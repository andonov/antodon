%% learn_vllm_analyzer.erl — Failure analyzer tuned for local LLMs
%%
%% Mirrors learn_llm_analyzer but uses tighter, more explicit prompts
%% that work reliably with 7-8B models served via vLLM.  Key differences:
%%
%%   • Single-pass (no batch variant for now — avoids huge contexts)
%%   • Very explicit JSON schema in the prompt
%%   • Strict temperature=0.1 for deterministic output
%%   • Shorter system prompt to save context window

-module(learn_vllm_analyzer).
-behaviour(learn_analyzer).
-include("learn.hrl").

-export([analyze_single/1, analyze_batch/1]).

-define(SYSTEM_PROMPT, <<
    "You analyze AI agent failures and output ONLY valid JSON.\n"
    "Find the root cause and suggest a concrete fix.\n\n"
    "Output exactly this JSON and nothing else:\n"
    "{\"fixes\": [{\"fix_type\": \"skill|checklist|routing_rule|anti_pattern|code_template\","
    " \"content\": \"<the actual rule or checklist>\","
    " \"applies_when\": \"<specific trigger condition>\","
    " \"confidence\": 0.0-1.0,"
    " \"reasoning\": \"<one sentence why this helps>\"}]}"
>>).

%% ---------------------------------------------------------------------------
%% learn_analyzer callbacks
%% ---------------------------------------------------------------------------

-spec analyze_single(#trace{}) -> [#candidate_fix{}].
analyze_single(#trace{outcome = #outcome{status = success}} = _Trace) ->
    [];   %% only analyze failures/partials
analyze_single(Trace) ->
    Prompt = build_prompt(Trace),
    Model  = learn_llm_cfg:model(),
    case learn_llm:chat(Model, ?SYSTEM_PROMPT, Prompt, #{temperature => 0.1}) of
        {ok, Text}    -> parse_fixes(Text, [Trace#trace.trace_id]);
        {error, Reason} ->
            logger:warning("[vllm_analyzer] LLM call failed for ~s: ~p",
                           [Trace#trace.trace_id, Reason]),
            []
    end.

-spec analyze_batch([#trace{}]) -> [#candidate_fix{}].
analyze_batch([]) -> [];
analyze_batch(Traces) ->
    %% Analyze each trace independently to keep context small for local models
    lists:flatmap(fun analyze_single/1, Traces).

%% ---------------------------------------------------------------------------
%% Internal
%% ---------------------------------------------------------------------------

build_prompt(#trace{task_input   = Input,
                    final_output = Output,
                    outcome      = Outcome,
                    steps        = Steps,
                    environment  = Env}) ->
    StepCount = length(Steps),
    %% STEM perception data — populated when using learn_stem_tracer
    Intent   = maps:get(intent,  Env, <<>>),
    Domain   = maps:get(domain,  Env, <<>>),
    Strategy = hd([maps:get(strategy, maps:get(metadata, S, #{}), <<>>)
                   || S <- Steps, S#step.step_type =:= llm_call] ++ [<<>>]),
    OutStatus = case Outcome of
        #outcome{status = S, score = Sc, reasoning = R} ->
            iolist_to_binary([
                atom_to_binary(S, utf8),
                case Sc of
                    undefined -> <<>>;
                    _         -> [" score=", float_to_binary(Sc, [{decimals, 2}])]
                end,
                case R of
                    undefined -> <<>>;
                    _         -> ["\nReason: ", R]
                end
            ]);
        _ -> <<"unknown">>
    end,
    OutputText = case Output of
        undefined -> <<"(no output)">>;
        <<>>      -> <<"(empty)">>;
        O         -> clip(O, 400)
    end,
    StemCtx = iolist_to_binary([
        case Intent   of <<>> -> <<>>; I  -> ["Intent: ",   I,  "\n"] end,
        case Domain   of <<>> -> <<>>; D  -> ["Domain: ",   D,  "\n"] end,
        case Strategy of <<>> -> <<>>; St -> ["Strategy: ", St, "\n"] end
    ]),
    iolist_to_binary([
        case StemCtx of <<>> -> <<>>; Ctx -> ["CONTEXT:\n", Ctx, "\n"] end,
        "TASK: ",   clip(Input, 300),  "\n",
        "OUTPUT: ", OutputText,         "\n",
        "OUTCOME: ",OutStatus,          "\n",
        "STEPS: ",  integer_to_binary(StepCount), "\n\n",
        "What specific rule or checklist would prevent this failure?"
    ]).

parse_fixes(Text, SourceTraceIds) ->
    case learn_llm:parse_json(Text) of
        #{<<"fixes">> := Fixes} when is_list(Fixes) ->
            Cands = lists:filtermap(fun(F) -> to_candidate(F, SourceTraceIds) end, Fixes),
            %% why a correction may give no rule: the model proposed none, or
            %% proposed some without content or applies_when
            logger:notice("[vllm_analyzer] ~s: ~b fixes proposed, ~b kept~s",
                          [hd(SourceTraceIds ++ [<<"?">>]), length(Fixes), length(Cands),
                           case Fixes of [] -> [" (model: ", clip(Text, 160), ")"]; _ -> "" end]),
            Cands;
        _ ->
            logger:warning("[vllm_analyzer] Could not parse JSON from: ~s",
                           [clip(Text, 200)]),
            []
    end.

to_candidate(F, SourceTraceIds) ->
    Content  = maps:get(<<"content">>,     F, <<>>),
    AppliesW = maps:get(<<"applies_when">>,F, <<>>),
    case Content =:= <<>> orelse AppliesW =:= <<>> of
        true  -> false;
        false ->
            FixTypeStr = maps:get(<<"fix_type">>,   F, <<"skill">>),
            FixType    = safe_atom(FixTypeStr, skill),
            Confidence = to_float(maps:get(<<"confidence">>, F, 0.5)),
            Reasoning  = maps:get(<<"reasoning">>,  F, <<>>),
            {true, #candidate_fix{
                fix_id           = learn_utils:new_id(),
                fix_type         = FixType,
                content          = Content,
                applies_when     = AppliesW,
                source_trace_ids = SourceTraceIds,
                confidence       = Confidence,
                reasoning        = Reasoning,
                created_at       = erlang:system_time(millisecond)
            }}
    end.

safe_atom(Bin, Default) ->
    ValidAtoms = [skill, checklist, routing_rule, anti_pattern, code_template],
    A = binary_to_atom(Bin, utf8),
    case lists:member(A, ValidAtoms) of true -> A; false -> Default end.

to_float(N) when is_integer(N) -> float(N);
to_float(N) when is_float(N)   -> N;
to_float(_)                    -> 0.5.

clip(B, N) when byte_size(B) =< N -> B;
clip(B, N) -> <<(binary:part(B, 0, N))/binary, "...">>.

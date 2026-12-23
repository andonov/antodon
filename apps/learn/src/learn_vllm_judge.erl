%% learn_vllm_judge.erl — Outcome evaluator tuned for local LLMs
%%
%% Difference from learn_llm_judge (OpenAI variant):
%%   • Single-pass: asks for score + reasoning in one call
%%   • No criteria-generation step (saves one LLM round-trip)
%%   • Explicit JSON schema, strict temperature, output clipping
%%   • Works reliably with Llama-3, Mistral, Qwen, Phi-3 etc.

-module(learn_vllm_judge).
-behaviour(learn_signal).
-include("learn.hrl").

-export([evaluate/1]).

-define(SUCCESS_THRESHOLD, 0.75).
-define(PARTIAL_THRESHOLD,  0.40).

-define(SYSTEM_PROMPT, <<
    "You evaluate AI agent responses and output ONLY valid JSON.\n"
    "Score the response from 0.0 (completely wrong) to 1.0 (perfect).\n\n"
    "Output exactly this JSON and nothing else:\n"
    "{\"score\": 0.0-1.0, \"reasoning\": \"one sentence explanation\"}"
>>).

%% ---------------------------------------------------------------------------
%% learn_signal callback
%% ---------------------------------------------------------------------------

-spec evaluate(#trace{}) -> #outcome{}.
evaluate(#trace{final_output = undefined}) ->
    make_outcome(0.0, <<"No output produced">>);
evaluate(#trace{final_output = <<>>}) ->
    make_outcome(0.0, <<"Empty output">>);
evaluate(#trace{task_input = Task, final_output = Output}) ->
    Prompt = iolist_to_binary([
        "TASK: ",     clip(Task,   300), "\n",
        "RESPONSE: ", clip(Output, 500), "\n\n",
        "Score this response 0.0-1.0."
    ]),
    Model = learn_llm_cfg:model(),
    case learn_llm:chat(Model, ?SYSTEM_PROMPT, Prompt,
                             #{temperature => 0.0, max_tokens => 128}) of
        {error, Reason} ->
            logger:warning("[vllm_judge] LLM call failed: ~p", [Reason]),
            make_outcome(0.5, <<"Evaluation failed — defaulting to partial"/utf8>>);
        {ok, Text} ->
            parse_result(Text)
    end.

%% ---------------------------------------------------------------------------
%% Internal
%% ---------------------------------------------------------------------------

parse_result(Text) ->
    case learn_llm:parse_json(Text) of
        #{<<"score">> := RawScore, <<"reasoning">> := Reasoning} ->
            Score = clamp(to_float(RawScore), 0.0, 1.0),
            make_outcome(Score, Reasoning);
        #{<<"score">> := RawScore} ->
            Score = clamp(to_float(RawScore), 0.0, 1.0),
            make_outcome(Score, <<"(no reasoning)">>);
        _ ->
            %% Last resort: scan for a float in the text
            case re:run(Text, "([0-9]+\\.?[0-9]*)",
                        [{capture, all_but_first, binary}]) of
                {match, [Num | _]} ->
                    Score = clamp(to_float(binary_to_float_safe(Num)), 0.0, 1.0),
                    make_outcome(Score, <<"(score extracted from text)">>);
                _ ->
                    logger:warning("[vllm_judge] Could not parse score from: ~s",
                                   [clip(Text, 100)]),
                    make_outcome(0.5, <<"Parse failed — defaulting to partial"/utf8>>)
            end
    end.

make_outcome(Score, Reasoning) ->
    Status = if
        Score >= ?SUCCESS_THRESHOLD -> success;
        Score >= ?PARTIAL_THRESHOLD -> partial;
        true                        -> failure
    end,
    #outcome{
        status        = Status,
        score         = Score,
        signal_source = <<"vllm_judge">>,
        reasoning     = Reasoning
    }.

to_float(N) when is_integer(N) -> float(N);
to_float(N) when is_float(N)   -> N;
to_float(B) when is_binary(B)  -> binary_to_float_safe(B);
to_float(_)                    -> 0.5.

binary_to_float_safe(B) ->
    try binary_to_float(B)
    catch _:_ ->
        try float(binary_to_integer(B))
        catch _:_ -> 0.5
        end
    end.

clamp(V, Min, _Max) when V < Min -> Min;
clamp(V, _Min, Max) when V > Max -> Max;
clamp(V, _, _) -> V.

clip(B, N) when byte_size(B) =< N -> B;
clip(B, N) -> <<(binary:part(B, 0, N))/binary, "...">>.

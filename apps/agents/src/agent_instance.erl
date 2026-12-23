%% agent_instance.erl
%% The agent of one eagent instance: its model, tools and system prompt
%% (device_profiles), and one conversation per thread (eagent_chat:thread/1).
%% A chat goes to the model through the chat completions API with the
%% instance's tools; tool calls run in parallel (agent_tools), their
%% results go back to the model, for up to 5 rounds.
-module(agent_instance).
-behaviour(gen_server).

-include_lib("agents/include/agent_logging.hrl").

-export([start_link/1, execute/2, execute/3, get_state/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-ifdef(TEST).
-export([tool_message/2, max_tool_rounds/0, schema_ok/2, ordered_schema/1, budget_note/3, compact_tool_results/3, proof_honesty/2, proof_honesty/3, reflect/4]).
-endif.

-record(state, {
    id :: binary(),
    name :: binary(),
    type :: atom(),
    model :: binary(),
    tools :: [atom()],
    system_prompt :: binary(),
    conversation_history = [] :: [map()],   %% the current thread's, newest first
    metrics :: map(),
    created_at :: erlang:timestamp(),
    last_activity :: erlang:timestamp(),
    local_endpoint :: map() | undefined,    %% #{base_url, api_key} from model selection
    %% conversation threads, by who asks: #{Thread => {LastUsed, History}}
    threads = #{} :: map(),
    %% the profile's work settings (device_profiles): tool rounds per request
    %% (undefined: the node's, max_tool_rounds/0), and a JSON schema the
    %% answer must follow (undefined: free text)
    max_tool_rounds :: pos_integer() | undefined,
    output_schema :: map() | undefined,
    %% how much the model may vary its answer (undefined: the caller's creativity, else the
    %% model server's own default); work whose answer must be exact asks for 0
    temperature :: number() | undefined
}).

-define(MAX_THREADS, 50).
-define(MAX_HISTORY, 12).            %% messages kept per thread (6 turns)

%% -- API --------------------------------------------------------------------------

start_link(Config) ->
    gen_server:start_link(?MODULE, Config, []).

execute(Pid, Action) ->
    gen_server:call(Pid, {execute, Action}, 60000).

%% With a caller-chosen timeout: an eagent instance's answer may take several
%% model rounds (tools, asking another owner) through a busy model.
execute(Pid, Action, Timeout) ->
    gen_server:call(Pid, {execute, Action}, Timeout).

get_state(Pid) ->
    gen_server:call(Pid, get_state).

%% -- gen_server -------------------------------------------------------------------

init(Config) ->
    process_flag(trap_exit, true),
    %% model and runtime endpoint: the product's policy (models:endpoint/2),
    %% else eAgent's model selection (select_model/1)
    {SelectedModel, LocalEndpoint} =
        case models:endpoint(chat, #{instance => maps:get(id, Config, undefined),
                                     task => maps:get(type, Config, ai),
                                     need_tools => maps:get(tools, Config, []) =/= []}) of
            {ok, #{model := PM} = PEP} ->
                %% a profile's own model name still wins
                {maps:get(model, Config, PM), maps:with([base_url, api_key], PEP)};
            {none, _} ->
                %% the agent starts; each of its calls answers {error, {no_model, Why}}
                {maps:get(model, Config, <<"none">>), undefined};
            default ->
                select_model(Config)
        end,
    State = #state{
        id = maps:get(id, Config, generate_id()),
        name = maps:get(name, Config, <<"agent">>),
        type = maps:get(type, Config, ai),
        model = SelectedModel,
        tools = maps:get(tools, Config, []),
        system_prompt = maps:get(system_prompt, Config, <<"You are a helpful assistant.">>),
        metrics = #{total_requests => 0, successful_requests => 0, failed_requests => 0, total_tokens => 0},
        created_at = erlang:timestamp(),
        last_activity = erlang:timestamp(),
        local_endpoint = LocalEndpoint,
        max_tool_rounds = maps:get(max_tool_rounds, Config, undefined),
        output_schema = maps:get(output_schema, Config, undefined),
        temperature = maps:get(temperature, Config, undefined)},
    %% model selection's usage registry, where it runs (the optional model_select app)
    _ = whereis(model_selection_strategy) =/= undefined andalso
        model_selection_strategy:register_model_usage(self(), SelectedModel),
    %% who this agent acts for, for tools that check (tools_mcp, eagent_owners;
    %% profile agents are "profile-<instance>"); copied into tool-call processes
    put(eagent_agent_id, State#state.id),
    logger:update_process_metadata(#{agent => State#state.id}),
    {ok, State}.

%% Action: #{action => <<"chat">>, message, thread?}. Thread: whose
%% conversation this message continues (default <<"default">>); none: no
%% history at all, the answer stands alone (a monitoring analysis, another
%% owner's question).
handle_call({execute, #{action := <<"chat">>, message := _} = Action}, _From, State) ->
    Thread = maps:get(thread, Action, <<"default">>),
    %% the owners waiting on this answer (eagent_owners), for its ask_owner calls
    put(eagent_ask_chain, maps:get(chain, Action, [])),
    %% this request's work settings, over the profile's (eagent_chat:work/0)
    Work = maps:get(work, Action, #{}),
    case task_tools(maps:get(task_tools, Work, undefined)) of
        {error, Why} ->
            {reply, {error, {task_tools, Why}}, State};
        {ok, Task, TaskTools} ->
            try chat_call(Action, Thread, Work, TaskTools, State)
            after stop_task_tools(Task)
            end
    end;
handle_call(get_state, _From, State) ->
    {reply, #{id => State#state.id, name => State#state.name, type => State#state.type,
              model => State#state.model, tools => State#state.tools,
              system_prompt => State#state.system_prompt, metrics => State#state.metrics,
              threads => maps:size(State#state.threads),
              created_at => State#state.created_at, last_activity => State#state.last_activity}, State};
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) -> {noreply, State}.
handle_info(_Info, State) -> {noreply, State}.
terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% One chat request; TaskTools are this request's own (task_tools), added to
%% the instance's and gone with it.
chat_call(#{message := Message} = _Action, Thread, Work, TaskTools, State) ->
    %% a public request (public_handler): only the tools that read
    Public = maps:get(public, Work, false) =:= true,
    case Public of true -> put(eagent_public, true); false -> erase(eagent_public) end,
    Tools = case Public of
        true -> [T || T <- State#state.tools ++ TaskTools, agent_tools:public_safe(T)];
        false -> State#state.tools ++ TaskTools
    end,
    %% how to reason about this request (eagent_strategy, chosen by the pipeline)
    Strategy = maps:get(strategy, Work, undefined),
    Prompt0 = case Strategy of
        undefined -> State#state.system_prompt;
        S -> <<(State#state.system_prompt)/binary, "\n\n", (eagent_strategy:instruction(S))/binary>>
    end,
    %% the caller's behaviour parameters (eagent_callers), once the profile
    %% has some confidence; until then eagent's own defaults stay
    Params = maps:get(params, Work, #{}),
    {Prompt, Rounds} = apply_params(Params, Prompt0, maps:get(max_tool_rounds, Work, State#state.max_tool_rounds)),
    NewState = State#state{last_activity = erlang:timestamp(),
                           conversation_history = thread_history(Thread, State),
                           system_prompt = Prompt,
                           tools = Tools,
                           max_tool_rounds = Rounds,
                           output_schema = maps:get(output_schema, Work, State#state.output_schema),
                           temperature = maps:get(temperature, Work, State#state.temperature)},
    erase(tool_call_log),
    erase(chat_fallback),
    erase(formal_verdicts),
    Result = process_chat(Message, NewState),
    Fallback = case erase(chat_fallback) of undefined -> null; M -> M end,
    Calls = lists:reverse(case erase(tool_call_log) of undefined -> []; L -> L end),
    erase(eagent_ask_chain),
    case Result of
        {ok, Response0, UpdatedState} when is_map(Response0) ->
            %% an answer held to the profile's schema (output_schema)
            Response1 = proof_honesty(structured(Response0, Message, NewState), erase(formal_verdicts),
                                      lists:member(formal_check, NewState#state.tools)),
            %% reflexion: the draft reviewed against what the tools returned
            Response = case Strategy =:= reflexion andalso NewState#state.output_schema =:= undefined of
                true -> reflect(Response1, Message, Calls, State, NewState);
                false -> Response1
            end,
            %% the tools this answer used, in order: fast_path learns procedures from them
            %% model_fallback: the smaller model answered (openai_chat), or null
            %% the profile's own settings again for the next request
            Kept = UpdatedState#state{max_tool_rounds = State#state.max_tool_rounds,
                                      output_schema = State#state.output_schema,
                                      temperature = State#state.temperature,
                                      system_prompt = State#state.system_prompt,
                                      tools = State#state.tools},
            {reply, {ok, Response#{tool_calls => Calls, model_fallback => Fallback}},
             keep_thread(Thread, update_metrics(Kept, successful_request))};
        {error, Reason} ->
            %% the profile's own settings again, after a failed request too
            Restored = NewState#state{max_tool_rounds = State#state.max_tool_rounds,
                                      output_schema = State#state.output_schema,
                                      temperature = State#state.temperature,
                                      system_prompt = State#state.system_prompt,
                                      tools = State#state.tools},
            {reply, {error, Reason}, keep_thread(Thread, update_metrics(Restored, failed_request))}
    end.

%% This run's temperature: the profile's or the request's (device_profiles `temperature`),
%% else the caller's creativity (apply_params), else none and the model server decides.
temperature(#state{temperature = T}) when is_number(T) -> T;
temperature(_) -> get(eagent_temperature).

%% formal_check's verdicts in this request, in the agent's own process: an
%% answer that claims a proof Lean never gave gets a note saying so. The model
%% wrote "I have successfully proven ..." after twelve invalid checks
%% (examples/formal-check, interlock, 2026-11-27).
note_verdict(Call, {ok, #{<<"verified">> := V}}) when is_boolean(V) ->
    case tool_name(Call) of
        <<"formal_check">> -> put(formal_verdicts, [V | case get(formal_verdicts) of undefined -> []; L -> L end]);
        _ -> ok
    end;
note_verdict(_, _) -> ok.

tool_name(#{<<"function">> := #{<<"name">> := N}}) -> N;
tool_name(#{<<"name">> := N}) -> N;
tool_name(_) -> undefined.

proof_honesty(#{message := Msg} = R, Verdicts) when is_list(Verdicts), Verdicts =/= [], is_binary(Msg) ->
    case lists:member(true, Verdicts) orelse not claims_proof(Msg) of
        true -> R;
        false ->
            ?LOG_WARNING("[AGENT_CHAT] the answer claims a proof after ~b formal_check verdict(s), none valid",
                         [length(Verdicts)]),
            R#{message => <<Msg/binary, "\n\n(Note: Lean verified none of the statements in this answer: all ",
                            (integer_to_binary(length(Verdicts)))/binary,
                            " formal checks were refused. Treat every claim above as unproven.)">>}
    end;
proof_honesty(R, _) -> R.

%% An instance that has formal_check and answers "verified by Lean" without a
%% single check: also noted.
proof_honesty(#{message := Msg} = R, Verdicts, true) when (Verdicts =:= undefined orelse Verdicts =:= []),
                                                       is_binary(Msg) ->
    case re:run(Msg, "(?i)(verified by lean|lean (has )?(verified|proved|confirmed)|formally (verified|proved|proven))",
                [{capture, none}]) of
        match ->
            ?LOG_WARNING("[AGENT_CHAT] the answer claims Lean verified it, without a formal_check call"),
            R#{message => <<Msg/binary, "\n\n(Note: no formal check was made for this answer: nothing in it was "
                            "verified by Lean.)">>};
        nomatch -> R
    end;
proof_honesty(R, Verdicts, _) ->
    proof_honesty(R, Verdicts).

claims_proof(Msg) ->
    re:run(Msg, "(?i)\\b(proven|proved|verified|confirmed by lean|lean (has )?(confirmed|verified|proved))\\b",
           [{capture, none}]) =:= match.

%% A task's tools for this request (tools_mcp:start_task/2): the server's
%% name and the tools as atoms; none without task_tools.
task_tools(undefined) -> {ok, none, []};
task_tools({Template, Params}) ->
    case catch tools_mcp:start_task(Template, Params) of
        {ok, Server, Names} ->
            ?LOG_INFO("[AGENT_CHAT] task tools ~ts started: ~p tool(s)", [Server, length(Names)]),
            {ok, Server, [binary_to_existing_atom(N) || N <- Names]};
        {error, Why} -> {error, Why};
        Other -> {error, Other}
    end.

stop_task_tools(none) -> ok;
stop_task_tools(Server) -> catch tools_mcp:stop_task(Server), ok.

%% -- Chat --------------------------------------------------------------------------

%% Chat API implementation (legacy)
process_chat(Message, State) ->
    Messages = build_messages(Message, State),
    Tools = agent_tools:get_enhanced_tools(State#state.tools),
    
    case agent:ensure_api_client(chat) of
        ok ->
            %% this run's temperature: the profile's or the request's first, then the
            %% caller's creativity; neither, and the model server decides
            ChatOpts0 = case temperature(State) of
                T when is_number(T) -> #{tools => Tools, tool_choice => <<"auto">>, temperature => T};
                _ -> #{tools => Tools, tool_choice => <<"auto">>}
            end,
            ChatOpts  = inject_endpoint(ChatOpts0, State#state.local_endpoint),
            case complete(State, Messages, ChatOpts) of
                {ok, Response} ->
                    handle_chat_response(Response, Messages, State);
                {error, Reason} ->
                    {error, Reason}
            end;
        Error ->
            {error, Error}
    end.

%% Helper functions for Chat API (legacy)
build_messages(UserMessage, State) ->
    SystemMsg = #{<<"role">> => <<"system">>, <<"content">> => State#state.system_prompt},
    UserMsg   = #{<<"role">> => <<"user">>,   <<"content">> => UserMessage},
    History   = lists:reverse(State#state.conversation_history),
    All       = [SystemMsg | History] ++ [UserMsg],
    %% Trim oldest history messages until estimated token count fits the
    %% context window.  Leaves headroom for the model's output tokens.
    trim_to_context_budget(All, context_budget()).

%% The model's window in tokens, less room for its answer: EAGENT_CONTEXT_TOKENS
%% (e.g. 110000 for a 140k model), default 52000.
context_budget() ->
    case catch list_to_integer(os:getenv("EAGENT_CONTEXT_TOKENS", "")) of
        N when is_integer(N), N >= 8000 -> N;
        _ -> 52000
    end.

%% Inside one run the messages only grow: a tool result may be 24,000
%% characters, and ten reads of code filled the window (a coding run reads
%% many files). Before each model call, the oldest tool results are reduced
%% to one line, oldest first, until the messages fit; the latest round's
%% results (the last Keep tool messages) are never touched.
compact_tool_results(Messages, Keep, Budget) ->
    case estimate_context_tokens(Messages) =< Budget of
        true -> Messages;
        false ->
            Idx = [I || {I, #{<<"role">> := <<"tool">>, <<"content">> := C}} <- lists:enumerate(Messages),
                        is_binary(C), not compacted(C)],
            Old = lists:sublist(Idx, max(0, length(Idx) - Keep)),
            compact(Messages, Old, Budget)
    end.

compact(Messages, [], _Budget) -> Messages;
compact(Messages, [I | Rest], Budget) ->
    M = lists:nth(I, Messages),
    C = maps:get(<<"content">>, M),
    Short = iolist_to_binary(io_lib:format("[earlier tool result, ~b characters, removed to keep the context "
                                           "small; call the tool again if you need it]", [string:length(C)])),
    Messages1 = lists:sublist(Messages, I - 1) ++ [M#{<<"content">> => Short}] ++ lists:nthtail(I, Messages),
    ?LOG_INFO("[AGENT_CHAT] context over ~p tokens: an earlier tool result removed", [Budget]),
    case estimate_context_tokens(Messages1) =< Budget of
        true -> Messages1;
        false -> compact(Messages1, Rest, Budget)
    end.

compacted(<<"[earlier tool result, ", _/binary>>) -> true;
compacted(_) -> false.

%% Rough token estimate: 4 chars ≈ 1 token, plus 10 per-message overhead.
estimate_context_tokens(Messages) ->
    lists:foldl(fun(Msg, Acc) ->
        Bytes = case maps:get(<<"content">>, Msg, <<>>) of
            B when is_binary(B) -> byte_size(B);
            L when is_list(L)   ->
                lists:foldl(fun(C, A) ->
                    A + case C of
                        #{<<"text">> := T} -> byte_size(T);
                        B2 when is_binary(B2) -> byte_size(B2);
                        _ -> 0
                    end
                end, 0, L);
            _ -> 0
        end,
        Acc + max(1, Bytes div 4) + 10
    end, 0, Messages).

%% Drop the oldest history message (index 1, right after the system message)
%% until the estimated token count is within Budget.
trim_to_context_budget(Messages, Budget) ->
    case estimate_context_tokens(Messages) =< Budget of
        true  -> Messages;
        false ->
            case Messages of
                [_Sys]                  -> Messages;   %% nothing left to drop
                [_Sys, _User]           -> Messages;   %% only system + user remain
                [Sys | [_Drop | Rest]]  ->
                    ?LOG_WARNING("[AGENT_CHAT] Context exceeds ~p token budget — "
                                 "dropping oldest history turn", [Budget]),
                    trim_to_context_budget([Sys | Rest], Budget)
            end
    end.

handle_chat_response(Response, Messages, State) ->
    %% Track costs
    track_cost(State, Response),
    
    case extract_tool_calls(Response) of
        [] ->
            Content = extract_message_content(Response),
            AssistantMsg = #{role => <<"assistant">>, content => Content},
            %% only the new turn: the request also holds the system prompt and the history
            NewHistory = update_history([user_message(Messages), AssistantMsg], State#state.conversation_history),
            UpdatedState = State#state{
                conversation_history = NewHistory,
                metrics = update_metrics_map(State#state.metrics, Response)
            },
            
            {ok, #{message => Content, response => Response}, UpdatedState};
        ToolCalls ->
            execute_tools_and_respond(ToolCalls, Response, Messages, State)
    end.

%% The model gave no answer after its tool calls: ask once more for the
%% answer, without tools. <<>> if it still says nothing.
%% The rounds used, for a profile that set its own (a long piece of work):
%% the model sees its budget instead of finding the end unannounced.
%% The caller's parameters for this request: the prompt with their style,
%% the tool rounds (max_plan_steps, unless the request or profile set them),
%% and in the agent's process the temperature (creativity), the passages a
%% document search returns (memory_breadth) and how often to reflect
%% (self_reflection_every). Below a confidence of 0.2 nothing changes.
apply_params(#{confidence := C} = P, Prompt, Rounds) when C >= 0.2 ->
    put(eagent_temperature, round((0.1 + 0.6 * maps:get(creativity, P, 0.5)) * 100) / 100),
    put(eagent_kb_breadth, maps:get(memory_breadth, P, 10)),
    put(eagent_reflect_every, maps:get(self_reflection_every, P, 5)),
    Style = eagent_callers:instruction(P),
    {case Style of <<>> -> Prompt; _ -> <<Prompt/binary, "\n\n", Style/binary>> end,
     case Rounds of undefined -> maps:get(max_plan_steps, P, undefined); R -> R end};
apply_params(_, Prompt, Rounds) ->
    [erase(K) || K <- [eagent_temperature, eagent_kb_breadth, eagent_reflect_every]],
    {Prompt, Rounds}.

%% Every self_reflection_every tool rounds, a pause to check the course.
reflect_note(Done) ->
    case get(eagent_reflect_every) of
        N when is_integer(N), N > 0, Done rem N =:= 0 ->
            [#{<<"role">> => <<"user">>,
               <<"content">> => <<"[Pause and check: do the results so far answer the question? If they do, answer now; "
                                  "if not, say what is still missing and get only that.]">>}];
        _ -> []
    end.

budget_note(_Done, _Max, #state{max_tool_rounds = undefined}) ->
    [];
budget_note(Done, Max, _State) ->
    [#{<<"role">> => <<"user">>,
       <<"content">> => iolist_to_binary(io_lib:format(
           "[Tool round ~b of ~b done. Use the rest only as you need it; act on what you have learned "
           "(propose, decide, answer) rather than reading more than the task needs.]", [Done, Max]))}].

%% structured(Response, UserMessage, State) -> Response: with an output_schema,
%% an answer that is not JSON of that shape is restated once, the server
%% constraining the output to the schema (response_format json_schema).
structured(Response, _Message, #state{output_schema = undefined}) ->
    Response;
structured(#{message := Content} = Response, Message, State) when is_binary(Content) ->
    case schema_ok(Content, State#state.output_schema) of
        true -> Response;
        false ->
            Msgs = [#{<<"role">> => <<"system">>, <<"content">> => State#state.system_prompt},
                    #{<<"role">> => <<"user">>, <<"content">> => to_text(Message)},
                    #{<<"role">> => <<"assistant">>, <<"content">> => Content},
                    #{<<"role">> => <<"user">>, <<"content">> =>
                          <<"Restate your answer above as JSON following the required schema; keep its content.">>}],
            Opts = inject_endpoint(#{response_format => #{<<"type">> => <<"json_schema">>,
                                                          <<"json_schema">> => #{<<"name">> => <<"answer">>,
                                                                                 <<"schema">> => ordered_schema(State#state.output_schema)}}},
                                   State#state.local_endpoint),
            case catch complete(State, Msgs, Opts) of
                {ok, R} ->
                    C = extract_message_content(R),
                    case schema_ok(C, State#state.output_schema) of
                        true -> Response#{message => C, restated => true};
                        false -> Response
                    end;
                _ -> Response
            end
    end;
structured(Response, _Message, _State) ->
    Response.

%% The schema with each object's properties in a fixed order: the required
%% ones in the order `required` lists them, then the others by name. The
%% server's constrained decoding writes the fields in the order the schema
%% lists them, and a map has no order of its own: a schema whose order was
%% lost came back with its reasoning fields last and its answers garbled
%% (L2's team leaders, 2026-11-30). A property list encodes as an object in
%% its order.
ordered_schema(#{} = S) ->
    S1 = case maps:get(<<"items">>, S, undefined) of
             Items when is_map(Items) -> S#{<<"items">> := ordered_schema(Items)};
             _ -> S
         end,
    case maps:get(<<"properties">>, S1, undefined) of
        Props when is_map(Props), map_size(Props) > 0 ->
            Req = [K || K <- maps:get(<<"required">>, S1, []), maps:is_key(K, Props)],
            Keys = Req ++ lists:sort(maps:keys(Props) -- Req),
            S1#{<<"properties">> := [{K, ordered_schema(maps:get(K, Props))} || K <- Keys]};
        _ -> S1
    end;
ordered_schema(S) ->
    S.

%% JSON that follows the schema: the part of JSON Schema a structured answer
%% uses (type, required, properties, items, minItems, maxItems, enum), at every
%% level. A one-card plan missing a required field passed the earlier check
%% (top-level keys only) and was never restated (a project-manager instance, 2026-11-22).
schema_ok(Content, Schema) ->
    try jsx:decode(Content, [return_maps]) of
        V -> conforms(V, Schema)
    catch _:_ -> false
    end.

conforms(V, S) when is_map(S) ->
    type_ok(V, maps:get(<<"type">>, S, undefined))
        andalso enum_ok(V, maps:get(<<"enum">>, S, undefined))
        andalso case V of
                    M when is_map(M) ->
                        lists:all(fun(K) -> maps:is_key(K, M) end, maps:get(<<"required">>, S, []))
                            andalso lists:all(fun({K, Sub}) -> not maps:is_key(K, M) orelse conforms(maps:get(K, M), Sub) end,
                                              maps:to_list(maps:get(<<"properties">>, S, #{})));
                    L when is_list(L) ->
                        length(L) >= maps:get(<<"minItems">>, S, 0)
                            andalso length(L) =< maps:get(<<"maxItems">>, S, length(L))
                            andalso case maps:get(<<"items">>, S, undefined) of
                                        Items when is_map(Items) -> lists:all(fun(X) -> conforms(X, Items) end, L);
                                        _ -> true
                                    end;
                    _ -> true
                end;
conforms(_V, _S) ->
    true.

type_ok(_, undefined) -> true;
type_ok(V, <<"object">>) -> is_map(V);
type_ok(V, <<"array">>) -> is_list(V);
type_ok(V, <<"string">>) -> is_binary(V);
type_ok(V, <<"integer">>) -> is_integer(V);
type_ok(V, <<"number">>) -> is_number(V);
type_ok(V, <<"boolean">>) -> is_boolean(V);
type_ok(V, <<"null">>) -> V =:= null;
type_ok(V, Ts) when is_list(Ts) -> lists:any(fun(T) -> type_ok(V, T) end, Ts);
type_ok(_, _) -> true.

enum_ok(_, undefined) -> true;
enum_ok(V, E) when is_list(E) -> lists:member(V, E);
enum_ok(_, _) -> true.

to_text(M) when is_binary(M) -> M;
to_text(M) -> iolist_to_binary(io_lib:format("~p", [M])).

%% Tool rounds per request: 5, or EAGENT_MAX_TOOL_ROUNDS for this node (1..30).
%% A planner reading a repository needs more rounds than a device owner
%% reading a metric (a project-manager instance, 2026-11-22).
max_tool_rounds() ->
    case catch list_to_integer(os:getenv("EAGENT_MAX_TOOL_ROUNDS", "5")) of
        N when is_integer(N), N >= 1, N =< 30 -> N;
        _ -> 5
    end.

wrap_up() ->
    #{<<"role">> => <<"user">>,
      <<"content">> => <<"[No more tool calls are possible for this request. Give your answer now, with what "
                         "the tool results above give you, in the form your instructions ask for (if they ask "
                         "for JSON, JSON only). Say plainly what is still unknown and who could tell.]">>}.

%% Reflexion's second pass: the draft, the question and what the tools
%% returned go back to the model once, to check and correct; its answer
%% replaces the draft. Any failure keeps the draft.
reflect(#{message := Draft} = Response, Message, Calls, State0, State) when is_binary(Draft), Draft =/= <<>> ->
    Evidence = iolist_to_binary([[<<"\n- ">>, to_text(T), <<": ">>, clip(to_text(R), 1500)]
                                 || #{tool := T, result := R} <- Calls]),
    Ask = #{<<"role">> => <<"user">>,
            <<"content">> => iolist_to_binary([
                <<"Review your draft answer above before it is sent. Check every statement against the facts and ">>,
                <<"the tool results you had">>,
                case Evidence of <<>> -> <<" (there were none)">>; _ -> [<<":">>, Evidence] end,
                <<"\nCorrect anything wrong or unsupported, fill a real gap if you can, and remove what is not ">>,
                <<"needed. Reply with the final answer only; if the draft is right, repeat it.">>])},
    Msgs = [#{<<"role">> => <<"system">>, <<"content">> => State0#state.system_prompt},
            #{<<"role">> => <<"user">>, <<"content">> => to_text(Message)},
            #{<<"role">> => <<"assistant">>, <<"content">> => Draft}, Ask],
    case catch complete(State, Msgs, inject_endpoint(#{}, State#state.local_endpoint)) of
        {ok, R} ->
            case extract_message_content(R) of
                Final when is_binary(Final), byte_size(Final) > 0 -> Response#{message => Final, reflexion => revised};
                _ -> Response#{reflexion => kept}
            end;
        _ -> Response#{reflexion => kept}
    end;
reflect(Response, _, _, _, _) ->
    Response.

-ifdef(TEST).
%% reflect/5 with an agent's state that has only this system prompt.
reflect(Response, Message, Calls, SystemPrompt) ->
    S = #state{system_prompt = SystemPrompt},
    reflect(Response, Message, Calls, S, S).
-endif.

clip(B, N) when byte_size(B) > N -> <<(binary:part(B, 0, N))/binary, "...">>;
clip(B, _) -> B.

nudge(State, Messages) ->
    Ask = #{<<"role">> => <<"user">>,
            <<"content">> => <<"You have the tool results above. Answer the question now, in plain text, "
                               "without calling any tool.">>},
    Opts = inject_endpoint(#{}, State#state.local_endpoint),
    case catch complete(State, Messages ++ [Ask], Opts) of
        {ok, R} ->
            ?LOG_INFO("[AGENT_CHAT] empty answer after tool calls; asked again"),
            extract_message_content(R);
        _ -> <<>>
    end.

%% One model call of this chat. Once the smaller model has answered (the
%% main one was busy), the rest of the chat goes to it directly.
complete(State, Messages, Opts0) ->
    Opts = case get(chat_fallback) of
        undefined -> Opts0;
        _ -> Opts0#{fallback_only => true}
    end,
    %% on the node with the most free model slots (eagent_cluster; local alone)
    R = eagent_cluster:complete(State#state.model, Messages, Opts),
    case R of
        {ok, #{<<"eagent_fallback">> := M}} -> put(chat_fallback, M);
        _ -> ok
    end,
    R.

extract_tool_calls(Response) ->
    case maps:get(<<"choices">>, Response, []) of
        [] -> [];
        [Choice|_] ->
            Message = maps:get(<<"message">>, Choice, #{}),
            case maps:get(<<"tool_calls">>, Message, []) of
                Calls when is_list(Calls) -> Calls;
                _ -> []                                %% null
            end
    end.

extract_message_content(Response) ->
    case maps:get(<<"choices">>, Response, []) of
        [] -> <<"No response">>;
        [Choice|_] ->
            Message = maps:get(<<"message">>, Choice, #{}),
            case maps:get(<<"content">>, Message, null) of
                Content when is_binary(Content) -> Content;
                _ -> <<>>                              %% null: the model said nothing
            end
    end.

execute_tools_and_respond(ToolCalls, InitialResponse, Messages, State) ->
    put(chat_user_message, user_message(Messages)),
    execute_tools_and_respond(ToolCalls, InitialResponse, Messages, State, 0).

execute_tools_and_respond(ToolCalls, CallingResponse, Messages, State, Depth) ->
    % Check recursion depth to prevent infinite loops
    MaxDepth = case State#state.max_tool_rounds of undefined -> max_tool_rounds(); N -> N end,
    case Depth >= MaxDepth of
        true ->
            ?LOG_WARNING("[AGENT_CHAT] Max tool call depth (~p) reached in Chat API, stopping recursion", [MaxDepth]),
            {ok, #{message => <<"Maximum tool call depth reached. Please refine your request.">>, response => #{}}, State};
        false ->
            ToolResults = execute_tool_calls(ToolCalls),
            
            ToolMessages = create_tool_messages(ToolCalls, ToolResults),
            %% the model's own message with its tool calls, then their results;
            %% older results reduced to a line if the run outgrows the window
            UpdatedMessages = compact_tool_results(Messages ++ [assistant_message(CallingResponse) | ToolMessages],
                                                   length(ToolMessages), context_budget()),

            %% the same tools as the first request: a model may need another
            %% round (read a metric, then ask another owner); the last round
            %% before MaxDepth gets none and is told so, so it answers with
            %% what it has instead of announcing one more call
            {Tools, UpdatedMessages1} = case Depth + 1 >= MaxDepth of
                true -> {[], UpdatedMessages ++ [wrap_up()]};
                false -> {agent_tools:get_enhanced_tools(State#state.tools),
                          UpdatedMessages ++ budget_note(Depth + 1, MaxDepth, State) ++ reflect_note(Depth + 1)}
            end,
            RecurOpts = inject_endpoint(case Tools of
                                            [] -> #{};
                                            _ -> #{tools => Tools, tool_choice => <<"auto">>}
                                        end, State#state.local_endpoint),
            case complete(State, UpdatedMessages1, RecurOpts) of
                {ok, FinalResponse} ->
                    case extract_tool_calls(FinalResponse) of
                        [] ->
                            % No more tool calls, return the final response; an empty
                            % one (content null, seen after tool rounds) gets one nudge
                            Content = case extract_message_content(FinalResponse) of
                                <<>> -> nudge(State, UpdatedMessages1);
                                C -> C
                            end,
                            %% the question and the final answer (tool rounds are not kept)
                            UserMsg = case erase(chat_user_message) of undefined -> user_message(Messages); U -> U end,
                            NewHistory = update_history([UserMsg, #{role => <<"assistant">>, content => Content}],
                                                        State#state.conversation_history),
                            
                            UpdatedState = State#state{
                                conversation_history = NewHistory,
                                metrics = update_metrics_map(State#state.metrics, FinalResponse)
                            },
                            
                            {ok, #{message => Content, response => FinalResponse}, UpdatedState};
                        MoreToolCalls ->
                            % Handle recursive tool calls
                            ?LOG_DEBUG("[AGENT_CHAT] Detected more tool calls in Chat API follow-up: ~p", [length(MoreToolCalls)]),
                            execute_tools_and_respond(MoreToolCalls, FinalResponse, UpdatedMessages, State, Depth + 1)
                    end;
                {error, Reason} ->
                    {error, Reason}
            end
    end.

execute_tool_calls(ToolCalls) ->
    ?LOG_DEBUG("[TOOL_EXEC] Starting parallel execution of ~p tool calls", [length(ToolCalls)]),
    % Execute tool calls in parallel for better performance
    ParentPid = self(),
    
    % Spawn parallel execution tasks
    AgentId = get(eagent_agent_id),
    Chain = get(eagent_ask_chain),
    Tasks = lists:map(fun(ToolCall) ->
        spawn_link(fun() ->
            put(eagent_agent_id, AgentId),
            put(eagent_ask_chain, Chain),
            ToolInfo = case maps:get(<<"type">>, ToolCall, undefined) of
                <<"function">> ->
                    FunctionInfo = maps:get(<<"function">>, ToolCall, #{}),
                    #{name => maps:get(<<"name">>, FunctionInfo, undefined),
                      id => maps:get(<<"id">>, ToolCall, undefined)};
                <<"function_call">> ->
                    #{name => maps:get(<<"name">>, ToolCall, undefined),
                      id => maps:get(<<"call_id">>, ToolCall, undefined)};
                _ -> #{}
            end,
            ?LOG_DEBUG("[TOOL_EXEC] Executing tool: ~p", [ToolInfo]),
            StartTime = erlang:monotonic_time(millisecond),
            Result = execute_single_tool_call(ToolCall),
            Duration = erlang:monotonic_time(millisecond) - StartTime,
            ?LOG_DEBUG("[TOOL_EXEC] Tool ~p completed in ~pms", [maps:get(name, ToolInfo, unknown), Duration]),
            ParentPid ! {tool_result, self(), Result}
        end)
    end, ToolCalls),
    
    % Collect results in order
    %% one deadline for the batch (they run side by side): as long as its
    %% slowest kind of tool may take
    Deadline = erlang:monotonic_time(millisecond) + lists:max([tool_wait(C) || C <- ToolCalls]),
    Results = collect_tool_results(Tasks, [], Deadline),
    ?LOG_DEBUG("[TOOL_EXEC] All tool calls completed"),
    log_tool_calls(ToolCalls, Results),
    Results.

%% Remember each call of the current chat as #{tool, args, result} (newest
%% first) in the agent process; handle_call returns them with the answer.
log_tool_calls(ToolCalls, Results) when length(ToolCalls) =:= length(Results) ->
    Entries = lists:zipwith(fun(Call, {_Id, Result}) ->
                                {Name, ArgsJson} = call_name_args(Call),
                                Args = case ArgsJson of
                                    M when is_map(M) -> M;
                                    J -> try jsx:decode(J, [return_maps]) catch _:_ -> #{} end
                                end,
                                #{tool => Name, args => Args, result => Result};
                               (Call, Other) ->
                                {Name, _} = call_name_args(Call),
                                #{tool => Name, args => #{}, result => {error, Other}}
                            end, ToolCalls, Results),
    Old = case get(tool_call_log) of undefined -> []; L -> L end,
    put(tool_call_log, lists:reverse(Entries) ++ Old),
    ok;
log_tool_calls(_ToolCalls, _Results) ->
    ok.

call_name_args(#{<<"type">> := <<"function">>, <<"function">> := F}) ->
    {maps:get(<<"name">>, F, <<>>), maps:get(<<"arguments">>, F, <<"{}">>)};
call_name_args(#{<<"type">> := <<"function_call">>} = C) ->
    {maps:get(<<"name">>, C, <<>>), maps:get(<<"arguments">>, C, <<"{}">>)};
call_name_args(_) ->
    {<<>>, <<"{}">>}.

execute_single_tool_call(ToolCall) ->
    case maps:get(<<"type">>, ToolCall, undefined) of
        <<"function">> ->
            % Standard OpenAI function calling format (Chat API)
            ToolId = maps:get(<<"id">>, ToolCall),
            FunctionInfo = maps:get(<<"function">>, ToolCall),
            ToolName = maps:get(<<"name">>, FunctionInfo),
            ArgsJson = maps:get(<<"arguments">>, FunctionInfo),
            
            ?LOG_DEBUG("[TOOL_EXEC] Executing function: ~s (id: ~s)", [ToolName, ToolId]),
            ?LOG_DEBUG("[TOOL_EXEC] Arguments JSON: ~s", [ArgsJson]),
            
            % Safely decode arguments
            Args = try
                Decoded = jsx:decode(ArgsJson, [return_maps]),
                ?LOG_DEBUG("[TOOL_EXEC] Decoded arguments: ~p", [Decoded]),
                Decoded
            catch
                Type:Error ->
                    ?LOG_ERROR("[TOOL_EXEC] Failed to decode arguments: ~p:~p", [Type, Error]),
                    #{}
            end,
            
            % Convert tool name to atom safely
            ToolNameAtom = try
                binary_to_existing_atom(ToolName, utf8)
            catch
                _:_ -> binary_to_atom(ToolName, utf8)
            end,
            
            ?LOG_DEBUG("[TOOL_EXEC] Calling agent_tools:execute_tool(~p, ~p)", [ToolNameAtom, Args]),
            Result = agent_tools:execute_tool(ToolNameAtom, Args),
            ?LOG_DEBUG("[TOOL_EXEC] Tool ~s returned: ~p", [ToolName, case Result of
                {ok, Data} when is_binary(Data) andalso byte_size(Data) > 100 ->
                    {ok, <<(binary:part(Data, 0, 100))/binary, "...">>};
                Other -> Other
            end]),
            {ToolId, Result};
        <<"function_call">> ->
            % Responses API function calling format
            ToolId = maps:get(<<"call_id">>, ToolCall),
            ToolName = maps:get(<<"name">>, ToolCall),
            ArgsJson = maps:get(<<"arguments">>, ToolCall),
            
            ?LOG_DEBUG("[TOOL_EXEC] Executing function_call: ~s (call_id: ~s)", [ToolName, ToolId]),
            ?LOG_DEBUG("[TOOL_EXEC] Arguments JSON: ~s", [ArgsJson]),
            
            % Safely decode arguments
            Args = try
                Decoded = jsx:decode(ArgsJson, [return_maps]),
                ?LOG_DEBUG("[TOOL_EXEC] Decoded arguments: ~p", [Decoded]),
                Decoded
            catch
                Type:Error ->
                    ?LOG_ERROR("[TOOL_EXEC] Failed to decode arguments: ~p:~p", [Type, Error]),
                    #{}
            end,
            
            % Convert tool name to atom safely
            ToolNameAtom = try
                binary_to_existing_atom(ToolName, utf8)
            catch
                _:_ -> binary_to_atom(ToolName, utf8)
            end,
            
            Result = agent_tools:execute_tool(ToolNameAtom, Args),
            {ToolId, Result};
        _ ->
            % Unknown format - log and return error
            ?LOG_WARNING("Unknown tool call format: ~p", [ToolCall]),
            {maps:get(<<"id">>, ToolCall, <<"unknown">>), {error, unknown_tool_call_format}}
    end.

%% How long a tool may take: asking another owner may include that owner's
%% own question to a third (eagent_owners' timeouts); a proof check up to
%% lean-check's 180 s for a proof search; other tools 60 s.
tool_wait(#{<<"function">> := #{<<"name">> := <<"ask_owner">>}}) -> 185_000;
tool_wait(#{<<"name">> := <<"ask_owner">>}) -> 185_000;
%% a proof check: lean-check's own limit (120 s) and the way there
tool_wait(#{<<"function">> := #{<<"name">> := <<"formal_check">>}}) -> 210_000;
tool_wait(#{<<"name">> := <<"formal_check">>}) -> 210_000;
%% an MCP tool: its server's own limit (a build, a test suite), and a little
tool_wait(#{<<"function">> := #{<<"name">> := Name}}) -> mcp_wait(Name);
tool_wait(#{<<"name">> := Name}) -> mcp_wait(Name);
tool_wait(_) -> 60_000.

mcp_wait(Name) ->
    case catch tools_mcp:is_mcp(Name) andalso tools_mcp:timeout(Name) of
        Ms when is_integer(Ms) -> max(60_000, Ms + 5_000);
        _ -> 60_000
    end.

collect_tool_results([], Results, _Deadline) ->
    lists:reverse(Results);
collect_tool_results([Pid | Remaining], Results, Deadline) ->
    receive
        {tool_result, Pid, Result} ->
            collect_tool_results(Remaining, [Result | Results], Deadline)
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        TimeoutResult = {<<"timeout">>, {error, tool_execution_timeout}},
        collect_tool_results(Remaining, [TimeoutResult | Results], Deadline)
    end.

create_tool_messages(ToolCalls, Results) ->
    ?LOG_DEBUG("[TOOL_MSG] Creating tool messages for ~p tool calls and ~p results", [length(ToolCalls), length(Results)]),
    lists:zipwith(fun tool_message/2, ToolCalls, Results).

%% One result as the model's tool message, under its own call id: a result
%% that cannot be formatted becomes an error text for that call only.
tool_message(ToolCall, ResultTuple) ->
    {ToolId, Result} = case ResultTuple of
        {Id, Res} -> {ensure_binary(Id), Res};
        Other ->
            ?LOG_WARNING("[TOOL_MSG] Unexpected result format: ~p", [Other]),
            {maps:get(<<"id">>, ToolCall, <<"unknown">>), Other}
    end,
    note_verdict(ToolCall, Result),
    Content = try format_tool_result(Result)
              catch C:R:St ->
                  ?LOG_ERROR("[TOOL_MSG] could not format the result of ~s: ~p:~p ~p",
                             [ToolId, C, R, hd(St ++ [none])]),
                  iolist_to_binary(io_lib:format("Error: the tool result could not be read (~p)", [R]))
              end,
    case maps:get(<<"type">>, ToolCall, <<"function">>) of
        <<"function_call">> ->
            #{<<"type">> => <<"function_call_output">>, <<"call_id">> => ToolId, <<"output">> => Content};
        _ ->
            #{<<"role">> => <<"tool">>, <<"tool_call_id">> => ToolId, <<"content">> => Content}
    end.

%% ── Context sanitization ─────────────────────────────────────────────────────
%% GEE tool results can contain thumbnail_url fields with data:image/png;base64
%% blobs (100-900 KB each) or long GEE URLs.  Feeding these raw into the LLM
%% context blows the token budget instantly.  Strip them before encoding.

%% Keys whose values should be stripped (image/URL payload, not useful to LLM)
-define(STRIP_KEY_PATTERNS, [<<"_url">>, <<"thumbnail">>, <<"swatch">>,
                               <<"layers">>, <<"base64">>, <<"image">>]).

%% Max characters kept for any single string value in a tool result
-define(MAX_STR_CHARS, 800).
%% A tool's plain-text result (code, a listing, search results) is the thing
%% itself, not a field of device data: it is kept up to this many characters.
-define(MAX_TOOL_TEXT, 24000).

%% Max items kept in a list value (e.g. timeseries with 36 monthly points)
-define(MAX_LIST_ITEMS, 18).

format_tool_result(Result) when is_binary(Result) ->
    %% Sanitize JSON strings — strips image blobs before storing in context
    sanitize_tool_result_binary(Result);
format_tool_result({ok, #{<<"content">> := Content} = _Map}) when is_list(Content) ->
    % Handle Jina AI tool response format
    case Content of
        [#{<<"text">> := Text} | _] -> Text;
        _ -> jsx:encode(Content)
    end;
format_tool_result({ok, Result}) ->
    % Handle generic {ok, Result} tuples
    format_tool_result(Result);
format_tool_result({error, Reason}) -> 
    % Handle error tuples safely
    ErrorBinary = iolist_to_binary(io_lib:format("Error: ~p", [Reason])),
    ErrorBinary;
format_tool_result(Result) when is_map(Result) ->
    %% Sanitize the map (strip image URLs, truncate large arrays) then encode
    Sanitized = sanitize_map_for_context(Result),
    try jsx:encode(Sanitized)
    catch _:_ ->
        try jsx:encode(sanitize_for_jsx(Sanitized))
        catch _:_ -> iolist_to_binary(io_lib:format("~p", [Result]))
        end
    end;
format_tool_result(Result) when is_list(Result) ->
    case io_lib:printable_unicode_list(Result) of
        true  -> unicode:characters_to_binary(Result);
        false ->
            try jsx:encode(Result)
            catch _:_ -> iolist_to_binary(io_lib:format("~p", [Result]))
            end
    end;
format_tool_result(Result) -> 
    % Handle any other type safely
    iolist_to_binary(io_lib:format("~p", [Result])).

%% Helper function to ensure a value is binary
ensure_binary(Value) when is_binary(Value) -> Value;
ensure_binary(Value) when is_atom(Value) -> erlang:atom_to_binary(Value, utf8);
ensure_binary(Value) when is_list(Value) -> 
    case io_lib:printable_list(Value) of
        true -> list_to_binary(Value);
        false -> iolist_to_binary(io_lib:format("~p", [Value]))
    end;
ensure_binary(Value) -> iolist_to_binary(io_lib:format("~p", [Value])).

%% conversation_history is newest-first (build_messages reverses it);
%% NewMessages oldest-first: [Question, Answer].
update_history(NewMessages, OldHistory) ->
    lists:sublist(lists:reverse(NewMessages) ++ OldHistory, ?MAX_HISTORY).

%% The user message of a chat request (its last user turn).
user_message(Messages) ->
    case [M || M <- Messages, role(M) =:= <<"user">>] of
        [] -> #{role => <<"user">>, content => <<>>};
        Us -> lists:last(Us)
    end.

role(#{<<"role">> := R}) -> to_role(R);
role(#{role := R}) -> to_role(R);
role(_) -> undefined.

to_role(R) when is_atom(R) -> atom_to_binary(R);
to_role(R) -> R.

%% The response's assistant message, tool calls included, for the follow-up.
assistant_message(Response) ->
    case maps:get(<<"choices">>, Response, []) of
        [#{<<"message">> := M} | _] ->
            Content = case maps:get(<<"content">>, M, null) of B when is_binary(B) -> B; _ -> <<>> end,
            maps:with([<<"role">>, <<"content">>, <<"tool_calls">>],
                      M#{<<"role">> => <<"assistant">>, <<"content">> => Content});
        _ ->
            #{<<"role">> => <<"assistant">>, <<"content">> => <<>>}
    end.

thread_history(none, _State) -> [];
thread_history(Thread, #state{threads = Ts}) ->
    case maps:find(Thread, Ts) of
        {ok, {_, H}} -> H;
        error -> []
    end.

%% Keep the thread's history; drop the least recently used past ?MAX_THREADS.
keep_thread(none, State) -> State#state{conversation_history = []};
keep_thread(Thread, #state{threads = Ts, conversation_history = H} = State) ->
    Ts1 = Ts#{Thread => {erlang:monotonic_time(), H}},
    Ts2 = case map_size(Ts1) > ?MAX_THREADS of
        true ->
            {Oldest, _} = lists:min([{T, K} || {K, {T, _}} <- maps:to_list(Ts1)]) ,
            maps:filter(fun(_, {T, _}) -> T =/= Oldest end, Ts1);
        false -> Ts1
    end,
    State#state{threads = Ts2, conversation_history = []}.

%% Merge local endpoint keys (base_url, api_key) into chat options map.
%% When local_endpoint is undefined (cloud path) the options are unchanged.
inject_endpoint(Opts, undefined) -> Opts;
inject_endpoint(Opts, EP) when is_map(EP) -> maps:merge(Opts, EP).

%% Cost tracking helper
%% cost tracking, where it runs (the optional model_select app)
track_cost(State, Response) ->
    case whereis(cost_tracker) of
        undefined -> ok;
        _ ->
            Usage = maps:get(<<"usage">>, Response, #{}),
            cost_tracker:track_usage(State#state.id, State#state.model, Usage, #{
                agent_name => State#state.name,
                api_type => chat
            })
    end.

update_metrics(State, successful_request) ->
    Metrics = State#state.metrics,
    NewMetrics = Metrics#{
        total_requests => maps:get(total_requests, Metrics, 0) + 1,
        successful_requests => maps:get(successful_requests, Metrics, 0) + 1
    },
    State#state{metrics = NewMetrics};

update_metrics(State, failed_request) ->
    Metrics = State#state.metrics,
    NewMetrics = Metrics#{
        total_requests => maps:get(total_requests, Metrics, 0) + 1,
        failed_requests => maps:get(failed_requests, Metrics, 0) + 1
    },
    State#state{metrics = NewMetrics}.

update_metrics_map(Metrics, Response) ->
    Usage = maps:get(<<"usage">>, Response, #{}),
    TotalTokens = maps:get(<<"total_tokens">>, Usage, 0),
    
    Metrics#{
        total_requests => maps:get(total_requests, Metrics, 0) + 1,
        successful_requests => maps:get(successful_requests, Metrics, 0) + 1,
        total_tokens => maps:get(total_tokens, Metrics, 0) + TotalTokens
    }.

generate_id() ->
    %% Generate a simple UUID-like identifier using crypto:strong_rand_bytes
    <<A:32, B:16, C:16, D:16, E:48>> = crypto:strong_rand_bytes(16),
    ID = io_lib:format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b", 
                       [A, B, C, D, E]),
    list_to_binary(ID).

sanitize_tool_result_binary(Bin) when is_binary(Bin) ->
    case byte_size(Bin) < 120 of
        true  -> Bin;    %% too short to be a blob — leave as-is
        false ->
            %% Plain text (a directory listing, grep output, a file's
            %% lines from an MCP tool) is not JSON: jsx:decode raises on it,
            %% and the model got "the tool result could not be read" instead
            %% of the text (a project-manager instance, 2026-11-21).
            case (try jsx:decode(Bin, [return_maps]) catch _:_ -> not_json end) of
                Decoded when is_map(Decoded) ->
                    jsx:encode(sanitize_map_for_context(Decoded));
                _ ->
                    %% Not a JSON object: text, kept up to MAX_TOOL_TEXT
                    case byte_size(Bin) > ?MAX_TOOL_TEXT of
                        true  -> clip_text(Bin);
                        false -> Bin
                    end
            end
    end.

sanitize_map_for_context(Map) when is_map(Map) ->
    maps:fold(fun(K, V, Acc) ->
        KB = ensure_binary(K),
        case is_bulky_field(KB, V) of
            true  -> Acc#{K => <<"[stripped — see viewer]"/utf8>>};
            false -> Acc#{K => sanitize_value_for_context(V)}
        end
    end, #{}, Map);
sanitize_map_for_context(Other) -> Other.

%% Helper function to sanitize data for JSX encoding
sanitize_for_jsx(Value) when is_map(Value) ->
    maps:fold(fun(K, V, Acc) ->
        SafeKey = case K of
            K when is_atom(K) -> erlang:atom_to_binary(K, utf8);
            K when is_binary(K) -> K;
            _ -> iolist_to_binary(io_lib:format("~p", [K]))
        end,
        SafeValue = sanitize_for_jsx(V),
        maps:put(SafeKey, SafeValue, Acc)
    end, #{}, Value);
sanitize_for_jsx(Value) when is_list(Value) ->
    [sanitize_for_jsx(Item) || Item <- Value];
sanitize_for_jsx(Value) when is_pid(Value) ->
    list_to_binary(pid_to_list(Value));
sanitize_for_jsx(Value) when is_reference(Value) ->
    list_to_binary(ref_to_list(Value));
sanitize_for_jsx(Value) when is_function(Value) ->
    <<"#Function">>;
sanitize_for_jsx(Value) when is_atom(Value) ->
    erlang:atom_to_binary(Value, utf8);
sanitize_for_jsx(Value) ->
    Value.

is_bulky_field(Key, Value) ->
    KeyMatch = lists:any(fun(Pat) ->
        binary:match(Key, Pat) =/= nomatch
    end, ?STRIP_KEY_PATTERNS),
    IsDataUrl = is_binary(Value) andalso byte_size(Value) > 80 andalso
                binary:match(Value, <<"data:">>) =/= nomatch,
    IsLongUrl = is_binary(Value) andalso byte_size(Value) > 400 andalso
                (binary:match(Value, <<"https://">>) =/= nomatch orelse
                 binary:match(Value, <<"http://">>) =/= nomatch),
    KeyMatch orelse IsDataUrl orelse IsLongUrl.

sanitize_value_for_context(V) when is_map(V)  -> sanitize_map_for_context(V);
sanitize_value_for_context(V) when is_list(V) ->
    Len = length(V),
    Items = case Len > ?MAX_LIST_ITEMS of
        true  -> lists:sublist(V, ?MAX_LIST_ITEMS);
        false -> V
    end,
    Sanitized = [sanitize_value_for_context(E) || E <- Items],
    case Len > ?MAX_LIST_ITEMS of
        true  -> Sanitized ++ [unicode:characters_to_binary(
                     io_lib:format("… ~b more items omitted", [Len - ?MAX_LIST_ITEMS]))];
        false -> Sanitized
    end;
sanitize_value_for_context(V) when is_binary(V) andalso byte_size(V) > ?MAX_STR_CHARS ->
    clip(V);
sanitize_value_for_context(V) -> V.

%% The first ?MAX_STR_CHARS characters (not bytes: never half a character)
%% and an ellipsis; bytes when it is not UTF-8.
clip_text(Bin) ->
    Head = try string:slice(Bin, 0, ?MAX_TOOL_TEXT) of
               H when is_binary(H) -> H;
               _ -> binary:part(Bin, 0, ?MAX_TOOL_TEXT)
           catch _:_ -> binary:part(Bin, 0, ?MAX_TOOL_TEXT)
           end,
    <<Head/binary, "\n[... cut: the result is longer; ask for less]">>.

clip(Bin) ->
    Head = try string:slice(Bin, 0, ?MAX_STR_CHARS) of
               H when is_binary(H) -> H;
               _ -> binary:part(Bin, 0, ?MAX_STR_CHARS)
           catch _:_ -> binary:part(Bin, 0, ?MAX_STR_CHARS)
           end,
    case byte_size(Head) < byte_size(Bin) of
        true -> <<Head/binary, "…"/utf8>>;
        false -> Head
    end.

%% eAgent's own choice, without a product policy: model selection (the local
%% tier); an explicit model wins unless it is a cloud-only name.
select_model(Config) ->
    case whereis(model_selection_strategy) of
        %% without model selection (the optional model_select app, not in
        %% eagent_core): the configured endpoint (openai_chat: VLLM_*)
        undefined -> {maps:get(model, Config, <<"default">>), undefined};
        _ -> select_model1(Config)
    end.

select_model1(Config) ->
    case model_selection_strategy:select(#{
            task      => maps:get(type, Config, ai),
            prompt    => maps:get(system_prompt, Config, <<>>),
            need_tools => maps:get(tools, Config, []) =/= []}) of
        {ok, #{model := M, source := configured} = Sel} ->
            EP = maps:with([base_url, api_key], Sel),
            EffModel = case maps:get(model, Config, undefined) of
                undefined -> M;
                Requested -> llm_selector:effective_model(Requested)
            end,
            {EffModel, EP};
        {ok, #{model := M} = Sel} ->
            {maps:get(model, Config, M), maps:with([base_url, api_key], Sel)};
        _ ->
            {maps:get(model, Config, <<"default">>), undefined}
    end.

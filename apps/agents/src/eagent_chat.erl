%% eagent_chat.erl
%% One request to an eagent instance through its 8-phase pipeline, the same
%% way from every caller (the HTTP API, the monitor): learning (traced and
%% scored) when agentlearn's runner is in this node, otherwise with the
%% instance's agent asked directly.
%%
%% Opts as eagent_pipeline takes them (mode, requester, notify), and
%% conversation: an id that keeps a requester's separate conversations apart.
%%
%% Conversations: the instance's agent keeps one history per thread
%% (thread/1): each requester (a person, a client service) has its own;
%% monitoring analyses and other owners' questions have none, so each is
%% answered from fresh data, not from what someone else asked before.
-module(eagent_chat).

-export([chat/3, ask_agent/2, ask_agent/3, learning/0, timeout/0, thread/1, note_fallback/1]).
-export([work/0]).

-spec chat(binary(), binary(), map()) -> {ok, map()} | {error, term()}.
chat(Id, Msg, Opts) ->
    %% the request's logs say whose instance and who asked
    Before = logger:get_process_metadata(),
    logger:update_process_metadata(#{instance => Id, requester => maps:get(requester, Opts, undefined)}),
    try chat1(Id, Msg, Opts)
    after
        case Before of
            undefined -> logger:unset_process_metadata();
            _ -> logger:set_process_metadata(Before)
        end
    end.

%% work(): this request's work settings (a chat request's output_schema and
%% max_tool_rounds, over its profile's), for the agent call; set by chat/3
%% in the request's own process, which both deep paths run in.
work() ->
    case get(eagent_work) of undefined -> #{}; W -> W end.

chat1(Id, Msg, Opts) ->
    case maps:get(work, Opts, undefined) of
        W when is_map(W), map_size(W) > 0 -> put(eagent_work, W);
        _ -> erase(eagent_work)
    end,
    case learning() of
        true ->
            learn_profile_runner:chat(Id, Msg, Opts);   %% adds learning => true
        false ->
            Thread = thread(Opts),
            case eagent_pipeline:run(Id, Msg, Opts#{deep => fun(Q) -> deep(Id, Q, Thread) end}) of
                {ok, Result} -> {ok, Result#{learning => false}};
                Other -> Other
            end
    end.

%% Is agentlearn running in this node? (Its code is always there; its
%% application may not be started, e.g. in a node or test without it.)
-spec learning() -> boolean().
learning() ->
    whereis(learn_sup) =/= undefined andalso
        code:ensure_loaded(learn_profile_runner) =:= {module, learn_profile_runner}.

%% The deep path without learn: the instance's agent (the model).
-spec ask_agent(binary(), binary()) -> {ok, binary(), [map()], undefined} | {error, term()}.
ask_agent(Id, Msg) -> ask_agent(Id, Msg, <<"default">>).

%% The deep path: the model, unless the product's policy says there is none
%% (models:endpoint/2); then the pipeline answers on its template path and no
%% agent is asked.
deep(Id, Msg, Thread) ->
    case models:endpoint(chat, #{instance => Id}) of
        {none, Why} -> {error, {no_model, Why}};
        _ -> ask_agent(Id, Msg, Thread)
    end.

-spec ask_agent(binary(), binary(), binary() | none) -> {ok, binary(), [map()], undefined} | {error, term()}.
ask_agent(Id, Msg, Thread) ->
    case device_profiles:start_agent(Id) of
        {ok, #{pid := Pid}} ->
            case catch agent_instance:execute(Pid, #{action => <<"chat">>, message => Msg, thread => Thread,
                                                     chain => eagent_owners:chain(), work => work()},
                                              timeout()) of
                {'EXIT', Why} -> {error, {agent_failed, Why}};
                {ok, #{message := R} = Resp} ->
                    note_fallback(Resp),
                    {ok, to_bin(R), maps:get(tool_calls, Resp, []), undefined};
                {ok, R} when is_binary(R) -> {ok, R, [], undefined};
                {ok, Other} -> {ok, iolist_to_binary(io_lib:format("~p", [Other])), [], undefined};
                {error, R} -> {error, {model_call_failed, R}}
            end;
        Err -> Err
    end.

%% How long an instance's agent may take for one answer (agents
%% profile_agent_timeout_ms, default 5 minutes).
-spec thread(map()) -> binary() | none.
thread(Opts) ->
    case maps:get(requester, Opts, null) of
        <<"monitor">> -> none;
        <<"owner:", _/binary>> -> none;
        R ->
            Who = case R of B when is_binary(B), B =/= <<>> -> B; _ -> <<"default">> end,
            case maps:get(conversation, Opts, null) of
                C when is_binary(C), C =/= <<>> -> <<Who/binary, "#", C/binary>>;
                _ -> Who
            end
    end.

%% The smaller model answered (agent_instance's model_fallback): the request
%% process notes it, eagent_pipeline reports it with the run.
-spec note_fallback(map()) -> ok.
note_fallback(#{model_fallback := M}) when is_binary(M) -> put(eagent_model_fallback, M), ok;
note_fallback(_) -> ok.

-spec timeout() -> pos_integer().
%% How long a request may take its agent: EAGENT_AGENT_TIMEOUT_MS, else the
%% agents profile_agent_timeout_ms setting, else 5 minutes. A coding stage on a
%% CPU model, many tool rounds long, outlasted 5 minutes
%% (examples/coding-agent, 2026-11-26).
timeout() ->
    case catch list_to_integer(os:getenv("EAGENT_AGENT_TIMEOUT_MS", "")) of
        N when is_integer(N), N >= 10_000 -> N;
        _ -> application:get_env(agents, profile_agent_timeout_ms, 300_000)
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(L) -> unicode:characters_to_binary(L).

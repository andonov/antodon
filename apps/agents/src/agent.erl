%% agent.erl — the agents application (eagent's instances): start, and two
%% helpers for the rest of eagent.
-module(agent).
-behaviour(application).

-export([start/2, stop/1, ensure_api_client/1, chat/2]).

start(_StartType, _StartArgs) ->
    %% credentials never go into the logs (crash reports carry whole requests)
    ok = secret_redact:install_log_filter(),
    log_settings(),
    case application:start(models) of
        ok                             -> ok;
        {error, {already_started, _}} -> ok;
        {error, _}                    -> ok
    end,
    pq_settings(),
    agent_sup:start_link().

stop(_State) -> ok.

%% EAGENT_PQ=averato: hybrid signatures and the agent network (the key
%% process, revocation feeds, membership), with averato_pq where it is installed (not part of eagent).
pq_settings() ->
    case os:getenv("EAGENT_PQ") of
        "averato" -> application:set_env(agents, pq_backend, eagent_pq_averato);
        _ -> ok
    end.

%% EAGENT_LOG_FORMAT=text (plain lines instead of JSON), EAGENT_LOG_LEVEL.
log_settings() ->
    case os:getenv("EAGENT_LOG_FORMAT") of
        "text" -> _ = logger:update_formatter_config(default, #{format => text}), ok;
        _ -> ok
    end,
    case os:getenv("EAGENT_LOG_LEVEL") of
        L when L =:= "debug"; L =:= "info"; L =:= "notice"; L =:= "warning"; L =:= "error" ->
            Level = list_to_atom(L),
            ok = logger:set_primary_config(level, Level),
            _ = logger:set_handler_config(default, level, Level), ok;
        _ -> ok
    end.

%% The model API client for ApiGroup (chat), started once.
ensure_api_client(ApiGroup) ->
    case openai_clients_sup:start_client(ApiGroup, #{}) of
        {ok, _}                       -> ok;
        {error, {already_started, _}} -> ok;
        Error                         -> Error
    end.

%% One question to an agent process, the answer as a string
%% ("Error: ..." when the model failed).
chat(Pid, Message) when is_pid(Pid) ->
    case catch agent_instance:execute(Pid, #{action  => <<"chat">>,
                                             message => ensure_binary(Message)}) of
        {ok, #{message := Msg}} -> binary_to_list(Msg);
        {ok, Msg} when is_binary(Msg) -> binary_to_list(Msg);
        {ok, Other}  -> io_lib:format("~p", [Other]);
        {error, R}   -> io_lib:format("Error: ~p", [R]);
        Other        -> io_lib:format("Unexpected: ~p", [Other])
    end.

ensure_binary(V) when is_binary(V) -> V;
ensure_binary(V) when is_list(V)   -> list_to_binary(V);
ensure_binary(V) when is_atom(V)   -> erlang:atom_to_binary(V, utf8);
ensure_binary(V)                   -> list_to_binary(io_lib:format("~p", [V])).

%% openai_app.erl
%% Main application module for the OpenAI Erlang client
-module(openai_app).
-behaviour(application).

-export([
    start/2,
    stop/1
]).

%% Application callbacks
start(_StartType, _StartArgs) ->
    % Get application environment
    EnvConfig = application:get_all_env(models),
    ConfigMap = maps:from_list(EnvConfig),
    
    ok = http_sessions(),
    % Start the supervisor tree
    case openai_sup:start_link(ConfigMap) of
        {ok, Pid} ->
            % Start the chat and embeddings clients
            openai_clients_sup:start_client(chat,       ConfigMap),
            openai_clients_sup:start_client(embeddings, ConfigMap),
            {ok, Pid};
        Error ->
            Error
    end.

stop(_State) ->
    ok.

%% Model calls, embeddings and the device_api tool use httpc's default profile,
%% which allows 2 connections per host and queues the rest behind them
%% (max_keep_alive_length 5, then more queueing). Every instance of a node calls
%% the same model server, so 2 connections capped the whole node at about 2 model
%% calls in flight: at 64 agent runs at once a 0.4 s answer took 6-10 s
%% (satellite-swarm-eagents, 2026-12-06). models http_max_sessions [64] is the
%% connections per host; a request that finds them all busy waits for one
%% (no pipelining behind a slow answer).
http_sessions() ->
    N = application:get_env(models, http_max_sessions, 64),
    _ = inets:start(),
    httpc:set_options([{max_sessions, N}, {max_keep_alive_length, 0}, {pipeline_timeout, 0}]).
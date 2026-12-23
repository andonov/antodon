%%% nova_frontend_sup.erl
%%% Top-level supervisor for the nova_frontend application.
%%%
%%% Starts:
%%%   - nova_ws_registry  - registry of live WS connections
%%%   - Cowboy HTTP listener on port 8080 (the sole HTTP server for the stack)
%%%
%%% The listener binds 127.0.0.1 by default and every request passes through
%%% nova_auth. Override with AGENTS_BIND / AGENTS_PORT or the bind_ip / port
%%% app env (e.g. AGENTS_BIND=0.0.0.0 inside a container).
-module(nova_frontend_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

-define(SERVER, ?MODULE).

start_link() ->
    supervisor:start_link({local, ?SERVER}, ?MODULE, []).

init([]) ->
    Port = listen_port(),
    Ip   = bind_ip(),
    ok   = nova_auth:init_token(),

    %% -- Nova / Cowboy dispatch ----------------------------------------------
    %% Nova routes are compiled here; Nova's own router plug-in picks them up.
    Dispatch = cowboy_router:compile(eagent_router:dispatch()),

    CowboyOpts = #{
        env             => #{dispatch => Dispatch},
        middlewares     => [eagent_api_v1, eagent_cluster_route, nova_auth, cowboy_router, cowboy_handler],
        %% secret_redact_h: no configured credential leaves in a response
        stream_handlers => [cowboy_compress_h, secret_redact_h, cowboy_metrics_h, cowboy_stream_h],
        metrics_callback => fun eagent_metrics:http/1,
        request_timeout => 60_000,
        idle_timeout    => infinity
    },

    {ok, _} = cowboy:start_clear(
        nova_frontend_listener,
        #{socket_opts => [{port, Port}, {ip, Ip}]},
        CowboyOpts
    ),
    logger:info("[web] Cowboy listening on ~s:~p", [inet:ntoa(Ip), Port]),

    %%  -- Child specs --------------------------------------------------------
    WsRegistry = #{
        id       => nova_ws_registry,
        start    => {nova_ws_registry, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => worker,
        modules  => [nova_ws_registry]
    },

    SupFlags = #{
        strategy  => one_for_one,
        intensity => 5,
        period    => 10
    },

    {ok, {SupFlags, [WsRegistry]}}.

listen_port() ->
    case os:getenv("AGENTS_PORT") of
        Env when is_list(Env), Env =/= "" -> list_to_integer(Env);
        _ -> application:get_env(web, port, 8080)
    end.

bind_ip() ->
    Configured = case os:getenv("AGENTS_BIND") of
        Env when is_list(Env), Env =/= "" -> Env;
        _ -> application:get_env(web, bind_ip, "127.0.0.1")
    end,
    {ok, Ip} = inet:parse_address(Configured),
    Ip.

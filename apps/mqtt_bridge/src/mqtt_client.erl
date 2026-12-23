%%% mqtt_client.erl
%%% gen_server wrapper around emqtt providing:
%%%   - Automatic connection with exponential back-off reconnect
%%%   - Default topic subscriptions from sys.config
%%%   - Publish / subscribe / unsubscribe public API
%%%   - Routes all incoming publishes to mqtt_agent_bridge
%%%
%%% Usage:
%%%   mqtt_client:publish(<<"topic">>, <<"payload">>, 1)
%%%   mqtt_client:subscribe(<<"agents/#">>, 1)
%%%   mqtt_client:unsubscribe(<<"agents/#">>)
%%%   mqtt_client:status()     connected | disconnected
-module(mqtt_client).
-behaviour(gen_server).

-export([start_link/0, stop/0]).
-export([publish/3, subscribe/2, unsubscribe/1, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(SERVER, ?MODULE).

-record(state, {
    conn_pid        :: pid() | undefined,
    status          :: connected | disconnected,
    reconnect_delay :: pos_integer(),
    subscriptions   :: [{binary(), 0 | 1 | 2}]
}).

%% -- Public API -----------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

stop() ->
    gen_server:stop(?SERVER).

-spec publish(binary(), binary() | iodata(), 0 | 1 | 2) -> ok | {error, term()}.
publish(Topic, Payload, QoS) ->
    gen_server:call(?SERVER, {publish, Topic, iolist_to_binary(Payload), QoS}).

-spec subscribe(binary(), 0 | 1 | 2) -> ok | {error, term()}.
subscribe(Topic, QoS) ->
    gen_server:call(?SERVER, {subscribe, Topic, QoS}).

-spec unsubscribe(binary()) -> ok | {error, term()}.
unsubscribe(Topic) ->
    gen_server:call(?SERVER, {unsubscribe, Topic}).

-spec status() -> connected | disconnected.
status() ->
    gen_server:call(?SERVER, status).

%% -- gen_server callbacks -------------------------------------------------

init([]) ->
    InitialDelay = application:get_env(mqtt_bridge,
                       reconnect_initial_delay_ms, 1000),
    State = #state{
        conn_pid        = undefined,
        status          = disconnected,
        reconnect_delay = InitialDelay,
        subscriptions   = []
    },
    %% Connect asynchronously so supervisor init returns immediately
    self() ! connect,
    {ok, State}.

%% -- Calls ----------------------------------------------------------------

handle_call({publish, Topic, Payload, QoS}, _From,
            #state{conn_pid = Pid, status = connected} = State) ->
    Res = emqtt:publish(Pid, Topic, Payload, QoS),
    {reply, Res, State};

handle_call({publish, _, _, _}, _From, State) ->
    {reply, {error, disconnected}, State};

handle_call({subscribe, Topic, QoS}, _From,
            #state{conn_pid = Pid, status = connected,
                   subscriptions = Subs} = State) ->
    Res = emqtt:subscribe(Pid, {Topic, QoS}),
    NewSubs = lists:keystore(Topic, 1, Subs, {Topic, QoS}),
    {reply, Res, State#state{subscriptions = NewSubs}};

handle_call({subscribe, Topic, QoS}, _From,
            #state{subscriptions = Subs} = State) ->
    %% Store for when we reconnect
    NewSubs = lists:keystore(Topic, 1, Subs, {Topic, QoS}),
    {reply, {error, disconnected}, State#state{subscriptions = NewSubs}};

handle_call({unsubscribe, Topic}, _From,
            #state{conn_pid = Pid, status = connected,
                   subscriptions = Subs} = State) ->
    Res = emqtt:unsubscribe(Pid, Topic),
    NewSubs = lists:keydelete(Topic, 1, Subs),
    {reply, Res, State#state{subscriptions = NewSubs}};

handle_call({unsubscribe, Topic}, _From,
            #state{subscriptions = Subs} = State) ->
    NewSubs = lists:keydelete(Topic, 1, Subs),
    {reply, ok, State#state{subscriptions = NewSubs}};

handle_call(status, _From, State) ->
    {reply, State#state.status, State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_call}, State}.

%% -- Casts ----------------------------------------------------------------

handle_cast(_Msg, State) -> {noreply, State}.

%% -- Info / async ---------------------------------------------------------

%% Attempt connection
handle_info(connect, State) ->
    case do_connect() of
        {ok, Pid} ->
            logger:info("[mqtt_client] Connected to EMQX broker"),
            %% Re-subscribe to all stored topics
            NewState = resubscribe_all(Pid, State),
            {noreply, NewState#state{
                conn_pid        = Pid,
                status          = connected,
                reconnect_delay = initial_delay()
            }};
        {error, Reason} ->
            Delay = State#state.reconnect_delay,
            logger:warning("[mqtt_client] Connection failed: ~p - retrying in ~pms",
                           [Reason, Delay]),
            erlang:send_after(Delay, self(), connect),
            MaxDelay = application:get_env(mqtt_bridge, reconnect_max_delay_ms, 30_000),
            NextDelay = min(Delay * 2, MaxDelay),
            {noreply, State#state{
                conn_pid        = undefined,
                status          = disconnected,
                reconnect_delay = NextDelay
            }}
    end;

%% emqtt connection dropped
handle_info({disconnected, _ReasonCode, _Properties}, State) ->
    logger:warning("[mqtt_client] Disconnected from EMQX - reconnecting..."),
    Delay = initial_delay(),
    erlang:send_after(Delay, self(), connect),
    {noreply, State#state{
        conn_pid        = undefined,
        status          = disconnected,
        reconnect_delay = Delay
    }};

%% Incoming MQTT publish - forward to the agent bridge
handle_info({publish, #{topic := Topic, payload := Payload} = Msg}, State) ->
    QoS = maps:get(qos, Msg, 0),
    logger:debug("[mqtt_client] RECV topic=~s qos=~p payload=~p",
                 [Topic, QoS, Payload]),
    mqtt_agent_bridge:on_message(Topic, Payload, #{qos => QoS}),
    {noreply, State};

%% emqtt may send {publish, Pid, Msg} in some versions
handle_info({publish, _Pid, #{topic := Topic, payload := Payload} = Msg}, State) ->
    QoS = maps:get(qos, Msg, 0),
    mqtt_agent_bridge:on_message(Topic, Payload, #{qos => QoS}),
    {noreply, State};

handle_info({'DOWN', _Ref, process, Pid, Reason},
            #state{conn_pid = Pid} = State) ->
    logger:warning("[mqtt_client] emqtt process ~p down: ~p - reconnecting", [Pid, Reason]),
    Delay = initial_delay(),
    erlang:send_after(Delay, self(), connect),
    {noreply, State#state{
        conn_pid        = undefined,
        status          = disconnected,
        reconnect_delay = Delay
    }};

handle_info(Info, State) ->
    logger:debug("[mqtt_client] unhandled info: ~p", [Info]),
    {noreply, State}.

terminate(_Reason, #state{conn_pid = Pid}) when is_pid(Pid) ->
    catch emqtt:disconnect(Pid),
    ok;
terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% -- Internal -------------------------------------------------------------

do_connect() ->
    Host      = application:get_env(mqtt_bridge, host,        "localhost"),
    Port      = application:get_env(mqtt_bridge, port,        1883),
    Username  = application:get_env(mqtt_bridge, username,    ""),
    Password  = application:get_env(mqtt_bridge, password,    ""),
    ClientId  = application:get_env(mqtt_bridge, clientid,    "agents-erl-bridge"),
    Clean     = application:get_env(mqtt_bridge, clean_start, true),
    Keepalive = application:get_env(mqtt_bridge, keepalive,   60),
    UseSSL    = application:get_env(mqtt_bridge, ssl,         false),

    Opts = #{
        host        => to_charlist(Host),
        port        => Port,
        clientid    => to_bin(ClientId),
        clean_start => Clean,
        keepalive   => Keepalive,
        username    => to_bin(Username),
        password    => to_bin(Password),
        ssl         => UseSSL,
        ssl_opts    => ssl_opts(UseSSL)
    },

    case emqtt:start_link(Opts) of
        {ok, Pid} ->
            erlang:monitor(process, Pid),
            case emqtt:connect(Pid) of
                {ok, _ConnAck} -> {ok, Pid};
                {error, Reason} ->
                    catch emqtt:stop(Pid),
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

resubscribe_all(Pid, #state{subscriptions = StoredSubs} = State) ->
    %% Default subscriptions from config
    DefaultTopics = application:get_env(mqtt_bridge, subscribe_topics, []),
    DefaultQoS    = application:get_env(mqtt_bridge, default_qos, 1),
    DefaultSubs   = [{T, DefaultQoS} || T <- DefaultTopics],

    %% Merge with previously added subs
    AllSubs = lists:usort(DefaultSubs ++ StoredSubs),

    lists:foreach(fun({Topic, QoS}) ->
        case emqtt:subscribe(Pid, {Topic, QoS}) of
            {ok, _, _} ->
                logger:info("[mqtt_client] Subscribed to ~s (qos=~p)", [Topic, QoS]);
            Err ->
                logger:warning("[mqtt_client] Failed to subscribe ~s: ~p", [Topic, Err])
        end
    end, AllSubs),

    State#state{subscriptions = AllSubs}.

initial_delay() ->
    application:get_env(mqtt_bridge, reconnect_initial_delay_ms, 1000).

ssl_opts(false) -> [];
ssl_opts(true)  -> [{verify, verify_peer}, {cacertfile, ""}].

to_bin(V) when is_binary(V) -> V;
to_bin(V) when is_list(V)   -> list_to_binary(V);
to_bin(V) when is_atom(V)   -> erlang:atom_to_binary(V, utf8).

to_charlist(V) when is_list(V)   -> V;
to_charlist(V) when is_binary(V) -> binary_to_list(V).

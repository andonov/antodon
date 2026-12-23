%%% nova_ws_registry.erl
%%% gproc-backed registry for all active Nova WebSocket connections.
%%%
%%% Every WS handler process registers itself on connect and
%%% de-registers on terminate.  The registry is used for:
%%%   - Targeted delivery to a specific connection
%%%   - System-wide broadcast (health alerts, MQTT events, etc.)
-module(nova_ws_registry).
-behaviour(gen_server).

-export([start_link/0]).
-export([register/2, unregister/1, broadcast/1, broadcast/2,
         send_to/2, connections/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(SERVER, ?MODULE).
-define(TAB,    nova_ws_connections).

%% -- Public API -----------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

%% Register the calling process as a WS connection.
%% Meta can carry {agent_id, AgentId}, {session_id, S}, etc.
-spec register(pid(), map()) -> ok.
register(Pid, Meta) ->
    gen_server:cast(?SERVER, {register, Pid, Meta}).

-spec unregister(pid()) -> ok.
unregister(Pid) ->
    gen_server:cast(?SERVER, {unregister, Pid}).

%% Broadcast a JSON-encodable map to every connected client.
-spec broadcast(map()) -> ok.
broadcast(Msg) ->
    Encoded = thoas:encode(Msg),
    gen_server:cast(?SERVER, {broadcast, Encoded}).

%% Broadcast only to connections whose meta satisfies Pred.
-spec broadcast(map(), fun((map()) -> boolean())) -> ok.
broadcast(Msg, Pred) ->
    Encoded = thoas:encode(Msg),
    gen_server:cast(?SERVER, {broadcast_filtered, Encoded, Pred}).

%% Send to one specific connection Pid.
-spec send_to(pid(), map()) -> ok.
send_to(Pid, Msg) ->
    Encoded = thoas:encode(Msg),
    Pid ! {ws_send, Encoded},
    ok.

%% Return list of {Pid, Meta} for all registered connections.
-spec connections() -> [{pid(), map()}].
connections() ->
    gen_server:call(?SERVER, connections).

%% -- gen_server callbacks -------------------------------------------------

init([]) ->
    ets:new(?TAB, [named_table, public, set, {keypos, 1}]),
    {ok, #{}}.

handle_call(connections, _From, State) ->
    Conns = ets:tab2list(?TAB),
    {reply, Conns, State}.

handle_cast({register, Pid, Meta}, State) ->
    _Ref = erlang:monitor(process, Pid),
    ets:insert(?TAB, {Pid, Meta}),
    logger:debug("[nova_ws_registry] registered ~p meta=~p", [Pid, Meta]),
    {noreply, State};

handle_cast({unregister, Pid}, State) ->
    ets:delete(?TAB, Pid),
    {noreply, State};

handle_cast({broadcast, Encoded}, State) ->
    do_broadcast(Encoded, fun(_) -> true end),
    {noreply, State};

handle_cast({broadcast_filtered, Encoded, Pred}, State) ->
    do_broadcast(Encoded, Pred),
    {noreply, State}.

handle_info({'DOWN', _Ref, process, Pid, _Reason}, State) ->
    ets:delete(?TAB, Pid),
    {noreply, State};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% -- Internal -------------------------------------------------------------

do_broadcast(Encoded, Pred) ->
    ets:foldl(
        fun({Pid, Meta}, _Acc) ->
            case Pred(Meta) of
                true  -> Pid ! {ws_send, Encoded};
                false -> ok
            end,
            ok
        end,
        ok,
        ?TAB
    ).

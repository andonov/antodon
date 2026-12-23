%%% mqtt_topic_router.erl
%%% ETS-backed topic router: maps MQTT topic patterns to handler functions.
%%%
%%% Built in: devices/<id>/metrics, numeric samples into device_metrics.
%%% Nothing that chats with instances, broadcasts or searches knowledge:
%%% those go through eagent's authenticated API only (anyone who can publish
%%% to the broker would otherwise bypass its tokens and team scopes).
%%%
%%% Custom routes can be added at runtime:
%%%   mqtt_topic_router:add_route(<<"my/topic/#">>, fun(T, P) -> ... end)
-module(mqtt_topic_router).
-behaviour(gen_server).

-export([start_link/0, stop/0]).
-export([route/2, add_route/2, remove_route/1, list_routes/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(SERVER, ?MODULE).
-define(TAB,    mqtt_routes).

%% -- Public API -----------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

stop() -> gen_server:stop(?SERVER).

%% Dispatch an incoming MQTT message to the matching handler(s).
-spec route(binary(), binary()) -> ok.
route(Topic, Payload) ->
    gen_server:cast(?SERVER, {route, Topic, Payload}).

%% Add/replace a custom topic route.
%% Pattern supports + (single-level) and # (multi-level) wildcards.
-spec add_route(binary(), fun((binary(), binary()) -> any())) -> ok.
add_route(Pattern, HandlerFun) ->
    gen_server:call(?SERVER, {add_route, Pattern, HandlerFun}).

-spec remove_route(binary()) -> ok.
remove_route(Pattern) ->
    gen_server:call(?SERVER, {remove_route, Pattern}).

-spec list_routes() -> [{binary(), fun()}].
list_routes() ->
    gen_server:call(?SERVER, list_routes).

%% -- gen_server callbacks -------------------------------------------------

init([]) ->
    Tab = ets:new(?TAB, [named_table, public, ordered_set]),
    register_builtin_routes(Tab),
    {ok, #{tab => Tab}}.

handle_call({add_route, Pattern, Fun}, _From, State) ->
    ets:insert(?TAB, {Pattern, Fun}),
    {reply, ok, State};

handle_call({remove_route, Pattern}, _From, State) ->
    ets:delete(?TAB, Pattern),
    {reply, ok, State};

handle_call(list_routes, _From, State) ->
    Routes = ets:tab2list(?TAB),
    {reply, Routes, State};

handle_call(_Req, _From, State) ->
    {reply, ok, State}.

handle_cast({route, Topic, Payload}, State) ->
    dispatch(Topic, Payload),
    {noreply, State};

handle_cast(_Msg, State) -> {noreply, State}.

handle_info(_Info, State) -> {noreply, State}.

terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% -- Internal: dispatch ---------------------------------------------------

dispatch(Topic, Payload) ->
    Routes = ets:tab2list(?TAB),
    Matched = [H || {Pattern, H} <- Routes, topic_matches(Pattern, Topic)],
    case Matched of
        [] ->
            logger:debug("[mqtt_topic_router] no handler for topic: ~s", [Topic]);
        _ ->
            lists:foreach(fun(Handler) ->
                try
                    Handler(Topic, Payload)
                catch Class:Err:Stack ->
                    logger:error("[mqtt_topic_router] handler error ~p:~p ~p",
                                 [Class, Err, Stack])
                end
            end, Matched)
    end.

%% -- Internal: built-in routes ----------------------------------------------

register_builtin_routes(Tab) ->
    ets:insert(Tab, {<<"devices/+/metrics">>, fun route_device_metrics/2}).

%% devices/<device_id>/metrics    numeric samples into device_metrics
route_device_metrics(Topic, Payload) ->
    case binary:split(Topic, <<"/">>, [global]) of
        [<<"devices">>, Device, <<"metrics">>] ->
            case catch device_metrics:ingest_json(Device, Payload) of
                {ok, #{rejected := []}} -> ok;
                {ok, #{rejected := Rejected}} ->
                    logger:warning("[mqtt_topic_router] ~s: rejected metrics ~p", [Device, Rejected]);
                Other ->
                    logger:warning("[mqtt_topic_router] ~s: metrics not stored: ~p", [Device, Other])
            end;
        _ ->
            logger:warning("[mqtt_topic_router] malformed topic: ~s", [Topic])
    end.

topic_matches(Pattern, Topic) when is_binary(Pattern), is_binary(Topic) ->
    match_parts(
        binary:split(Pattern, <<"/">>, [global]),
        binary:split(Topic,   <<"/">>, [global])
    );
topic_matches(_, _) -> false.

match_parts([<<"#">>], _)           -> true;
match_parts([<<"#">>|_], _)         -> true;
match_parts([], [])                 -> true;
match_parts([], _)                  -> false;
match_parts(_, [])                  -> false;
match_parts([<<"+">>|PT], [_|TT])   -> match_parts(PT, TT);
match_parts([H|PT], [H|TT])         -> match_parts(PT, TT);
match_parts(_, _)                   -> false.

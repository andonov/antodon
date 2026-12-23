%% eagent_events.erl — what happens to an instance, as events: kept as its
%% timeline (incident history), sent to webhooks (eagent_webhooks), on the
%% stack's MQTT (eagent/events/<instance>) when the bridge runs, and to the
%% instance's team broker when it has one (mqtt_team_bridge).
%%
%% Types:
%%   alert.opened | alert.analysed | alert.acknowledged | alert.resolved
%%   approval.requested | approval.decided | approval.expired
%%   procedure.committed | procedure.retired
%%   golden.finished          a golden run ended (passed, total, regressions)
%%   owner.asked              another owner asked this instance (question, answer)
%%   profile.changed | instance.deleted
%%
%% An event: #{id, type, instance, at, data}. emit/3 never fails its caller.
%% The timeline keeps 90 days and at most 2000 events per instance, in an
%% ETS table snapshotted with the stats.
-module(eagent_events).
-behaviour(gen_server).

-export([start_link/0, emit/3, timeline/2, types/0, forget/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, eagent_events).            %% ordered_set {{Inst, At, Seq}, Event}
-define(KEEP_MS, 90 * 86_400_000).
-define(MAX_PER_INSTANCE, 2000).
-define(SAVE_DELAY_MS, 5_000).
-define(TICK_MS, 3_600_000).

-define(TYPES, [<<"alert.opened">>, <<"alert.analysed">>, <<"alert.acknowledged">>, <<"alert.resolved">>,
                <<"approval.requested">>, <<"approval.decided">>, <<"approval.expired">>,
                <<"procedure.committed">>, <<"procedure.retired">>, <<"golden.finished">>,
                <<"owner.asked">>, <<"profile.changed">>, <<"instance.deleted">>]).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec types() -> [binary()].
types() -> ?TYPES.

-spec emit(binary(), binary(), map()) -> ok.
emit(Type, Inst, Data) when is_binary(Type), is_binary(Inst), is_map(Data) ->
    At = erlang:system_time(millisecond),
    Event = #{id => <<"ev_", (binary:encode_hex(crypto:strong_rand_bytes(6), lowercase))/binary>>,
              type => Type, instance => Inst, at => At, data => trim(Data)},
    _ = catch gen_server:cast(?MODULE, {event, Event}),
    _ = catch eagent_webhooks:notify(Event),
    _ = catch mqtt_team_bridge:publish_event(Event),
    _ = catch eagent_notify:event(Event),
    %% the domains' (eagent_ext: the Averato Messenger's, ...)
    _ = [catch M:F(Event) || {M, F} <- eagent_ext:event_handlers()],
    case whereis(mqtt_client) of
        undefined -> ok;
        _ -> _ = catch mqtt_client:publish(<<"eagent/events/", Inst/binary>>, iolist_to_binary(json:encode(Event)), 1)
    end,
    _ = catch eagent_metrics:inc(eagent_events_total, [{type, Type}]),
    ok;
emit(_, _, _) ->
    ok.

%% Inst's events, newest first. Opts: since (ms), until (ms), types ([binary]),
%% limit (default 200, at most 2000).
-spec timeline(binary(), map()) -> [map()].
timeline(Inst, Opts) ->
    Since = maps:get(since, Opts, 0),
    Until = maps:get(until, Opts, erlang:system_time(millisecond) + 1),
    Types = maps:get(types, Opts, all),
    Limit = min(max(maps:get(limit, Opts, 200), 1), ?MAX_PER_INSTANCE),
    Ms = [{{{Inst, '$1', '_'}, '$2'}, [{'>=', '$1', Since}, {'<', '$1', Until}], ['$2']}],
    All = try ets:select_reverse(?TAB, Ms) catch _:_ -> [] end,
    Wanted = case Types of
        all -> All;
        _ -> [E || #{type := T} = E <- All, lists:member(T, Types)]
    end,
    lists:sublist(Wanted, Limit).

%% The instance is deleted: its history goes too (after instance.deleted).
-spec forget(binary()) -> ok.
forget(Inst) ->
    _ = catch gen_server:call(?MODULE, {forget, Inst}),
    ok.

%% -- gen_server ------------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    _ = ets_snapshot:restore(?TAB, Dir, fun() -> ets:new(?TAB, [named_table, ordered_set, protected, {read_concurrency, true}]) end),
    erlang:send_after(?TICK_MS, self(), tick),
    {ok, #{dir => Dir, timer => undefined, seq => 0}}.

handle_call({forget, Inst}, _From, S) ->
    ets:select_delete(?TAB, [{{{Inst, '_', '_'}, '_'}, [], [true]}]),
    {reply, ok, schedule(S)};
handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.

handle_cast({event, #{instance := Inst, at := At} = E}, #{seq := Seq} = S) ->
    ets:insert(?TAB, {{Inst, At, Seq}, E}),
    {noreply, schedule(S#{seq := Seq + 1})};
handle_cast(_, S) -> {noreply, S}.

handle_info(save, #{dir := Dir} = S) ->
    _ = case Dir of undefined -> ok; _ -> ets_snapshot:save([?TAB], Dir) end,
    {noreply, S#{timer := undefined}};
handle_info(tick, S) ->
    prune(),
    erlang:send_after(?TICK_MS, self(), tick),
    {noreply, schedule(S)};
handle_info(_, S) -> {noreply, S}.

terminate(_, #{dir := Dir}) when Dir =/= undefined -> _ = ets_snapshot:save([?TAB], Dir), ok;
terminate(_, _) -> ok.
code_change(_, S, _) -> {ok, S}.

%% -- internal ----------------------------------------------------------------------

schedule(#{dir := undefined} = S) -> S;
schedule(#{timer := undefined} = S) -> S#{timer := erlang:send_after(?SAVE_DELAY_MS, self(), save)};
schedule(S) -> S.

prune() ->
    Cut = erlang:system_time(millisecond) - ?KEEP_MS,
    ets:select_delete(?TAB, [{{{'_', '$1', '_'}, '_'}, [{'<', '$1', Cut}], [true]}]),
    Counts = ets:foldl(fun({{I, _, _}, _}, Acc) -> maps:update_with(I, fun(N) -> N + 1 end, 1, Acc) end, #{}, ?TAB),
    [drop_oldest(I, N - ?MAX_PER_INSTANCE) || {I, N} <- maps:to_list(Counts), N > ?MAX_PER_INSTANCE],
    ok.

drop_oldest(Inst, N) ->
    Keys = ets:select(?TAB, [{{{Inst, '$1', '$2'}, '_'}, [], [{{Inst, '$1', '$2'}}]}], N),
    case Keys of
        {Ks, _} -> [ets:delete(?TAB, K) || K <- Ks];
        _ -> ok
    end.

%% long texts clipped, terms that JSON cannot carry turned into text
trim(M) when is_map(M) -> maps:from_list([{K, trim(V)} || {K, V} <- maps:to_list(M)]);
trim(L) when is_list(L) -> case io_lib:printable_unicode_list(L) of
                               true -> trim(unicode:characters_to_binary(L));
                               false -> [trim(V) || V <- lists:sublist(L, 100)]
                           end;
trim(B) when is_binary(B) ->
    case byte_size(B) > 8000 of
        true -> <<(string:slice(B, 0, 4000))/binary, "…"/utf8>>;
        false -> B
    end;
trim(V) when is_number(V); is_boolean(V); V =:= null -> V;
trim(A) when is_atom(A) -> atom_to_binary(A);
trim(T) -> iolist_to_binary(io_lib:format("~0P", [T, 8])).

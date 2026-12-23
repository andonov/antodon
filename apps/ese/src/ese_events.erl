%% ese_events.erl
%% The run's structured events (specification §18.2): what happened, when in
%% simulation and wall time, to which entities. Kept in memory, at most
%% ?KEEP, the oldest dropped; read by sequence number (the visualisation
%% interface, swarm_api).
%%
%% emit/4 is one counter add and one ETS insert, from whichever process saw the
%% event: a satellite's owner (commands, alerts), a manager, the avoidance
%% workflow, the run control. Without the table (no run, or the swarm started
%% without it) it does nothing. Hot paths emit only on a change (an alert
%% raised or cleared, a command decided), never per step.
-module(ese_events).

-export([init/0, emit/4, since/3, clear/0, count/0]).

-define(TAB, ese_events).
-define(SEQ, {?MODULE, seq}).
-define(KEEP, 200_000).

%% Called by the table's owner: the run control (swarm_runs), so that a stopped
%% run's events stay readable after the swarm itself has stopped.
init() ->
    ets:new(?TAB, [named_table, public, ordered_set, {write_concurrency, true}, {read_concurrency, true}]),
    persistent_term:put(?SEQ, atomics:new(1, [])),
    ok.

%% Type: atom, Severity: info | warning | critical, Entities: [binary()],
%% Payload: a small map.
emit(Type, Severity, Entities, Payload) ->
    case persistent_term:get(?SEQ, undefined) of
        undefined -> ok;
        A ->
            N = atomics:add_get(A, 1, 1),
            SimNs = case catch ese_clock:now() of #{sim_ns := T} -> T; _ -> null end,
            _ = catch ets:insert(?TAB, {N, #{event_id => N, event_type => Type, severity => Severity,
                                              sim_time_ns => SimNs, wall_time => erlang:system_time(millisecond),
                                              source_node => node(), entity_ids => Entities, payload => Payload}}),
            _ = N rem 10_000 =:= 0 andalso trim(N),
            ok
    end.

%% Events after sequence number Seq, at most Limit, optionally of the given types.
since(Seq, Types, Limit) ->
    case ets:whereis(?TAB) of
        undefined -> [];
        _ -> take(ets:next(?TAB, Seq), Types, Limit, [])
    end.

take('$end_of_table', _, _, Acc) -> lists:reverse(Acc);
take(_, _, 0, Acc) -> lists:reverse(Acc);
take(K, Types, L, Acc) ->
    case ets:lookup(?TAB, K) of
        [{_, #{event_type := T} = E}] ->
            case Types =:= all orelse lists:member(T, Types) of
                true -> take(ets:next(?TAB, K), Types, L - 1, [E | Acc]);
                false -> take(ets:next(?TAB, K), Types, L, Acc)
            end;
        [] -> take(ets:next(?TAB, K), Types, L, Acc)
    end.

clear() -> catch ets:delete_all_objects(?TAB), ok.

count() -> case ets:whereis(?TAB) of undefined -> 0; _ -> ets:info(?TAB, size) end.

trim(N) when N > ?KEEP ->
    ets:select_delete(?TAB, [{{'$1', '_'}, [{'=<', '$1', N - ?KEEP}], [true]}]);
trim(_) -> ok.

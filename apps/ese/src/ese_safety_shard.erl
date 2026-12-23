%% ese_safety_shard.erl
%% One worker of the Safety Validator pool (SAFE-007): requests are routed to
%% a shard by the satellite's cluster, so a cluster's commands are decided in
%% one place and the load spreads over the shards. A shard holds no satellite
%% state; the decision itself is ese_safety:validate/2.
%%
%% It adds what a pure function cannot:
%%   - the audit record (SAFE-006): every decision is appended to the shard's
%%     disk_log under the app env audit_dir, when one is set
%%   - bounded deferral (SAFE-008): a deferred command is remembered with its
%%     satellite's owner, at most deferred_max_pending per shard; past that the
%%     command is rejected (deferral_overflow) and escalated. On each clock
%%     step ({tick, SimNs}) deferrals older than deferred_max_age_s, or past
%%     their deadline, end: the owner is told ({deferral_ended, CmdId, Why}),
%%     and the cluster manager gets an escalation. A deferral never stays
%%     pending, and the simulation never waits for it.
%%   - latency (SAFE-007): queue wait and processing time of every request.
-module(ese_safety_shard).
-behaviour(gen_server).

-export([start_link/1, name/1, shard/1, validate/2, stats/1, all_stats/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(SAMPLES, 2000).

start_link(N) -> gen_server:start_link({local, name(N)}, ?MODULE, N, []).

name(N) -> list_to_atom("ese_safety_" ++ integer_to_list(N)).

%% the shard of a routing key (the cluster manager's id, or the satellite's)
shard(Key) -> erlang:phash2(Key, ese:partitions()).

%% Decide Req (see ese_safety); Owner is the satellite's owner process.
validate(Key, Req) ->
    gen_server:call(name(shard(Key)), {validate, Req#{sent_us => now_us()}, self(), Key}, 30_000).

stats(N) -> gen_server:call(name(N), stats).

%% every shard's stats, summed; latency percentiles over all their samples
all_stats() ->
    L = [stats(N) || N <- lists:seq(0, ese:partitions() - 1)],
    Sum = fun(K) -> lists:sum([maps:get(K, S) || S <- L]) end,
    Wait = lists:sort(lists:append([maps:get(wait_samples, S) || S <- L])),
    Proc = lists:sort(lists:append([maps:get(proc_samples, S) || S <- L])),
    Dec = lists:foldl(fun(S, Acc) -> maps:fold(fun(K, V, A) -> A#{K => maps:get(K, A, 0) + V} end, Acc,
                                               maps:get(decisions, S)) end, #{}, L),
    #{shards => length(L), requests => Sum(requests), decisions => Dec, deferred_now => Sum(deferred_now),
      escalations => Sum(escalations),
      queue_wait_us => pcts(Wait), processing_us => pcts(Proc)}.

%% -- gen_server ---------------------------------------------------------------

init(N) ->
    Log = case application:get_env(ese, audit_dir) of
        {ok, Dir} ->
            ok = filelib:ensure_dir(filename:join(Dir, "x")),
            Name = {?MODULE, N},
            {ok, _} = disk_log:open([{name, Name}, {file, filename:join(Dir, "safety-" ++ integer_to_list(N) ++ ".log")},
                                     {type, halt}, {format, internal}]),
            Name;
        undefined -> undefined
    end,
    {ok, #{n => N, log => Log, deferred => #{}, requests => 0, decisions => #{}, escalations => 0,
           wait => [], proc => [], count => 0}}.

handle_call({validate, #{command_id := Cmd, sent_us := Sent} = Req, Owner, Key}, _From, S) ->
    T0 = now_us(),
    P = ese_safety:policy(),
    D0 = ese_safety:validate(maps:remove(sent_us, Req), P),
    {Prev, Df} = case maps:take(Cmd, maps:get(deferred, S)) of
        {E, Rest} -> {E, Rest};
        error -> {undefined, maps:get(deferred, S)}
    end,
    {D, S1} = defer(D0, Req, Owner, Key, P, Prev, Df, S),
    record(D, S1),
    Proc = now_us() - T0,
    {reply, D, note(D, T0 - Sent, Proc, S1)};
handle_call(stats, _From, #{deferred := Df, decisions := Dc} = S) ->
    {reply, #{requests => maps:get(requests, S), decisions => Dc, deferred_now => map_size(Df),
              escalations => maps:get(escalations, S),
              wait_samples => maps:get(wait, S), proc_samples => maps:get(proc, S)}, S}.

handle_cast({tick, Now}, #{deferred := Df} = S) ->
    MaxAge = maps:get(deferred_max_age_s, ese_safety:policy()) * 1_000_000_000,
    {Ended, Kept} = maps:fold(fun(Cmd, #{since := Since, deadline := Dl} = E, {End, Keep}) ->
                                  Why = if Now > Dl -> deferral_deadline;
                                           Now - Since > MaxAge -> deferral_expired;
                                           true -> keep end,
                                  case Why of
                                      keep -> {End, Keep#{Cmd => E}};
                                      _ -> {[{Cmd, E, Why} | End], Keep}
                                  end
                              end, {[], #{}}, Df),
    S1 = lists:foldl(fun({Cmd, #{owner := O} = E, Why}, Acc) ->
                         gen_server:cast(O, {deferral_ended, Cmd, Why}),
                         escalate(Cmd, E, Why, Acc)
                     end, S#{deferred := Kept}, lists:sort(Ended)),
    {noreply, S1};
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(_Info, S) -> {noreply, S}.

terminate(_Reason, #{log := undefined}) -> ok;
terminate(_Reason, #{log := L}) -> disk_log:close(L).

%% -- deferral -------------------------------------------------------------------

%% Prev: the command's earlier deferral, if any; its age counts from then.
defer(#{decision := deferred} = D, Req, Owner, Key, P, Prev, Df, S) ->
    #{command_id := Cmd, sat_id := Sat, deadline_sim_ns := Dl, state := #{sim_ns := Now}} = Req,
    Since = case Prev of #{since := T} -> T; undefined -> Now end,
    E = #{owner => Owner, sat_id => Sat, key => Key, since => Since, deadline => Dl},
    case Prev =:= undefined andalso map_size(Df) >= maps:get(deferred_max_pending, P) of
        true ->
            {D#{decision := rejected, reason_codes := [deferral_overflow]},
             escalate(Cmd, E, deferral_overflow, S#{deferred := Df})};
        false ->
            {D, S#{deferred := Df#{Cmd => E}}}
    end;
defer(D, _Req, _Owner, _Key, _P, _Prev, Df, S) ->
    {D, S#{deferred := Df}}.

%% The cluster manager hears about it (HUM-002 aggregates these later).
escalate(Cmd, #{sat_id := Sat, key := Key}, Why, #{escalations := N} = S) ->
    ese_mgr:escalate(Key, #{command_id => Cmd, sat_id => Sat, reason => Why}),
    record(#{command_id => Cmd, sat_id => Sat, decision => escalated, reason_codes => [Why]}, S),
    S#{escalations := N + 1}.

%% -- records and numbers -----------------------------------------------------------

record(_D, #{log := undefined}) -> ok;
record(D, #{log := L}) -> disk_log:log(L, D#{wall_ms => erlang:system_time(millisecond)}).

note(#{decision := Dec}, Wait, Proc, #{requests := R, decisions := Dc, wait := W, proc := Pr, count := C} = S) ->
    {W1, P1} = case C < ?SAMPLES of
        true -> {[Wait | W], [Proc | Pr]};
        false ->                                       %% keep a uniform sample
            case rand:uniform(C + 1) =< ?SAMPLES of
                true -> {[Wait | tl(W)], [Proc | tl(Pr)]};
                false -> {W, Pr}
            end
    end,
    S#{requests := R + 1, decisions := Dc#{Dec => maps:get(Dec, Dc, 0) + 1}, wait := W1, proc := P1, count := C + 1}.

pcts([]) -> #{p50 => null, p95 => null, p99 => null, max => null};
pcts(L) -> #{p50 => pct(L, 50), p95 => pct(L, 95), p99 => pct(L, 99), max => lists:last(L)}.
pct(L, P) -> lists:nth(max(1, min(length(L), round(length(L) * P / 100))), L).

now_us() -> erlang:monotonic_time(microsecond).

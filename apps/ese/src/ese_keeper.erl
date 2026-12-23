%% ese_keeper.erl
%% One partition's keeper: it starts the partition's owners, watches them,
%% and decides what happens when one fails (specification §16.2, REC-001,
%% REC-002).
%%
%% Owners are temporary children of the partition's owner supervisor, so no
%% owner's crash, and no burst of crashes, can end that supervisor or the
%% partition. The keeper monitors every owner instead:
%%   - an owner that exits abnormally is started again from the store (its
%%     last committed snapshot); it catches up with the clock on the next
%%     step. Restarts back off: 0, 100, 200, 400 ms ...
%%   - an owner that fails more than `owner_max_restarts` times within
%%     `owner_restart_window_ms` is quarantined: recorded in the quarantine
%%     table with its reason and time, removed from the partition's members,
%%     not started again. Nothing is dropped silently; release/1 brings it
%%     back.
%%   - if the owner supervisor itself ends, every owner it held exits and is
%%     started again the same way, from the store.
%% A keeper that restarts finds the partition's owners again in the members
%% table, which the application's supervisor owns.
-module(ese_keeper).
-behaviour(gen_server).

-export([start_link/1, name/1, start_owner/2, quarantine/3, release/1, quarantined/0, restarts/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(Q, ese_quarantine).

start_link(N) -> gen_server:start_link({local, name(N)}, ?MODULE, N, []).

name(N) -> list_to_atom("ese_keeper_" ++ integer_to_list(N)).

%% Start the owner of a new satellite (its spec) in partition N.
start_owner(N, Spec) -> gen_server:call(name(N), {start, Spec}, 30_000).

%% Put a satellite aside: no more clock steps, no restarts, recorded.
quarantine(Id, Reason, SimNs) -> gen_server:call(name(ese:partition(Id)), {quarantine, Id, Reason, SimNs}).

%% Bring a quarantined satellite back: started from the store.
release(Id) -> gen_server:call(name(ese:partition(Id)), {release, Id}, 30_000).

quarantined() -> ets:tab2list(?Q).

restarts(N) -> gen_server:call(name(N), restarts).

%% -- gen_server ---------------------------------------------------------------

init(N) ->
    ok = ese_store:open(N),
    %% after a keeper restart: watch the owners that are still running
    Mons = ets:foldl(fun({Id, Pid}, Acc) ->
                         case is_process_alive(Pid) of
                             true -> Acc#{erlang:monitor(process, Pid) => Id};
                             false -> self() ! {restart, Id}, Acc
                         end
                     end, #{}, ese:members(N)),
    %% after the whole node started again (app env restore_on_start, with a durable
    %% store): every owner the store holds and nobody runs, started from its snapshot
    _ = [self() ! {restart, Id} || application:get_env(ese, restore_on_start, false), ese_store:durable(),
                                   Id <- ese_store:ids(N), not ets:member(ese:members(N), Id)],
    {ok, #{n => N, mons => Mons, history => #{}, restarts => 0}}.

handle_call({start, #{id := Id} = Spec}, _From, S) ->
    case start(Id, Spec, S) of
        {ok, Pid, S1} -> {reply, {ok, Pid}, S1};
        {error, _} = E -> {reply, E, S}
    end;
handle_call({quarantine, Id, Reason, SimNs}, _From, S) ->
    {reply, ok, do_quarantine(Id, Reason, SimNs, S)};
handle_call({release, Id}, _From, S) ->
    case ets:take(?Q, Id) of
        [] -> {reply, {error, not_quarantined}, S};
        [_] ->
            case start(Id, {restore, Id}, S#{history := maps:remove(Id, maps:get(history, S))}) of
                {ok, Pid, S1} -> {reply, {ok, Pid}, S1};
                {error, _} = E -> {reply, E, S}
            end
    end;
handle_call(restarts, _From, S) ->
    {reply, maps:get(restarts, S), S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info({'DOWN', Ref, process, _Pid, Reason}, #{mons := M} = S) ->
    case maps:take(Ref, M) of
        {Id, M1} ->
            S1 = S#{mons := M1},
            case Reason of
                normal -> {noreply, S1};
                shutdown -> {noreply, S1};
                {shutdown, _} -> {noreply, S1};
                _ -> {noreply, failed(Id, Reason, S1)}
            end;
        error -> {noreply, S}
    end;
handle_info({restart, Id}, S) -> {noreply, restart(Id, 0, S)};
handle_info({restart, Id, Tries}, S) -> {noreply, restart(Id, Tries, S)};
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, #{n := N}) -> ese_store:close(N).

%% -- internals -------------------------------------------------------------------

start(_Id, Spec, #{n := N, mons := M} = S) ->
    case supervisor:start_child(ese_part_sup:name(N), [Spec]) of
        {ok, Pid} -> {ok, Pid, S#{mons := M#{erlang:monitor(process, Pid) => owner_id(Spec)}}};
        {error, _} = E -> E
    end.

owner_id({restore, Id}) -> Id;
owner_id(#{id := Id}) -> Id.

%% Start a failed owner again from the store. Its supervisor may itself be
%% restarting (it ended, and the application's supervisor is starting it
%% again): that is a reason to wait, not to give up on the satellite, so the
%% start is tried again every 100 ms for up to 5 s.
restart(Id, Tries, S) ->
    case ets:member(?Q, Id) of
        true -> S;
        false ->
            try start(Id, {restore, Id}, S) of
                {ok, _, S1} -> S1#{restarts := maps:get(restarts, S1) + 1};
                {error, Why} -> do_quarantine(Id, {restart_failed, Why}, now_sim(), S)
            catch
                exit:{noproc, _} when Tries < 50 ->
                    erlang:send_after(100, self(), {restart, Id, Tries + 1}),
                    S
            end
    end.

%% An owner failed: restart it, backing off, unless it fails too often.
failed(Id, Reason, #{history := H} = S) ->
    Now = erlang:monotonic_time(millisecond),
    Window = application:get_env(ese, owner_restart_window_ms, 60_000),
    Max = application:get_env(ese, owner_max_restarts, 3),
    Recent = [T || T <- maps:get(Id, H, []), Now - T < Window],
    case length(Recent) >= Max of
        true ->
            do_quarantine(Id, {crashed_too_often, Reason}, now_sim(), S);
        false ->
            Delay = case Recent of [] -> 0; _ -> 100 bsl (length(Recent) - 1) end,
            erlang:send_after(Delay, self(), {restart, Id}),
            S#{history := H#{Id => [Now | Recent]}}
    end.

do_quarantine(Id, Reason, SimNs, #{n := N} = S) ->
    ets:insert(?Q, {Id, Reason, SimNs}),
    ets:delete(ese:members(N), Id),
    logger:warning("[ese_keeper] ~s quarantined: ~0p", [Id, Reason]),
    S.

now_sim() ->
    try maps:get(sim_ns, ese_clock:now()) catch _:_ -> null end.

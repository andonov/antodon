%% eagent_jobs.erl
%% Long requests as jobs: started, then asked for, instead of one HTTP request
%% held open for the whole of it.
%%
%% A PM's plan in stages took 16 to 25 minutes (2026-11-22), each stage one
%% chat request held open up to 25 minutes: a dropped connection or a proxy's
%% timeout lost the work, though the instance finished it. A job runs the same
%% chat in its own process; the client polls for it.
%%
%% Jobs live in memory: a node restart forgets them (a poll then gets 404, and
%% the client starts the job again). Finished jobs are kept for ?KEEP_S, at
%% most ?MAX_KEPT in all. At most ?MAX_RUNNING run at once per instance.
%% A job belongs to who started it (the client token's name, or "operator"):
%% only they see it.
-module(eagent_jobs).
-behaviour(gen_server).

-export([start_link/0, start/4, get/3, list/2, cancel/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TAB, eagent_jobs).
-define(MAX_RUNNING, 4).
-define(KEEP_S, 24 * 3600).
-define(MAX_KEPT, 500).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Run Fun (-> {ok, Result} | {error, Reason}) as a job of the instance.
-spec start(binary(), binary(), fun(() -> term()), map()) -> {ok, binary()} | {error, busy}.
start(Instance, Owner, Fun, Meta) ->
    gen_server:call(?MODULE, {start, Instance, Owner, Fun, Meta}).

%% The job, if it is the owner's and the instance's.
-spec get(binary(), binary(), binary()) -> {ok, map()} | {error, not_found}.
get(Instance, Owner, JobId) ->
    case ets:lookup(?TAB, JobId) of
        [{_, #{instance := Instance, owner := Owner} = J}] -> {ok, J};
        _ -> {error, not_found}
    end.

%% Stop a running job of the owner's: ok, {error, not_found}, or
%% {error, finished} (it ended already).
-spec cancel(binary(), binary(), binary()) -> ok | {error, not_found | finished}.
cancel(Instance, Owner, JobId) ->
    gen_server:call(?MODULE, {cancel, Instance, Owner, JobId}).

%% The owner's jobs of the instance, newest first, without their results.
-spec list(binary(), binary()) -> [map()].
list(Instance, Owner) ->
    Js = [maps:without([result, error], J) || {_, #{instance := I, owner := O} = J} <- ets:tab2list(?TAB),
                                               I =:= Instance, O =:= Owner],
    lists:reverse(lists:sort(fun(A, B) -> maps:get(started_at, A) =< maps:get(started_at, B) end, Js)).

init([]) ->
    ?TAB = ets:new(?TAB, [named_table, set, protected, {read_concurrency, true}]),
    {ok, #{}}.     %% monitor ref -> {job id, pid}

handle_call({start, Instance, Owner, Fun, Meta}, _From, Mons) ->
    prune(),
    Running = length([x || {_, #{instance := I, status := running}} <- ets:tab2list(?TAB), I =:= Instance]),
    if
        Running >= ?MAX_RUNNING ->
            {reply, {error, busy}, Mons};
        true ->
            Id = job_id(),
            {Pid, Ref} = spawn_monitor(fun() -> exit({job_done, catch Fun()}) end),
            true = ets:insert(?TAB, {Id, Meta#{id => Id, instance => Instance, owner => Owner,
                                               status => running, started_at => now_s()}}),
            {reply, {ok, Id}, Mons#{Ref => {Id, Pid}}}
    end;
handle_call({cancel, Instance, Owner, JobId}, _From, Mons) ->
    case ets:lookup(?TAB, JobId) of
        [{_, #{instance := Instance, owner := Owner, status := running} = J}] ->
            %% marked first, so the process's end keeps it canceled
            ets:insert(?TAB, {JobId, J#{status => canceled, finished_at => now_s()}}),
            [exit(Pid, kill) || {_, {Id, Pid}} <- maps:to_list(Mons), Id =:= JobId],
            {reply, ok, Mons};
        [{_, #{instance := Instance, owner := Owner}}] -> {reply, {error, finished}, Mons};
        _ -> {reply, {error, not_found}, Mons}
    end;
handle_call(_, _From, Mons) ->
    {reply, {error, unknown_call}, Mons}.

handle_cast(_, Mons) ->
    {noreply, Mons}.

handle_info({'DOWN', Ref, process, _, Why}, Mons) ->
    case maps:take(Ref, Mons) of
        {{Id, _Pid}, Mons1} ->
            case ets:lookup(?TAB, Id) of
                [{_, #{status := canceled}}] -> ok;
                [{_, J}] -> ets:insert(?TAB, {Id, finish(J, Why)});
                [] -> ok
            end,
            {noreply, Mons1};
        error ->
            {noreply, Mons}
    end;
handle_info(_, Mons) ->
    {noreply, Mons}.

finish(J0, Why) ->
    J = J0#{finished_at => now_s()},
    case Why of
        {job_done, {ok, Result}} -> J#{status => done, result => Result};
        {job_done, {error, Reason}} -> J#{status => failed, error => Reason};
        {job_done, {'EXIT', Crash}} -> J#{status => failed, error => {crashed, Crash}};
        {job_done, Other} -> J#{status => done, result => Other};
        Other -> J#{status => failed, error => {crashed, Other}}
    end.

%% Finished jobs past their keeping, then the oldest finished beyond ?MAX_KEPT.
prune() ->
    Now = now_s(),
    Done = [{maps:get(finished_at, J), Id} || {Id, #{status := S} = J} <- ets:tab2list(?TAB), S =/= running],
    [ets:delete(?TAB, Id) || {At, Id} <- Done, Now - At > ?KEEP_S],
    Left = lists:sort([X || {At, _} = X <- Done, Now - At =< ?KEEP_S]),
    case length(Left) - ?MAX_KEPT of
        N when N > 0 -> [ets:delete(?TAB, Id) || {_, Id} <- lists:sublist(Left, N)];
        _ -> ok
    end,
    ok.

job_id() ->
    <<"job_", (binary:encode_hex(crypto:strong_rand_bytes(9), lowercase))/binary>>.

now_s() ->
    erlang:system_time(second).

%% ese_procedures.erl
%% The procedure lifecycle (specification §15, LRN-001 to LRN-003, HUM-001).
%%
%% A procedure version (LRN-001):
%%   #{id, version, purpose, trigger, preconditions, allowed_actions, params,
%%     evidence => #{min_executions, max_failure_rate, max_safety_violations},
%%     status, cohort, approvals, previous}
%% status: candidate -> tested_in_simulation -> canary -> active, or rejected,
%% rolled_back, disabled, superseded.
%%
%%   propose/1        a new version, as candidate
%%   shadow/2         tested in simulation: satellites compute what it would do
%%                    beside the active version, without executing it, and the
%%                    decisions and agreement are counted
%%   canary/4         runs for real on a cohort (shell ids), the rest keeping the
%%                    active version; needs an approval
%%   promote/3        active everywhere; needs the canary's evidence (enough
%%                    executions, failure rate within bounds, no safety
%%                    violation) and an approval (LRN-002)
%%   rollback/2       the previous active version again (LRN-003)
%%   disable/3        out of use, recorded
%% An approval (HUM-001) is #{by, shell, scripted}: it must come from the
%% responsible owner of every shell concerned (app env responsible_owners,
%% #{ShellId => Name}); a scripted approval (benchmarks) is accepted and
%% recorded as scripted.
%%
%% Satellites read which version applies to them, and which is shadowed, from a
%% persistent_term snapshot rewritten on every change (for/2), and report what
%% each execution led to (report/4). A proposal the Safety Validator refuses on
%% a safety rule is a safety violation: the version is disabled for its cohort
%% at once and the cluster manager hears of it (§15.4). A refusal for power,
%% stale data or a deferral is a circumstance, not a violation.
-module(ese_procedures).
-behaviour(gen_server).

-export([start_link/0, propose/1, shadow/2, canary/4, promote/3, rollback/2, disable/3,
         for/2, report/4, shadow_report/4, stats/2, get/2, list/0, effectiveness/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TAB, ese_procedure_versions).     %% {{Id, Version}, Def}
-define(STATS, ese_procedure_stats).      %% {{Id, Version, Counter}, N}
-define(VIEW, {?MODULE, view}).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

propose(Def) -> gen_server:call(?MODULE, {propose, Def}).
shadow(Id, V) -> gen_server:call(?MODULE, {shadow, Id, V}).
canary(Id, V, Cohort, Approval) -> gen_server:call(?MODULE, {canary, Id, V, Cohort, Approval}).
promote(Id, V, Approval) -> gen_server:call(?MODULE, {promote, Id, V, Approval}).
rollback(Id, Approval) -> gen_server:call(?MODULE, {rollback, Id, Approval}).
disable(Id, V, Why) -> gen_server:call(?MODULE, {disable, Id, V, Why}).
get(Id, V) -> case ets:lookup(?TAB, {Id, V}) of [{_, D}] -> D; [] -> undefined end.
list() -> [D || {_, D} <- lists:sort(ets:tab2list(?TAB))].

%% Which version a satellite of Shell runs, and which it shadows:
%% #{run => {Version, Params} | none, shadow => {Version, Params} | none}.
for(Id, Shell) ->
    View = persistent_term:get(?VIEW, #{}),
    case maps:find(Id, View) of
        error -> #{run => none, shadow => none};
        {ok, #{active := A, canary := C, shadow := Sh}} ->
            Run = case C of
                {V, P, Cohort} -> case lists:member(Shell, Cohort) of true -> {V, P}; false -> A end;
                none -> A
            end,
            #{run => Run, shadow => Sh}
    end.

%% What an execution of version V led to: accepted, or {rejected, Reasons}, or
%% deferred. Satellite and cluster for the escalation of a violation.
report(Id, V, Outcome, #{sat := Sat, cluster := Cl}) ->
    incr(Id, V, executions),
    case Outcome of
        accepted -> incr(Id, V, accepted);
        deferred -> incr(Id, V, deferred);
        {rejected, Reasons} ->
            Violations = (ese_safety:rules()):violations(),
            case [R || R <- Reasons, lists:member(R, Violations)] of
                [] -> incr(Id, V, rejected_circumstance);
                Safety ->
                    incr(Id, V, safety_violations),
                    ese_mgr:escalate(Cl, #{sat_id => Sat, reason => {procedure_safety_violation, Id, V, Safety}}),
                    gen_server:cast(?MODULE, {violation, Id, V, Safety})
            end
    end,
    ok.

%% A shadowed version's decision beside the one that ran: agreed or not.
shadow_report(Id, V, Agreed, WouldAct) ->
    incr(Id, V, shadow_decisions),
    Agreed andalso incr(Id, V, shadow_agreed),
    WouldAct andalso incr(Id, V, shadow_would_act),
    ok.

stats(Id, V) ->
    maps:from_list([{C, N} || [C, N] <- ets:match(?STATS, {{Id, V, '$1'}, '$2'})]).

%% LRN / §17.2 procedure effectiveness: decisions taken by procedures without a
%% model, against the questions put to the model gate.
effectiveness() ->
    Exec = lists:sum([N || [N] <- ets:match(?STATS, {{'_', '_', executions}, '$1'})]),
    Evaluations = lists:sum([N || [N] <- ets:match(?STATS, {{'_', '_', evaluations}, '$1'})]),
    Model = lists:sum([maps:get(asked, L, 0) || L <- maps:values(catch_stats())]),
    #{procedure_evaluations => Evaluations, procedure_executions => Exec, model_questions => Model,
      decisions_without_model_share => case Evaluations + Model of 0 -> null; T -> Evaluations / T end}.

catch_stats() -> try ese_model:stats() catch _:_ -> #{} end.

incr(Id, V, C) -> ets:update_counter(?STATS, {Id, V, C}, 1, {{Id, V, C}, 0}).

%% -- gen_server ---------------------------------------------------------------

init([]) ->
    %% the domain's built-in procedures, installed active when no version of them exists yet
    [ets:insert(?TAB, {{Id, V}, B#{history => [{active, wall_ms()}]}})
     || #{id := Id, version := V} = B <- (ese_entity:module()):procedures(),
        ets:match(?TAB, {{Id, '_'}, '_'}) =:= []],
    publish(),
    {ok, #{}}.

handle_call({propose, #{id := Id, version := V} = D}, _From, S) ->
    case ets:member(?TAB, {Id, V}) of
        true -> {reply, {error, version_exists}, S};
        false ->
            ets:insert(?TAB, {{Id, V}, D#{status => candidate, approvals => [], history => [{candidate, wall_ms()}]}}),
            publish(),
            {reply, ok, S}
    end;
handle_call({shadow, Id, V}, _From, S) ->
    {reply, transition(Id, V, [candidate], tested_in_simulation, #{}), S};
handle_call({canary, Id, V, Cohort, Approval}, _From, S) ->
    Reply = case first_error([fun() -> can_move(Id, V, [tested_in_simulation], canary) end,
                              fun() -> approved(Approval, Cohort) end]) of
        {error, _} = E0 -> E0;
        ok -> case evidence_shadow(Id, V) of
                  ok -> transition(Id, V, [tested_in_simulation], canary, #{cohort => Cohort, approval => Approval});
                  E -> E
              end
    end,
    {reply, Reply, S};
handle_call({promote, Id, V, Approval}, _From, S) ->
    Reply = case first_error([fun() -> can_move(Id, V, [canary], active) end,
                              fun() -> approved(Approval, all_shells()) end]) of
        {error, _} = E0 -> E0;
        ok -> case evidence_canary(Id, V) of
                  ok ->
                      Prev = active_version(Id),
                      _ = case Prev of
                          none -> ok;
                          P -> transition(Id, P, [active], superseded, #{})
                      end,
                      transition(Id, V, [canary], active, #{approval => Approval, previous => Prev});
                  E -> E
              end
    end,
    {reply, Reply, S};
handle_call({rollback, Id, Approval}, _From, S) ->
    Reply = case {approved(Approval, all_shells()), active_version(Id)} of
        {ok, none} -> {error, nothing_active};
        {ok, V} ->
            case maps:get(previous, get(Id, V), none) of
                none -> {error, no_previous_version};
                P -> transition(Id, V, [active], rolled_back, #{approval => Approval}),
                     transition(Id, P, [superseded], active, #{approval => Approval})
            end;
        {E, _} -> E
    end,
    {reply, Reply, S};
handle_call({disable, Id, V, Why}, _From, S) ->
    {reply, transition(Id, V, [candidate, tested_in_simulation, canary, active], disabled, #{why => Why}), S}.

handle_cast({violation, Id, V, Safety}, S) ->
    %% §15.4: a safety-rule violation disables the version at once
    _ = case get(Id, V) of
        #{status := St} when St =/= disabled ->
            logger:warning("[ese_procedures] ~s v~p disabled: safety violation ~0p", [Id, V, Safety]),
            transition(Id, V, [candidate, tested_in_simulation, canary, active], disabled,
                       #{why => {safety_violation, Safety}});
        _ -> ok
    end,
    {noreply, S};
handle_cast(_Msg, S) -> {noreply, S}.

handle_info(_Info, S) -> {noreply, S}.

%% -- lifecycle ----------------------------------------------------------------------

transition(Id, V, From, To, Extra) ->
    case get(Id, V) of
        undefined -> {error, unknown_version};
        #{status := St} = D ->
            case lists:member(St, From) of
                false -> {error, {not_allowed, St, To}};
                true ->
                    Apps = case maps:find(approval, Extra) of
                        {ok, A} -> [A#{for => To} | maps:get(approvals, D, [])];
                        error -> maps:get(approvals, D, [])
                    end,
                    D1 = maps:merge(D, maps:without([approval], Extra)),
                    New = D1#{status => To, approvals => Apps, history => [{To, wall_ms()} | maps:get(history, D, [])]},
                    %% satellites' snapshot first, then the table: once anyone can read the new
                    %% status, no satellite runs by the old one (a disabled version is not run)
                    publish(#{{Id, V} => New}),
                    ets:insert(?TAB, {{Id, V}, New}),
                    ok
            end
    end.

%% The first check that fails, in order, or ok.
first_error([]) -> ok;
first_error([F | Rest]) ->
    case F() of
        {error, _} = E -> E;
        _ -> first_error(Rest)
    end.

%% The status a version is in allows this move: true, or the error (checked
%% before approval and evidence, so the answer names the real obstacle).
can_move(Id, V, From, To) ->
    case get(Id, V) of
        undefined -> {error, unknown_version};
        #{status := St} -> lists:member(St, From) orelse {error, {not_allowed, St, To}}
    end.

%% HUM-001: the responsible owner of every shell concerned, or a scripted approval.
approved(#{scripted := true}, _Shells) -> ok;
approved(#{by := By}, Shells) ->
    Owners = application:get_env(ese, responsible_owners, #{}),
    case [Sh || Sh <- Shells, maps:get(Sh, Owners, undefined) =/= By] of
        [] -> ok;
        Missing -> {error, {not_the_responsible_owner, Missing}}
    end;
approved(_, _) -> {error, approval_required}.

all_shells() -> maps:keys(application:get_env(ese, responsible_owners, #{})).

%% LRN-002: shadow evidence before a canary, canary evidence before promotion.
evidence_shadow(Id, V) ->
    #{evidence := E} = get(Id, V),
    St = stats(Id, V),
    case maps:get(shadow_decisions, St, 0) >= maps:get(min_shadow_decisions, E, 100) of
        true -> ok;
        false -> {error, {not_enough_evidence, shadow_decisions, maps:get(shadow_decisions, St, 0)}}
    end.

evidence_canary(Id, V) ->
    #{evidence := E} = get(Id, V),
    St = stats(Id, V),
    Exec = maps:get(executions, St, 0),
    Violations = maps:get(safety_violations, St, 0),
    Failed = maps:get(rejected_circumstance, St, 0) + Violations,
    MaxViolations = maps:get(max_safety_violations, E, 0),
    if
        Exec < map_get(min_executions, E) -> {error, {not_enough_evidence, executions, Exec}};
        Violations > MaxViolations -> {error, {safety_violations, Violations}};
        Failed / Exec > map_get(max_failure_rate, E) -> {error, {failure_rate, Failed / Exec}};
        true -> ok
    end.

active_version(Id) ->
    case [V || {{I, V}, #{status := active}} <- ets:tab2list(?TAB), I =:= Id] of
        [V] -> V;
        [] -> none
    end.

%% The snapshot satellites read: per procedure, the active version, the canary
%% with its cohort, and the version under test in simulation.
publish() -> publish(#{}).

%% Changes: entries not yet in the table, which the snapshot must already show.
publish(Changes) ->
    All = maps:to_list(maps:merge(maps:from_list(ets:tab2list(?TAB)), Changes)),
    Ids = lists:usort([Id || {{Id, _}, _} <- All]),
    Pick = fun(Id, St) -> [{V, D} || {{I, V}, #{status := S} = D} <- All, I =:= Id, S =:= St] end,
    View = maps:from_list([{Id, #{active => case Pick(Id, active) of [{V, D} | _] -> {V, maps:get(params, D)}; [] -> none end,
                                  canary => case Pick(Id, canary) of
                                                [{V, D} | _] -> {V, maps:get(params, D), maps:get(cohort, D)};
                                                [] -> none end,
                                  shadow => case Pick(Id, tested_in_simulation) of
                                                [{V, D} | _] -> {V, maps:get(params, D)};
                                                [] -> none end}} || Id <- Ids]),
    persistent_term:put(?VIEW, View).

wall_ms() -> erlang:system_time(millisecond).

%% ese_stepper.erl
%% One partition's part of a clock step (specification §23.2, REC-007). The
%% clock sends {step, StepId, ToNs, ClockEpoch, Clock}; the stepper sends every
%% member owner {advance, ...} and tells the clock its partition has reached
%% ToNs only when every member either advanced or was quarantined.
%%
%% Per owner:
%%   ok, partial         advanced
%%   failed              the physics result could not be committed: quarantined
%%                       at once (repeating the step would fail the same way)
%%   behind              the owner is past ToNs, which no step should allow:
%%                       quarantined, as inconsistent
%%   stale_clock         the owner has seen a newer clock epoch: this clock has
%%                       lost its authority, and the partition reports `fenced`
%%   dead, no answer     tried again, looking the owner up again each time (a
%%                       restarted owner restores its snapshot and catches up),
%%                       at most ?ATTEMPTS times, ?RETRY_MS apart; then
%%                       quarantined
%% The partition's report: status complete, complete_with_quarantined or
%% fenced; the owners, how many advanced, which were quarantined and why.
-module(ese_stepper).
-behaviour(gen_server).

-export([start_link/1, name/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(ATTEMPTS, 3).
-define(RETRY_MS, 200).

start_link(N) -> gen_server:start_link({local, name(N)}, ?MODULE, N, []).

name(N) -> list_to_atom("ese_step_" ++ integer_to_list(N)).

init(N) -> {ok, #{partition => N, step => undefined}}.

handle_call(_Req, _From, S) -> {reply, {error, unknown_request}, S}.

handle_cast({step, StepId, To, Epoch, Clock}, #{partition := N} = S) ->
    Members = ets:tab2list(ese:members(N)),
    Step = #{id => StepId, to => To, epoch => Epoch, clock => Clock, attempt => 0,
             owners => length(Members), advanced => 0, quarantined => [], outcomes => #{},
             t0 => erlang:monotonic_time(microsecond), fenced => false},
    {noreply, first_attempt(Members, S#{step := Step})};
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info({advanced, Ref, Pid, Outcome}, #{step := #{ref := Ref, pending := P} = St} = S) ->
    case maps:take(Pid, P) of
        {Id, P1} -> {noreply, maybe_done(S#{step := answered(Id, Outcome, St#{pending := P1})})};
        error -> {noreply, S}
    end;
handle_info({timeout, Ref}, #{step := #{ref := Ref, pending := P, missing := M} = St} = S) ->
    %% no answer this attempt: try those again, or quarantine them
    {noreply, retry_or_end(maps:values(P) ++ M, S#{step := St#{pending := #{}, missing := []}})};
handle_info({retry, Ref, Ids}, #{step := #{ref := Ref}} = S) ->
    {noreply, attempt(Ids, S)};
handle_info(_Info, S) ->
    {noreply, S}.

%% -- attempts ----------------------------------------------------------------------

%% The first attempt: straight from the member list just read.
first_attempt(Members, #{step := #{to := To, epoch := E} = St} = S) ->
    Ref = make_ref(),
    Self = self(),
    {Pending, Gone} = lists:foldl(fun({Id, Pid}, {P, G}) ->
        case is_process_alive(Pid) of
            true -> gen_server:cast(Pid, {advance, To, E, Self, Ref}), {P#{Pid => Id}, G};
            false -> {P, [Id | G]}
        end end, {#{}, []}, Members),
    Timer = erlang:send_after(application:get_env(ese, step_timeout_ms, 30_000), self(), {timeout, Ref}),
    maybe_done(S#{step := St#{ref => Ref, pending => Pending, timer => Timer, attempt := 1, missing => Gone}}).

%% A later attempt: these owners, each looked up again (a restarted one has a new pid).
attempt(Ids, #{partition := N, step := #{to := To, epoch := E, attempt := A} = St} = S) ->
    Ref = make_ref(),
    Self = self(),
    {Pending, Gone} = lists:foldl(fun(Id, {P, G}) ->
        case ets:lookup(ese:members(N), Id) of
            [{_, Pid}] ->
                case is_process_alive(Pid) of
                    true -> gen_server:cast(Pid, {advance, To, E, Self, Ref}), {P#{Pid => Id}, G};
                    false -> {P, [Id | G]}
                end;
            [] -> {P, G}                                   %% quarantined meanwhile: no longer a member
        end end, {#{}, []}, Ids),
    Timer = erlang:send_after(application:get_env(ese, step_timeout_ms, 30_000), self(), {timeout, Ref}),
    St1 = St#{ref => Ref, pending => Pending, timer => Timer, attempt := A + 1, missing => Gone},
    maybe_done(S#{step := St1}).

answered(Id, Outcome, #{advanced := Adv, outcomes := O} = St) ->
    St1 = St#{outcomes := O#{Outcome => maps:get(Outcome, O, 0) + 1}},
    case Outcome of
        ok -> St1#{advanced := Adv + 1};
        partial -> St1#{advanced := Adv + 1};
        stale_clock -> St1#{fenced := true};
        Other -> quarantine(Id, Other, St1)
    end.

maybe_done(#{step := #{pending := P, missing := M} = St} = S) when map_size(P) =:= 0 ->
    _ = erlang:cancel_timer(maps:get(timer, St)),
    retry_or_end(M, S#{step := St#{missing := []}});
maybe_done(S) -> S.

retry_or_end([], S) -> done(S);
retry_or_end(Ids, #{step := #{attempt := A, ref := Ref}} = S) when A < ?ATTEMPTS ->
    erlang:send_after(?RETRY_MS, self(), {retry, Ref, Ids}),
    S;
retry_or_end(Ids, #{step := St} = S) ->
    done(S#{step := lists:foldl(fun(Id, Acc) -> quarantine(Id, step_not_completed, Acc) end, St, Ids)}).

quarantine(Id, Why, #{to := To, quarantined := Q} = St) ->
    ok = ese_keeper:quarantine(Id, {step, Why}, To),
    St#{quarantined := [Id | Q]}.

done(#{partition := N, step := #{id := Id, to := To, clock := Clock, t0 := T0, owners := Owners, advanced := Adv,
                                 quarantined := Q, outcomes := O, attempt := A, fenced := F}} = S) ->
    Status = if F -> fenced;
                Q =/= [] -> complete_with_quarantined;
                true -> complete
             end,
    gen_server:cast(Clock, {partition_done, N, Id, To,
                            #{status => Status, owners => Owners, advanced => Adv, quarantined => Q,
                              outcomes => O, attempts => A, us => erlang:monotonic_time(microsecond) - T0}}),
    S#{step := undefined}.

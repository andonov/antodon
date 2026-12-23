%% learn_golden_validator.erl — does a candidate rule make its instance's
%% answers better? Tried on the instance's golden set (eagent_golden), the
%% way requests would get it.
%%
%% The instance is the one the candidate was learned from (its source runs'
%% `profile`). Up to ?MAX_CASES of its golden cases (the newest) are asked by
%% the model: once with the rules a request gets now, and twice with those
%% plus the candidate. A case is gained only when it fails without the
%% candidate and passes in BOTH runs with it, and lost only when it passed
%% without and fails in both: one answer flipping by chance is not a result
%% (2026-11-02, after 109 near-identical rules passed on one-off flips).
%% It passes when it gains a case and loses none; improvement is the share
%% of cases gained. The run without it is kept for the cycle (until the
%% rules change), so similar candidates after a promoted one only pass if
%% they add something.
%%
%% Before any model call, a candidate that repeats an active rule of the
%% same instance (most of its words already there) is rejected.
%%
%% Fewer than ?MIN_CASES golden cases: too few to measure. The candidate then
%% passes only when it comes from a person's verdict (feedback), since such
%% a correction is the instance owner's own word; otherwise it is rejected.
-module(learn_golden_validator).
-behaviour(learn_validator).

-include("learn.hrl").

-export([validate/4, self_contained/0]).
-export([decide/2, decide/3, similar/2]).   %% pure, for tests

-define(MAX_CASES, 8).
-define(MIN_CASES, 3).
-define(DUPLICATE, 0.6).   %% share of a candidate's words already in one active rule
-define(BASELINE_TTL_MS, 15 * 60_000).

%% learn_engine runs it without an agent runner.
self_contained() -> true.

validate(Candidate, _EvalSet, _AgentRunner, _ApprovalCallback) ->
    T0 = erlang:monotonic_time(millisecond),
    R = case instance(Candidate#candidate_fix.source_trace_ids) of
        undefined -> person_verdict(Candidate);
        Inst ->
            case duplicate_of(Inst, Candidate) of
                {yes, Id} ->
                    logger:info("[learn] candidate rule for ~s repeats rule ~s: rejected", [Inst, Id]),
                    rejected();
                no ->
                    case cases(Inst) of
                        Cases when length(Cases) >= ?MIN_CASES -> compare(Inst, Cases, Candidate);
                        _ -> person_verdict(Candidate)
                    end
            end
    end,
    R#validation_result{duration_ms = erlang:monotonic_time(millisecond) - T0}.

compare(Inst, Cases, Candidate) ->
    Block = block(Candidate),
    Base = baseline(Inst, Cases),
    WithRule = fun() -> maps:from_list(eagent_golden:try_cases(Inst, Cases,
                            fun(Q) -> <<(learn_profile_runner:knowledge_for(Inst, Q))/binary, Block/binary>> end)) end,
    With1 = WithRule(),
    %% the second run only when the first one looks like a gain
    With2 = case decide(Base, With1) of
        {true, _, _} -> WithRule();
        _ -> With1
    end,
    {Passed, Gained, Lost} = decide(Base, With1, With2),
    N = length(Cases),
    logger:notice("[learn] candidate rule for ~s: ~b of ~b golden case(s) pass without it, ~b and ~b with it (~b gained in both, ~b lost in both) -> ~s",
                  [Inst, count(Base), N, count(With1), count(With2), Gained, Lost,
                   case Passed of true -> "promoted"; false -> "rejected" end]),
    #validation_result{passed = Passed, improvement = Gained / N, regression_count = Lost,
                       confidence = case Passed of true -> 1.0; false -> 0.0 end,
                       details = []}.

%% {passes, cases gained, cases lost} for two #{CaseId => Passed}.
-spec decide(#{binary() => boolean()}, #{binary() => boolean()}) -> {boolean(), integer(), non_neg_integer()}.
decide(Base, With) ->
    Lost = length([Id || {Id, true} <- maps:to_list(Base), maps:get(Id, With, false) =:= false]),
    Gained = count(With) - count(Base),
    {Gained > 0 andalso Lost =:= 0, Gained, Lost}.

%% Two runs with the candidate: a case is gained only if it passes in both,
%% lost only if it fails in both (a passing case of the baseline).
-spec decide(#{binary() => boolean()}, #{binary() => boolean()}, #{binary() => boolean()}) ->
    {boolean(), integer(), non_neg_integer()}.
decide(Base, With1, With2) ->
    Gained = length([Id || {Id, false} <- maps:to_list(Base),
                           maps:get(Id, With1, false) andalso maps:get(Id, With2, false)]),
    Lost = length([Id || {Id, true} <- maps:to_list(Base),
                         not maps:get(Id, With1, false) andalso not maps:get(Id, With2, false)]),
    {Gained > 0 andalso Lost =:= 0, Gained, Lost}.

count(M) -> length([x || {_, true} <- maps:to_list(M)]).

rejected() ->
    #validation_result{passed = false, improvement = 0.0, regression_count = 0, confidence = 0.0, details = []}.

%% An active rule of Inst that the candidate mostly repeats.
duplicate_of(Inst, #candidate_fix{content = C}) ->
    Tag = <<"instance:", Inst/binary>>,
    Rules = [R || R <- catch_list(fun() -> learn_store:list_all(whereis(learn_store), <<"active">>) end),
                  lists:member(Tag, R#knowledge_item.tags)],
    case [R#knowledge_item.item_id || R <- Rules, similar(C, R#knowledge_item.content) >= ?DUPLICATE] of
        [Id | _] -> {yes, Id};
        [] -> no
    end.

%% The share of A's words (3 letters or more) that are also in B.
-spec similar(binary(), binary()) -> float().
similar(A, B) ->
    WA = words(A), WB = words(B),
    case sets:size(WA) of
        0 -> 0.0;
        N -> sets:size(sets:intersection(WA, WB)) / N
    end.

words(T) when is_binary(T) ->
    Lower = string:lowercase(T),
    sets:from_list([W || W <- re:split(Lower, <<"[^\\p{L}\\p{N}_]+">>, [unicode, ucp, {return, binary}]),
                         byte_size(W) >= 3], [{version, 2}]);
words(_) -> sets:new([{version, 2}]).

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.

%% The cases' results with the current rules, reused while those rules stand.
baseline(Inst, Cases) ->
    Key = {?MODULE, baseline, Inst},
    Rules = [learn_profile_runner:knowledge_for(Inst, Q) || #{<<"question">> := Q} <- Cases],
    Now = erlang:system_time(millisecond),
    case get(Key) of
        {Rules, At, Result} when Now - At < ?BASELINE_TTL_MS -> Result;
        _ ->
            Result = maps:from_list(eagent_golden:try_cases(Inst, Cases,
                                        fun(Q) -> learn_profile_runner:knowledge_for(Inst, Q) end)),
            put(Key, {Rules, Now, Result}),
            Result
    end.

%% The candidate as the injector shows a rule.
block(#candidate_fix{fix_type = FT, content = C}) ->
    iolist_to_binary(["\n[", string:uppercase(atom_to_list(FT)), "] candidate\n", C, "\n"]).

cases(Inst) ->
    try eagent_golden:cases(Inst) of
        L when is_list(L) -> lists:sublist(lists:reverse(L), ?MAX_CASES);
        _ -> []
    catch _:_ -> []
    end.

instance(TraceIds) ->
    Store = whereis(learn_store),
    case [P || Id <- TraceIds, #trace{environment = #{profile := P}} <- [catch learn_store:get_trace(Store, Id)],
               is_binary(P)] of
        [I | _] -> I;
        [] -> undefined
    end.

person_verdict(#candidate_fix{source_trace_ids = Ids}) ->
    Store = whereis(learn_store),
    Person = lists:any(fun(Id) ->
                           case catch learn_store:get_trace(Store, Id) of
                               #trace{outcome = #outcome{signal_source = <<"human_feedback">>}} -> true;
                               _ -> false
                           end
                       end, Ids),
    #validation_result{passed = Person, improvement = 0.0, regression_count = 0,
                       confidence = case Person of true -> 1.0; false -> 0.0 end, details = []}.

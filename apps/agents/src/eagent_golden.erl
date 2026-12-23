%% eagent_golden.erl — a golden set per instance: questions with checks on
%% their answers, run on demand and after every change to the instance's
%% profile; answers that got worse open an alert for the owner.
%%
%% A case: #{id, question, checks, source (manual | feedback), created_at,
%% run_id (feedback: the run that was wrong)}. Checks, all must pass:
%%   #{type => contains,     text}       the answer contains text (any case)
%%   #{type => not_contains, text}
%%   #{type => metric, metric, tolerance_pct (5)}
%%                                       the answer states the metric's
%%                                       current value (within tolerance)
%%   #{type => uses_tool, tool}          the run called the tool
%%   #{type => reference, answer}        the local model judges the answer
%%                                       consistent with this one (a person's
%%                                       correction, eagent's feedback)
%%
%% Suggested cases (B7): a run a person found helpful is suggested as a
%% case (status "suggested"), judged against that answer. A suggestion is
%% not run or used to validate rules until the owner accepts it by saving
%% the case (PUT, checks edited as needed: an answer with live values needs
%% a metric check rather than its old numbers), or deletes it. Learned rules
%% are only measured with at least ?MIN_CASES cases (learn_golden_validator).
%%
%% A run asks every case through the instance's pipeline as a requester
%% would (learned procedures and learned rules included), as requester "golden": nothing is
%% learned, counted or traced (eagent_pipeline). One run per instance at a
%% time; the last run is kept. A case that passed in the previous run and
%% fails now is a regression: alert "golden" (eagent_monitor) until a run
%% passes those cases again.
%%
%% Every night (EAGENT_GOLDEN_NIGHTLY, "HH:MM" UTC, default 03:30; "off"
%% turns it off) every instance with cases is run, one instance after the
%% other, trigger "nightly": a change of the model, the documents or the
%% data shows up by the next morning even when no profile changed.
%%
%% Kept in two ETS tables, snapshotted to AGENTS_GOLDEN_DIR (else the stats
%% directory).
-module(eagent_golden).
-behaviour(gen_server).

-export([start_link/0, cases/1, put_case/2, delete_case/2, from_feedback/3,
         suggestions/1, suggest_from_helpful/2, min_cases/0,
         run/2, last_run/1, forget/1, validate/1]).
-export([try_cases/3]).             %% learn's rule validation
-export([check/3, regressions/2, ms_until/2]).   %% pure, for tests
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(CASES, eagent_golden_cases).     %% {{Inst, CaseId}, Case}
-define(RUNS, eagent_golden_runs).       %% {Inst, Run}
-define(MAX_CASES, 100).
-define(MIN_CASES, 3).                   %% fewer: learned rules cannot be measured
-define(MAX_SUGGESTIONS, 20).
-define(ALERT_KEY, <<"golden">>).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% -- cases ----------------------------------------------------------------------

-spec cases(binary()) -> [map()].
cases(Inst) ->
    [C || C <- all_cases(Inst), not suggested(C)].

%% Cases suggested from helpful answers, waiting for the owner.
-spec suggestions(binary()) -> [map()].
suggestions(Inst) ->
    [C || C <- all_cases(Inst), suggested(C)].

-spec min_cases() -> pos_integer().
min_cases() -> ?MIN_CASES.

all_cases(Inst) ->
    lists:sort(fun(A, B) -> maps:get(<<"created_at">>, A) =< maps:get(<<"created_at">>, B) end,
               [C || {{I, _}, C} <- ets:tab2list(?CASES), I =:= Inst]).

suggested(C) -> maps:get(<<"status">>, C, undefined) =:= <<"suggested">>.

-spec put_case(binary(), map()) -> {ok, map()} | {error, term()}.
put_case(Inst, Case) ->
    case validate(Case) of
        {ok, C} -> gen_server:call(?MODULE, {put, Inst, C});
        Err -> Err
    end.

-spec delete_case(binary(), binary()) -> ok | not_found.
delete_case(Inst, CaseId) ->
    gen_server:call(?MODULE, {delete, Inst, CaseId}).

%% "This answer was wrong; this is the right one": the run's question
%% becomes a case judged against the correction.
-spec from_feedback(binary(), binary(), binary()) -> {ok, map()} | {error, term()}.
from_feedback(Inst, RunId, Correct) ->
    case question_of(Inst, RunId) of
        {ok, Q} ->
            put_case(Inst, #{<<"question">> => Q, <<"source">> => <<"feedback">>, <<"run_id">> => RunId,
                             <<"checks">> => [#{<<"type">> => <<"reference">>, <<"answer">> => Correct}]});
        Err -> Err
    end.

%% "This answer was helpful": the run's question and answer are suggested
%% as a case. Not when the question is already a case, or the answer was
%% not kept in full.
-spec suggest_from_helpful(binary(), binary()) -> {ok, map()} | {error, term()}.
suggest_from_helpful(Inst, RunId) ->
    case {question_of(Inst, RunId), reply_of(Inst, RunId)} of
        {{ok, Q}, {ok, A}} ->
            Norm = fun(T) -> string:lowercase(string:trim(T)) end,
            case {[x || C <- all_cases(Inst), Norm(maps:get(<<"question">>, C)) =:= Norm(Q)],
                  length(suggestions(Inst)) >= ?MAX_SUGGESTIONS} of
                {[_ | _], _} -> {error, already_a_case};
                {_, true} -> {error, {too_many_suggestions, ?MAX_SUGGESTIONS}};
                _ ->
                    case validate(#{<<"question">> => Q, <<"run_id">> => RunId,
                                    <<"checks">> => [#{<<"type">> => <<"reference">>, <<"answer">> => A}]}) of
                        {ok, C} -> gen_server:call(?MODULE, {put, Inst, C#{<<"source">> => <<"helpful">>,
                                                                            <<"status">> => <<"suggested">>}});
                        Err -> Err
                    end
            end;
        {{error, _} = E, _} -> E;
        {_, E} -> E
    end.

%% A case as given (API) to a stored case, or {error, {invalid, Field, Why}}.
-spec validate(map()) -> {ok, map()} | {error, term()}.
validate(#{<<"question">> := Q} = C) when is_binary(Q), Q =/= <<>>, byte_size(Q) =< 4000 ->
    case maps:get(<<"checks">>, C, []) of
        Checks when is_list(Checks), Checks =/= [], length(Checks) =< 20 ->
            case [Why || Ch <- Checks, {error, Why} <- [valid_check(Ch)]] of
                [] ->
                    Id = case maps:get(<<"id">>, C, undefined) of
                        I when is_binary(I), I =/= <<>>, byte_size(I) =< 64 -> I;
                        _ -> <<"case_", (binary:encode_hex(crypto:strong_rand_bytes(5), lowercase))/binary>>
                    end,
                    {ok, (maps:with([<<"run_id">>], C))#{
                        <<"id">> => Id, <<"question">> => Q, <<"checks">> => Checks,
                        <<"source">> => case maps:get(<<"source">>, C, <<"manual">>) of
                                            <<"feedback">> -> <<"feedback">>; _ -> <<"manual">> end}};
                [Why | _] -> {error, {invalid, <<"checks">>, Why}}
            end;
        _ -> {error, {invalid, <<"checks">>, <<"1 to 20 checks">>}}
    end;
validate(_) ->
    {error, {invalid, <<"question">>, <<"a question (text, at most 4000 bytes)">>}}.

valid_check(#{<<"type">> := T, <<"text">> := X}) when (T =:= <<"contains">> orelse T =:= <<"not_contains">>),
                                                       is_binary(X), X =/= <<>> -> ok;
valid_check(#{<<"type">> := <<"metric">>, <<"metric">> := M} = C) when is_binary(M) ->
    case maps:get(<<"tolerance_pct">>, C, 5) of
        T when is_number(T), T >= 0, T =< 100 -> ok;
        _ -> {error, <<"tolerance_pct: 0 to 100">>}
    end;
valid_check(#{<<"type">> := <<"uses_tool">>, <<"tool">> := T}) when is_binary(T) -> ok;
valid_check(#{<<"type">> := <<"reference">>, <<"answer">> := A}) when is_binary(A), A =/= <<>> -> ok;
valid_check(_) ->
    {error, <<"each check: contains/not_contains + text, metric + metric, uses_tool + tool, or reference + answer">>}.

%% -- runs -----------------------------------------------------------------------

%% Start a run of Inst's cases (Trigger: <<"manual">> | <<"profile_change">> | <<"nightly">>).
-spec run(binary(), binary()) -> {ok, map()} | {error, term()}.
run(Inst, Trigger) ->
    gen_server:call(?MODULE, {run, Inst, Trigger}).

-spec last_run(binary()) -> map() | null.
last_run(Inst) ->
    case ets:lookup(?RUNS, Inst) of
        [{_, R}] -> R;
        [] -> null
    end.

%% The instance was deleted: its cases and runs go too.
-spec forget(binary()) -> ok.
forget(Inst) ->
    _ = catch gen_server:call(?MODULE, {forget, Inst}),
    ok.

%% -- pure -----------------------------------------------------------------------

%% One check against a run's result: {Passed, Detail}. Ctx: #{reply, tools,
%% metric_value => fun((Metric) -> number() | undefined), judge => fun((Answer, Reference) -> boolean() | {error, _})}.
-spec check(map(), map(), map()) -> {boolean(), binary()}.
check(#{<<"type">> := <<"contains">>, <<"text">> := X}, #{reply := R}, _) ->
    {contains(R, X), <<"contains \"", X/binary, "\"">>};
check(#{<<"type">> := <<"not_contains">>, <<"text">> := X}, #{reply := R}, _) ->
    {not contains(R, X), <<"does not contain \"", X/binary, "\"">>};
check(#{<<"type">> := <<"uses_tool">>, <<"tool">> := T}, #{tools := Ts}, _) ->
    {lists:member(T, Ts), <<"uses ", T/binary>>};
check(#{<<"type">> := <<"metric">>, <<"metric">> := M} = C, #{reply := R}, #{metric_value := F}) ->
    %% the values the metric had while the run went on (and now): a value
    %% that moves fast (a ramp) is right when it was read
    Tol = maps:get(<<"tolerance_pct">>, C, 5),
    case [V || V <- lists:flatten([F(M)]), is_number(V)] of
        [] ->
            {false, <<"no current value of ", M/binary>>};
        Vs ->
            Stated = [N || N <- numbers(R), lists:any(fun(V) -> close(N, V, Tol) end, Vs)],
            Range = case {lists:min(Vs), lists:max(Vs)} of
                {Same, Same} -> num(Same);
                {Lo, Hi} -> <<(num(Lo))/binary, "–"/utf8, (num(Hi))/binary>>
            end,
            {Stated =/= [], unicode:characters_to_binary(io_lib:format("states ~ts = ~ts (±~ts%)", [M, Range, num(Tol)]))}
    end;
check(#{<<"type">> := <<"reference">>, <<"answer">> := Ref}, #{reply := R}, #{judge := J}) ->
    case J(R, Ref) of
        true  -> {true, <<"consistent with the reference answer">>};
        false -> {false, <<"not consistent with the reference answer">>};
        {error, Why} -> {false, iolist_to_binary(io_lib:format("could not be judged: ~0p", [Why]))}
    end.

%% Cases that passed in Prev and fail in Now (ids).
-spec regressions(map() | null, map()) -> [binary()].
regressions(null, _) -> [];
regressions(#{cases := Prev}, #{cases := Now}) ->
    Passed = [Id || #{id := Id, passed := true} <- Prev],
    [Id || #{id := Id, passed := false} <- Now, lists:member(Id, Passed)].

%% -- gen_server -----------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    Dir = ets_snapshot:usable_dir(dir()),
    [ets_snapshot:restore(T, Dir, fun() -> ets:new(T, [named_table, set, protected, {read_concurrency, true}]) end)
     || T <- [?CASES, ?RUNS]],
    %% a run cut short by a restart is not running any more
    [ets:insert(?RUNS, {I, R#{status => <<"interrupted">>}}) || {I, #{status := <<"running">>} = R} <- ets:tab2list(?RUNS)],
    schedule(),
    {ok, #{dir => Dir, running => #{}, nightly => []}}.

handle_call({put, Inst, #{<<"id">> := Id} = C}, _From, S) ->
    Count = length([x || {{I, _}, _} <- ets:tab2list(?CASES), I =:= Inst]),
    case {ets:member(?CASES, {Inst, Id}), Count >= ?MAX_CASES} of
        {false, true} -> {reply, {error, {too_many_cases, ?MAX_CASES}}, S};
        _ ->
            Created = case ets:lookup(?CASES, {Inst, Id}) of
                [{_, #{<<"created_at">> := T}}] -> T;
                [] -> now_ms()
            end,
            C1 = C#{<<"created_at">> => Created, <<"updated_at">> => now_ms()},
            ets:insert(?CASES, {{Inst, Id}, C1}),
            save(S),
            {reply, {ok, C1}, S}
    end;
handle_call({delete, Inst, Id}, _From, S) ->
    case ets:member(?CASES, {Inst, Id}) of
        true -> ets:delete(?CASES, {Inst, Id}), save(S), {reply, ok, S};
        false -> {reply, not_found, S}
    end;
handle_call({forget, Inst}, _From, S) ->
    ets:match_delete(?CASES, {{Inst, '_'}, '_'}),
    ets:delete(?RUNS, Inst),
    save(S),
    {reply, ok, S};
handle_call({run, Inst, Trigger}, _From, S) ->
    {Reply, S1} = start(Inst, Trigger, S),
    {reply, Reply, S1};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(nightly, S) ->
    schedule(),
    Insts = lists:usort([I || {{I, _}, _} <- ets:tab2list(?CASES)]),
    logger:notice("[golden] nightly run of ~b instance(s)", [length(Insts)]),
    {noreply, next_nightly(S#{nightly := Insts})};
handle_info({finished, Inst, Run}, #{running := Running} = S) ->
    ets:insert(?RUNS, {Inst, Run}),
    save(S),
    {noreply, next_nightly(S#{running := maps:remove(Inst, Running)})};
handle_info({'EXIT', Pid, Reason}, #{running := Running} = S) when Reason =/= normal ->
    case [I || {I, P} <- maps:to_list(Running), P =:= Pid] of
        [Inst] ->
            logger:warning("[golden] run for ~s failed: ~0p", [Inst, Reason]),
            case last_run(Inst) of
                #{} = R -> ets:insert(?RUNS, {Inst, R#{status => <<"failed">>}});
                null -> ok
            end,
            {noreply, next_nightly(S#{running := maps:remove(Inst, Running)})};
        [] -> {noreply, S}
    end;
handle_info(_Msg, S) -> {noreply, S}.

terminate(_Reason, S) -> save(S).
code_change(_Old, S, _Extra) -> {ok, S}.

start(Inst, Trigger, #{running := Running} = S) ->
    case {maps:is_key(Inst, Running), cases(Inst)} of
        {true, _} -> {{error, already_running}, S};
        {_, []} -> {{error, no_cases}, S};
        {false, Cases} ->
            Prev = case last_run(Inst) of #{status := <<"done">>} = P -> P; _ -> null end,
            Run = #{id => <<"golden_", (binary:encode_hex(crypto:strong_rand_bytes(5), lowercase))/binary>>,
                    instance => Inst, trigger => Trigger, status => <<"running">>,
                    started_at => now_ms(), total => length(Cases), cases => []},
            ets:insert(?RUNS, {Inst, Run#{previous => summary(Prev)}}),
            Self = self(),
            Pid = spawn_link(fun() -> Self ! {finished, Inst, execute(Inst, Cases, Run, Prev)} end),
            {{ok, Run}, S#{running := Running#{Inst => Pid}}}
    end.

%% The nightly run: the next instance once nothing runs (the model serves
%% the instances' requesters too). An instance running already, or with no
%% cases left, is skipped.
next_nightly(#{nightly := []} = S) -> S;
next_nightly(#{running := R} = S) when map_size(R) > 0 -> S;
next_nightly(#{nightly := [Inst | Rest]} = S) ->
    case start(Inst, <<"nightly">>, S#{nightly := Rest}) of
        {{ok, _}, S1} -> S1;
        {_, S1} -> next_nightly(S1)
    end.

schedule() ->
    case nightly_at() of
        off -> ok;
        At -> erlang:send_after(ms_until(At, calendar:universal_time()), self(), nightly)
    end.

nightly_at() ->
    case string:trim(os:getenv("EAGENT_GOLDEN_NIGHTLY", "03:30")) of
        "off" -> off;
        V ->
            case io_lib:fread("~d:~d", V) of
                {ok, [H, M], []} when H >= 0, H < 24, M >= 0, M < 60 -> {H, M};
                _ -> logger:warning("[golden] EAGENT_GOLDEN_NIGHTLY=~s is not HH:MM; using 03:30", [V]), {3, 30}
            end
    end.

%% Milliseconds from Now (UTC datetime) to the next {H, M}.
-spec ms_until({0..23, 0..59}, calendar:datetime()) -> pos_integer().
ms_until({H, M}, {Date, _} = Now) ->
    S0 = calendar:datetime_to_gregorian_seconds(Now),
    T = calendar:datetime_to_gregorian_seconds({Date, {H, M, 0}}),
    1000 * (case T > S0 of true -> T - S0; false -> T + 86400 - S0 end).

%% -- running the cases ------------------------------------------------------------

execute(Inst, Cases, Run, Prev) ->
    Results = [run_case(Inst, C) || C <- Cases],
    Done = Run#{status => <<"done">>, finished_at => now_ms(), cases => Results,
                passed => length([x || #{passed := true} <- Results]), previous => summary(Prev)},
    Regressed = regressions(Prev, Done),
    Done1 = Done#{regressions => Regressed},
    alert(Inst, Done1, Regressed),
    eagent_events:emit(<<"golden.finished">>, Inst,
                       maps:with([id, trigger, passed, total, regressions], Done1#{total => length(Results)})),
    logger:notice("[golden] ~s: ~b of ~b cases pass (~s)", [Inst, maps:get(passed, Done), length(Results),
                                                          maps:get(trigger, Run)]),
    Done1.

%% Cases asked by the model (never a learned procedure) with the rules
%% Rules(Question) gives, side by side: [{CaseId, Passed}]. Nothing is kept:
%% learn uses it to see whether a candidate rule helps (learn_golden_validator).
-spec try_cases(binary(), [map()], fun((binary()) -> binary())) -> [{binary(), boolean()}].
try_cases(Inst, Cases, Rules) ->
    Self = self(),
    Refs = [begin
                Ref = make_ref(),
                _ = spawn(fun() ->
                        R = try run_case(Inst, C, Rules, deep) catch _:_ -> #{passed => false} end,
                        Self ! {Ref, maps:get(passed, R, false)}
                    end),
                {Id, Ref}
            end || #{<<"id">> := Id} = C <- Cases],
    [{Id, receive {Ref, P} -> P after 300_000 -> false end} || {Id, Ref} <- Refs].

run_case(Inst, Case) ->
    run_case(Inst, Case, fun(M) -> learned_rules(Inst, M) end, auto).

run_case(Inst, #{<<"id">> := Id, <<"question">> := Q, <<"checks">> := Checks}, Rules, Mode) ->
    T0 = erlang:monotonic_time(millisecond),
    Since = erlang:system_time(millisecond) - 10_000,
    Opts = #{requester => <<"golden">>, mode => Mode,
             deep => fun(M) -> eagent_chat:ask_agent(Inst, with_rules(M, Rules(M)), none) end},
    Base = #{id => Id, question => Q},
    case catch eagent_pipeline:run(Inst, Q, Opts) of
        {ok, #{reply := Reply, path := Path} = R} ->
            Ctx = #{reply => Reply, tools => tools(R)},
            Env = #{metric_value => fun(M) -> values_since(Inst, M, Since) end,
                    judge => fun(A, Ref) -> judge(Inst, Q, A, Ref) end},
            Results = [begin {P, D} = check(C, Ctx, Env), #{type => maps:get(<<"type">>, C), passed => P, detail => D} end
                       || C <- Checks],
            Base#{passed => lists:all(fun(#{passed := P}) -> P end, Results), checks => Results,
                  reply => clip(Reply), path => Path, ms => erlang:monotonic_time(millisecond) - T0};
        Other ->
            Base#{passed => false, checks => [], error => iolist_to_binary(io_lib:format("~0P", [Other, 8])),
                  ms => erlang:monotonic_time(millisecond) - T0}
    end.

%% the tools a run called (fast: the procedure's steps; deep: the model's)
tools(#{phase_trace := Trace}) ->
    lists:usort(lists:append([Steps || #{phase := plan, data := #{steps := Steps}} <- Trace]));
tools(_) -> [].

%% the metric's samples since Since, and its current value
values_since(Inst, Metric, Since) ->
    Recent = [V || {_, V} <- catch_list(fun() -> device_metrics:recent(Inst, Metric, #{since => Since, limit => 1000}) end)],
    Recent ++ [current(Inst, Metric)].

current(Inst, Metric) ->
    case [V || #{metric := M, last_value := V} <- catch_list(fun() -> device_metrics:list_metrics(Inst) end),
               M =:= Metric] of
        [V | _] -> V;
        [] -> undefined
    end.

%% The local model as judge: does the answer agree with the reference?
judge(Inst, Question, Answer, Reference) ->
    Prompt = iolist_to_binary([
        <<"You check answers of an assistant for \"">>, Inst, <<"\".\n\nQuestion:\n">>, Question,
        <<"\n\nReference answer (correct):\n">>, Reference,
        <<"\n\nAnswer to check:\n">>, Answer,
        <<"\n\nDoes the answer agree with the reference on the facts that matter (values, causes, "
          "what to do)? Wording and extra detail do not matter; a contradiction or a missing key fact "
          "does. Reply with one word: PASS or FAIL.">>]),
    %% through the instance's own agent (its model and route, e.g. its pearl
    %% project), without a conversation
    case catch eagent_chat:ask_agent(Inst, <<Prompt/binary, " Do not call any tool.">>, none) of
        {ok, C, _Calls, _} when is_binary(C) ->
            Up = string:uppercase(C),
            case {binary:match(Up, <<"PASS">>), binary:match(Up, <<"FAIL">>)} of
                {nomatch, nomatch} -> {error, {unclear_verdict, clip(C)}};
                {_, nomatch} -> true;
                {nomatch, _} -> false;
                {{P, _}, {F, _}} -> P < F
            end;
        Other -> {error, Other}
    end.

alert(Inst, Run, []) ->
    %% the regressed cases pass again: the alert resolves
    case maps:get(passed, Run) =:= maps:get(total, Run) of
        true -> eagent_monitor:clear(Inst, ?ALERT_KEY);
        false -> ok
    end;
alert(Inst, Run, Regressed) ->
    Detail = iolist_to_binary(io_lib:format("~b golden case(s) passed before and fail now (~s after ~s): ~s",
                                            [length(Regressed), maps:get(id, Run), maps:get(trigger, Run),
                                             lists:join(<<", ">>, Regressed)])),
    _ = eagent_monitor:raise(Inst, ?ALERT_KEY, #{kind => golden, detail => Detail}),
    ok.

summary(null) -> null;
summary(#{id := Id, passed := P, total := T, finished_at := F}) -> #{id => Id, passed => P, total => T, finished_at => F};
summary(_) -> null.

%% the request a run answered (learn's trace for the run id)
question_of(Inst, RunId) ->
    case [M || #{run_id := R, message := M, instance := I} <- catch_list(fun() ->
                   eagent_stats:recent_runs(#{instance => Inst, limit => 300}) end),
               R =:= RunId, I =:= Inst, is_binary(M)] of
        [M | _] ->
            %% eagent_stats keeps the first 400 characters and "…": a longer
            %% request is not there in full
            case string:length(M) > 400 of
                true -> {error, request_not_kept_in_full};
                false -> {ok, M}
            end;
        [] -> {error, unknown_run}
    end.

reply_of(Inst, RunId) ->
    case [R || #{run_id := Id, reply := R, instance := I} <- catch_list(fun() ->
                   eagent_stats:recent_runs(#{instance => Inst, limit => 300}) end),
               Id =:= RunId, I =:= Inst] of
        [R | _] when is_binary(R), R =/= <<>> ->
            %% kept as its first 400 characters and "…" (eagent_pipeline)
            case string:length(R) > 400 of
                true -> {error, answer_not_kept_in_full};
                false -> {ok, R}
            end;
        [_ | _] -> {error, no_answer};
        [] -> {error, unknown_run}
    end.

%% -- helpers ----------------------------------------------------------------------

contains(R, X) -> binary:match(string:lowercase(R), string:lowercase(X)) =/= nomatch.

numbers(Text) ->
    case re:run(Text, <<"-?\\d+(?:[.,]\\d+)?">>, [global, {capture, first, binary}]) of
        {match, Ms} -> [N || [M] <- Ms, N <- [to_float(binary:replace(M, <<",">>, <<".">>))], is_number(N)];
        nomatch -> []
    end.

to_float(B) ->
    try binary_to_float(B) catch _:_ ->
        try float(binary_to_integer(B)) catch _:_ -> undefined end
    end.

close(N, V, Tol) ->
    abs(N - V) =< max(abs(V) * Tol / 100, 1.0e-9).

num(V) when is_integer(V) -> integer_to_binary(V);
num(V) when is_float(V) -> float_to_binary(V, [short]);
num(V) -> iolist_to_binary(io_lib:format("~p", [V])).

clip(B) when is_binary(B) ->
    case string:length(B) =< 600 of
        true -> B;
        false -> <<(string:slice(B, 0, 600))/binary, "…"/utf8>>
    end;
clip(Other) -> iolist_to_binary(io_lib:format("~0P", [Other, 6])).

%% The learned rules a requester's question would get (learn, when it runs).
learned_rules(Inst, Msg) ->
    case eagent_chat:learning() of
        true -> learn_profile_runner:knowledge_for(Inst, Msg);
        false -> <<>>
    end.

with_rules(Msg, <<>>) -> Msg;
with_rules(Msg, Rules) -> learn_profile_runner:with_knowledge(Msg, Rules).

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.

dir() ->
    case os:getenv("AGENTS_GOLDEN_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> eagent_stats:dir()
    end.

save(#{dir := undefined}) -> ok;
save(#{dir := Dir}) ->
    case ets_snapshot:save([?CASES, ?RUNS], Dir) of
        ok -> ok;
        Err -> logger:warning("[golden] snapshot to ~s failed: ~p", [Dir, Err])
    end.

now_ms() -> erlang:system_time(millisecond).

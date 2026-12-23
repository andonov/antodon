%% eagent_learning_report.erl — does eagent learn, on real traffic?
%%
%% report/1 over a window (default 7 days), all instances or one; only what
%% people and services asked counts (the monitor's analyses are one-off by
%% design, golden runs are evaluations):
%%   requests     runs, answered without the model (fast) or by it, latency
%%   repeats      requests whose wording (up to numbers) came before in the
%%                window on the same instance, and every answer from a
%%                learned procedure: what could be learned, and how much of
%%                it was answered without the model
%%   fast_outcomes  how the answers without the model were judged
%%   procedures   learned, trusted and retired in the window; time to trusted
%%   golden       each instance's last golden run
%%   rules        learned rules in use, and their measured effect: runs with
%%                rules against control runs asked without them (lift)
%%   findings     the above in sentences, worst first
%%
%% GET /api/v1/learning/report (?window=7d|30d|24h, ?instance=) answers it;
%% every week (EAGENT_LEARNING_REPORT, "mon 07:00" UTC; "off") it is mailed
%% to the operator (EAGENT_OPERATOR_EMAIL) when mail is set up.
-module(eagent_learning_report).
-behaviour(gen_server).

-export([start_link/0, report/1, text/1]).
-export([ms_until/2, findings/1, repeats/1]).   %% pure, for tests
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(DAY_MS, 86_400_000).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Opts: window_ms (default 7 days), instance (binary | {prefix, P} | all).
-spec report(map()) -> map().
report(Opts) ->
    Window = maps:get(window_ms, Opts, 7 * ?DAY_MS),
    Inst = maps:get(instance, Opts, all),
    Now = erlang:system_time(millisecond),
    From = Now - Window,
    Rows = [R || R <- eagent_stats:rows(#{window_ms => Window, instance => Inst}),
                 not monitor(maps:get(requester, R, null))],
    Ok = [R || R <- Rows, maps:get(error, R, false) =:= false],
    Fast = [R || #{path := fast} = R <- Ok],
    Deep = [R || #{path := deep} = R <- Ok],
    Repeats = repeats(Ok),
    Procs = procedures(Inst),
    R0 = #{window_ms => Window, from => From, generated_at => Now,
           instance => case Inst of all -> null; {prefix, P} -> <<P/binary, "*">>; I -> I end,
           requests => #{runs => length(Rows), errors => length(Rows) - length(Ok),
                         fast => length(Fast), deep => length(Deep),
                         local_share => share(length(Fast), length(Ok)),
                         fast_p50_ms => p50([D || #{duration_ms := D} <- Fast]),
                         deep_p50_ms => p50([D || #{duration_ms := D} <- Deep])},
           repeats => #{requests => length(Repeats),
                        fast => length([x || #{path := fast} <- Repeats]),
                        local_share => share(length([x || #{path := fast} <- Repeats]), length(Repeats))},
           fast_outcomes => outcomes(Fast),
           procedures => procedure_figures(Procs, From),
           golden => golden(Inst),
           rules => rules()},
    R0#{findings => findings(R0)}.

%% The monitor's own runs (analyses, and routine checks being taught).
monitor(<<"monitor", _/binary>>) -> true;
monitor(_) -> false.

%% -- findings ---------------------------------------------------------------------

%% Plain sentences, the problems first.
-spec findings(map()) -> [binary()].
findings(#{requests := Q, repeats := Rp, fast_outcomes := FO, procedures := P, golden := G, rules := Ru}) ->
    Bad = [S || S <- [
        case maps:get(failure, FO, 0) of
            0 -> skip;
            N -> fmt("~b answer(s) without the model were judged wrong: their procedures retire", [N])
        end,
        case [I || #{instance := I, passed := Pa, total := T} <- G, Pa < T] of
            [] -> skip;
            Is -> fmt("golden sets failing on ~s", [join(Is)])
        end,
        case Ru of
            #{lift := #{significant := true, lift := L}} when L < 0 ->
                fmt("learned rules make answers worse (lift ~.2f): review them", [L]);
            _ -> skip
        end] ++ [
        case {maps:get(requests, Rp), maps:get(fast, Rp)} of
            {N, 0} when N >= 3 -> fmt("~b repeated request(s), none answered without the model", [N]);
            _ -> skip
        end], S =/= skip],
    Good = [S || S <- [
        case maps:get(runs, Q) of
            0 -> <<"no requests from people or services in this window: nothing to learn from">>;
            N -> fmt("~b request(s): ~b answered without the model, ~b by the model", [N, maps:get(fast, Q), maps:get(deep, Q)])
        end,
        case maps:get(requests, Rp) of
            0 -> <<"no request came twice (up to its numbers): learned procedures had nothing to answer">>;
            N -> fmt("~b repeated request(s), ~b of them answered without the model", [N, maps:get(fast, Rp)])
        end,
        fmt("procedures: ~b learned, ~b trusted, ~b retired in the window", [maps:get(learned, P), maps:get(trusted, P), maps:get(retired, P)]),
        case Ru of
            #{lift := #{significant := true, lift := L}} when L >= 0 ->
                fmt("learned rules help: lift ~.2f over control runs", [L]);
            #{lift := #{control_count := C, treatment_count := T}} ->
                fmt("learned rules: effect not measured yet (~b run(s) with rules, ~b control run(s))", [T, C]);
            _ -> <<"learned rules: learn is not running">>
        end], S =/= skip],
    Bad ++ Good.

%% -- parts ------------------------------------------------------------------------

%% Requests whose wording (request_key: normalised, numbers as #) came before
%% on the same instance in the window; an answer from a learned procedure is
%% a repeat whatever its key (rows from before keys were kept have none).
-spec repeats([map()]) -> [map()].
repeats(Rows) ->
    {_, Rs} = lists:foldl(fun(#{instance := I} = R, {Seen, Acc}) ->
                              K = {I, maps:get(request_key, R, null)},
                              Fast = maps:get(path, R, null) =:= fast,
                              case element(2, K) of
                                  null when Fast -> {Seen, [R | Acc]};
                                  null -> {Seen, Acc};
                                  _ ->
                                      case Fast orelse sets:is_element(K, Seen) of
                                          true -> {sets:add_element(K, Seen), [R | Acc]};
                                          false -> {sets:add_element(K, Seen), Acc}
                                      end
                              end
                          end, {sets:new([{version, 2}]), []}, lists:sort(fun by_ts/2, Rows)),
    Rs.

by_ts(A, B) -> maps:get(ts, A, 0) =< maps:get(ts, B, 0).

outcomes(Rows) ->
    lists:foldl(fun(R, Acc) ->
                    O = case maps:get(outcome, R, undefined) of
                        X when X =:= success; X =:= partial; X =:= failure; X =:= pending -> X;
                        _ -> unknown
                    end,
                    maps:update_with(O, fun(N) -> N + 1 end, 1, Acc)
                end, #{success => 0, partial => 0, failure => 0, pending => 0, unknown => 0}, Rows).

procedures(all) ->
    lists:append([catch_list(fun() -> procedure_store:list(Id) end) || Id <- instance_ids()]);
procedures({prefix, _} = S) ->
    lists:append([catch_list(fun() -> procedure_store:list(Id) end) || Id <- instance_ids(),
                                                                         eagent_scope:match(S, Id)]);
procedures(Inst) ->
    catch_list(fun() -> procedure_store:list(Inst) end).

instance_ids() ->
    [Id || #{<<"id">> := Id} <- catch_list(fun device_profiles:list_profiles/0)].

procedure_figures(Procs, From) ->
    In = fun(K) -> [P || P <- Procs, is_integer(maps:get(K, P, null)), maps:get(K, P) >= From] end,
    Trusted = In(<<"committed_at">>),
    Status = fun(S) -> length([x || #{<<"status">> := X} <- Procs, X =:= S]) end,
    #{learned => length(In(<<"created_at">>)),
      trusted => length(Trusted),
      retired => length([P || #{<<"status">> := <<"retired">>} = P <- In(<<"updated_at">>)]),
      time_to_trusted_p50_ms => p50([C - Cr || #{<<"committed_at">> := C, <<"created_at">> := Cr} <- Trusted]),
      now => #{progenitor => Status(<<"progenitor">>), committed => Status(<<"committed">>),
               mature => Status(<<"mature">>), awaiting_approval => Status(<<"awaiting_approval">>),
               retired => Status(<<"retired">>)}}.

golden(Inst) ->
    Ids = case Inst of
        all -> instance_ids();
        {prefix, _} -> [I || I <- instance_ids(), eagent_scope:match(Inst, I)];
        I -> [I]
    end,
    [#{instance => I, passed => P, total => T, finished_at => F, trigger => maps:get(trigger, R, null)}
     || I <- Ids, #{status := <<"done">>, passed := P, total := T, finished_at := F} = R
                  <- [catch eagent_golden:last_run(I)]].

rules() ->
    case eagent_chat:learning() of
        false -> null;
        true ->
            try #{active => maps:get(knowledge_active, learn_profile_runner:status_map()),
                  lift => learn_profile_runner:lift_map()}
            catch _:_ -> null
            end
    end.

%% -- the weekly mail -------------------------------------------------------------------

%% The report as a mail body.
-spec text(map()) -> binary().
text(#{findings := F, window_ms := W, requests := Q, procedures := P, golden := G, rules := Ru}) ->
    iolist_to_binary([
        fmt("eagent learning report, last ~b day(s)\n\n", [W div ?DAY_MS]),
        [[<<"- ">>, S, <<"\n">>] || S <- F],
        fmt("\nRequests: ~b (~b without the model, ~b by the model, ~b errors); "
            "median ~s ms without the model, ~s ms with it\n",
            [maps:get(runs, Q), maps:get(fast, Q), maps:get(deep, Q), maps:get(errors, Q),
             num(maps:get(fast_p50_ms, Q)), num(maps:get(deep_p50_ms, Q))]),
        fmt("Procedures now: ~s\n", [join([fmt("~s ~b", [K, V]) || {K, V} <- lists:sort(maps:to_list(maps:get(now, P)))])]),
        case G of
            [] -> <<"Golden sets: none\n">>;
            _ -> [<<"Golden sets:\n">>, [fmt("  ~s: ~b of ~b pass (~s)\n", [I, Pa, T, Tr]) || #{instance := I, passed := Pa, total := T, trigger := Tr} <- G]]
        end,
        case Ru of
            #{active := A, lift := #{treatment_avg := TA, control_avg := CA, treatment_count := TC, control_count := CC}} ->
                fmt("Learned rules: ~b active; score with rules ~.2f (~b runs), without ~.2f (~b control runs)\n",
                    [A, float(TA), TC, float(CA), CC]);
            _ -> <<>>
        end]).

%% Milliseconds from Now (UTC datetime) to the next {Weekday (1 = Monday), H, M}.
-spec ms_until({1..7, 0..23, 0..59}, calendar:datetime()) -> pos_integer().
ms_until({Day, H, M}, {Date, _} = Now) ->
    S0 = calendar:datetime_to_gregorian_seconds(Now),
    Ahead = (Day - calendar:day_of_the_week(Date) + 7) rem 7,
    T = calendar:datetime_to_gregorian_seconds({Date, {H, M, 0}}) + Ahead * 86400,
    1000 * (case T > S0 of true -> T - S0; false -> T + 7 * 86400 - S0 end).

init([]) ->
    schedule(),
    {ok, #{}}.

handle_info(weekly, S) ->
    schedule(),
    case os:getenv("EAGENT_OPERATOR_EMAIL", "") of
        "" -> ok;
        To ->
            R = report(#{window_ms => 7 * ?DAY_MS}),
            _ = spawn(fun() -> eagent_notify:mail(list_to_binary(To), <<"eagent: learning this week">>, text(R)) end)
    end,
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.
handle_cast(_, S) -> {noreply, S}.

schedule() ->
    case at() of
        off -> ok;
        At -> erlang:send_after(ms_until(At, calendar:universal_time()), self(), weekly)
    end.

at() ->
    Days = [{"mon", 1}, {"tue", 2}, {"wed", 3}, {"thu", 4}, {"fri", 5}, {"sat", 6}, {"sun", 7}],
    case string:lowercase(string:trim(os:getenv("EAGENT_LEARNING_REPORT", "mon 07:00"))) of
        "off" -> off;
        V ->
            case io_lib:fread("~s ~d:~d", V) of
                {ok, [D, H, M], []} when H >= 0, H < 24, M >= 0, M < 60 ->
                    case lists:keyfind(D, 1, Days) of
                        {_, N} -> {N, H, M};
                        false -> default(V)
                    end;
                _ -> default(V)
            end
    end.

default(V) ->
    logger:warning("[learning_report] EAGENT_LEARNING_REPORT=~s is not \"day HH:MM\"; using mon 07:00", [V]),
    {1, 7, 0}.

%% -- helpers ---------------------------------------------------------------------------

p50([]) -> null;
p50(L) -> eagent_stats:percentile(L, 50).

share(_, 0) -> null;
share(A, B) -> round(A / B * 1000) / 1000.

num(null) -> <<"-">>;
num(N) when is_integer(N) -> integer_to_binary(N);
num(N) -> float_to_binary(float(N), [{decimals, 0}]).

join(L) -> iolist_to_binary(lists:join(<<", ">>, L)).

fmt(F, A) -> iolist_to_binary(io_lib:format(F, A)).

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.

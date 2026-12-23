%% eagent_upkeep: what in an agent's membership runs out, and the owner told
%% in time. The operator's keys are the owner's, offline (passphrases), so
%% nothing here re-signs: it warns, on the agent's timeline (and by mail
%% when eagent sends mail and the owner has an address), once a day:
%%
%%   the grant                 14 days before it ends   (operator.sh grant)
%%   the operator's feed       14 days before it ends   (operator.sh feed, then publish)
%%   the witness delegation     7 days before it ends   (operator.sh freshness, monthly)
%%
%% and once when one has ended. The operator's feed is watched on the mirrors
%% (eagent_revocations), so its end is the newest version's. status/1 gives
%% the dates (the owner API's membership view).
-module(eagent_upkeep).
-behaviour(gen_server).

-export([start_link/0, status/1, check/0, check/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(DAY_MS, 86_400_000).
-define(WARN, #{grant => 14, feed => 14, witness => 7}).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% status(Instance) -> #{grant, feed, witness => #{until, days_left} | null}
status(Instance) ->
    Now = erlang:system_time(second),
    maps:map(fun(_, none) -> null;
                (_, Until) -> #{until => rfc3339(Until), days_left => (Until - Now) div 86400}
             end, ends(Instance)).

%% check() -> [warning]: every member agent now (as the daily run).
check() -> gen_server:call(?MODULE, check, 60000).
check(Now) -> gen_server:call(?MODULE, {check, Now}, 60000).

%% -- what ends when --------------------------------------------------------------

ends(Instance) ->
    case catch eagent_membership:stored(Instance) of
        {ok, #{<<"parts">> := #{<<"grant">> := G, <<"operator">> := #{<<"id">> := OpId}}} = Rec} ->
            #{grant => field_time(G, 5),
              feed => feed_end(OpId),
              witness => case maps:get(<<"witness">>, Rec, none) of
                             #{<<"delegation">> := D} -> field_time(D, 4);
                             _ -> none
                         end};
        _ -> #{}
    end.

%% the Nth field of a signed item's statement (after the tag), as a time
field_time(#{<<"statement">> := St}, N) ->
    case binary:split(St, <<"|">>, [global]) of
        L when length(L) > N -> time(lists:nth(N + 1, L));
        _ -> none
    end;
field_time(_, _) -> none.

feed_end(OpId) ->
    _ = (catch eagent_revocations:watch([OpId])),
    case catch eagent_revocations:held(OpId) of
        #{} = F -> field_time(F, 5);
        _ -> none
    end.

members() ->
    Dir = filename:join(os:getenv("AGENTS_DATA_DIR", "data"), "membership"),
    [list_to_binary(filename:basename(F, ".json")) || F <- filelib:wildcard(filename:join(Dir, "*.json"))].

%% -- the daily check ---------------------------------------------------------------

init([]) ->
    erlang:send_after(60_000, self(), tick),
    {ok, #{warned => #{}}}.

handle_call(check, _, S) -> {W, S1} = run(erlang:system_time(second), S), {reply, W, S1};
handle_call({check, Now}, _, S) -> {W, S1} = run(Now, S), {reply, W, S1};
handle_call(_, _, S) -> {reply, ok, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info(tick, S) ->
    {_, S1} = run(erlang:system_time(second), S),
    erlang:send_after(?DAY_MS, self(), tick),
    {noreply, S1};
handle_info(_, S) -> {noreply, S}.

%% A warning per instance, kind and end, once a day.
run(Now, #{warned := Warned} = S) ->
    Day = Now div 86400,
    Ws = [{I, K, Until} || I <- members(), {K, Until} <- maps:to_list(ends(I)), Until =/= none,
                           Until - Now =< maps:get(K, ?WARN) * 86400],
    New = [W || {I, K, U} = W <- Ws, maps:get({I, K, U}, Warned, -1) =/= Day],
    [warn(I, K, U, Now) || {I, K, U} <- New],
    {[#{instance => I, kind => K, until => rfc3339(U)} || {I, K, U} <- New],
     S#{warned := maps:merge(Warned, maps:from_list([{W, Day} || W <- New]))}}.

warn(Instance, Kind, Until, Now) ->
    Days = (Until - Now) div 86400,
    {What, How} = case Kind of
        grant -> {<<"the grant">>, <<"sign a new one: tools/operator/operator.sh grant <agent id> <terms.json> 365, "
                                     "then store it with the agent's membership">>};
        feed -> {<<"your revocation feed">>, <<"sign a new version: tools/operator/operator.sh feed 90, then "
                                               "tools/operator/operator.sh publish">>};
        witness -> {<<"your phone's witness delegation">>, <<"re-sign it: tools/operator/operator.sh freshness "
                                                             "<your test-city or averato.com id> 30, then set it on the agent">>}
    end,
    {Subject, Msg} =
        case Days < 0 of
            true -> {iolist_to_binary([What, " has ended"]),
                     iolist_to_binary([What, " for ", Instance, " ended on ", rfc3339(Until),
                                       ". Until it's renewed, sellers and other agents may refuse this agent. To renew: ", How, "."])};
            false -> {iolist_to_binary([What, " ends in ", integer_to_binary(Days), " day(s)"]),
                      iolist_to_binary([What, " for ", Instance, " ends on ", rfc3339(Until), ". To renew: ", How, "."])}
        end,
    Urgency = case Days < 3 of true -> <<"warning">>; false -> <<"info">> end,
    Mail = mail(Instance, Urgency, Subject, Msg),
    catch eagent_events:emit(<<"owner.notified">>, Instance, #{subject => Subject, message => Msg, urgency => Urgency,
                                                                mail => Mail, upkeep => Kind}),
    logger:notice("[upkeep] ~s: ~s", [Instance, Subject]).

mail(Instance, Urgency, Subject, Msg) ->
    case catch device_profiles:get_profile(Instance) of
        {ok, #{<<"owner">> := #{<<"contact">> := C}} = P} when is_binary(C) ->
            case binary:match(C, <<"@">>) =/= nomatch andalso
                 (catch eagent_notify:mail(C, iolist_to_binary(["[", Urgency, "] ", maps:get(<<"name">>, P, Instance), ": ",
                                                                Subject]), Msg)) of
                ok -> <<"sent">>;
                _ -> <<"on the timeline only">>
            end;
        _ -> <<"on the timeline only">>
    end.

time(B) -> try calendar:rfc3339_to_system_time(binary_to_list(B)) catch _:_ -> none end.

rfc3339(S) -> list_to_binary(calendar:system_time_to_rfc3339(S, [{offset, "Z"}])).

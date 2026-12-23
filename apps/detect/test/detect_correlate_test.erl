%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_correlate_test.erl — correlation rules end to end through
%% detect_rules: brute force, password spray, success after failures.
-module(detect_correlate_test).
-include_lib("eunit/include/eunit.hrl").

-export([on_hit/2]).

on_hit(#{id := Id}, Hit) -> detect_correlate_test_sink ! {hit, Id, Hit}, ok.

-define(SSH, #{<<"product">> => <<"linux">>, <<"service">> => <<"sshd">>}).

base(Id, Name, Sel) ->
    #{<<"id">> => Id, <<"name">> => Name, <<"title">> => Name, <<"level">> => <<"low">>, <<"logsource">> => ?SSH,
      <<"detection">> => #{<<"selection">> => Sel, <<"condition">> => <<"selection">>}}.

corr(Id, Type, Rules, Extra) ->
    #{<<"id">> => Id, <<"title">> => Id, <<"level">> => <<"high">>,
      <<"correlation">> => maps:merge(#{<<"type">> => Type, <<"rules">> => Rules,
                                        <<"group-by">> => [<<"SourceIp">>], <<"timespan">> => <<"5m">>}, Extra)}.

-define(FAILED, base(<<"b-failed">>, <<"ssh_failed_logon">>, #{<<"class_uid">> => 3002, <<"activity_id">> => 1, <<"status_id">> => 2})).
-define(OK, base(<<"b-ok">>, <<"ssh_logon">>, #{<<"class_uid">> => 3002, <<"activity_id">> => 1, <<"status_id">> => 1})).

with_rules(Rules, Fun) ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/corr_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "rules.json"), json:encode(Rules)),
    register(detect_correlate_test_sink, self()),
    case whereis(detect_rules) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, P} = detect_rules:start_link(#{dirs => [Dir], on_hit => {?MODULE, on_hit}}), unlink(P),
    try Fun()
    after
        gen_server:stop(detect_rules),
        unregister(detect_correlate_test_sink),
        file:del_dir_r(Dir)
    end.

hits() -> hits([]).
hits(Acc) ->
    _ = sys:get_state(detect_rules),
    receive {hit, Id, H} -> hits([{Id, H} | Acc])
    after 100 -> lists:reverse(Acc)
    end.

brute_force_test() ->
    with_rules([?FAILED, corr(<<"c-brute">>, <<"event_count">>, [<<"ssh_failed_logon">>], #{<<"condition">> => #{<<"gte">> => 5}})],
        fun() ->
            #{rules := 1, correlations := 1, refused := []} = detect_rules:status(),
            ok = detect:events(fixture_events()),
            Hs = hits(),
            %% the base rule is quiet; the correlation fires once, for .50 only
            [{<<"c-brute">>, #{kind := correlation, group := #{<<"src_endpoint.ip">> := <<"203.0.113.50">>},
                               count := 5, events := Evs}}] = Hs,
            ?assertEqual(5, length(Evs)),
            #{hits := #{<<"b-failed">> := 9, <<"c-brute">> := 1}} = detect_rules:status(),
            [#{id := <<"b-failed">>, quiet := true} | _] = detect_rules:rules()
        end).

generate_test() ->
    with_rules([?FAILED, corr(<<"c-brute">>, <<"event_count">>, [<<"b-failed">>],
                              #{<<"condition">> => #{<<"gte">> => 5}, <<"generate">> => true})],
        fun() ->
            ok = detect:events(fixture_events()),
            Hs = hits(),
            ?assertEqual(9, length([x || {<<"b-failed">>, #{kind := match}} <- Hs])),   %% every failure, with or without a source
            ?assertEqual(1, length([x || {<<"c-brute">>, _} <- Hs]))
        end).

spray_test() ->
    with_rules([?FAILED, corr(<<"c-spray">>, <<"value_count">>, [<<"ssh_failed_logon">>],
                              #{<<"timespan">> => <<"10m">>, <<"condition">> => #{<<"field">> => <<"User">>, <<"gte">> => 10}})],
        fun() ->
            T0 = 1_792_900_000_000,
            Users = [<<"u", (integer_to_binary(N))/binary>> || N <- lists:seq(1, 12)],
            %% the same three users again and again: no spray
            ok = detect:events([fail(T0 + N, <<"198.51.100.9">>, lists:nth(N rem 3 + 1, Users)) || N <- lists:seq(1, 30)]),
            [] = hits(),
            %% twelve different users from one address: fires at the tenth
            ok = detect:events([fail(T0 + 1000 + N * 1000, <<"203.0.113.77">>, U) || {N, U} <- lists:enumerate(Users)]),
            [{<<"c-spray">>, #{count := 10, group := #{<<"src_endpoint.ip">> := <<"203.0.113.77">>}}}] = hits()
        end).

success_after_failure_test() ->
    with_rules([?FAILED, ?OK, corr(<<"c-success">>, <<"temporal_ordered">>, [<<"ssh_failed_logon">>, <<"ssh_logon">>],
                                   #{<<"timespan">> => <<"10m">>})],
        fun() ->
            ok = detect:events(fixture_events()),
            %% the fixture: failures from .50, then "Accepted password for root from .50"
            [{<<"c-success">>, #{group := #{<<"src_endpoint.ip">> := <<"203.0.113.50">>}, events := Evs}}] = hits(),
            #{<<"message">> := <<"Accepted password for root", _/binary>>} = lists:last(Evs),
            %% a success with no failures before it from that address: nothing
            ok = detect:events([ok_login(1_792_900_100_000, <<"198.51.100.20">>)]),
            [] = hits()
        end).

once_per_span_test() ->
    with_rules([?FAILED, corr(<<"c-brute">>, <<"event_count">>, [<<"ssh_failed_logon">>], #{<<"condition">> => #{<<"gte">> => 3}})],
        fun() ->
            T0 = 1_792_900_000_000,
            Burst = fun(Start) -> [fail(Start + N * 1000, <<"203.0.113.9">>, <<"root">>) || N <- lists:seq(1, 10)] end,
            ok = detect:events(Burst(T0)),
            [{<<"c-brute">>, #{count := 3}}] = hits(),               %% once, not eight times
            ok = detect:events(Burst(T0 + 600_000)),                  %% ten minutes later: again
            [{<<"c-brute">>, #{count := 3}}] = hits(),
            %% spread over an hour, never three in five minutes
            ok = detect:events([fail(T0 + 3_600_000 + N * 200_000, <<"192.0.2.33">>, <<"root">>) || N <- lists:seq(1, 10)]),
            [] = hits()
        end).

refusals_test() ->
    Bases = #{<<"ssh_failed_logon">> => <<"b-failed">>},
    M = detect_sigma:mapping(),
    R = fun(Type, Rules, Extra) -> element(2, detect_correlate:compile(corr(<<"c">>, Type, Rules, Extra), Bases, M)) end,
    ?assertMatch(<<"correlation names an unknown rule", _/binary>>, R(<<"event_count">>, [<<"nope">>], #{<<"condition">> => #{<<"gte">> => 2}})),
    ?assertMatch(<<"unsupported correlation type", _/binary>>, R(<<"value_sum">>, [<<"ssh_failed_logon">>], #{})),
    ?assertMatch(<<"timespan must be", _/binary>>, R(<<"event_count">>, [<<"ssh_failed_logon">>], #{<<"timespan">> => <<"5 minutes">>, <<"condition">> => #{<<"gte">> => 2}})),
    ?assertMatch(<<"condition operator not supported", _/binary>>, R(<<"event_count">>, [<<"ssh_failed_logon">>], #{<<"condition">> => #{<<"lte">> => 2}})),
    ?assertMatch(<<"value_count needs condition.field">>, R(<<"value_count">>, [<<"ssh_failed_logon">>], #{<<"condition">> => #{<<"gte">> => 2}})),
    ?assertMatch(<<"temporal_ordered needs at least two rules">>, R(<<"temporal_ordered">>, [<<"ssh_failed_logon">>], #{})),
    %% loaded through detect_rules, a bad correlation is refused with its reason
    with_rules([?FAILED, corr(<<"c-bad">>, <<"event_count">>, [<<"missing">>], #{<<"condition">> => #{<<"gte">> => 2}})],
        fun() ->
            #{correlations := 0, refused := [#{id := <<"c-bad">>, reason := <<"correlation names an unknown rule: missing">>}]} =
                detect_rules:status()
        end).

fail(T, Ip, User) ->
    #{<<"class_uid">> => 3002, <<"activity_id">> => 1, <<"status_id">> => 2, <<"time">> => T,
      <<"src_endpoint">> => #{<<"ip">> => Ip}, <<"user">> => #{<<"name">> => User}, <<"message">> => <<"Failed">>,
      <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"ssh">>}}}.

ok_login(T, Ip) ->
    (fail(T, Ip, <<"alice">>))#{<<"status_id">> => 1, <<"message">> => <<"Accepted">>}.

fixture_events() ->
    {ok, Bin} = file:read_file(filename:join([code:lib_dir(collect), "test", "fixtures", "ubuntu-24.04-auth.jsonl"])),
    [E || L <- binary:split(Bin, <<"\n">>, [global]), L =/= <<>>,
          {ok, E} <- [ocsf:from_record(collect_journald:record(json:decode(L)))]].

%% Many sources (a botnet): the group bound must not cost a sort per event.
%% It did: past 10,000 groups detection fell to ~230 events/s and the node
%% ran out of memory under the E7 load test.
many_sources_test() ->
    {ok, C} = detect_correlate:compile(#{<<"id">> => <<"c">>, <<"title">> => <<"t">>,
                                         <<"correlation">> => #{<<"type">> => <<"event_count">>, <<"rules">> => [<<"b">>],
                                                                <<"group-by">> => [<<"src_endpoint.ip">>], <<"timespan">> => <<"5m">>,
                                                                <<"condition">> => #{<<"gte">> => 20}}},
                                       #{<<"b">> => <<"b">>}, #{<<"fields">> => #{}}),
    Ev = fun(I) -> #{<<"time">> => 1_792_900_000_000 + I, <<"src_endpoint">> => #{<<"ip">> => integer_to_binary(I)}} end,
    T0 = erlang:monotonic_time(millisecond),
    S = lists:foldl(fun(I, St) -> {none, St1} = detect_correlate:hit(C, <<"b">>, Ev(I), St), St1 end,
                    detect_correlate:new_state(), lists:seq(1, 30_000)),
    Ms = erlang:monotonic_time(millisecond) - T0,
    ?assert(map_size(maps:get(<<"c">>, S)) =< 10_000),
    ?assert(Ms < 5_000).

%% eagent_explain_test.erl — prepared explanations (no processes needed).
-module(eagent_explain_test).
-include_lib("eunit/include/eunit.hrl").

-define(P, #{<<"id">> => <<"ssh">>, <<"name">> => <<"SSH server">>,
             <<"metrics">> => [#{<<"name">> => <<"auth_failed_per_min">>, <<"max">> => 10},
                               #{<<"name">> => <<"listening_ports">>, <<"min">> => 1, <<"max">> => 3,
                                 <<"unit">> => <<"ports">>}]}).

keys_test() ->
    ?assertEqual([<<"abnormal:auth_failed_per_min">>, <<"abnormal">>],
                 eagent_explain:keys({escalated, {abnormal, #{metric => <<"auth_failed_per_min">>, value => 40}}, undefined})),
    ?assertEqual([<<"step_failed:events_query">>, <<"step_failed">>],
                 eagent_explain:keys({escalated, {step_failed, <<"events_query">>, timeout}, undefined})),
    ?assertEqual([<<"escalated">>], eagent_explain:keys({escalated, other, undefined})),
    ?assertEqual([<<"no_procedure">>], eagent_explain:keys(no_procedure)).

fill_test() ->
    ?assertEqual(<<"a 1 b {nope} c x">>,
                 eagent_explain:fill(<<"a {n} b {nope} c {s}">>, #{<<"n">> => 1, <<"s">> => <<"x">>})),
    ?assertEqual(<<"no placeholders">>, eagent_explain:fill(<<"no placeholders">>, #{})).

abnormal_default_test() ->
    S = {escalated, {abnormal, #{metric => <<"auth_failed_per_min">>, value => 40}}, undefined},
    #{reply := R, key := <<"abnormal">>, source := default} =
        eagent_explain:explain(?P, <<"failed logins?">>, S, #{cause => {no_model, <<"x">>}}),
    ?assertMatch(<<"SSH server: auth_failed_per_min is 40, outside its normal range (at most 10).", _/binary>>, R),
    ?assertNotEqual(nomatch, binary:match(R, <<"(Prepared explanation: no model is configured.)">>)),
    %% no readings, no readings section
    ?assertEqual(nomatch, binary:match(R, <<"What the routine check read">>)).

units_ranges_and_readings_test() ->
    S = {escalated, {abnormal, #{metric => <<"listening_ports">>, value => 5}}, undefined},
    #{reply := R} = eagent_explain:explain(?P, <<"ports?">>, S,
                                           #{cause => {model_failed, timeout},
                                             readings => [<<"listening_ports: 5 now">>]}),
    ?assertMatch(<<"SSH server: listening_ports is 5 ports, outside its normal range (1 to 3).", _/binary>>, R),
    ?assertNotEqual(nomatch, binary:match(R, <<"What the routine check read:\n- listening_ports: 5 now">>)),
    ?assertNotEqual(nomatch, binary:match(R, <<"the model could not be asked">>)).

step_failed_default_test() ->
    #{reply := R, key := <<"step_failed">>} =
        eagent_explain:explain(?P, <<"x">>, {escalated, {step_failed, <<"events_query">>, timeout}, undefined},
                               #{cause => {no_model, <<"x">>}}),
    ?assertMatch(<<"SSH server: the routine check for this request could not finish: its events_query step failed.", _/binary>>, R).

source_order_test() ->
    S = {escalated, {abnormal, #{metric => <<"auth_failed_per_min">>, value => 40}}, undefined},
    Prof = maps:put(<<"explanations">>, #{<<"abnormal">> => <<"profile generic">>,
                                          <<"abnormal:auth_failed_per_min">> => <<"profile specific">>}, ?P),
    Proc = #{<<"example">> => <<"triage brute force">>,
             <<"explanations">> => #{<<"abnormal">> => <<"procedure generic">>}},
    %% the most specific key wins first, across sources
    #{reply := <<"profile specific", _/binary>>, source := profile} =
        eagent_explain:explain(Prof, <<"x">>, S, #{cause => {no_model, <<"x">>}}),
    #{reply := <<"procedure generic", _/binary>>, source := procedure} =
        eagent_explain:explain(Prof, <<"x">>, setelement(3, S, Proc), #{cause => {no_model, <<"x">>}}).

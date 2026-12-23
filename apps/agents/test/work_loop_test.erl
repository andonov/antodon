-module(work_loop_test).
-include_lib("eunit/include/eunit.hrl").

%% An instance that does work: its own tool rounds, an answer held to a schema.

schema_ok_test() ->
    S = #{<<"type">> => <<"object">>, <<"required">> => [<<"cards">>]},
    ?assert(agent_instance:schema_ok(<<"{\"cards\": []}">>, S)),
    ?assertNot(agent_instance:schema_ok(<<"{\"cannot\": \"x\"}">>, S)),
    ?assertNot(agent_instance:schema_ok(<<"I need to read more first.">>, S)),
    ?assert(agent_instance:schema_ok(<<"[1, 2]">>, #{<<"type">> => <<"array">>})),
    ?assertNot(agent_instance:schema_ok(<<"{}">>, #{<<"type">> => <<"array">>})).

schema_nested_test() ->
    S = #{<<"type">> => <<"object">>, <<"required">> => [<<"cards">>], <<"properties">> => #{
          <<"cards">> => #{<<"type">> => <<"array">>, <<"minItems">> => 2, <<"items">> => #{
              <<"type">> => <<"object">>, <<"required">> => [<<"title">>, <<"files">>],
              <<"properties">> => #{<<"assignee">> => #{<<"type">> => <<"string">>, <<"enum">> => [<<"fe">>, <<"be">>]},
                                    <<"minutes">> => #{<<"type">> => <<"integer">>}}}}}},
    Ok = <<"{\"cards\": [{\"title\": \"a\", \"files\": [], \"assignee\": \"fe\", \"minutes\": 30},"
           "{\"title\": \"b\", \"files\": [\"x\"]}]}">>,
    ?assert(agent_instance:schema_ok(Ok, S)),
    ?assertNot(agent_instance:schema_ok(<<"{\"cards\": [{\"title\": \"a\", \"files\": []}]}">>, S)),        % minItems
    ?assertNot(agent_instance:schema_ok(<<"{\"cards\": [{\"title\": \"a\"}, {\"title\": \"b\", \"files\": []}]}">>, S)),  % item required
    ?assertNot(agent_instance:schema_ok(<<"{\"cards\": [{\"title\": \"a\", \"files\": [], \"assignee\": \"pm\"},"
                                          "{\"title\": \"b\", \"files\": []}]}">>, S)),                        % enum
    ?assertNot(agent_instance:schema_ok(<<"{\"cards\": [{\"title\": \"a\", \"files\": [], \"minutes\": \"30\"},"
                                          "{\"title\": \"b\", \"files\": []}]}">>, S)).                        % type

profile(Extra) -> maps:merge(#{<<"id">> => <<"pm">>, <<"name">> => <<"PM">>, <<"kind">> => <<"software">>,
                               <<"tools">> => []}, Extra).

profile_fields_test() ->
    ?assertMatch({ok, #{<<"max_tool_rounds">> := 12}}, device_profiles:validate(profile(#{<<"max_tool_rounds">> => 12}))),
    ?assertMatch({error, {invalid, <<"max_tool_rounds">>, _}}, device_profiles:validate(profile(#{<<"max_tool_rounds">> => 31}))),
    ?assertMatch({error, {invalid, <<"max_tool_rounds">>, _}}, device_profiles:validate(profile(#{<<"max_tool_rounds">> => <<"12">>}))),
    Schema = #{<<"type">> => <<"object">>, <<"properties">> => #{<<"cards">> => #{<<"type">> => <<"array">>}}},
    ?assertMatch({ok, #{<<"output_schema">> := Schema}}, device_profiles:validate(profile(#{<<"output_schema">> => Schema}))),
    ?assertMatch({error, {invalid, <<"output_schema">>, _}}, device_profiles:validate(profile(#{<<"output_schema">> => <<"x">>}))),
    ?assertMatch({error, {invalid, <<"output_schema">>, _}}, device_profiles:validate(profile(#{<<"output_schema">> => #{}}))).

%% Inside a run: the oldest tool results reduced to a line, oldest first, only
%% as far as needed; the latest round's results kept.
compact_test() ->
    Big = fun(N) -> #{<<"role">> => <<"tool">>, <<"tool_call_id">> => integer_to_binary(N),
                      <<"content">> => binary:copy(<<"x">>, 40000)} end,   %% about 10,000 tokens each
    Sys = #{<<"role">> => <<"system">>, <<"content">> => <<"s">>},
    Msgs = [Sys, Big(1), Big(2), Big(3), Big(4)],
    %% small enough: untouched
    ?assertEqual(Msgs, agent_instance:compact_tool_results(Msgs, 1, 100000)),
    %% 25,000 tokens: the two oldest go, the last two stay
    Out = agent_instance:compact_tool_results(Msgs, 1, 25000),
    [_, R1, R2, R3, R4] = Out,
    ?assertMatch(<<"[earlier tool result, 40000 characters", _/binary>>, maps:get(<<"content">>, R1)),
    ?assertMatch(<<"[earlier tool result, ", _/binary>>, maps:get(<<"content">>, R2)),
    ?assertEqual(maps:get(<<"content">>, Big(3)), maps:get(<<"content">>, R3)),
    ?assertEqual(maps:get(<<"content">>, Big(4)), maps:get(<<"content">>, R4)),
    ?assertEqual(<<"1">>, maps:get(<<"tool_call_id">>, R1)),
    %% the latest round is never touched, even when over budget
    Keep2 = agent_instance:compact_tool_results(Msgs, 2, 1000),
    ?assertEqual(lists:nthtail(3, Msgs), lists:nthtail(3, Keep2)),
    %% an already reduced result is not counted again
    ?assertEqual(Keep2, agent_instance:compact_tool_results(Keep2, 2, 1000)).

%% An answer that claims a proof after formal_check refused every attempt gets a
%% note; one with a valid check, or claiming nothing, is left as it is.
proof_honesty_test() ->
    Claim = #{message => <<"I have successfully proven both properties.">>},
    #{message := M1} = agent_instance:proof_honesty(Claim, [false, false, false]),
    ?assertMatch({match, _}, re:run(M1, "Lean verified none of the statements in this answer: all 3 formal checks")),
    ?assertEqual(Claim, agent_instance:proof_honesty(Claim, [false, true])),
    ?assertEqual(Claim, agent_instance:proof_honesty(Claim, [])),
    Plain = #{message => <<"I could not prove it; the claim is unproven.">>},
    ?assertEqual(Plain, agent_instance:proof_honesty(Plain, [false])).

%% formal_check's verdicts are recorded from its tool results, other tools' are not.
verdicts_recorded_test() ->
    erase(formal_verdicts),
    Call = fun(N) -> #{<<"id">> => <<"c">>, <<"type">> => <<"function">>,
                       <<"function">> => #{<<"name">> => N, <<"arguments">> => <<"{}">>}} end,
    _ = agent_instance:tool_message(Call(<<"formal_check">>), {<<"c">>, {ok, #{<<"verified">> => false}}}),
    _ = agent_instance:tool_message(Call(<<"formal_check">>), {<<"c">>, {ok, #{<<"verified">> => true}}}),
    _ = agent_instance:tool_message(Call(<<"calculate">>), {<<"c">>, {ok, #{<<"verified">> => true}}}),
    ?assertEqual([true, false], erase(formal_verdicts)).

%% "Verified by Lean" with no formal check at all: noted, for an instance that has the tool.
proof_honesty_no_check_test() ->
    Claim = #{message => <<"This was verified by Lean.">>},
    #{message := M} = agent_instance:proof_honesty(Claim, undefined, true),
    ?assertMatch({match, _}, re:run(M, "no formal check was made")),
    ?assertEqual(Claim, agent_instance:proof_honesty(Claim, undefined, false)),
    ?assertEqual(#{message => <<"The pump runs.">>},
                 agent_instance:proof_honesty(#{message => <<"The pump runs.">>}, undefined, true)),
    #{message := M2} = agent_instance:proof_honesty(#{message => <<"I proved it.">>}, [false], true),
    ?assertMatch({match, _}, re:run(M2, "all 1 formal checks were refused")).

%% The restated answer's schema keeps a field order: the required ones as
%% listed, then the rest by name, at every level; encoded as JSON in that order.
ordered_schema_test() ->
    S = #{<<"type">> => <<"object">>, <<"required">> => [<<"card">>, <<"acceptance">>],
          <<"properties">> => #{<<"acceptance">> => #{<<"type">> => <<"array">>,
                                                      <<"items">> => #{<<"type">> => <<"object">>,
                                                                       <<"required">> => [<<"call">>, <<"check">>, <<"expect">>],
                                                                       <<"properties">> => #{<<"working">> => #{}, <<"expect">> => #{},
                                                                                             <<"check">> => #{}, <<"call">> => #{}}}},
                                <<"card">> => #{<<"type">> => <<"string">>},
                                <<"note">> => #{<<"type">> => <<"string">>}}},
    O = agent_instance:ordered_schema(S),
    #{<<"properties">> := [{<<"card">>, _}, {<<"acceptance">>, #{<<"items">> := #{<<"properties">> := Items}}},
                           {<<"note">>, _}]} = O,
    ?assertEqual([<<"call">>, <<"check">>, <<"expect">>, <<"working">>], [K || {K, _} <- Items]),
    J = jsx:encode(O),
    {C, _} = binary:match(J, <<"\"call\"">>),
    {W, _} = binary:match(J, <<"\"working\"">>),
    ?assert(C < W),
    %% still a schema: an answer is checked against it as before
    ?assertEqual(#{}, agent_instance:ordered_schema(#{})).

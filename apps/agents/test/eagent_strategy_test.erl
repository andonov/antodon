%%% eagent_strategy_test.erl — a request's intent and complexity, the
%%% strategy the paper's rules pick (and a profile's choice), and reflexion's
%%% second pass: the draft reviewed against what the tools returned.
-module(eagent_strategy_test).
-include_lib("eunit/include/eunit.hrl").

-define(PUMP, #{<<"metrics">> => [#{<<"name">> => <<"pressure_bar">>}]}).

intent_test() ->
    I = fun(M) -> maps:get(intent, eagent_strategy:perceive(M, #{})) end,
    ?assertEqual(status, I(<<"What is the pressure now?">>)),
    ?assertEqual(diagnosis, I(<<"Why does the pump trip every morning?">>)),
    ?assertEqual(action, I(<<"Set the valve to 40 percent.">>)),
    ?assertEqual(howto, I(<<"How do I replace the seal?">>)),
    ?assertEqual(explain, I(<<"Explain cavitation in simple words.">>)),
    ?assertEqual(analysis, I(<<"Compare the two pumps and recommend one.">>)),
    ?assertEqual(creative, I(<<"Write a short notice for the operators.">>)),
    ?assertEqual(code, I(<<"This Erlang function crashes with badarg.">>)),
    ?assertEqual(proof, I(<<"Prove that the flow never exceeds 40.">>)),
    ?assertEqual(chat, I(<<"Thanks, that helped.">>)).

complexity_test() ->
    C = fun(M) -> maps:get(complexity, eagent_strategy:perceive(M, #{})) end,
    ?assertEqual(simple, C(<<"Is the pump on?">>)),
    ?assertEqual(medium, C(<<"Which maintenance steps are due this month for the pump, and what do they need?">>)),
    ?assertEqual(complex, C(<<"If the pressure falls while the valve is open, and then the flow rises, what does it ",
                              "mean? Is it the seal? Or the impeller? Which should we check first, and why?">>)).

needs_tools_test() ->
    P = fun(M) -> maps:get(needs_tools, eagent_strategy:perceive(M, ?PUMP)) end,
    ?assert(P(<<"pressure_bar over the last hour?">>)),
    ?assert(P(<<"What does it read at the moment?">>)),
    ?assertNot(P(<<"Explain cavitation.">>)).

select_test() ->
    S = fun(M, Tools) -> eagent_strategy:select(eagent_strategy:perceive(M, ?PUMP), ?PUMP, Tools) end,
    ?assertEqual(react, S(<<"What is pressure_bar now?">>, [<<"device_metrics">>])),
    %% without tools a live question cannot be a tool loop
    ?assertNotEqual(react, S(<<"What is pressure_bar now?">>, [])),
    ?assertEqual(reflexion, S(<<"If the pressure falls while the valve is open, and then the flow rises, what does it ",
                                "mean? Is it the seal? Or the impeller? Which should we check first, and why?">>, [])),
    ?assertEqual(debate, S(<<"Compare the two maintenance plans.">>, [])),
    ?assertEqual(cot, S(<<"Explain cavitation.">>, [])),
    %% the profile decides when it says so; anything else it says is ignored
    ?assertEqual(debate, eagent_strategy:select(#{intent => status, complexity => simple, needs_tools => true},
                                                #{<<"reasoning">> => <<"debate">>}, [<<"device_metrics">>])),
    ?assertEqual(react, eagent_strategy:select(#{intent => status, complexity => simple, needs_tools => true},
                                               #{<<"reasoning">> => <<"nonsense">>}, [<<"device_metrics">>])).

instructions_test() ->
    [?assert(byte_size(eagent_strategy:instruction(S)) > 40) || S <- eagent_strategy:strategies()].

reflexion_test_() ->
    {setup,
     fun() -> meck:new(eagent_cluster, [passthrough]), ets:new(reflect_seen, [named_table, public]) end,
     fun(_) -> meck:unload(eagent_cluster), ets:delete(reflect_seen) end,
     [{"the review sees the draft and the tool results, and replaces the draft", fun() ->
          meck:expect(eagent_cluster, complete, fun(_M, Msgs, _O) ->
              ets:insert(reflect_seen, {msgs, Msgs}),
              {ok, #{<<"choices">> => [#{<<"message">> => #{<<"content">> => <<"Revised: 4.2 bar, normal.">>}}]}}
          end),
          Calls = [#{tool => <<"device_metrics">>, args => #{}, result => {ok, <<"{\"last\": 4.2}">>}}],
          R = agent_instance:reflect(#{message => <<"Draft: 9 bar.">>}, <<"Pressure?">>, Calls, <<"You own a pump.">>),
          ?assertMatch(#{message := <<"Revised: 4.2 bar, normal.">>, reflexion := revised}, R),
          [{msgs, [Sys, User, Asst, Review]}] = ets:lookup(reflect_seen, msgs),
          ?assertEqual(<<"You own a pump.">>, maps:get(<<"content">>, Sys)),
          ?assertEqual(<<"Pressure?">>, maps:get(<<"content">>, User)),
          ?assertEqual(<<"Draft: 9 bar.">>, maps:get(<<"content">>, Asst)),
          ?assertNotEqual(nomatch, binary:match(maps:get(<<"content">>, Review), <<"4.2">>))
      end},
      {"a failed review keeps the draft", fun() ->
          meck:expect(eagent_cluster, complete, fun(_, _, _) -> {error, busy} end),
          ?assertMatch(#{message := <<"Draft.">>, reflexion := kept},
                       agent_instance:reflect(#{message => <<"Draft.">>}, <<"Q">>, [], <<"P">>))
      end}]}.

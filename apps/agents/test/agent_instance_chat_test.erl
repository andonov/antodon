%%% agent_instance_chat_test.erl — the chat loop of an instance's agent,
%%% with the model mocked: what the model is sent (history in order, no
%%% repeated system prompt, its own tool calls before their results, tools
%%% on every round) and what is kept (one history per thread, none for
%%% thread none).
-module(agent_instance_chat_test).
-include_lib("eunit/include/eunit.hrl").

-define(SYS, <<"You are the pump's owner.">>).

chat_test_() ->
    {foreach, fun setup/0, fun cleanup/1,
     [fun history_in_order_without_repeats/0, fun threads_are_separate/0, fun last_round_told_to_answer/0,
      fun tool_round_sends_the_call_then_results/0, fun second_round_gets_tools/0,
      fun null_answer_is_empty/0, fun long_unicode_tool_result/0,
      fun empty_answer_nudged/0, fun fallback_sticks/0, fun task_tools_for_one_request/0]}.

setup() ->
    Mods = [antodon_model, agent, openai_chat, agent_tools],
    [meck:new(M, [passthrough, non_strict, no_link]) || M <- Mods],
    meck:expect(antodon_model, endpoint, fun() -> {ok, #{model => <<"m">>, base_url => <<"http://127.0.0.1:9/v1">>,
                                                          api_key => <<"none">>}} end),
    meck:expect(agent, ensure_api_client, fun(_) -> ok end),
    meck:expect(agent_tools, get_enhanced_tools, fun(Ts) -> [#{<<"name">> => atom_to_binary(T)} || T <- Ts] end),
    meck:expect(agent_tools, execute_tool, fun(_, _) -> {ok, <<"4.2 bar">>} end),
    ets:new(sent, [named_table, public, duplicate_bag]),
    {ok, Pid} = agent_instance:start_link(#{id => <<"profile-t">>, name => <<"t">>, type => ai,
                                            tools => [device_metrics], system_prompt => ?SYS}),
    unlink(Pid),
    Pid.

cleanup(Pid) ->
    catch gen_server:stop(Pid),
    ets:delete(sent),
    meck:unload().

%% The model answers from a script: a list of responses, one per call.
script(Responses) ->
    put(script, Responses),
    Counter = ets:new(counter, [public]),
    ets:insert(Counter, {n, 0}),
    meck:expect(openai_chat, create_chat_completion,
        fun(_Model, Messages, Opts) ->
            N = ets:update_counter(Counter, n, 1),
            ets:insert(sent, {N, Messages, Opts}),
            {ok, lists:nth(min(N, length(Responses)), Responses)}
        end).

answer(Text) ->
    #{<<"choices">> => [#{<<"message">> => #{<<"role">> => <<"assistant">>, <<"content">> => Text}}]}.

calls(Name) ->
    #{<<"choices">> => [#{<<"message">> => #{<<"role">> => <<"assistant">>, <<"content">> => null,
        <<"tool_calls">> => [#{<<"id">> => <<"c1">>, <<"type">> => <<"function">>,
                               <<"function">> => #{<<"name">> => Name, <<"arguments">> => <<"{}">>}}]}}]}.

chat(Pid, Msg, Thread) ->
    {ok, #{message := R}} = agent_instance:execute(Pid, #{action => <<"chat">>, message => Msg, thread => Thread}),
    R.

sent(N) -> [{M, O}] = [{M, O} || {I, M, O} <- ets:tab2list(sent), I =:= N], {M, O}.

contents(Messages) -> [maps:get(<<"content">>, M, maps:get(content, M, null)) || M <- Messages].

history_in_order_without_repeats() ->
    Pid = setup_pid(),
    script([answer(<<"A1">>), answer(<<"A2">>), answer(<<"A3">>)]),
    <<"A1">> = chat(Pid, <<"Q1">>, <<"anna">>),
    <<"A2">> = chat(Pid, <<"Q2">>, <<"anna">>),
    <<"A3">> = chat(Pid, <<"Q3">>, <<"anna">>),
    {M3, _} = sent(3),
    ?assertEqual([?SYS, <<"Q1">>, <<"A1">>, <<"Q2">>, <<"A2">>, <<"Q3">>], contents(M3)).

threads_are_separate() ->
    Pid = setup_pid(),
    script([answer(<<"A1">>), answer(<<"B1">>), answer(<<"N1">>), answer(<<"A2">>)]),
    _ = chat(Pid, <<"Q1">>, <<"anna">>),
    _ = chat(Pid, <<"P1">>, <<"bob">>),
    _ = chat(Pid, <<"monitor question">>, none),
    _ = chat(Pid, <<"Q2">>, <<"anna">>),
    {Bob, _} = sent(2), {Mon, _} = sent(3), {Anna2, _} = sent(4),
    ?assertEqual([?SYS, <<"P1">>], contents(Bob)),                    %% nothing of anna's
    ?assertEqual([?SYS, <<"monitor question">>], contents(Mon)),      %% no history at all
    ?assertEqual([?SYS, <<"Q1">>, <<"A1">>, <<"Q2">>], contents(Anna2)). %% bob's and the monitor's are not in it

tool_round_sends_the_call_then_results() ->
    Pid = setup_pid(),
    script([calls(<<"device_metrics">>), answer(<<"It is 4.2 bar.">>), answer(<<"next">>)]),
    <<"It is 4.2 bar.">> = chat(Pid, <<"pressure?">>, <<"anna">>),
    {Follow, _} = sent(2),
    [_Sys, _Q, Call, Result] = Follow,
    ?assertMatch(#{<<"role">> := <<"assistant">>, <<"tool_calls">> := [#{<<"id">> := <<"c1">>}]}, Call),
    ?assertEqual(<<>>, maps:get(<<"content">>, Call)),             %% the model sent null
    ?assertMatch(#{<<"role">> := <<"tool">>, <<"tool_call_id">> := <<"c1">>}, Result),
    %% kept: the question and the final answer, not the tool round
    _ = chat(Pid, <<"and now?">>, <<"anna">>),
    {Next, _} = sent(3),
    ?assertEqual([?SYS, <<"pressure?">>, <<"It is 4.2 bar.">>, <<"and now?">>], contents(Next)).

second_round_gets_tools() ->
    Pid = setup_pid(),
    script([calls(<<"device_metrics">>), calls(<<"device_metrics">>), answer(<<"done">>)]),
    <<"done">> = chat(Pid, <<"q">>, <<"anna">>),
    {_, Opts2} = sent(2),
    ?assertMatch(#{tools := [_ | _]}, Opts2).

%% The last round gets no tools and is told why, so it answers with what it
%% has instead of announcing one more call.
last_round_told_to_answer() ->
    Pid = setup_pid(),
    script([calls(<<"device_metrics">>) || _ <- lists:seq(1, 5)] ++ [answer(<<"what I have">>)]),
    <<"what I have">> = chat(Pid, <<"q">>, <<"anna">>),
    {Last, Opts} = sent(6),
    ?assertNot(maps:is_key(tools, Opts)),
    #{<<"content">> := Wrap} = lists:last(Last),
    ?assertNotEqual(nomatch, binary:match(Wrap, <<"No more tool calls are possible">>)),
    {_, Opts5} = sent(5),
    ?assertMatch(#{tools := [_ | _]}, Opts5).

%% A model may answer with content and tool_calls null (seen with vLLM after
%% a tool round): an empty answer, not a crash.
null_answer_is_empty() ->
    Pid = setup_pid(),
    Null = #{<<"choices">> => [#{<<"message">> => #{<<"role">> => <<"assistant">>, <<"content">> => null,
                                                    <<"tool_calls">> => null}}]},
    script([calls(<<"device_metrics">>), Null, Null]),
    ?assertEqual(<<>>, chat(Pid, <<"q">>, <<"anna">>)),
    ?assertEqual(<<>>, chat(Pid, <<"q2">>, none)).

%% An empty answer after a tool round gets one more request, without tools,
%% asking for the answer.
empty_answer_nudged() ->
    Pid = setup_pid(),
    Null = #{<<"choices">> => [#{<<"message">> => #{<<"role">> => <<"assistant">>, <<"content">> => null}}]},
    script([calls(<<"device_metrics">>), Null, answer(<<"It is 4.2 bar.">>)]),
    ?assertEqual(<<"It is 4.2 bar.">>, chat(Pid, <<"pressure?">>, <<"anna">>)),
    {Nudge, Opts} = sent(3),
    ?assertNot(maps:is_key(tools, Opts)),
    #{<<"content">> := Ask} = lists:last(Nudge),
    ?assertNotEqual(nomatch, binary:match(Ask, <<"Answer the question now">>)).

%% Once the smaller model answered, the rest of the chat goes to it, and the
%% reply says so; the next chat starts with the main model again.
fallback_sticks() ->
    Pid = setup_pid(),
    Fb = fun(R) -> R#{<<"eagent_fallback">> => <<"small">>} end,
    script([Fb(calls(<<"device_metrics">>)), Fb(answer(<<"4.2 bar">>)), answer(<<"next">>)]),
    {ok, #{message := <<"4.2 bar">>, model_fallback := <<"small">>}} =
        agent_instance:execute(Pid, #{action => <<"chat">>, message => <<"pressure?">>, thread => <<"anna">>}),
    {_, Opts1} = sent(1), {_, Opts2} = sent(2),
    ?assertNot(maps:is_key(fallback_only, Opts1)),
    ?assertMatch(#{fallback_only := true}, Opts2),
    {ok, #{model_fallback := null}} =
        agent_instance:execute(Pid, #{action => <<"chat">>, message => <<"again">>, thread => <<"anna">>}),
    {_, Opts3} = sent(3),
    ?assertNot(maps:is_key(fallback_only, Opts3)).

%% A large tool result (long list, long text with non-ASCII characters) is
%% shortened, stays valid UTF-8, and goes back under its own call id.
long_unicode_tool_result() ->
    Pid = setup_pid(),
    Note = binary:copy(<<"Temperatur über 5 °C … "/utf8>>, 60),
    meck:expect(agent_tools, execute_tool,
                fun(_, _) -> {ok, #{<<"samples">> => lists:seq(1, 30), <<"note">> => Note}} end),
    script([calls(<<"device_metrics">>), answer(<<"ok">>)]),
    <<"ok">> = chat(Pid, <<"q">>, <<"anna">>),
    {Follow, _} = sent(2),
    [_Sys, _Q, _Call, #{<<"tool_call_id">> := <<"c1">>, <<"content">> := Content}] = Follow,
    ?assert(is_binary(unicode:characters_to_binary(Content))),
    #{<<"samples">> := Samples, <<"note">> := Short} = jsx:decode(Content, [return_maps]),
    ?assertEqual(<<"… 12 more items omitted"/utf8>>, lists:last(Samples)),
    ?assertEqual(<<"…"/utf8>>, string:slice(Short, string:length(Short) - 1)),
    ?assert(string:length(Short) =< 801).

%% foreach passes the pid to cleanup only; tests find it by name
setup_pid() ->
    [Pid] = [P || P <- processes(), is_agent(P)],
    Pid.

is_agent(P) ->
    case erlang:process_info(P, dictionary) of
        {dictionary, D} -> proplists:get_value(eagent_agent_id, D) =:= <<"profile-t">>;
        _ -> false
    end.

%% Who gets which conversation (eagent_chat:thread/1).
thread_rules_test() ->
    T = fun eagent_chat:thread/1,
    ?assertEqual(none, T(#{requester => <<"monitor">>})),
    ?assertEqual(none, T(#{requester => <<"owner:ex-pump">>})),
    ?assertEqual(<<"default">>, T(#{})),
    ?assertEqual(<<"techupgrade:coa">>, T(#{requester => <<"techupgrade:coa">>})),
    ?assertEqual(<<"anna#ticket-7">>, T(#{requester => <<"anna">>, conversation => <<"ticket-7">>})).

%% A request's own tools (task_tools): started for it, offered to the model,
%% stopped after it; the next request does not see them. A server that does
%% not start refuses the request.
task_tools_for_one_request() ->
    Pid = setup_pid(),
    meck:new(tools_mcp, [non_strict, no_link]),
    meck:expect(tools_mcp, start_task,
                fun(<<"code">>, #{<<"worktree">> := <<"/w">>}) -> {ok, <<"t1_code">>, [<<"mcp__t1_code__read">>]} end),
    meck:expect(tools_mcp, stop_task, fun(<<"t1_code">>) -> ok end),
    %% the atom must exist, as tools_mcp's registration makes it; kept in the
    %% process dictionary, or the compiler drops the unused call (the test then
    %% passed alone and failed in the full suite)
    put(task_tool_atom, binary_to_atom(<<"mcp__t1_code__read">>)),
    script([answer(<<"done">>), answer(<<"again">>)]),
    Work = #{task_tools => {<<"code">>, #{<<"worktree">> => <<"/w">>}}},
    {ok, #{message := <<"done">>}} =
        agent_instance:execute(Pid, #{action => <<"chat">>, message => <<"q">>, thread => <<"a">>, work => Work}),
    Names = fun(N) -> {_, O} = sent(N), [maps:get(<<"name">>, T) || T <- maps:get(tools, O, [])] end,
    ?assert(lists:member(<<"mcp__t1_code__read">>, Names(1))),
    ?assert(meck:called(tools_mcp, stop_task, [<<"t1_code">>])),
    <<"again">> = chat(Pid, <<"q2">>, <<"a">>),
    ?assertNot(lists:member(<<"mcp__t1_code__read">>, Names(2))),
    ?assert(lists:member(<<"device_metrics">>, Names(2))),
    meck:expect(tools_mcp, start_task, fun(_, _) -> {error, no_free_task_slot} end),
    ?assertEqual({error, {task_tools, no_free_task_slot}},
                 agent_instance:execute(Pid, #{action => <<"chat">>, message => <<"q3">>, thread => <<"a">>,
                                               work => Work})).

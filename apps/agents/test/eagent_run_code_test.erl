-module(eagent_run_code_test).
-include_lib("eunit/include/eunit.hrl").

%% run_code: the sandbox's answers shaped for the model; bad input refused.

run_code_test_() ->
    {setup,
     fun() -> meck:new(sandbox_manager, [non_strict, no_link]) end,
     fun(_) -> meck:unload() end,
     [fun results/0, fun refused/0]}.

results() ->
    put(eagent_agent_id, <<"profile-pump-02">>),
    meck:expect(sandbox_manager, execute, fun(<<"profile-pump-02">>, python, <<"print(6)">>) -> {ok, <<"6\n">>} end),
    ?assertMatch({ok, #{<<"exit_status">> := 0, <<"output">> := <<"6\n">>}},
                 eagent_run_code:tool(#{<<"language">> => <<"python">>, <<"code">> => <<"print(6)">>})),
    meck:expect(sandbox_manager, execute, fun(_, shell, _) -> {exit, 2, <<"no such file">>} end),
    ?assertMatch({ok, #{<<"exit_status">> := 2, <<"output">> := <<"no such file">>}},
                 eagent_run_code:tool(#{<<"language">> => <<"shell">>, <<"code">> => <<"cat /etc/x">>})),
    meck:expect(sandbox_manager, execute, fun(_, _, _) -> {error, timeout} end),
    {ok, #{<<"error">> := T}} = eagent_run_code:tool(#{<<"language">> => <<"lua">>, <<"code">> => <<"while true do end">>}),
    ?assertMatch({match, _}, re:run(T, "time limit")),
    meck:expect(sandbox_manager, execute, fun(_, _, _) -> {error, {sandbox_unavailable, no_root}} end),
    {ok, #{<<"error">> := U}} = eagent_run_code:tool(#{<<"language">> => <<"erlang">>, <<"code">> => <<"main(_) -> ok.">>}),
    ?assertMatch({match, _}, re:run(U, "not available")),
    meck:expect(sandbox_manager, execute, fun(_, _, _) -> {ok, binary:copy(<<"x">>, 20000)} end),
    {ok, #{<<"output">> := Long}} = eagent_run_code:tool(#{<<"language">> => <<"python">>, <<"code">> => <<"print('x'*20000)">>}),
    ?assert(byte_size(Long) < 8100),
    erase(eagent_agent_id).

refused() ->
    ?assertMatch({error, _}, eagent_run_code:tool(#{<<"language">> => <<"bash">>, <<"code">> => <<"ls">>})),
    ?assertMatch({error, _}, eagent_run_code:tool(#{<<"language">> => <<"python">>, <<"code">> => binary:copy(<<"x">>, 70000)})),
    ?assertMatch({error, _}, eagent_run_code:tool(#{<<"code">> => <<"print(1)">>})).

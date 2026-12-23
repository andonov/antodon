-module(learn_archive_test).
-include_lib("eunit/include/eunit.hrl").
-include("learn.hrl").

archive_test_() ->
    {foreach, fun setup/0, fun cleanup/1,
     [{"every outcome kept, newest first, filtered", fun kept_and_filtered/0},
      {"a run stored again: its latest line wins", fun latest_wins/0},
      {"a line cut short is skipped; a run that can't be written is skipped", fun damaged/0},
      {"over the cap, the oldest days go, never the newest", fun cap/0}]}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/archive_" ++ integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("AGENTLEARN_ARCHIVE_DIR", Dir),
    {ok, Pid} = learn_archive:start_link(),
    unlink(Pid),
    Dir.

cleanup(Dir) ->
    catch gen_server:stop(learn_archive),
    [os:unsetenv(V) || V <- ["AGENTLEARN_ARCHIVE_DIR", "AGENTLEARN_ARCHIVE_MAX_MB"]],
    file:del_dir_r(Dir).

trace(Id, Inst, Status, At) ->
    #trace{trace_id = Id, task_input = <<"is the pump ok?">>, final_output = <<"yes">>,
           outcome = case Status of undefined -> undefined; _ -> #outcome{status = Status} end,
           steps = [#step{step_id = <<"s">>, step_type = tool_use, input_context = <<>>, decision = <<"device_metrics">>,
                          result = <<>>, timestamp = At}],
           environment = #{profile => Inst}, created_at = At}.

ids(Opts) ->
    {ok, Runs} = learn_archive:list(Opts),
    [maps:get(<<"trace_id">>, R) || R <- Runs].

kept_and_filtered() ->
    Now = erlang:system_time(millisecond),
    ok = learn_archive:add(trace(<<"t1">>, <<"pump-1">>, success, Now - 3000)),
    ok = learn_archive:add(trace(<<"t2">>, <<"pump-1">>, failure, Now - 2000)),
    ok = learn_archive:add(trace(<<"t3">>, <<"pump-2">>, partial, Now - 1000)),
    ok = learn_archive:add(trace(<<"t4">>, <<"pump-2">>, undefined, Now)),          %% no outcome yet: not archived
    ?assertEqual([<<"t3">>, <<"t2">>, <<"t1">>], ids(#{})),
    ?assertEqual([<<"t2">>, <<"t1">>], ids(#{instance => <<"pump-1">>})),
    ?assertEqual([<<"t1">>], ids(#{outcome => <<"success">>})),
    ?assertEqual([<<"t3">>], ids(#{limit => 1})),
    ?assertEqual([<<"t2">>], ids(#{since => Now - 2500, until => Now - 1500})),
    {ok, [R | _]} = learn_archive:list(#{}),
    #{<<"tools">> := [<<"device_metrics">>], <<"steps">> := 1, <<"instance">> := <<"pump-2">>,
      <<"input">> := <<"is the pump ok?">>} = R,
    #{archive := true, days := 1} = learn_archive:stats().

latest_wins() ->
    Now = erlang:system_time(millisecond),
    ok = learn_archive:add(trace(<<"d1">>, <<"pump-1">>, partial, Now)),
    ok = learn_archive:add(trace(<<"d1">>, <<"pump-1">>, success, Now)),
    {ok, [#{<<"outcome">> := <<"success">>}]} = learn_archive:list(#{}).

damaged() ->
    Dir = os:getenv("AGENTLEARN_ARCHIVE_DIR"),
    Now = erlang:system_time(millisecond),
    ok = learn_archive:add(trace(<<"ok1">>, <<"pump-1">>, success, Now)),
    ok = learn_archive:flush(),
    [F] = filelib:wildcard(filename:join(Dir, "*.jsonl")),
    ok = file:write_file(F, <<"{\"trace_id\":\"cut">>, [append]),
    ok = learn_archive:add((trace(<<"bad">>, <<"pump-1">>, success, Now))#trace{task_input = <<255, 254>>}),
    ?assertEqual([<<"ok1">>], ids(#{})),
    ?assert(is_process_alive(whereis(learn_archive))).

cap() ->
    Dir = os:getenv("AGENTLEARN_ARCHIVE_DIR"),
    Day = 86_400_000,
    Now = erlang:system_time(millisecond),
    [ok = learn_archive:add(trace(<<"c", (integer_to_binary(N))/binary>>, <<"pump-1">>, success, Now - N * Day))
     || N <- [3, 2, 1]],
    ok = learn_archive:flush(),
    3 = length(filelib:wildcard(filename:join(Dir, "*.jsonl"))),
    os:putenv("AGENTLEARN_ARCHIVE_MAX_MB", "0"),
    ok = learn_archive:add(trace(<<"c0">>, <<"pump-1">>, success, Now)),
    ok = learn_archive:flush(),
    ?assertEqual([<<"c0">>], ids(#{since => 0})).

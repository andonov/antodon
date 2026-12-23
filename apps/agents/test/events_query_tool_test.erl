%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% events_query_tool_test.erl — the agents' window on the event store.
-module(events_query_tool_test).
-include_lib("eunit/include/eunit.hrl").

tool_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [
        {"the agent's own component by default", fun own_component/0},
        {"counts per source IP: failures and successes", fun grouped/0},
        {"filters: user, outcome, text, class", fun filters/0},
        {"another component when asked", fun other_component/0},
        {"no store: says so", fun no_store/0}
    ] end}.

setup() ->
    %% Antodon's tools, approval kind and profile sections (antodon_ext, eAgent 0.6.0)
    ok = eagent_ext:register(antodon_ext),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/evtool_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    os:putenv("ANTODON_EVENTS_DIR", Dir),
    ok = evstore:init_counters(),
    {ok, I} = evstore_index:start_link(Dir), unlink(I),
    {ok, W} = evstore_writer:start_link(Dir), unlink(W),
    case whereis(agent_tools) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, T} = agent_tools:start_link(#{}), unlink(T),
    Now = os:system_time(millisecond),
    Evs = [login(Now - 60_000 + N, <<"203.0.113.50">>, <<"root">>, 2) || N <- lists:seq(1, 30)]
          ++ [login(Now - 50_000, <<"203.0.113.50">>, <<"root">>, 1)]
          ++ [login(Now - 40_000 + N, <<"198.51.100.7">>, <<"admin">>, 2) || N <- lists:seq(1, 5)]
          ++ [sudo(Now - 30_000)],
    {ok, _} = evstore:append(Evs),
    Dir.

cleanup(Dir) ->
    [catch gen_server:stop(N) || N <- [agent_tools, evstore_writer, evstore_index]],
    os:unsetenv("ANTODON_EVENTS_DIR"),
    erase(eagent_agent_id),
    file:del_dir_r(Dir).

login(T, Ip, User, Status) ->
    #{<<"class_uid">> => 3002, <<"activity_id">> => 1, <<"status_id">> => Status, <<"severity_id">> => 1,
      <<"time">> => T, <<"src_endpoint">> => #{<<"ip">> => Ip}, <<"user">> => #{<<"name">> => User},
      <<"message">> => case Status of 2 -> <<"Failed password for ", User/binary>>;
                                      1 -> <<"Accepted password for ", User/binary>> end,
      <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"ssh">>}}}.

sudo(T) ->
    #{<<"class_uid">> => 1007, <<"activity_id">> => 1, <<"severity_id">> => 1, <<"time">> => T,
      <<"actor">> => #{<<"user">> => #{<<"name">> => <<"bob">>}},
      <<"process">> => #{<<"cmd_line">> => <<"/usr/bin/id">>}, <<"message">> => <<"bob : COMMAND=/usr/bin/id">>,
      <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"accounts">>}}}.

run(Args) ->
    put(eagent_agent_id, <<"profile-ssh">>),
    agent_tools:execute_tool(events_query, Args).

own_component() ->
    {ok, #{<<"component">> := <<"ssh">>, <<"count">> := 20, <<"more">> := true, <<"events">> := [E | _]}} = run(#{}),
    ?assertMatch(#{<<"class_uid">> := 3002, <<"src_ip">> := _, <<"user">> := _, <<"time">> := <<_:4/binary, "-", _/binary>>}, E).

grouped() ->
    {ok, #{<<"groups">> := [G1, G2], <<"events">> := 36}} = run(#{<<"group_by">> => <<"src_ip">>}),
    ?assertMatch(#{<<"src_ip">> := <<"203.0.113.50">>, <<"count">> := 31, <<"failures">> := 30, <<"successes">> := 1}, G1),
    ?assertMatch(#{<<"src_ip">> := <<"198.51.100.7">>, <<"count">> := 5, <<"failures">> := 5, <<"successes">> := 0}, G2).

filters() ->
    {ok, #{<<"count">> := 1, <<"events">> := [#{<<"outcome">> := <<"success">>}]}} =
        run(#{<<"user">> => <<"root">>, <<"outcome">> => <<"success">>}),
    {ok, #{<<"count">> := 5}} = run(#{<<"text">> => <<"failed admin">>, <<"limit">> => 100}),
    {ok, #{<<"count">> := 0}} = run(#{<<"class">> => <<"process">>}).

other_component() ->
    {ok, #{<<"component">> := <<"accounts">>, <<"count">> := 1, <<"events">> := [#{<<"actor">> := <<"bob">>}]}} =
        run(#{<<"component">> => <<"accounts">>}).

no_store() ->
    gen_server:stop(evstore_writer),
    try
        ?assertEqual({error, <<"the event store is not running">>}, run(#{}))
    after
        {ok, W} = evstore_writer:start_link(os:getenv("ANTODON_EVENTS_DIR")), unlink(W)
    end.

%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_ioc_test.erl — indicator lists, lookups, hits on stored events,
%% and the agents' ioc_lookup tool.
-module(detect_ioc_test).
-include_lib("eunit/include/eunit.hrl").

-export([on_hit/2]).

-define(HASH, <<"9F86D081884C7D659A2FEAA0C55AD015A3BF4F1B2B0B822CD15D6C15B0F00A08">>).

on_hit(Rule, Hit) -> detect_ioc_test_sink ! {hit, Rule, Hit}, ok.

ioc_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [
        {"lists load; bad ones are refused", fun loading/0},
        {"lookups by kind", fun lookups/0},
        {"stored events that name an indicator are hits", fun hits/0},
        {"the agents' tool", fun tool/0}
    ] end}.

setup() ->
    %% Antodon's tools, approval kind and profile sections (antodon_ext, eAgent 0.6.0)
    ok = eagent_ext:register(antodon_ext),
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/ioc_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    Inds = [#{<<"type">> => <<"ip">>, <<"value">> => <<"203.0.113.50">>, <<"confidence">> => 95, <<"tags">> => [<<"ssh-bruteforce">>]},
            #{<<"type">> => <<"cidr">>, <<"value">> => <<"198.51.100.0/24">>, <<"confidence">> => 70},
            #{<<"type">> => <<"domain">>, <<"value">> => <<"Evil.Example">>, <<"confidence">> => 80},
            #{<<"type">> => <<"sha256">>, <<"value">> => ?HASH},
            #{<<"type">> => <<"url">>, <<"value">> => <<"http://203.0.113.5/x.sh">>, <<"confidence">> => 60},
            #{<<"type">> => <<"ip">>, <<"value">> => <<"192.0.2.5">>, <<"expires">> => <<"2020-01-01T00:00:00Z">>},
            #{<<"type">> => <<"ip">>, <<"value">> => <<"999.1.1.1">>},
            #{<<"type">> => <<"asn">>, <<"value">> => <<"AS64496">>}],
    ok = file:write_file(filename:join(Dir, "a.json"),
                         json:encode(#{<<"source">> => <<"test-feed">>, <<"licence">> => <<"CC0-1.0">>, <<"indicators">> => Inds})),
    ok = file:write_file(filename:join(Dir, "b.json"), json:encode(#{<<"source">> => <<"no-licence">>, <<"indicators">> => []})),
    ok = file:write_file(filename:join(Dir, "c.json"), <<"[oops">>),
    [catch gen_server:stop(N) || N <- [detect_ioc, agent_tools], whereis(N) =/= undefined],
    {ok, P} = detect_ioc:start_link(#{dirs => [Dir], on_hit => {?MODULE, on_hit}}), unlink(P),
    {ok, T} = agent_tools:start_link(#{}), unlink(T),
    Dir.

cleanup(Dir) ->
    [catch gen_server:stop(N) || N <- [detect_ioc, agent_tools]],
    catch unregister(detect_ioc_test_sink),
    file:del_dir_r(Dir).

loading() ->
    #{sources := [#{source := <<"test-feed">>, indicators := 6, malformed := 2}], indicators := 6,
      refused := Refused} = detect_ioc:status(),
    ?assertEqual([<<"a list needs source, licence and indicators">>, <<"not valid JSON">>],
                 [R || #{reason := R} <- Refused]).

lookups() ->
    Src = fun(V) -> [S || #{source := S} <- detect_ioc:lookup(V)] end,
    ?assertEqual([<<"test-feed">>], Src(<<"203.0.113.50">>)),
    ?assertEqual([<<"test-feed">>], Src(<<"::ffff:203.0.113.50">>)),
    ?assertEqual([<<"test-feed">>], Src(<<"198.51.100.200">>)),          %% the /24
    ?assertEqual([], Src(<<"198.51.101.1">>)),
    ?assertEqual([<<"test-feed">>], Src(<<"evil.example.">>)),
    ?assertEqual([], Src(<<"www.evil.example">>)),                       %% exact domains only
    ?assertEqual([<<"test-feed">>], Src(string:lowercase(?HASH))),
    ?assertEqual([<<"test-feed">>], Src(<<"http://203.0.113.5/x.sh">>)),
    ?assertEqual([], Src(<<"192.0.2.5">>)),                              %% expired
    ?assertEqual([], Src(<<"8.8.8.8">>)).

hits() ->
    {ok, Bin} = file:read_file(filename:join([code:lib_dir(collect), "test", "fixtures", "ubuntu-24.04-auth.jsonl"])),
    Events = [E || L <- binary:split(Bin, <<"\n">>, [global]), L =/= <<>>,
                   {ok, E} <- [ocsf:from_record(collect_journald:record(json:decode(L)))]],
    %% eunit runs the test in another process than setup: hits come here
    catch unregister(detect_ioc_test_sink),
    register(detect_ioc_test_sink, self()),
    ok = detect_ioc:events(Events),
    _ = sys:get_state(detect_ioc),
    Hits = receive_all([]),
    %% every event from the attacker's address, at the list's confidence (95: high)
    Attacker = [H || {#{id := <<"ioc:test-feed">>, level := <<"high">>},
                      #{kind := ioc, field := <<"src_endpoint.ip">>, indicator := #{value := <<"203.0.113.50">>}} = H} <- Hits],
    ?assert(length(Attacker) >= 7),
    %% and alice, whose address falls in the listed /24 (confidence 70: medium)
    ?assert(lists:any(fun({#{level := <<"medium">>}, #{indicator := #{type := <<"cidr">>}}}) -> true; (_) -> false end, Hits)),
    #{hits := N} = detect_ioc:status(),
    ?assertEqual(length(Hits), N).

tool() ->
    {ok, #{<<"known_bad">> := true, <<"matches">> := [#{<<"source">> := <<"test-feed">>, <<"confidence">> := 70}]}} =
        agent_tools:execute_tool(ioc_lookup, #{<<"value">> => <<"198.51.100.9">>}),
    {ok, #{<<"known_bad">> := false, <<"matches">> := []}} =
        agent_tools:execute_tool(ioc_lookup, #{<<"value">> => <<"example.org">>}),
    {error, _} = agent_tools:execute_tool(ioc_lookup, #{}).

receive_all(Acc) ->
    receive {hit, R, H} -> receive_all([{R, H} | Acc])
    after 100 -> lists:reverse(Acc)
    end.

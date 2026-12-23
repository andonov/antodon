%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_rules_test.erl — loading rule files, refusing bad ones, hits.
-module(detect_rules_test).
-include_lib("eunit/include/eunit.hrl").

-export([on_hit/2]).

on_hit(#{id := Id}, #{event := E}) -> detect_rules_test_sink ! {hit, Id, maps:get(<<"message">>, E)}, ok.

loader_test() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/rules_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    Good = #{<<"id">> => <<"antodon-ssh-failed-logon">>, <<"title">> => <<"Failed SSH logon">>, <<"level">> => <<"low">>,
             <<"tags">> => [<<"attack.t1110">>],
             <<"logsource">> => #{<<"product">> => <<"linux">>, <<"service">> => <<"sshd">>},
             <<"detection">> => #{<<"selection">> => #{<<"class_uid">> => 3002, <<"status_id">> => 2},
                                  <<"condition">> => <<"selection">>}},
    Bad = Good#{<<"id">> => <<"bad-rule">>, <<"detection">> => #{<<"s">> => #{<<"x|windash">> => 1}, <<"condition">> => <<"s">>}},
    ok = file:write_file(filename:join(Dir, "a.json"), json:encode([Good, Bad])),
    ok = file:write_file(filename:join(Dir, "b.json"), json:encode(Good#{<<"title">> => <<"again">>})),
    ok = file:write_file(filename:join(Dir, "c.json"), <<"{not json">>),
    register(detect_rules_test_sink, self()),
    case whereis(detect_rules) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, P} = detect_rules:start_link(#{dirs => [Dir], on_hit => {?MODULE, on_hit}}), unlink(P),
    try
        #{rules := 1, refused := Refused} = detect_rules:status(),
        ?assertEqual([{<<"bad-rule">>, <<"unsupported modifier in s: windash">>},
                      {<<"antodon-ssh-failed-logon">>, <<"duplicate id">>},
                      {null, <<"not valid JSON">>}],
                     [{Id, Why} || #{id := Id, reason := Why} <- Refused]),
        [#{id := <<"antodon-ssh-failed-logon">>, level := <<"low">>}] = detect_rules:rules(),
        ok = detect:events(fixture_events()),
        #{hits := #{<<"antodon-ssh-failed-logon">> := 9}} = detect_rules:status(),
        ?assertEqual(9, length(detect_rules:recent_hits(100))),
        ?assertEqual(9, length(receive_hits([]))),
        %% a new file and a reload
        ok = file:write_file(filename:join(Dir, "d.json"), json:encode(Good#{<<"id">> => <<"second">>})),
        #{rules := 2} = detect_rules:reload()
    after
        gen_server:stop(detect_rules),
        unregister(detect_rules_test_sink),
        file:del_dir_r(Dir)
    end.

receive_hits(Acc) ->
    receive {hit, _, M} -> receive_hits([M | Acc])
    after 200 -> Acc
    end.

fixture_events() ->
    {ok, Bin} = file:read_file(filename:join([code:lib_dir(collect), "test", "fixtures", "ubuntu-24.04-auth.jsonl"])),
    [E || L <- binary:split(Bin, <<"\n">>, [global]), L =/= <<>>,
          {ok, E} <- [ocsf:from_record(collect_journald:record(json:decode(L)))]].

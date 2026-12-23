%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_stage_test.erl — a rule in shadow raises no finding and asks for no
%% block, it records what it would have done; the stage survives a restart;
%% promoted, it raises findings again. "x-antodon-stage" is its default.
-module(detect_stage_test).
-include_lib("eunit/include/eunit.hrl").

-define(RULE, #{id => <<"antodon-test-new-rule">>, title => <<"A new rule">>, level => <<"high">>,
                description => <<"x">>, tags => []}).

ev(Ip) ->
    #{<<"class_uid">> => 3002, <<"activity_id">> => 1, <<"status_id">> => 2, <<"time">> => erlang:system_time(millisecond),
      <<"src_endpoint">> => #{<<"ip">> => Ip}, <<"user">> => #{<<"name">> => <<"root">>}, <<"message">> => <<"Failed">>,
      <<"metadata">> => #{<<"uid">> => <<"abc">>}, <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"ssh">>}}}.

hit(Ip) -> #{kind => correlation, group => #{<<"src_endpoint.ip">> => Ip}, count => 20, events => [ev(Ip)]}.

default_test() ->
    ?assertEqual(shadow, detect_sigma:stage(#{<<"x-antodon-stage">> => <<"shadow">>})),
    ?assertEqual(active, detect_sigma:stage(#{})),
    ?assertEqual(shadow, detect_stage:stage(maps:put(stage, shadow, ?RULE))).

stage_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Dir) -> [fun() -> shadow_then_active(Dir) end] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/stage_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    [catch gen_server:stop(N) || N <- [eagent_monitor, detect_stage], whereis(N) =/= undefined],
    os:putenv("AGENTS_STATS_DIR", filename:join(Dir, "stats")),
    {ok, M} = eagent_monitor:start_link(), unlink(M),
    start(Dir),
    Dir.

start(Dir) ->
    {ok, P} = detect_stage:start_link(#{dir => Dir, rules => fun() -> [?RULE] end,
                                        blocked => fun() -> #{<<"203.0.113.50">> => true} end}),
    unlink(P).

cleanup(Dir) ->
    [catch gen_server:stop(N) || N <- [eagent_monitor, detect_stage]],
    persistent_term:erase({detect_stage, overrides}),
    os:unsetenv("AGENTS_STATS_DIR"),
    file:del_dir_r(Dir).

shadow_then_active(Dir) ->
    {error, <<"no such rule: ", _/binary>>} = detect_stage:set(<<"nope">>, shadow, <<"Anto">>),
    {ok, #{stage := shadow, default := active, set_by_owner := true}} = detect_stage:set(<<"antodon-test-new-rule">>, shadow, <<"Anto">>),
    [ok = detect_findings:on_hit(?RULE, hit(<<"203.0.113.50">>)) || _ <- [1, 2, 3]],
    ok = detect_findings:on_hit(?RULE, hit(<<"198.51.100.9">>)),
    [#{stage := shadow, shadow := #{hits := 4, addresses := 2, blocked_by_others := 1,
                                    recent := [#{ip := <<"198.51.100.9">>, hits := 1, blocked_by_others := false},
                                               #{ip := <<"203.0.113.50">>, hits := 3, blocked_by_others := true}]}}] =
        detect_stage:status(),
    ?assertEqual([], eagent_monitor:alerts(#{instance => <<"ssh">>})),
    %% a restart: the stage and the evidence are kept
    gen_server:stop(detect_stage),
    persistent_term:erase({detect_stage, overrides}),
    start(Dir),
    [#{stage := shadow, shadow := #{hits := 4}}] = detect_stage:status(),
    %% promoted: findings again
    {ok, #{stage := active}} = detect_stage:set(<<"antodon-test-new-rule">>, active, <<"Anto">>),
    ok = detect_findings:on_hit(?RULE, hit(<<"198.51.100.9">>)),
    [#{title := <<"A new rule">>}] = eagent_monitor:alerts(#{instance => <<"ssh">>}),
    %% back to the rule's own default
    {ok, #{stage := active, set_by_owner := false}} = detect_stage:set(<<"antodon-test-new-rule">>, default, <<"Anto">>).

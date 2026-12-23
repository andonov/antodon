%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_cli_posture_test.erl — antodon posture: the drift from the
%% baseline, and accepting it, against a listener answering as the node does.
-module(antodon_cli_posture_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).

-define(L, antodon_cli_posture_test).

posture_test_() ->
    {setup, fun setup/0, fun(_) -> cowboy:stop_listener(?L) end, fun(_) -> [
        {"the drift", fun drift/0},
        {"accept", fun accept/0}
    ] end}.

setup() ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', [{"/api/[...]", ?MODULE, []}]}])}}),
    ok.

report(Drift) ->
    #{facts => #{<<"ssh:permitrootlogin">> => <<"yes">>, <<"group:sudo:mallory">> => <<"member">>},
      baseline_at => 1797800000000, drift => Drift, error => null}.

init(Req0, S) ->
    {ok, B, Req} = cowboy_req:read_body(Req0),
    {Status, Body} = case {cowboy_req:method(Req), cowboy_req:path(Req)} of
        {<<"GET">>, <<"/api/v1/posture">>} ->
            {200, report([#{key => <<"ssh:permitrootlogin">>, from => <<"prohibit-password">>, to => <<"yes">>, severity => 5},
                          #{key => <<"group:sudo:mallory">>, from => null, to => <<"member">>, severity => 4}])};
        {<<"POST">>, <<"/api/v1/posture/accept">>} ->
            #{<<"facts">> := [<<"group:sudo:mallory">>]} = json:decode(B),
            {200, (report([#{key => <<"ssh:permitrootlogin">>, from => <<"prohibit-password">>, to => <<"yes">>, severity => 5}]))
                      #{accepted => [<<"group:sudo:mallory">>]}}
    end,
    {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, json:encode(Body), Req), S}.

cli(Args) ->
    put(out, []),
    Collect = fun(L) -> put(out, [iolist_to_binary(L) | get(out)]) end,
    Code = antodon_cli:run([unicode:characters_to_binary(A) || A <- Args],
                           #{url => "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)), token => "t",
                             io => #{out => Collect, err => fun(L) -> Collect([<<"ERR ">>, L]) end}, env => fun(_) -> false end}),
    {Code, iolist_to_binary(lists:join(<<"\n">>, lists:reverse(get(out))))}.

has(Out, Text) -> ?assertNotEqual({nomatch, Text}, {binary:match(Out, Text), Text}).

drift() ->
    {0, Out} = cli(["posture"]),
    [has(Out, T) || T <- [<<"Configuration: 2 facts">>, <<"Differs from the baseline (2)">>,
                          <<"ssh:permitrootlogin  prohibit-password -> yes">>, <<"group:sudo:mallory  none -> member">>,
                          <<"posture accept <fact>">>]].

accept() ->
    {0, Out} = cli(["posture", "accept", "group:sudo:mallory"]),
    [has(Out, T) || T <- [<<"Accepted: group:sudo:mallory">>, <<"Differs from the baseline (1)">>]],
    {2, U} = cli(["posture", "accept"]),
    has(U, <<"posture accept --all">>).

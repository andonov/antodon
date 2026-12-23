%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_cli_knock_test.erl — antodon knock: the status, the key line,
%% knocking (SSH checked after), and listing a peer, against a listener
%% answering as the node's API does.
-module(antodon_cli_knock_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).

-define(L, antodon_cli_knock_test).

knock_test_() ->
    {setup, fun setup/0, fun(_) -> cowboy:stop_listener(?L) end, fun(Dir) -> [
        {"status and key", fun status/0},
        {"knock on a peer, SSH checked", fun knock/0},
        {"add a peer", fun() -> add(Dir) end}
    ] end}.

setup() ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', [{"/api/v1/[...]", ?MODULE, []}]}])}}),
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/ck" ++ integer_to_list(erlang:unique_integer([positive]))),
    _ = file:del_dir_r(Dir),       %% a run before may have left it (unique_integer starts again)
    ok = filelib:ensure_path(Dir),
    Dir.

init(Req, S) ->
    {Status, Body} = case {cowboy_req:method(Req), cowboy_req:path(Req)} of
        {<<"GET">>, <<"/api/v1/knock">>} ->
            {200, #{line => <<"lab-a AAAAkey">>, listening => true, peers_file => <<"/etc/antodon/knock-peers">>,
                    peers => [#{name => <<"lab-b">>, host => <<"127.0.0.1">>, port => 62201, from => [], ttl => 300},
                              #{name => <<"laptop">>, host => null, port => null, from => [<<"198.51.100.0/24">>], ttl => 60}],
                    peers_refused => [#{line => 7, why => <<"not a public key">>}],
                    recent => [#{at => 1797800000000, src => <<"198.51.100.20">>, result => <<"opened">>, peer => <<"laptop">>},
                               #{at => 1797800001000, src => <<"192.0.2.66">>, result => <<"refused">>, why => <<"from no known peer">>}]}};
        {<<"POST">>, <<"/api/v1/knock/lab-b">>} ->
            {200, #{peer => <<"lab-b">>, host => <<"127.0.0.1">>, address => <<"127.0.0.1">>, port => 62201, ttl_s => 120}};
        {<<"POST">>, <<"/api/v1/knock/", _/binary>>} -> {400, #{error => <<"no peer named nobody in /etc/antodon/knock-peers">>}}
    end,
    {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req), S}.

cli(Args) -> cli(Args, #{}).
cli(Args, Extra) ->
    put(out, []),
    Collect = fun(L) -> put(out, [iolist_to_binary(L) | get(out)]) end,
    Io = #{out => Collect, err => fun(L) -> Collect([<<"ERR ">>, L]) end},
    Code = antodon_cli:run([unicode:characters_to_binary(A) || A <- Args],
                           maps:merge(#{url => "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)), token => "t",
                                        io => Io, env => fun(_) -> false end}, Extra)),
    {Code, iolist_to_binary(lists:join(<<"\n">>, lists:reverse(get(out))))}.

has(Out, Text) -> ?assertNotEqual({nomatch, Text}, {binary:match(Out, Text), Text}).

status() ->
    {0, Out} = cli(["knock"]),
    [has(Out, T) || T <- [<<"  lab-a AAAAkey">>, <<"Receiving knocks: yes">>, <<"Peers (/etc/antodon/knock-peers): 2">>,
                          <<"lab-b           127.0.0.1:62201">>, <<"laptop          (knocks here only)  from 198.51.100.0/24">>,
                          <<"REFUSED line 7: not a public key">>, <<"198.51.100.20     opened  laptop">>,
                          <<"refused  - (from no known peer)">>]],
    {0, <<"lab-a AAAAkey">>} = cli(["knock", "key"]).

knock() ->
    {0, Out} = cli(["knock", "lab-b"], #{ssh_probe => fun(<<"127.0.0.1">>, 22) -> ok end}),
    has(Out, <<"Knocked on lab-b (127.0.0.1:62201/udp); SSH should be open to this host for 120 s.">>),
    has(Out, <<"SSH answers on 127.0.0.1:22.">>),
    {1, Out2} = cli(["knock", "lab-b", "--ssh-port", "2222"], #{ssh_probe => fun(_, 2222) -> {error, timeout} end}),
    has(Out2, <<"ERR SSH does not answer on 127.0.0.1:2222 (timeout)">>),
    {1, Out3} = cli(["knock", "nobody"]),
    has(Out3, <<"no peer named nobody">>),
    %% the real probe: a port nothing listens on is refused at once
    {ok, L} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]), {ok, Free} = inet:port(L), gen_tcp:close(L),
    {1, Out4} = cli(["knock", "lab-b", "--ssh-port", integer_to_list(Free)]),
    has(Out4, <<"(econnrefused)">>).

add(Dir) ->
    File = filename:join(Dir, "knock-peers"),
    Key = base64:encode(element(1, crypto:generate_key(eddsa, ed25519))),
    {0, Out} = cli(["knock", "add", "lab-b", binary_to_list(Key), "203.0.113.5:62201", "ttl=60"], #{knock_peers_file => File}),
    has(Out, <<"Listed lab-b in">>),
    {ok, B} = file:read_file(File),
    {[#{name := <<"lab-b">>, port := 62201, ttl := 60}], []} = knock_wire:parse_peers(B),
    has(B, <<"# Antodon hosts">>),
    {1, Out2} = cli(["knock", "add", "lab-b", binary_to_list(Key)], #{knock_peers_file => File}),
    has(Out2, <<"a peer named lab-b is listed already">>),
    {1, Out3} = cli(["knock", "add", "lab-c", "notakey"], #{knock_peers_file => File}),
    has(Out3, <<"not a public key">>),
    {0, _} = cli(["knock", "add", "laptop", binary_to_list(Key), "from=198.51.100.0/24"], #{knock_peers_file => File}),
    {ok, B2} = file:read_file(File),
    {[_, #{name := <<"laptop">>, host := null}], []} = knock_wire:parse_peers(B2).

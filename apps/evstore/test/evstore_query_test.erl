%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_query_test.erl — queries over sealed blocks and the open block.
-module(evstore_query_test).
-include_lib("eunit/include/eunit.hrl").

-define(T0, 1_792_900_000_000).

query_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [
        {"by ip, newest first", fun by_ip/0},
        {"blocks that cannot match are not read", fun skips_blocks/0},
        {"by user, component, class, severity", fun by_fields/0},
        {"full text, all words", fun by_text/0},
        {"exact OCSF fields", fun by_exact_fields/0},
        {"time range", fun by_time/0},
        {"paging both ways, no repeats, no gaps", fun paging/0},
        {"the open block is searched too", fun open_block/0},
        {"late events are found by their time", fun late_arrival/0},
        {"a bad cursor is refused", fun bad_cursor/0}
    ] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/evq_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    os:putenv("ANTODON_EVENTS_DIR", Dir),
    application:set_env(evstore, seal_events, 100),
    application:set_env(evstore, clock_offset_ms, ?T0 + 3_600_000 - os:system_time(millisecond)),
    ok = evstore:init_counters(),
    {ok, I} = evstore_index:start_link(Dir), unlink(I),
    {ok, W} = evstore_writer:start_link(Dir), unlink(W),
    %% 1,000 events over 1,000 s in 10 sealed blocks: one attacker in the
    %% middle block, the rest ordinary logins and sudo commands
    [{ok, _} = evstore:append([ev(N) || N <- lists:seq(B, B + 99)]) || B <- lists:seq(0, 999, 100)],
    _ = evstore:status(),
    Dir.

cleanup(Dir) ->
    [catch gen_server:stop(N) || N <- [evstore_writer, evstore_index]],
    [application:unset_env(evstore, K) || K <- [seal_events, clock_offset_ms]],
    os:unsetenv("ANTODON_EVENTS_DIR"),
    file:del_dir_r(Dir).

ev(N) when N >= 500, N < 520 ->
    auth(N, <<"203.0.113.50">>, <<"root">>, 2, <<"Failed password for root from 203.0.113.50 port 4022 ssh2">>);
ev(N) when N rem 2 =:= 0 ->
    auth(N, <<"198.51.100.", (integer_to_binary(N rem 200))/binary>>, <<"alice">>, 1,
         <<"Accepted publickey for alice">>);
ev(N) ->
    #{<<"class_uid">> => 1007, <<"severity_id">> => 1, <<"time">> => ?T0 + N * 1000,
      <<"actor">> => #{<<"user">> => #{<<"name">> => <<"bob">>}},
      <<"process">> => #{<<"cmd_line">> => <<"/usr/bin/apt update">>},
      <<"message">> => <<"bob : USER=root ; COMMAND=/usr/bin/apt update">>,
      <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"accounts">>}}}.

auth(N, Ip, User, Status, Msg) ->
    #{<<"class_uid">> => 3002, <<"severity_id">> => Status, <<"status_id">> => Status, <<"time">> => ?T0 + N * 1000,
      <<"src_endpoint">> => #{<<"ip">> => Ip}, <<"user">> => #{<<"name">> => User}, <<"message">> => Msg,
      <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"ssh">>}}}.

q(F) -> q(F, #{}).
q(F, O) ->
    {ok, R} = evstore:query(maps:merge(#{from => ?T0 - 1000, to => ?T0 + 2_000_000}, F), O),
    R.

by_ip() ->
    #{events := Es, next := null} = q(#{ip => <<"203.0.113.50">>}),
    ?assertEqual(20, length(Es)),
    ?assertEqual(lists:seq(520, 501, -1), [S || #{seq := S} <- Es]),     %% newest first
    #{event := #{<<"user">> := #{<<"name">> := <<"root">>}}} = hd(Es).

skips_blocks() ->
    #{blocks_read := Read, blocks_skipped := Skipped} = q(#{ip => <<"203.0.113.50">>}),
    ?assertEqual(1, Read),
    ?assertEqual(9, Skipped).

by_fields() ->
    #{events := Root} = q(#{user => <<"root">>, component => <<"ssh">>}),
    ?assertEqual(20, length(Root)),
    #{events := Bob} = q(#{class_uid => 1007}, #{limit => 1000}),
    ?assertEqual(490, length(Bob)),                     %% odd n, less the attacker's ten
    #{events := Sev} = q(#{severity_min => 2}),
    ?assertEqual(20, length(Sev)),
    #{events := []} = q(#{component => <<"firewall">>}).

by_text() ->
    #{events := Es} = q(#{text => <<"failed PASSWORD root">>}, #{limit => 1000}),
    ?assertEqual(20, length(Es)),
    #{events := []} = q(#{text => <<"failed alice">>}).

by_exact_fields() ->
    #{events := Es} = q(#{fields => [{[<<"status_id">>], 2}, {[<<"src_endpoint">>, <<"ip">>], <<"203.0.113.50">>}]}),
    ?assertEqual(20, length(Es)).

by_time() ->
    #{events := Es} = q(#{from => ?T0 + 100_000, to => ?T0 + 109_000}),
    ?assertEqual(lists:seq(110, 101, -1), [S || #{seq := S} <- Es]).

paging() ->
    Page = fun(Order, Cursor) -> q(#{class_uid => 3002}, #{limit => 77, order => Order, cursor => Cursor}) end,
    All = fun Loop(Order, Cursor, Acc) ->
              #{events := Es, next := Next} = Page(Order, Cursor),
              Acc1 = Acc ++ [S || #{seq := S} <- Es],
              case Next of null -> Acc1; _ -> Loop(Order, Next, Acc1) end
          end,
    Asc = All(asc, null, []),
    Desc = All(desc, null, []),
    Expected = [N + 1 || N <- lists:seq(0, 999), N rem 2 =:= 0 orelse (N >= 500 andalso N < 520)],
    ?assertEqual(Expected, Asc),
    ?assertEqual(lists:reverse(Expected), Desc).

open_block() ->
    {ok, [S]} = evstore:append([auth(1500, <<"192.0.2.99">>, <<"eve">>, 2, <<"Failed password for eve">>)]),
    #{open_block_events := 1} = evstore:status(),
    #{events := [#{seq := S, event := #{<<"user">> := #{<<"name">> := <<"eve">>}}}]} = q(#{user => <<"eve">>}).

late_arrival() ->
    %% an event from 20 hours before T0 that only arrives now
    Late = maps:put(<<"time">>, ?T0 - 72_000_000, auth(0, <<"192.0.2.200">>, <<"mallory">>, 2, <<"late">>)),
    {ok, _} = evstore:append([Late]),
    #{events := [_]} = q(#{user => <<"mallory">>, from => ?T0 - 73_000_000, to => ?T0 - 71_000_000}).

bad_cursor() ->
    ?assertEqual({error, invalid_cursor}, evstore:query(#{}, #{cursor => <<"yesterday">>})).

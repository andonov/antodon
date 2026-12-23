%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_owner_test.erl — one-time codes against the RFCs' vectors, and
%% the owner's sign-in: set up in two steps, codes good once, locked after
%% five failures, kept across restarts.
-module(antodon_owner_test).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

-define(RFC_SECRET, <<"12345678901234567890">>).

%% RFC 6238 appendix B (SHA1), the last six of its eight digits.
rfc6238_test() ->
    [?assertEqual(Want, antodon_totp:code(?RFC_SECRET, antodon_totp:step(T)))
     || {T, Want} <- [{59, <<"287082">>}, {1111111109, <<"081804">>}, {1111111111, <<"050471">>},
                      {1234567890, <<"005924">>}, {2000000000, <<"279037">>}, {20000000000, <<"353130">>}]].

%% RFC 4226 appendix D: HOTP counters 0..2.
rfc4226_test() ->
    ?assertEqual([<<"755224">>, <<"287082">>, <<"359152">>], [antodon_totp:code(?RFC_SECRET, C) || C <- [0, 1, 2]]).

check_test() ->
    T = 1_800_000_000, Code = antodon_totp:code(?RFC_SECRET, antodon_totp:step(T)),
    {ok, S} = antodon_totp:check(?RFC_SECRET, Code, T, -1),
    {ok, S} = antodon_totp:check(?RFC_SECRET, Code, T + 30, -1),          %% a step late: drift
    error = antodon_totp:check(?RFC_SECRET, Code, T + 90, -1),            %% too late
    error = antodon_totp:check(?RFC_SECRET, Code, T, S),                  %% used already
    error = antodon_totp:check(?RFC_SECRET, <<"12345">>, T, -1),
    error = antodon_totp:check(?RFC_SECRET, <<"abcdef">>, T, -1).

%% RFC 4648 section 10 (without padding), and what people type.
base32_test() ->
    [?assertEqual(B, antodon_totp:base32(P)) || {P, B} <- [{<<>>, <<>>}, {<<"f">>, <<"MY">>}, {<<"fo">>, <<"MZXQ">>},
                                                          {<<"foo">>, <<"MZXW6">>}, {<<"foob">>, <<"MZXW6YQ">>},
                                                          {<<"fooba">>, <<"MZXW6YTB">>}, {<<"foobar">>, <<"MZXW6YTBOI">>}]],
    {ok, <<"foobar">>} = antodon_totp:unbase32(<<"mzxw 6ytb-oi======">>),
    error = antodon_totp:unbase32(<<"MZ1W">>),
    S = antodon_totp:new_secret(),
    {ok, S} = antodon_totp:unbase32(antodon_totp:base32(S)),
    <<"otpauth://totp/Antodon%3Aanto%40srv1?secret=", _/binary>> = antodon_totp:uri(S, <<"anto@srv1">>, <<"Antodon">>).

%% Every possible secret reads back (text written with ~p failed for about
%% one in fifty: bytes above 127 came back as invalid UTF-8).
owner_file_round_trip_test() ->
    [begin
         O = #{name => <<"anto">>, password => antodon_owner:hash_password(<<"x">>, 1), totp => antodon_totp:new_secret(),
               last_step => 1, set_at => 2},
         ?assertEqual({ok, O}, antodon_owner:decode(antodon_owner:encode(O)))
     end || _ <- lists:seq(1, 2000)],
    %% the first format, an Erlang term as text, still reads
    {ok, #{name := <<"anto">>}} = antodon_owner:decode(<<"#{name => <<\"anto\">>, password => #{}, totp => <<1,2>>}.\n">>),
    error = antodon_owner:decode(<<"garbage">>),
    error = antodon_owner:decode(term_to_binary(#{other => map})).

password_test() ->
    H = antodon_owner:hash_password(<<"correct horse battery">>, 1000),
    ?assert(antodon_owner:password_ok(<<"correct horse battery">>, H)),
    ?assertNot(antodon_owner:password_ok(<<"correct horse batterY">>, H)),
    ?assertNotEqual(H, antodon_owner:hash_password(<<"correct horse battery">>, 1000)).   %% salted

%% -- the owner ------------------------------------------------------------------

owner_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Dir) -> [
        {"two-step setup", fun() -> two_step() end},
        {"sign in; a code is good once", fun() -> sign_in() end},
        {"five failures lock it", fun() -> lock() end},
        {"kept across a restart, file readable by the node only", fun() -> restart(Dir) end}
    ] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/owner_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    start(Dir),
    Dir.

start(Dir) ->
    case whereis(antodon_owner) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, P} = antodon_owner:start_link(#{dir => Dir, rounds => 1000, clock => fun clock/0}), unlink(P).

%% A clock the tests move: starts at a fixed time, steps 30 s at a time.
clock() -> persistent_term:get({?MODULE, clock}, 1_800_000_000_000).
wait_next_step() -> persistent_term:put({?MODULE, clock}, clock() + 30_000).

cleanup(Dir) -> gen_server:stop(antodon_owner), file:del_dir_r(Dir).

now_code(Secret32) ->
    {ok, Sec} = antodon_totp:unbase32(Secret32),
    antodon_totp:code(Sec, antodon_totp:step(clock() div 1000)).

two_step() ->
    #{configured := false} = antodon_owner:status(),
    {error, not_configured} = antodon_owner:login(<<"anto">>, <<"whatever password">>, <<"123456">>),
    {error, _} = antodon_owner:begin_setup(<<"anto">>, <<"short">>),
    {error, _} = antodon_owner:begin_setup(<<"an to">>, <<"long enough password">>),
    {error, <<"begin the setup first">>} = antodon_owner:confirm(<<"123456">>),
    {ok, #{secret := Sec, uri := <<"otpauth://totp/", _/binary>>}} = antodon_owner:begin_setup(<<"anto">>, <<"long enough password">>),
    Wrong = case now_code(Sec) of <<"000000">> -> <<"111111">>; _ -> <<"000000">> end,
    {error, <<"that code does not fit", _/binary>>} = antodon_owner:confirm(Wrong),
    #{configured := false} = antodon_owner:status(),
    ok = antodon_owner:confirm(now_code(Sec)),
    #{configured := true, name := <<"anto">>} = antodon_owner:status(),
    persistent_term:put({?MODULE, secret}, Sec).

sign_in() ->
    Sec = persistent_term:get({?MODULE, secret}),
    %% the code confirmed at setup is used: wait for the next step
    wait_next_step(),
    Code = now_code(Sec),
    {ok, <<"anto">>} = antodon_owner:login(<<"anto">>, <<"long enough password">>, Code),
    {error, bad_credentials} = antodon_owner:login(<<"anto">>, <<"long enough password">>, Code),   %% replay
    {error, bad_credentials} = antodon_owner:login(<<"ANTO">>, <<"long enough password">>, now_code(Sec)),
    {error, bad_credentials} = antodon_owner:login(<<"anto">>, <<"wrong password!!">>, now_code(Sec)).

lock() ->
    Sec = persistent_term:get({?MODULE, secret}),
    %% sign_in left 3 failures; two more lock it
    {error, bad_credentials} = antodon_owner:login(<<"anto">>, <<"wrong password!!">>, <<"000000">>),
    {error, bad_credentials} = antodon_owner:login(<<"anto">>, <<"wrong password!!">>, <<"000000">>),
    #{locked := true} = antodon_owner:status(),
    wait_next_step(),
    %% locked: even the right password and code are refused
    {error, {locked, Secs}} = antodon_owner:login(<<"anto">>, <<"long enough password">>, now_code(Sec)),
    ?assert(Secs > 800 andalso Secs =< 900),
    %% and after 15 minutes it opens again
    persistent_term:put({?MODULE, clock}, clock() + 15 * 60_000),
    {ok, <<"anto">>} = antodon_owner:login(<<"anto">>, <<"long enough password">>, now_code(Sec)).

restart(Dir) ->
    start(Dir),                                            %% a restart ends the lock (it needs root)
    #{configured := true, name := <<"anto">>, locked := false} = antodon_owner:status(),
    {ok, #file_info{mode = Mode}} = file:read_file_info(filename:join(Dir, "owner.term")),
    ?assertEqual(8#600, Mode band 8#777),
    Sec = persistent_term:get({?MODULE, secret}),
    wait_next_step(),
    {ok, <<"anto">>} = antodon_owner:login(<<"anto">>, <<"long enough password">>, now_code(Sec)),
    {ok, Bin} = file:read_file(filename:join(Dir, "owner.term")),
    ?assertEqual(nomatch, binary:match(Bin, <<"long enough password">>)).


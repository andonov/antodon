%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect_test.erl — the journal parsers against the fixture corpus, and
%% the collector end to end with a fake journalctl.
-module(collect_test).
-include_lib("eunit/include/eunit.hrl").

-define(FIXTURES, ["ubuntu-22.04-auth.jsonl", "ubuntu-24.04-auth.jsonl", "ubuntu-newer-auth.jsonl"]).

%% -- parsers ---------------------------------------------------------------------

fixtures_test_() ->
    [{F ++ ": " ++ integer_to_list(N), fun() -> check(E) end}
     || F <- ?FIXTURES, {N, E} <- lists:zip(lists:seq(1, length(entries(F))), entries(F))].

check(E) ->
    R = collect_journald:record(E),
    Expect = binary_to_atom(maps:get(<<"EXPECT">>, E)),
    ?assertEqual({Expect, maps:get(<<"MESSAGE">>, E)}, {maps:get(type, R), maps:get(message, R)}),
    Fields = maps:get(fields, R),
    [?assertEqual({K, V}, {K, maps:get(binary_to_atom(K), Fields, missing)})
     || {K, V} <- maps:to_list(maps:get(<<"EXPECT_FIELDS">>, E))],
    ?assertMatch(#{source := journald, host := <<"srv1">>, cursor := <<"s=fixture-", _/binary>>}, R),
    ?assert(is_integer(maps:get(time, R))).

outcomes_test() ->
    [?assertEqual(Outcome, element(2, collect_auth:parse(Id, M))) || {Id, M, Outcome} <- [
        {<<"sshd">>, <<"Failed password for root from 203.0.113.9 port 22 ssh2">>, failure},
        {<<"sshd">>, <<"Accepted password for root from 203.0.113.9 port 22 ssh2">>, success},
        {<<"sshd">>, <<"Disconnected from 203.0.113.9 port 22">>, null},
        {<<"cron">>, <<"anything">>, null}]].

not_utf8_test() ->
    %% journalctl gives MESSAGE as a byte list when it is not valid UTF-8
    E = #{<<"SYSLOG_IDENTIFIER">> => <<"sshd">>, <<"__REALTIME_TIMESTAMP">> => <<"1792900000000000">>,
          <<"MESSAGE">> => binary_to_list(<<"Invalid user ", 200, 201, " from 203.0.113.9 port 4000">>)},
    R = collect_journald:record(E),
    ?assertMatch(#{type := ssh_invalid_user, fields := #{src_ip := <<"203.0.113.9">>, src_port := 4000}}, R),
    ?assertEqual(1792900000000, maps:get(time, R)).

%% -- the collector, end to end ---------------------------------------------------------

collector_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun delivers_and_resumes/1,
        fun restarts_after_exit/1,
        fun reports_permission_problem/1,
        fun ingests_into_store/1,
        fun over_budget/1,
        fun catches_up_in_chunks/1
    ]}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/collect_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    Fixture = filename:join(Dir, "journal.jsonl"),
    {ok, _} = file:copy(fixture("ubuntu-24.04-auth.jsonl"), Fixture),
    Script = filename:join(Dir, "journalctl"),
    ok = file:write_file(Script, <<"#!/bin/sh\n"
        "# fake journalctl: prints FAKE_JOURNAL, after --after-cursor=C if given\n"
        "for a in \"$@\"; do echo \"$a\" >> \"$FAKE_JOURNAL.args\"; done\n"
        "if [ -n \"$FAKE_STDERR\" ]; then echo \"$FAKE_STDERR\"; exit 1; fi\n"
        "C=''\n"
        "for a in \"$@\"; do case \"$a\" in --after-cursor=*) C=\"${a#--after-cursor=}\";; esac; done\n"
        "if [ -n \"$C\" ]; then\n"
        "  N=$(grep -n -F \"\\\"$C\\\"\" \"$FAKE_JOURNAL\" | head -1 | cut -d: -f1)\n"
        "  tail -n +$((N + 1)) \"$FAKE_JOURNAL\"\n"
        "else cat \"$FAKE_JOURNAL\"; fi\n"
        "if [ -n \"$FAKE_EXIT\" ]; then exit 0; fi\n"
        "# as journalctl: without --follow it ends at the end of the journal\n"
        "case \" $* \" in *\" --follow \"*) exec cat > /dev/null;; esac\n">>),
    ok = file:change_mode(Script, 8#755),
    os:putenv("FAKE_JOURNAL", Fixture),
    {ok, Sink} = restart_sink(),
    #{dir => Dir, fixture => Fixture, script => Script, sink => Sink}.

cleanup(#{dir := Dir}) ->
    [catch gen_server:stop(N) || N <- [collect_journald, collect_sink], whereis(N) =/= undefined],
    [os:unsetenv(V) || V <- ["FAKE_JOURNAL", "FAKE_EXIT", "FAKE_STDERR"]],
    file:del_dir_r(Dir).

delivers_and_resumes(#{dir := Dir, fixture := Fix} = C) ->
    ?_test(begin
        All = length(entries_file(Fix)),
        start(C),
        wait(fun() -> maps:get(delivered, collect_journald:status()) =:= All end),
        Counts = collect_sink:counts(),
        ?assertEqual(2, maps:get({journald, ssh_auth_failure}, Counts)),
        ?assertEqual(1, maps:get({journald, unknown}, Counts)),
        #{unknown := 1, records := All, cursor := Last} = collect_journald:status(),
        ?assertEqual(Last, maps:get(<<"__CURSOR">>, lists:last(entries_file(Fix)))),
        %% asked only for what it parses, and started at the end the first time
        {ok, Args} = file:read_file(Fix ++ ".args"),
        ?assertNotEqual(nomatch, binary:match(Args, <<"--lines=0">>)),
        ?assertNotEqual(nomatch, binary:match(Args, <<"sshd-session">>)),
        gen_server:stop(collect_journald),
        ?assertEqual(Last, element(2, file:read_file(filename:join(Dir, "journald.cursor")))),
        %% a restart resumes after the saved cursor: nothing again...
        {ok, _} = restart_sink(),
        start(C),
        timer:sleep(500),
        #{delivered := 0} = collect_journald:status(),
        %% ...and new entries arrive
        gen_server:stop(collect_journald),
        [E1, E2 | _] = entries(fixture("ubuntu-newer-auth.jsonl")),
        ok = file:write_file(Fix, [json:encode(E) || E <- [renumber(E1, 100), renumber(E2, 101)]] , [append]),
        ok = file:write_file(Fix, <<>>, [append]),
        add_newlines(Fix),
        start(C),
        wait(fun() -> maps:get(delivered, collect_journald:status()) =:= 2 end),
        ?assertEqual([<<"sshd">>, <<"sshd-session">>], [maps:get(ident, R) || R <- collect_sink:recent(2)])
    end).

restarts_after_exit(#{fixture := Fix} = C) ->
    {timeout, 30, ?_test(begin
        os:putenv("FAKE_EXIT", "1"),
        All = length(entries_file(Fix)),
        start(C),
        wait(fun() -> maps:get(restarts, collect_journald:status()) >= 1 end),
        %% restarted from the cursor: nothing twice
        wait(fun() -> maps:get(restarts, collect_journald:status()) >= 2 end),
        #{delivered := All} = collect_journald:status(),
        ?assertEqual(All, lists:sum(maps:values(collect_sink:counts())))
    end)}.

reports_permission_problem(C) ->
    ?_test(begin
        os:putenv("FAKE_STDERR", "No journal files were opened due to insufficient permissions."),
        start(C),
        wait(fun() -> maps:get(error, collect_journald:status()) =/= null end),
        #{error := Err} = collect_journald:status(),
        ?assertNotEqual(nomatch, binary:match(Err, <<"insufficient permissions">>)),
        %% a source that cannot be read is down (FR-TC-07)
        application:set_env(collect, sources, [journald]),
        #{journald := #{state := down, reason := Err}} = collect:health(),
        application:unset_env(collect, sources)
    end).

%% Past the rate budget lines are dropped, counted, and the source is degraded.
over_budget(#{dir := Dir, script := Script, fixture := Fix}) ->
    ?_test(begin
        All = length(entries_file(Fix)),
        {ok, P} = collect_journald:start_link(#{journalctl => Script, state_dir => Dir, batch_ms => 20,
                                                sink => {collect_sink, deliver}, max_rate => 1, burst => 10}),
        unlink(P),
        wait(fun() -> maps:get(lines, collect_journald:status()) =:= All end),
        #{over_budget := Over} = collect_journald:status(),
        wait(fun() -> maps:get(delivered, collect_journald:status()) =:= All - Over end),
        ?assert(Over >= All - 12),                     %% 10 of the burst, a token or two refilled
        application:set_env(collect, sources, [journald]),
        #{journald := #{state := degraded}} = collect:health(),
        application:unset_env(collect, sources)
    end).

%% A backlog (a saved cursor, or a backfill) is read in chunks, each stored
%% before the next: all of it, whatever the live rate budget, and then it
%% follows. The collector never holds more than a chunk (seen on a production server, 2026-12).
catches_up_in_chunks(#{dir := Dir, script := Script, fixture := Fix}) ->
    {timeout, 60, ?_test(begin
        Lines = [json:encode(#{<<"__CURSOR">> => <<"c-", (integer_to_binary(I))/binary>>,
                               <<"__REALTIME_TIMESTAMP">> => integer_to_binary(1797000000000000 + I),
                               <<"SYSLOG_IDENTIFIER">> => <<"sshd">>, <<"_HOSTNAME">> => <<"h">>,
                               <<"MESSAGE">> => <<"Failed password for root from 198.18.0.1 port 22 ssh2">>})
                 || I <- lists:seq(1, 2500)],
        ok = file:write_file(Fix, [[L, "\n"] || L <- Lines]),
        {ok, P} = collect_journald:start_link(#{journalctl => Script, state_dir => Dir, batch_ms => 20,
                                                sink => {collect_sink, deliver}, backfill => "-1d",
                                                catchup_lines => 100, max_rate => 1, burst => 10}),
        unlink(P),
        #{mode := catchup} = collect_journald:status(),
        wait(fun() -> maps:get(mode, collect_journald:status()) =:= follow end),
        #{delivered := 2500, over_budget := 0, dropped := 0, chunks := Chunks, cursor := <<"c-2500">>} =
            collect_journald:status(),
        ?assert(Chunks >= 25),
        %% each chunk after the first began after the cursor saved before it
        {ok, Args} = file:read_file(Fix ++ ".args"),
        ?assertNotEqual(nomatch, binary:match(Args, <<"--after-cursor=c-100\n">>)),
        %% and then it follows (the fake writes its arguments as it starts)
        wait(fun() -> {ok, A2} = file:read_file(Fix ++ ".args"), binary:match(A2, <<"--follow">>) =/= nomatch end)
    end)}.

%% The default sink: journal → OCSF → event store, all of it valid OCSF.
ingests_into_store(#{dir := Dir, script := Script, fixture := Fix}) ->
    ?_test(begin
        Events = filename:join(Dir, "events"),
        os:putenv("ANTODON_EVENTS_DIR", Events),
        ok = evstore:init_counters(),
        {ok, I} = evstore_index:start_link(Events), unlink(I),
        {ok, W} = evstore_writer:start_link(Events), unlink(W),
        try
            All = length(entries_file(Fix)),
            {ok, P} = collect_journald:start_link(#{journalctl => Script, state_dir => Dir, batch_ms => 20}),
            unlink(P),
            wait(fun() -> maps:get(delivered, collect_journald:status()) =:= All end),
            ok = evstore:seal(),
            Day = evstore_writer:today(),
            Stored = lists:append([element(2, evstore:read_block(E)) || E <- evstore_index:entries(Day)]),
            ?assertEqual(All, length(Stored)),
            [?assertEqual(ok, ocsf_validate:validate(E)) || {_, _, E} <- Stored],
            Classes = lists:usort([maps:get(<<"class_uid">>, E) || {_, _, E} <- Stored]),
            ?assertEqual([0, 1007, 3001, 3002, 3006, 4001, 6002], Classes),
            %% the block index knows the attacker's address and the components
            [Entry | _] = evstore_index:entries(Day),
            ?assert(evstore_bloom:member({ip, <<"203.0.113.50">>}, maps:get(bloom, Entry))),
            ?assertEqual([<<"accounts">>, <<"ssh">>], maps:get(components, Entry)),
            %% and the sink still counts what came through
            ?assertEqual(2, maps:get({journald, ssh_auth_failure}, collect_sink:counts()))
        after
            catch gen_server:stop(collect_journald),
            gen_server:stop(W), gen_server:stop(I),
            os:unsetenv("ANTODON_EVENTS_DIR")
        end
    end).

%% -- helpers -------------------------------------------------------------------

start(#{dir := Dir, script := Script}) ->
    {ok, P} = collect_journald:start_link(#{journalctl => Script, state_dir => Dir, batch_ms => 20,
                                            sink => {collect_sink, deliver}}),
    unlink(P),
    ok.

restart_sink() ->
    case whereis(collect_sink) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, P} = collect_sink:start_link(),
    unlink(P),
    {ok, P}.

fixture(Name) ->
    filename:join([code:lib_dir(collect), "test", "fixtures", Name]).

entries(Name) -> entries_file(fixture(Name)).

entries_file(Path) ->
    {ok, Bin} = file:read_file(Path),
    [json:decode(L) || L <- binary:split(Bin, <<"\n">>, [global]), L =/= <<>>].

renumber(E, N) ->
    E#{<<"__CURSOR">> => <<"s=fixture-new;i=", (integer_to_binary(N))/binary>>}.

%% json:encode/1 gives no line breaks: put one after each object
add_newlines(Path) ->
    {ok, Bin} = file:read_file(Path),
    ok = file:write_file(Path, binary:replace(Bin, <<"}{">>, <<"}\n{">>, [global])),
    {ok, B2} = file:read_file(Path),
    case binary:last(B2) of $\n -> ok; _ -> ok = file:write_file(Path, <<"\n">>, [append]) end.

wait(F) -> wait(F, 100).
wait(F, 0) -> ?assert(F());
wait(F, N) ->
    case catch F() of
        true -> ok;
        _ -> timer:sleep(50), wait(F, N - 1)
    end.

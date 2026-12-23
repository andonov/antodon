%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_cli_test.erl — the antodon command against a real listener and
%% the parts behind it: setup's questions answered as a person would
%% (reading the key it prints), then the everyday commands.
-module(antodon_cli_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, antodon_cli_test).
-define(TOKEN, "cli-test-token-0123456789abcdefgh").
-define(PW, <<"a long enough password">>).

cli_test_() ->
    case respond_helper_test:start_helper_available() of
        false -> {"antodon-helper not built (make helper): skipped", []};
        true -> {setup, fun setup/0, fun cleanup/1, fun(_) -> [
                    {"no token, no node: clear errors", fun errors/0},
                    {"setup: owner, SSH blocking, never-block list", fun setup_run/0},
                    {"setup again: keeps what is set", fun setup_again/0},
                    {"status, block, unblock, kill switch", fun everyday/0},
                    {"findings, approvals, audit", fun findings_and_audit/0},
                    {"usage", fun usage/0}
                ] end}
    end.

setup() ->
    %% Antodon's tools, approval kind and profile sections (antodon_ext, eAgent 0.6.0)
    ok = eagent_ext:register(antodon_ext),
    Ctx = respond_helper_test:start_helper("cl"),
    Dir = maps:get(dir, Ctx),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"}, {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"}, {"AGENTS_METRICS_DIR", "metrics"},
                                                          {"ANTODON_EVENTS_DIR", "events"}]],
    os:putenv("AGENTS_API_TOKEN", ?TOKEN),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    ok = evstore:init_counters(),
    Start = fun(M, F) ->
                case whereis(M) of undefined -> ok; Old -> catch gen_server:stop(Old) end,
                {ok, P} = F(), unlink(P), P
            end,
    Pids = [Start(audit_log, fun() -> audit_log:start_link(#{dir => filename:join(Dir, "audit")}) end),
            Start(eagent_sessions, fun eagent_sessions:start_link/0),
            Start(agent_tools, fun() -> agent_tools:start_link(#{}) end),
            Start(procedure_store, fun procedure_store:start_link/0),
            Start(device_metrics, fun device_metrics:start_link/0),
            Start(device_profiles, fun device_profiles:start_link/0),
            Start(eagent_stats, fun eagent_stats:start_link/0),
            Start(eagent_approvals, fun eagent_approvals:start_link/0),
            Start(eagent_monitor, fun eagent_monitor:start_link/0),
            Start(evstore_index, fun() -> evstore_index:start_link(filename:join(Dir, "events")) end),
            Start(evstore_writer, fun() -> evstore_writer:start_link(filename:join(Dir, "events")) end),
            Start(respond_guard, fun() -> respond_guard:start_link(#{dir => Dir}) end),
            Start(respond_verify, fun() -> respond_verify:start_link(#{verify_after_ms => 3_600_000}) end),
            Start(antodon_owner, fun() -> antodon_owner:start_link(#{dir => Dir, rounds => 1000}) end)],
    {ok, #{created := _}} = antodon_setup:run(),
    ok = nova_auth:init_token(),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile(eagent_router:dispatch())},
                                   middlewares => [eagent_api_v1, nova_auth, cowboy_router, cowboy_handler]}),
    persistent_term:put({?MODULE, ctx}, #{port => ranch:get_port(?L), dir => Dir}),
    Ctx#{pids => Pids}.

cleanup(#{pids := Pids} = Ctx) ->
    cowboy:stop_listener(?L),
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR", "AGENTS_METRICS_DIR",
                             "ANTODON_EVENTS_DIR", "AGENTS_API_TOKEN"]],
    respond_helper_test:stop_helper(Ctx).

%% Run the CLI: Answers is a list of answers, or funs of the output so far.
cli(Args) -> cli(Args, []).
cli(Args, Answers) -> cli(Args, Answers, #{}).
cli(Args, Answers, Extra) ->
    #{port := Port, dir := Dir} = persistent_term:get({?MODULE, ctx}),
    put(out, []), put(answers, Answers), put(restarts, 0),
    %% a prompt is part of what the person sees
    Take = fun(P) ->
               put(out, [iolist_to_binary(P) | get(out)]),
               case get(answers) of
                   [] -> error({no_answer_for, P});
                   [A | Rest] -> put(answers, Rest), case A of F when is_function(F) -> F(output()); _ -> A end
               end
           end,
    Collect = fun(L) -> put(out, [iolist_to_binary(L) | get(out)]) end,
    Io = #{out => Collect, err => fun(L) -> Collect([<<"ERR ">>, L]) end, line => Take, secret => Take},
    Opts = maps:merge(#{url => "http://127.0.0.1:" ++ integer_to_list(Port), token => ?TOKEN, io => Io,
                        never_block_file => filename:join(Dir, "never-block.list"),
                        restart_helper => fun() -> put(restarts, get(restarts) + 1) end,
                        env => fun("SUDO_USER") -> "anto"; ("SSH_CONNECTION") -> "198.51.100.44 50122 10.0.0.5 22"; (_) -> false end},
                      Extra),
    Code = antodon_cli:run([unicode:characters_to_binary(A) || A <- Args], Opts),
    {Code, output()}.

output() -> iolist_to_binary(lists:join(<<"\n">>, lists:reverse(get(out)))).

has(Out, Text) -> ?assertNotEqual({nomatch, Text}, {binary:match(Out, Text), Text}).

%% The code for the key setup printed.
code_from(Out) ->
    {match, [Key]} = re:run(Out, <<"key:  ([A-Z2-7 ]+)">>, [{capture, all_but_first, binary}]),
    {ok, Sec} = antodon_totp:unbase32(Key),
    antodon_totp:code(Sec, antodon_totp:step(erlang:system_time(second))).

%% -- tests ------------------------------------------------------------------------

errors() ->
    {1, Out} = cli(["status"], [], #{token => "wrong-token-wrong-token-wrong"}),
    has(Out, <<"the node refused the token">>),
    {1, Out2} = cli(["status"], [], #{url => "http://127.0.0.1:1"}),
    has(Out2, <<"cannot reach the node">>).

setup_run() ->
    {0, Out} = cli(["setup"], [
        <<>>,                                   %% name: the sudo user, anto
        <<"short">>, <<"short">>,               %% too short: asked again
        ?PW, ?PW,
        fun code_from/1,
        <<"y">>,                                %% block SSH attackers automatically
        <<"198.51.100.44, 203.0.113.0/24">>]),
    has(Out, <<"Owner's name [anto]">>),
    has(Out, <<"Too short.">>),
    has(Out, <<"Sign-in set up.">>),
    has(Out, <<"You are connected from 198.51.100.44.">>),
    has(Out, <<"SSH attackers are blocked automatically.">>),
    #{configured := true, name := <<"anto">>} = antodon_owner:status(),
    {ok, #{<<"response_policy">> := #{<<"automatic">> := [<<"block_ip">>]}}} = device_profiles:get_profile(<<"ssh">>),
    #{dir := Dir} = persistent_term:get({?MODULE, ctx}),
    {ok, List} = file:read_file(filename:join(Dir, "never-block.list")),
    has(List, <<"198.51.100.44\n203.0.113.0/24\n">>),
    1 = get(restarts).

setup_again() ->
    %% keep the sign-in; keep automatic blocking (the default is what is set); keep the list
    {0, Out} = cli(["setup"], [<<"n">>, <<>>, <<>>]),
    has(Out, <<"An owner is set up (anto). Replace the sign-in? [y/N]">>),
    has(Out, <<"[Y/n]">>),
    0 = get(restarts),
    {ok, #{<<"response_policy">> := #{<<"automatic">> := [<<"block_ip">>]}}} = device_profiles:get_profile(<<"ssh">>),
    %% a typo in the list is refused, nothing written
    {1, Bad} = cli(["setup"], [<<"n">>, <<>>, <<"198.51.100.300">>]),
    has(Bad, <<"not an address or range: 198.51.100.300">>).

everyday() ->
    {0, S} = cli(["status"]),
    has(S, <<"open findings     0">>),
    has(S, <<"blocked addresses 0">>),
    has(S, <<"model             none (prepared explanations)">>),
    {0, B} = cli(["block", "203.0.113.66", "--hours", "2", "--reason", "seen in our logs"]),
    has(B, <<"blocked 203.0.113.66 until ">>),
    {0, S2} = cli(["status"]),
    has(S2, <<"blocked addresses 1">>),
    {1, L} = cli(["block", "127.0.0.1"]),
    has(L, <<"lockout">>),
    {0, U} = cli(["unblock", "203.0.113.66"]),
    has(U, <<"unblocked 203.0.113.66">>),
    {0, K} = cli(["kill-switch", "on"]),
    has(K, <<"Kill switch on">>),
    {0, S3} = cli(["status"]),
    has(S3, <<"KILL SWITCH ON">>),
    {0, _} = cli(["kill-switch", "off"]),
    {0, R} = cli(["resume"]),
    has(R, <<"Automation resumed.">>).

findings_and_audit() ->
    {0, None} = cli(["findings"]),
    has(None, <<"No findings.">>),
    Ev = #{<<"class_uid">> => 3002, <<"status_id">> => 2, <<"time">> => erlang:system_time(millisecond),
           <<"message">> => <<"Failed password for root from 203.0.113.50">>, <<"src_endpoint">> => #{<<"ip">> => <<"203.0.113.50">>},
           <<"unmapped">> => #{<<"antodon">> => #{<<"component">> => <<"ssh">>}}},
    ok = detect_findings:on_hit(#{id => <<"antodon-r0-ssh-brute-force">>, title => <<"SSH brute force">>, level => <<"high">>},
                                #{kind => correlation, group => #{<<"src_endpoint.ip">> => <<"203.0.113.50">>}, count => 20, events => [Ev]}),
    {0, Fs} = cli(["findings"]),
    has(Fs, <<"CRITICAL">>),                    %% high, +1: ssh is exposed to the internet
    has(Fs, <<"SSH brute force  [src_endpoint.ip=203.0.113.50]">>),
    {match, [Id]} = re:run(Fs, <<"(alert_[0-9a-f]+)">>, [{capture, all_but_first, binary}]),
    {0, F} = cli(["finding", binary_to_list(Id)]),
    has(F, <<"Failed password for root from 203.0.113.50">>),
    %% an agent's request waits; approve it from the command line
    {ok, #{approval := A}} = respond:request(#{instance => <<"accounts">>, action => <<"block_ip">>, origin => agent,
                                               params => #{<<"ip">> => <<"203.0.113.51">>}, reason => <<"spray">>}),
    {0, St} = cli(["status"]),
    has(St, <<"approvals waiting 1">>),
    has(St, A),
    {0, Ap} = cli(["approve", binary_to_list(A)]),
    has(Ap, <<A/binary, ": executed">>),
    {1, Again} = cli(["approve", binary_to_list(A)]),
    has(Again, <<"already decided">>),
    {0, V} = cli(["verify-audit"]),
    has(V, <<"Audit log intact: ">>).

usage() ->
    {2, U} = cli([]),
    has(U, <<"usage: antodon status">>),
    {2, _} = cli(["block", "1.2.3.4", "--hours"]),
    {2, _} = cli(["frobnicate"]).

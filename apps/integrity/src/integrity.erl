%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% integrity.erl — periodic checks of the files an attacker changes to stay
%% (accounts, sudo, SSH keys and settings, cron, systemd, the loader, PAM,
%% shell profiles, the firewall's saved rules, Antodon's own settings) and
%% of system binaries against their packages.
%%
%%   run/0    check now: {ok, Report} | {error, Why}
%%   last/0   the last report, or none
%%
%% Every every_minutes (integrity app env, 15; 0: only when asked) the helper
%% reads the watched files (file_states: hashes, metadata, the content of
%% files without secrets). The first run records them (the baseline); each
%% later one compares (integrity_diff) and raises a finding per change on
%% its component, then the baseline moves on: each change is reported once,
%% and stays open as a finding until the owner deals with it. A change while
%% dpkg was installing or upgrading packages (its log, since the last run) is
%% informational, except where no package writes.
%%
%% Once every binaries_every_hours (24) the programs an attacker replaces
%% (sshd, sudo, su, login, passwd, ps, ss, ls, ...) and the PAM modules are
%% hashed and compared with the MD5 sums their packages installed
%% (/var/lib/dpkg/info/*.md5sums): a difference is critical.
%%
%% The baseline is kept in ANTODON_DATA_DIR/integrity/baseline.term.
-module(integrity).
-behaviour(gen_server).

-export([start_link/0, run/0, last/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-export([binaries/2, package_activity/3]).     %% for tests

-define(TAB, integrity_last).
-define(FIRST_RUN_MS, 120_000).
-define(TIMEOUT_MS, 60_000).

-define(BINARIES, ["/usr/sbin/sshd", "/usr/bin/sudo", "/usr/bin/su", "/usr/bin/login", "/usr/bin/passwd",
                   "/usr/bin/chsh", "/usr/bin/newgrp", "/usr/sbin/useradd", "/usr/sbin/usermod", "/usr/bin/bash",
                   "/usr/bin/dash", "/usr/bin/ls", "/usr/bin/ps", "/usr/bin/ss", "/usr/bin/top", "/usr/bin/w",
                   "/usr/bin/who", "/usr/bin/find", "/usr/bin/netstat", "/usr/bin/lsof", "/usr/bin/crontab",
                   "/usr/sbin/cron", "/usr/bin/systemctl", "/usr/bin/ssh", "/usr/bin/scp", "/usr/bin/curl",
                   "/usr/bin/wget", "/usr/sbin/iptables-nft", "/usr/sbin/xtables-nft-multi", "/usr/sbin/nft",
                   "/usr/lib/openssh/sftp-server", "/usr/bin/kill", "/usr/bin/pgrep", "/usr/bin/grep"]).
-define(PAM_DIRS, ["/usr/lib/x86_64-linux-gnu/security", "/usr/lib/aarch64-linux-gnu/security"]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec run() -> {ok, map()} | {error, term()}.
run() -> gen_server:call(?MODULE, run, 3 * ?TIMEOUT_MS).

-spec last() -> {ok, map()} | none.
last() ->
    case ets:whereis(?TAB) =/= undefined andalso ets:lookup(?TAB, last) of
        [{last, R}] -> {ok, R};
        _ -> none
    end.

%% -- gen_server -------------------------------------------------------------------

init([]) ->
    _ = ets:new(?TAB, [named_table, protected, {read_concurrency, true}]),
    _ = every() > 0 andalso erlang:send_after(?FIRST_RUN_MS, self(), tick),
    {ok, #{binaries_at => 0}}.

handle_call(run, _From, S) ->
    {Reply, S1} = safe_check(S, true),
    {reply, Reply, S1}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(tick, S) ->
    {_, S1} = safe_check(S, false),
    _ = every() > 0 andalso erlang:send_after(every() * 60_000, self(), tick),
    {noreply, S1};
handle_info(_Msg, S) -> {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

every() -> application:get_env(integrity, every_minutes, 15).

%% A check never crashes the process (a crash loop would take the node down).
safe_check(S, Asked) ->
    try check(S, Asked)
    catch C:E:St ->
        logger:error("[integrity] the check failed: ~0p:~0p ~0p", [C, E, St]),
        {{error, iolist_to_binary(io_lib:format("the check failed: ~0p", [E]))}, S}
    end.

%% -- a check ----------------------------------------------------------------------

check(#{binaries_at := BinAt} = S, Asked) ->
    Now = erlang:system_time(millisecond),
    case files() of
        {error, Why} ->
            logger:warning("[integrity] the files could not be read: ~0p", [Why]),
            R = #{at => Now, error => reason(Why)},
            ets:insert(?TAB, {last, R}),
            {{error, Why}, S};
        {ok, Files} ->
            {Base, Prev} = load_baseline(),
            Pkg = package_activity(dpkg_log(), Prev, Now),
            Changes = case Base of
                none -> [];
                _ -> integrity_diff:changes(Base, Files, Pkg =/= [])
            end,
            %% binaries: once a day, or when asked
            DoBins = Asked orelse Now - BinAt >= application:get_env(integrity, binaries_every_hours, 24) * 3_600_000,
            Bins = case DoBins of true -> binaries(?BINARIES ++ pam_modules(), "/var/lib/dpkg/info"); false -> undefined end,
            BinFindings = case Bins of undefined -> []; #{mismatched := M} -> [binary_finding(B) || B <- M] end,
            [raise(C) || C <- Changes ++ BinFindings],
            save_baseline(Files, Now),
            R = #{at => Now, files => map_size(Files), baseline_made => Base =:= none,
                  changes => [maps:with([path, kind, change, component, severity, title, during_package], C) || C <- Changes],
                  package_activity => Pkg,
                  binaries => case Bins of undefined -> previous_bins(); _ -> maps:without([mismatched_paths], Bins) end},
            ets:insert(?TAB, {last, R}),
            logger:info("[integrity] ~b files, ~b changes~s", [map_size(Files), length(Changes),
                                                                case Base of none -> " (the baseline made)"; _ -> "" end]),
            {{ok, R}, S#{binaries_at := case DoBins of true -> Now; false -> BinAt end}}
    end.

previous_bins() ->
    case last() of {ok, #{binaries := B}} -> B; _ -> null end.

files() ->
    case respond_helper:call_once(<<"file_states">>, #{}, ?TIMEOUT_MS) of
        {ok, #{<<"files">> := F}} when is_map(F) -> {ok, F};
        {error, {<<"unknown_action">>, _}} -> {error, <<"this helper does not read files: update antodon-helper">>};
        {ok, Other} -> {error, {unexpected, Other}};
        {error, _} = E -> E
    end.

reason(B) when is_binary(B) -> B;
reason({C, M}) when is_binary(C), is_binary(M) -> <<C/binary, ": ", M/binary>>;
reason(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

%% -- findings -----------------------------------------------------------------------

raise(#{component := Inst, path := P, title := T, detail := D, severity := Sev} = C) ->
    Key = <<"integrity:", P/binary>>,
    Fields = #{kind => finding, title => T, description => D, severity_id => Sev, confidence => 95,
               evidence => [],
               data => #{detection => #{id => <<"integrity">>, kind => integrity}, entity => P,
                         change => maps:get(change, C), during_package => maps:get(during_package, C, false)}},
    case whereis(eagent_monitor) =/= undefined andalso eagent_monitor:raise(Inst, Key, Fields) of
        {ok, _} -> ok;
        false -> logger:warning("[integrity] no monitor: ~s not kept", [T]);
        {error, Why} -> logger:warning("[integrity] cannot raise ~s: ~0p", [Key, Why])
    end.

binary_finding(#{path := P, package := Pkg, expected := E, actual := A}) ->
    #{path => P, kind => <<"binary">>, change => modified, component => <<"os-linux">>, severity => 5,
      during_package => false,
      title => <<"System binary differs from its package: ", P/binary>>,
      detail => iolist_to_binary([P, <<" is not the file package ">>, Pkg, <<" installed (MD5 ">>, A, <<", the package's ">>, E,
                                  <<"). A replaced system program is a classic way to hide an intruder. Check with: "
                                    "sudo dpkg --verify ">>, Pkg, <<"; reinstall with: sudo apt install --reinstall ">>, Pkg,
                                  <<" (after finding out how it changed).">>])}.

%% -- dpkg's activity ------------------------------------------------------------------

%% Packages dpkg installed, upgraded or removed between From and To (ms), from
%% its log text: [#{at, action, package}]. From undefined: none (no window).
-spec package_activity(binary(), integer() | undefined, integer()) -> [map()].
package_activity(_Log, undefined, _To) -> [];
package_activity(Log, From, To) ->
    [#{at => At, action => A, package => P}
     || L <- binary:split(Log, <<"\n">>, [global]),
        {match, [Ts, A, P]} <- [re:run(L, "^(\\d{4}-\\d\\d-\\d\\d \\d\\d:\\d\\d:\\d\\d) (install|upgrade|remove|purge) (\\S+)",
                                       [{capture, all_but_first, binary}])],
        At <- [ts(Ts)], At >= From - 60_000, At =< To].

ts(<<Y:4/binary, "-", Mo:2/binary, "-", D:2/binary, " ", H:2/binary, ":", Mi:2/binary, ":", S:2/binary>>) ->
    I = fun binary_to_integer/1,
    %% dpkg writes local time: compared with the node's clock in local time
    Local = {{I(Y), I(Mo), I(D)}, {I(H), I(Mi), I(S)}},
    case calendar:local_time_to_universal_time_dst(Local) of
        [U | _] -> (calendar:datetime_to_gregorian_seconds(U) - 62167219200) * 1000;
        [] -> 0
    end.

dpkg_log() ->
    case file:read_file("/var/log/dpkg.log") of
        {ok, B} when byte_size(B) > 2_000_000 -> binary:part(B, byte_size(B) - 2_000_000, 2_000_000);
        {ok, B} -> B;
        _ -> <<>>
    end.

%% -- binaries against their packages --------------------------------------------------------

pam_modules() ->
    lists:append([filelib:wildcard(filename:join(D, "pam_*.so")) || D <- ?PAM_DIRS]).

%% Each existing path (symlinks followed) hashed and compared with the MD5 sums
%% in InfoDir's *.md5sums. #{checked, mismatched => [#{path, package, expected,
%% actual}], unknown (no package lists it)}.
-spec binaries([file:filename()], file:filename()) -> map().
binaries(Paths, InfoDir) ->
    Real = lists:usort([R || P <- Paths, {ok, R} <- [real(P)]]),
    Wanted = maps:from_list(lists:append([[{rel(R), R}, {rel(alt(R)), R}] || R <- Real])),
    Sums = lists:foldl(fun(F, Acc) -> sums(F, Wanted, Acc) end, #{}, filelib:wildcard(filename:join(InfoDir, "*.md5sums"))),
    Results = [{R, maps:get(R, Sums, undefined)} || R <- Real],
    Mismatched = [#{path => list_to_binary(R), package => Pkg, expected => Exp, actual => Act}
                  || {R, {Pkg, Exp}} <- Results, {ok, Data} <- [file:read_file(R)],
                     Act <- [binary:encode_hex(crypto:hash(md5, Data), lowercase)], Act =/= Exp],
    #{checked => length([x || {_, {_, _}} <- Results]), unknown => length([x || {_, undefined} <- Results]),
      mismatched => Mismatched, at => erlang:system_time(millisecond)}.

real(P) ->
    case filelib:is_regular(P) of
        true ->
            case file:read_link_all(P) of
                {ok, T} -> {ok, filename:absname(T, filename:dirname(P))} ;
                _ -> {ok, P}
            end;
        false -> error
    end.

%% "/usr/bin/bash" in md5sums is "usr/bin/bash", or "bin/bash" in packages from
%% before the /usr merge
rel("/" ++ R) -> list_to_binary(R).
alt("/usr/" ++ R) -> "/" ++ R;
alt(P) -> P.

sums(File, Wanted, Acc) ->
    Pkg = list_to_binary(hd(string:split(filename:basename(File, ".md5sums"), ":"))),
    case file:read_file(File) of
        {ok, B} ->
            lists:foldl(fun(L, A) ->
                            case binary:split(L, <<"  ">>) of
                                [Md5, Path] when is_map_key(Path, Wanted) -> A#{maps:get(Path, Wanted) => {Pkg, Md5}};
                                _ -> A
                            end
                        end, Acc, binary:split(B, <<"\n">>, [global]));
        _ -> Acc
    end.

%% -- the baseline ------------------------------------------------------------------------

baseline_file() ->
    Dir = case os:getenv("ANTODON_DATA_DIR") of D when is_list(D), D =/= "" -> D; _ -> "/var/lib/antodon" end,
    application:get_env(integrity, baseline_file, filename:join([Dir, "integrity", "baseline.term"])).

load_baseline() ->
    case file:read_file(baseline_file()) of
        {ok, B} ->
            try binary_to_term(B, [safe]) of
                #{files := F, at := At} -> {F, At};
                _ -> {none, undefined}
            catch _:_ -> {none, undefined}
            end;
        _ -> {none, undefined}
    end.

save_baseline(Files, At) ->
    F = baseline_file(),
    ok = filelib:ensure_dir(F),
    Tmp = F ++ ".tmp",
    ok = file:write_file(Tmp, term_to_binary(#{files => Files, at => At})),
    ok = file:rename(Tmp, F).

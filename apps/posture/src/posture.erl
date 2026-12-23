%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% posture.erl — the host's configuration against its accepted baseline
%% (docs/design/ese-system-protection.md, step 4: posture baselines;
%% docs/posture.md).
%%
%%   run/0             compare now: {ok, Report}
%%   status/0          the facts, the baseline's age, the drift
%%   accept/2          the baseline takes the current value of these facts
%%                     (all: every one); By is audited (posture.accept)
%%   facts/0           the current facts (the fleet compares hosts with them)
%%
%% Every every_minutes (posture app env, 15; 0: only when asked) it reads the
%% sources: netaudit's last report (ports and what the firewall makes of
%% them, containers, kernel network settings), the files the helper reads
%% for the integrity checks (sshd's settings, accounts, groups) and APT's
%% periodic settings; posture_facts turns them into facts. The first run
%% makes the baseline. Each later one raises a finding per fact that
%% differs (posture:<fact>, on its component, its severity by how much it
%% weakens the host), and clears those that no longer differ. The baseline
%% moves only when the owner accepts: a drift stays open until then.
%%
%% Permissions (posture_perms): the files, directories and sockets an
%% attacker uses against a policy, whatever they were before: each
%% violation is a finding permissions:<path> until it is fixed. Every
%% scan_hours (6) a scan of /usr, /etc, /opt and /boot, in the background,
%% finds the setuid and setgid programs (facts suid:<path>: a new one is
%% drift) and the world-writable files (violations).
%%
%% A kind of fact the baseline has never had (a new Antodon's, or the first
%% scan's setuid programs) joins it as it is: only what changes after is
%% drift.
%%
%% The baseline is kept in ANTODON_DATA_DIR/posture/baseline.term.
-module(posture).
-behaviour(gen_server).

-export([start_link/0, start_link/1, run/0, status/0, accept/2, facts/0]).
-export([scan/1, new_kinds/2]).            %% for tests
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-include_lib("kernel/include/file.hrl").

-define(PREFIX, <<"posture:">>).
-define(PERM_PREFIX, <<"permissions:">>).
-define(SCAN_ROOTS, ["/usr", "/etc", "/opt", "/boot"]).
-define(SCAN_MAX, 400_000).
-define(COMPONENTS, [<<"firewall">>, <<"network">>, <<"ssh">>, <<"accounts">>, <<"packages">>, <<"os-linux">>]).
-define(FIRST_RUN_MS, 120_000).        %% after netaudit's and the helper's first answers
-define(TIMEOUT_MS, 60_000).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec run() -> {ok, map()} | {error, term()}.
run() -> gen_server:call(?MODULE, run, 120_000).

-spec status() -> map().
status() -> gen_server:call(?MODULE, status, 30_000).

-spec accept(all | [binary()], binary() | null) -> {ok, map()} | {error, binary()}.
accept(Keys, By) -> gen_server:call(?MODULE, {accept, Keys, By}, 120_000).

-spec facts() -> map().
facts() ->
    case whereis(?MODULE) of
        undefined -> #{};
        _ -> gen_server:call(?MODULE, facts, 30_000)
    end.

%% -- gen_server ---------------------------------------------------------------------------

init(Opts) ->
    Get = fun(K, D) -> maps:get(K, Opts, application:get_env(posture, K, D)) end,
    File = Get(baseline_file, default_file()),
    {Base, At} = load(File),
    S = #{file => File, base => Base, base_at => At, every => Get(every_minutes, 15),
          sources => maps:get(sources, Opts, fun sources/0), raise => maps:get(raise, Opts, fun raise/2),
          clear => maps:get(clear, Opts, fun clear/1), now => #{}, at => null, drift => [], error => null,
          violations => [], scan => #{at => 0, suid => [], writable => []}, scanning => false,
          scan_every => Get(scan_hours, 6) * 3_600_000, scanner => maps:get(scanner, Opts, fun scan/0)},
    _ = maps:get(every, S) > 0 andalso erlang:send_after(Get(first_run_ms, ?FIRST_RUN_MS), self(), tick),
    {ok, S}.

handle_call(run, _From, S) ->
    S1 = check(S),
    {reply, case maps:get(error, S1) of null -> {ok, report(S1)}; E -> {error, E} end, S1};
handle_call(status, _From, S) -> {reply, report(S), S};
handle_call(facts, _From, #{now := Now} = S) -> {reply, Now, S};
handle_call({accept, Keys, By}, _From, S0) ->
    S = case maps:get(at, S0) of null -> check(S0); _ -> S0 end,
    #{base := Base, now := Now} = S,
    Ks = case Keys of all -> lists:usort(maps:keys(Base) ++ maps:keys(Now)); _ -> Keys end,
    Unknown = [K || K <- Ks, not maps:is_key(K, Base), not maps:is_key(K, Now)],
    case Unknown of
        [U | _] -> {reply, {error, <<"no such fact: ", U/binary>>}, S};
        [] ->
            Base1 = lists:foldl(fun(K, B) ->
                                    case maps:find(K, Now) of
                                        {ok, V} -> B#{K => V};
                                        error -> maps:remove(K, B)
                                    end
                                end, Base, Ks),
            Accepted = [K || K <- Ks, maps:get(K, Base, undefined) =/= maps:get(K, Now, undefined)],
            _ = catch audit_log:append(By, <<"posture.accept">>, null, #{facts => Accepted}),
            logger:notice("[posture] ~b fact(s) accepted by ~s", [length(Accepted), case By of null -> <<"-">>; _ -> By end]),
            S1 = save(S#{base := Base1, base_at := erlang:system_time(millisecond)}),
            S2 = findings(S1#{drift := posture_facts:diff(Base1, Now)}),
            {reply, {ok, (report(S2))#{accepted => Accepted}}, S2}
    end.

handle_cast({scanned, R}, S) ->
    logger:notice("[posture] scan: ~b setuid/setgid programs, ~b world-writable files",
                  [length(maps:get(suid, R)), length(maps:get(writable, R))]),
    S1 = S#{scan := R, scanning := false},
    {noreply, try check(S1) catch C:E:St -> logger:error("[posture] ~0p:~0p ~0p", [C, E, St]), S1 end};
handle_cast(_Msg, S) -> {noreply, S}.

handle_info(tick, #{every := E} = S) ->
    erlang:send_after(E * 60_000, self(), tick),
    {noreply, maybe_scan(try check(S) catch C:R:St -> logger:error("[posture] ~0p:~0p ~0p", [C, R, St]), S end)};
handle_info(_Msg, S) -> {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- a check ----------------------------------------------------------------------------------

check(#{sources := Sources, scan := Scan} = S) ->
    case Sources() of
        {ok, Src} ->
            Now = posture_facts:facts(Src#{suid => maps:get(suid, Scan)}),
            At = erlang:system_time(millisecond),
            Violations = posture_perms:check(maps:get(perm_stats, Src, #{}), maps:get(names, Src, #{}))
                         ++ posture_perms:scan_findings(maps:get(writable, Scan)),
            case maps:get(base, S) of
                none ->
                    logger:notice("[posture] the baseline made: ~b facts", [map_size(Now)]),
                    findings(save(S#{base := Now, base_at := At, now := Now, at := At, drift := [], error := null,
                                     violations := Violations}));
                Base0 ->
                    Base = new_kinds(Base0, Now),
                    S1 = case Base =:= Base0 of true -> S; false -> save(S#{base := Base}) end,
                    findings(S1#{now := Now, at := At, drift := posture_facts:diff(Base, Now), error := null,
                                 violations := Violations})
            end;
        {error, Why} ->
            logger:warning("[posture] cannot read the configuration: ~0p", [Why]),
            S#{error := reason(Why)}
    end.

%% A kind of fact (its prefix: "suid", "docker", ...) the baseline has never
%% had joins it as it is.
new_kinds(Base, Now) ->
    Kinds = fun(M) -> lists:usort([kind(K) || K <- maps:keys(M)]) end,
    New = Kinds(Now) -- Kinds(Base),
    case New of
        [] -> Base;
        _ ->
            logger:notice("[posture] new kinds of fact join the baseline as they are: ~0p", [New]),
            maps:merge(Base, maps:filter(fun(K, _) -> lists:member(kind(K), New) end, Now))
    end.

kind(K) -> hd(binary:split(K, <<":">>)).

%% The scan, every scan_hours, in the background (never in a status call).
maybe_scan(#{scanning := true} = S) -> S;
maybe_scan(#{scan := #{at := At}, scan_every := Every, scanner := Scanner} = S) ->
    case erlang:system_time(millisecond) - At >= Every of
        false -> S;
        true ->
            Self = self(),
            spawn(fun() ->
                      process_flag(priority, low),
                      R = try Scanner() catch C:E -> logger:warning("[posture] scan failed: ~0p:~0p", [C, E]), #{suid => [], writable => []} end,
                      gen_server:cast(Self, {scanned, R#{at => erlang:system_time(millisecond)}})
                  end),
            S#{scanning := true}
    end.

%% The system's trees: setuid/setgid programs (path, which, owner uid) and
%% world-writable files and directories (not sticky ones, not symlinks).
scan() -> scan(?SCAN_ROOTS).

scan(Roots) ->
    {Suid, Writable, _} = lists:foldl(fun(R, Acc) -> walk(R, Acc) end, {[], [], 0}, Roots),
    #{suid => lists:sort(Suid), writable => lists:sort(Writable)}.

walk(_, {_, _, N} = Acc) when N >= ?SCAN_MAX -> Acc;
walk(P, {Su, Wr, N}) ->
    case file:read_link_info(P, [{time, posix}]) of
        {ok, #file_info{type = T, mode = M, uid = Uid}} ->
            B = unicode:characters_to_binary(P),
            Su1 = case T =:= regular andalso M band 8#6000 =/= 0 of
                true -> [{B, case M band 8#6000 of 8#6000 -> <<"setuid+setgid">>; 8#4000 -> <<"setuid">>; _ -> <<"setgid">> end, Uid} | Su];
                false -> Su
            end,
            Wr1 = case (T =:= regular orelse (T =:= directory andalso M band 8#1000 =:= 0)) andalso M band 8#002 =/= 0 of
                true -> [B | Wr];
                false -> Wr
            end,
            case T of
                directory ->
                    case file:list_dir_all(P) of
                        {ok, Names} -> lists:foldl(fun(Nm, Acc) -> walk(filename:join(P, Nm), Acc) end, {Su1, Wr1, N + 1}, lists:sort(Names));
                        _ -> {Su1, Wr1, N + 1}
                    end;
                _ -> {Su1, Wr1, N + 1}
            end;
        _ -> {Su, Wr, N}
    end.

%% The permissions to check: the helper's files (it reads as root what the
%% node cannot), the directories and sockets the node stats itself; the
%% names of uids and gids.
perm_stats(F) ->
    Helper = maps:from_list(
        [{P, #{mode => binary_to_integer(M, 8), uid => Uid, gid => Gid,
               type => case St of #{<<"symlink">> := _} -> symlink; #{<<"dir">> := true} -> directory; _ -> regular end}}
         || {P, #{<<"exists">> := true, <<"mode">> := M, <<"uid">> := Uid, <<"gid">> := Gid} = St} <- maps:to_list(F),
            is_binary(M)]),
    Socks = posture_perms:sockets(),
    Own = maps:from_list(
        [{unicode:characters_to_binary(P), #{mode => M, uid => Uid, gid => Gid,
                                             type => case {T, lists:member(P, Socks)} of {other, true} -> socket; _ -> T end}}
         || P <- posture_perms:dirs() ++ Socks,
            {ok, #file_info{type = T, mode = M, uid = Uid, gid = Gid}} <- [file:read_link_info(P, [{time, posix}])]]),
    maps:merge(Own, Helper).

names(Files) ->
    Ids = fun(Path) ->
              case maps:get(Path, Files, undefined) of
                  B when is_binary(B) ->
                      maps:from_list([{binary_to_integer(Id), N} || L <- binary:split(B, <<"\n">>, [global]),
                                                                    [N, _, Id | _] <- [binary:split(L, <<":">>, [global])],
                                                                    N =/= <<>>, re:run(Id, <<"^[0-9]+$">>) =/= nomatch]);
                  _ -> #{}
              end
          end,
    #{uid => Ids(<<"/etc/passwd">>), gid => Ids(<<"/etc/group">>)}.

%% netaudit's last report (the network part is left out without one), the
%% helper's file contents, APT's periodic settings.
sources() ->
    case catch respond_helper:call_once(<<"file_states">>, #{}, ?TIMEOUT_MS) of
        {ok, #{<<"files">> := F}} when is_map(F) ->
            Files = maps:from_list([{P, C} || {P, #{<<"content">> := C}} <- maps:to_list(F), is_binary(C)]),
            Net = case catch netaudit:last() of {ok, #{} = R} -> json_map(R); #{} = R -> json_map(R); _ -> none end,
            Apt = [C || P <- lists:sort(filelib:wildcard("/etc/apt/apt.conf.d/*")), {ok, C} <- [file:read_file(P)]],
            {ok, #{files => Files, netaudit => Net, apt => Apt, docker_socket => docker_socket(),
                   perm_stats => perm_stats(F), names => names(Files)}};
        {error, _} = E -> E;
        Other -> {error, {unexpected, Other}}
    end.

%% the Docker socket's mode and group (none without Docker)
docker_socket() ->
    case file:read_file_info("/var/run/docker.sock", [{time, posix}]) of
        {ok, #file_info{mode = M, gid = Gid}} -> #{mode => M, group => group_name(Gid)};
        _ -> none
    end.

group_name(Gid) ->
    case file:read_file("/etc/group") of
        {ok, B} ->
            case [G || L <- binary:split(B, <<"\n">>, [global]), [G, _, Id | _] <- [binary:split(L, <<":">>, [global])],
                       Id =:= integer_to_binary(Gid)] of
                [G | _] -> G;
                [] -> integer_to_binary(Gid)
            end;
        _ -> integer_to_binary(Gid)
    end.

%% netaudit's report with binary keys, as its API gives it (none if it
%% cannot be: the network's facts are left out, the rest still compared)
json_map(R) ->
    try json:decode(iolist_to_binary(json:encode(R)))
    catch C:E -> logger:warning("[posture] netaudit's report not read: ~0p:~0p", [C, E]), none
    end.

findings(#{drift := Drift, raise := Raise, clear := Clear} = S) ->
    [Raise(<<?PREFIX/binary, K/binary>>, D) || #{key := K} = D <- Drift],
    Vs = maps:get(violations, S, []),
    [Raise(<<?PERM_PREFIX/binary, P/binary>>, V#{key => P, change => violation, from => null, to => null})
     || #{path := P} = V <- Vs],
    Open = [<<?PREFIX/binary, K/binary>> || #{key := K} <- Drift] ++ [<<?PERM_PREFIX/binary, P/binary>> || #{path := P} <- Vs],
    Clear(Open),
    S.

raise(Key, #{component := Inst, title := T, detail := D, severity := Sev} = Dr) ->
    Fields = #{kind => finding, title => T, description => D, severity_id => Sev, confidence => 95, evidence => [],
               data => #{detection => #{id => <<"posture">>, kind => posture}, entity => maps:get(key, Dr),
                         change => maps:get(change, Dr), from => maps:get(from, Dr), to => maps:get(to, Dr)}},
    case whereis(eagent_monitor) =/= undefined andalso eagent_monitor:raise(Inst, Key, Fields) of
        {ok, _} -> ok;
        false -> ok;
        {error, Why} -> logger:warning("[posture] cannot raise ~s: ~0p", [Key, Why])
    end.

%% the posture findings open on any component that are not in Open: cleared
clear(Open) ->
    case whereis(eagent_monitor) of
        undefined -> ok;
        _ ->
            [eagent_monitor:clear(Inst, Key)
             || Inst <- ?COMPONENTS,
                #{key := Key, status := St} <- (catch eagent_monitor:alerts(#{instance => Inst})),
                St =/= <<"resolved">>, is_binary(Key),
                lists:any(fun(Pre) -> binary:longest_common_prefix([Key, Pre]) =:= byte_size(Pre) end, [?PREFIX, ?PERM_PREFIX]),
                not lists:member(Key, Open)],
            ok
    end.

report(#{now := Now, at := At, base := Base, base_at := BAt, drift := Drift, error := E} = S) ->
    Scan = maps:get(scan, S, #{}),
    #{at => At, facts => Now, baseline_at => BAt, baseline_facts => case Base of none -> 0; _ -> map_size(Base) end,
      drift => [maps:with([key, change, from, to, severity, component, title], D) || D <- Drift], error => E,
      permissions => [maps:with([path, severity, component, title, detail], V) || V <- maps:get(violations, S, [])],
      scan => #{at => case maps:get(at, Scan, 0) of 0 -> null; T -> T end, running => maps:get(scanning, S, false),
                setuid_programs => length(maps:get(suid, Scan, [])), world_writable => length(maps:get(writable, Scan, []))}}.

reason(B) when is_binary(B) -> B;
reason(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

%% -- the baseline -------------------------------------------------------------------------------

default_file() ->
    Dir = case os:getenv("ANTODON_DATA_DIR") of D when is_list(D), D =/= "" -> D; _ -> "/var/lib/antodon" end,
    filename:join([Dir, "posture", "baseline.term"]).

load(File) ->
    case file:read_file(File) of
        {ok, B} ->
            try binary_to_term(B, [safe]) of
                #{facts := F, at := At} when is_map(F) -> {F, At};
                _ -> {none, null}
            catch _:_ -> {none, null}
            end;
        _ -> {none, null}
    end.

save(#{file := File, base := Base, base_at := At} = S) ->
    Tmp = File ++ ".tmp",
    case filelib:ensure_dir(File) =:= ok andalso file:write_file(Tmp, term_to_binary(#{facts => Base, at => At})) =:= ok
             andalso file:rename(Tmp, File) of
        ok -> ok;
        Err -> logger:error("[posture] cannot save ~s: ~0p", [File, Err])
    end,
    S.

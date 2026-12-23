%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect_packages.erl — installed software (spec FR-TC-01, §3.1: APT and
%% snaps). dpkg's status file is read again when it changes (checked every
%% poll_ms, 60 s); `snap list` runs every snap_ms (1 h) where snapd is
%% installed. The first read is a baseline; then each difference is a record:
%%   package_installed / package_removed / package_changed
%%   fields: manager (dpkg | snap), name, arch, version, old_version
-module(collect_packages).
-behaviour(gen_server).

-export([start_link/0, start_link/1, status/0, parse_dpkg/1, parse_snap/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

init(Opts) ->
    Get = fun(K, D) -> maps:get(K, Opts, application:get_env(collect, K, D)) end,
    S = #{dpkg => Get(dpkg_status, "/var/lib/dpkg/status"), snap => Get(snap, os:find_executable("snap")),
          poll_ms => Get(packages_poll_ms, 60_000), snap_ms => Get(snap_ms, 3_600_000),
          sink => Get(sink, {collect_ingest, deliver}), host => host(),
          dpkg_mtime => undefined, known => #{dpkg => undefined, snap => undefined},
          counts => #{installed => 0, removed => 0, changed => 0, delivered => 0, dropped => 0,
                      last_ok => null, last_drop => null}},
    self() ! poll,
    self() ! snap,
    {ok, S}.

handle_call(status, _From, #{counts := C, known := K} = S) ->
    Size = fun(undefined) -> 0; (M) -> map_size(M) end,
    {reply, C#{dpkg_packages => Size(maps:get(dpkg, K)), snaps => Size(maps:get(snap, K)),
               poll_ms => maps:get(poll_ms, S)}, S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(poll, #{poll_ms := Ms, dpkg := Path, dpkg_mtime := Old, counts := C0} = S0) ->
    erlang:send_after(Ms, self(), poll),
    S = case filelib:last_modified(Path) of
        0 -> S0;                                            %% no dpkg status: not ok
        _ -> S0#{counts := C0#{last_ok := erlang:system_time(millisecond)}}
    end,
    case filelib:last_modified(Path) of
        Old -> {noreply, S};
        0 -> {noreply, S};
        New ->
            Now = case file:read_file(Path) of {ok, B} -> parse_dpkg(B); _ -> #{} end,
            {noreply, compare(dpkg, Now, S#{dpkg_mtime := New})}
    end;
handle_info(snap, #{snap := false} = S) ->
    {noreply, S};
handle_info(snap, #{snap := Exe, snap_ms := Ms} = S) ->
    erlang:send_after(Ms, self(), snap),
    case run(Exe, ["list"]) of
        {0, Out} -> {noreply, compare(snap, parse_snap(Out), S)};
        Other ->
            logger:info("[collect_packages] snap list failed: ~0p", [Other]),
            {noreply, S}
    end;
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- Differences ------------------------------------------------------------

compare(Manager, Now, #{known := K, counts := C} = S) ->
    case maps:get(Manager, K) of
        undefined -> S#{known := K#{Manager := Now}};               %% the baseline
        Old ->
            Installed = [{N, V} || {N, V} <- maps:to_list(Now), not maps:is_key(N, Old)],
            Removed = [{N, V} || {N, V} <- maps:to_list(Old), not maps:is_key(N, Now)],
            Changed = [{N, maps:get(N, Old), V} || {N, V} <- maps:to_list(Now),
                                                   maps:is_key(N, Old), maps:get(N, Old) =/= V],
            Records = [rec(package_installed, Manager, N, V, null, S) || {N, V} <- Installed]
                      ++ [rec(package_removed, Manager, N, V, null, S) || {N, V} <- Removed]
                      ++ [rec(package_changed, Manager, N, V, OldV, S) || {N, OldV, V} <- Changed],
            C1 = C#{installed := maps:get(installed, C) + length(Installed),
                    removed := maps:get(removed, C) + length(Removed),
                    changed := maps:get(changed, C) + length(Changed)},
            S#{known := K#{Manager := Now}, counts := deliver(Records, S, C1)}
    end.

rec(Type, Manager, {Name, Arch}, Version, Old, #{host := Host}) ->
    Verb = case Type of package_installed -> <<"installed">>; package_removed -> <<"removed">>;
                        package_changed -> <<"changed">> end,
    #{source => packages, type => Type, outcome => null, time => os:system_time(millisecond), host => Host,
      ident => <<"packages">>,
      message => iolist_to_binary([atom_to_binary(Manager), <<" package ">>, Name, <<" ">>, Version, <<" ">>, Verb,
                                   case Old of null -> <<>>; _ -> [<<" (was ">>, Old, <<")">>] end]),
      fields => #{manager => Manager, name => Name, arch => Arch, version => Version, old_version => Old}}.

deliver([], _S, C) -> C;
deliver(Records, #{sink := {M, F}}, C) ->
    case catch M:F(Records) of
        ok -> C#{delivered := maps:get(delivered, C) + length(Records)};
        Other ->
            logger:warning("[collect_packages] the sink refused ~b records: ~0p", [length(Records), Other]),
            C#{dropped := maps:get(dropped, C) + length(Records), last_drop := erlang:system_time(millisecond)}
    end.

%% -- Parsing ------------------------------------------------------------------

%% dpkg's status file → #{{Name, Arch} => Version}, installed packages only.
-spec parse_dpkg(binary()) -> map().
parse_dpkg(Bin) ->
    Stanzas = binary:split(Bin, <<"\n\n">>, [global, trim_all]),
    maps:from_list([{{N, maps:get(<<"Architecture">>, F, <<>>)}, V}
                    || St <- Stanzas, F <- [fields(St)],
                       #{<<"Package">> := N, <<"Version">> := V, <<"Status">> := Status} <- [F],
                       binary:match(Status, <<" installed">>) =/= nomatch,
                       binary:match(Status, <<"not-installed">>) =:= nomatch]).

fields(Stanza) ->
    maps:from_list([{K, string:trim(V)} || L <- binary:split(Stanza, <<"\n">>, [global]),
                                           [K, V] <- [binary:split(L, <<":">>)],
                                           K =/= <<>>, binary:first(K) =/= $\s]).

%% `snap list` → #{{Name, <<"snap">>} => Version (with revision)}.
-spec parse_snap(binary()) -> map().
parse_snap(Bin) ->
    case binary:split(Bin, <<"\n">>, [global, trim_all]) of
        [_Header | Lines] ->
            maps:from_list([{{N, <<"snap">>}, <<V/binary, " (", R/binary, ")">>}
                            || L <- Lines, [N, V, R | _] <- [binary:split(L, <<" ">>, [global, trim_all])]]);
        [] -> #{}
    end.

run(Exe, Args) ->
    Port = open_port({spawn_executable, Exe}, [{args, Args}, binary, exit_status, stderr_to_stdout, use_stdio]),
    collect_out(Port, []).

collect_out(Port, Acc) ->
    receive
        {Port, {data, D}} -> collect_out(Port, [D | Acc]);
        {Port, {exit_status, St}} -> {St, iolist_to_binary(lists:reverse(Acc))}
    after 60_000 -> catch port_close(Port), timeout
    end.

host() ->
    {ok, H} = inet:gethostname(),
    list_to_binary(H).

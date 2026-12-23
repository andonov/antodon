%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% netaudit.erl — the firewall and routing audit, run every every_minutes
%% (netaudit app env, 15; 0: only when asked) and on request:
%%
%%   run/0     audit now; the report (netaudit_analyze:analyze/3, plus
%%             at, took_ms, errors)
%%   last/0    the last report, or none
%%
%% What it reads it asks the helper for (net_snapshot, docker_snapshot: read
%% only), on a connection of its own (respond_helper:call_once/3), and the
%% host's listening sockets (/proc/net, as collect_sockets reads them).
%%
%% Each finding is an alert of its component (firewall or network), raised
%% at every run while it holds (one open alert per key: its occurrences
%% count the runs that saw it) and cleared at the first run that no longer
%% sees it. A run that could not read the rules changes no finding.
-module(netaudit).
-behaviour(gen_server).

-export([start_link/0, run/0, last/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-export([listeners/1, alert_fields/1]).

-define(TAB, netaudit_last).
-define(FIRST_RUN_MS, 60_000).
-define(SNAPSHOT_TIMEOUT_MS, 60_000).
-define(PREFIX, <<"netaudit:">>).
-define(COMPONENTS, [<<"firewall">>, <<"network">>]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec run() -> {ok, map()} | {error, term()}.
run() -> gen_server:call(?MODULE, run, 3 * ?SNAPSHOT_TIMEOUT_MS).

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
    {ok, #{}}.

handle_call(run, _From, S) -> {reply, safe_audit(), S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(tick, S) ->
    _ = safe_audit(),
    _ = every() > 0 andalso erlang:send_after(every() * 60_000, self(), tick),
    {noreply, S};
handle_info(_Msg, S) -> {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

every() -> application:get_env(netaudit, every_minutes, 15).

%% -- a run ------------------------------------------------------------------------

%% A run never crashes the process (a crash loop would take the node down).
safe_audit() ->
    try audit()
    catch C:E:St ->
        logger:error("[netaudit] the audit failed: ~0p:~0p ~0p", [C, E, St]),
        {error, iolist_to_binary(io_lib:format("the audit failed: ~0p", [E]))}
    end.

audit() ->
    T0 = erlang:monotonic_time(millisecond),
    Net = snapshot(<<"net_snapshot">>),
    Docker = snapshot(<<"docker_snapshot">>),
    case Net of
        {error, Why} ->
            logger:warning("[netaudit] the network could not be read: ~0p", [Why]),
            R = #{at => erlang:system_time(millisecond), error => reason(Why)},
            ets:insert(?TAB, {last, R}),
            {error, Why};
        {ok, N} ->
            D = case Docker of
                {ok, Dk} -> Dk;
                {error, W} -> #{<<"available">> => false, <<"reason">> => reason(W)}
            end,
            Report = (netaudit_analyze:analyze(N, D, listeners(fun read_proc/1)))#{
                at => erlang:system_time(millisecond),
                took_ms => erlang:monotonic_time(millisecond) - T0,
                errors => read_errors(N)},
            case maps:get(errors, Report) of
                #{iptables_v4 := _} -> logger:warning("[netaudit] the IPv4 rules could not be read: findings unchanged");
                _ -> findings(maps:get(findings, Report))
            end,
            ets:insert(?TAB, {last, Report}),
            logger:info("[netaudit] audit done in ~b ms: ~b findings",
                        [maps:get(took_ms, Report), length(maps:get(findings, Report))]),
            {ok, Report}
    end.

snapshot(Action) ->
    case respond_helper:call_once(Action, #{}, ?SNAPSHOT_TIMEOUT_MS) of
        {ok, M} when is_map(M) -> {ok, M};
        {ok, Other} -> {error, {unexpected, Other}};
        %% a helper older than this node: it does not know the action
        {error, {<<"unknown_action">>, _}} -> {error, <<"this helper does not read the network: update antodon-helper">>};
        {error, _} = E -> E
    end.

reason(B) when is_binary(B) -> B;
reason({C, M}) when is_binary(C), is_binary(M) -> <<C/binary, ": ", M/binary>>;
reason(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

%% What the helper could not read, by part.
read_errors(N) ->
    Parts = [{iptables_v4, [<<"iptables">>, <<"v4">>]}, {iptables_v6, [<<"iptables">>, <<"v6">>]},
             {nft, [<<"nft">>]}, {routes_v4, [<<"routes">>, <<"v4">>]}, {routes_v6, [<<"routes">>, <<"v6">>]},
             {addresses, [<<"addresses">>]}],
    maps:from_list([{K, E} || {K, Path} <- Parts, #{<<"error">> := E} <- [get_in(Path, N)]]).

get_in([], V) -> V;
get_in([K | Ks], M) when is_map(M) -> get_in(Ks, maps:get(K, M, undefined));
get_in(_, _) -> undefined.

%% -- listening sockets ------------------------------------------------------------

%% The host's sockets, from /proc/net/{tcp,tcp6,udp,udp6} (Read: the file's
%% name -> its content | error).
-spec listeners(fun((string()) -> {ok, binary()} | {error, term()})) -> [map()].
listeners(Read) ->
    lists:append([case Read("/proc/net/" ++ atom_to_list(P)) of
                      {ok, Bin} -> collect_sockets:parse(P, Bin);
                      {error, _} -> []
                  end || P <- [tcp, tcp6, udp, udp6]]).

%% /proc, or the netaudit app env proc_dir (tests)
read_proc("/proc/" ++ Rest) ->
    file:read_file(filename:join(application:get_env(netaudit, proc_dir, "/proc"), Rest)).

%% -- findings ---------------------------------------------------------------------

findings(Fs) ->
    case whereis(eagent_monitor) of
        undefined -> logger:warning("[netaudit] no monitor: ~b findings not kept", [length(Fs)]);
        _ ->
            Now = [{component(F), maps:get(key, F)} || F <- Fs],
            [raise(F) || F <- Fs],
            %% the audit's open findings that this run did not see: cleared
            [eagent_monitor:clear(Inst, Key)
             || Inst <- ?COMPONENTS,
                #{key := Key, status := St} <- safe(fun() -> eagent_monitor:alerts(#{instance => Inst}) end),
                St =/= <<"resolved">>, is_binary(Key), binary:longest_common_prefix([Key, ?PREFIX]) =:= byte_size(?PREFIX),
                not lists:member({Inst, Key}, Now)]
    end,
    ok.

raise(F) ->
    case eagent_monitor:raise(component(F), maps:get(key, F), alert_fields(F)) of
        {ok, _} -> ok;
        {error, Why} -> logger:warning("[netaudit] cannot raise ~s: ~0p", [maps:get(key, F), Why])
    end.

component(F) -> atom_to_binary(maps:get(component, F)).

%% A finding as eAgent's monitor keeps it (as detect_findings' are: title,
%% description, severity_id, confidence, evidence; Antodon's own in data).
alert_fields(F) ->
    #{kind => finding, title => maps:get(title, F),
      description => iolist_to_binary([maps:get(detail, F), <<"\n\nWhat to do: ">>, maps:get(recommendation, F)]),
      severity_id => maps:get(severity, F), confidence => 90,
      evidence => maps:get(evidence, F, []),
      data => #{detection => #{id => <<"netaudit">>, kind => audit}, entity => maps:get(key, F),
                recommendation => maps:get(recommendation, F)}}.

safe(F) -> try F() catch _:_ -> [] end.

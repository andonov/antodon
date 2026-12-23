%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect_proc.erl — processes started (spec FR-TC-01, R0: /proc polling;
%% eBPF replaces it in R1 and also sees processes shorter than a poll).
%%
%% Every poll_ms (10 s) it lists /proc and reads each process's stat
%% (parent, start time, name), status (real uid) and cmdline. A process is
%% {pid, start time}, so a reused pid is a new process. The first poll is
%% a baseline; later polls hand over one record per new process:
%%   #{source => proc, type => process_started, time, host, message,
%%     fields => #{pid, ppid, uid, user, name, cmdline, exe, parent_name,
%%                 parent_cmdline}}
%% Kernel threads (no cmdline, children of kthreadd) are left out. exe is
%% known only where /proc lets this user read it (its own processes,
%% without CAP_SYS_PTRACE). At most max_per_poll (1000) records a poll;
%% the rest are counted as dropped (FR-TC-06).
-module(collect_proc).
-behaviour(gen_server).

-export([start_link/0, start_link/1, status/0, snapshot/1, stat/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

init(Opts) ->
    Get = fun(K, D) -> maps:get(K, Opts, application:get_env(collect, K, D)) end,
    S = #{proc => Get(proc_root, "/proc"), poll_ms => Get(proc_poll_ms, 10_000),
          max => Get(max_per_poll, 1000), sink => Get(sink, {collect_ingest, deliver}),
          known => undefined, host => host(),
          counts => #{polls => 0, started => 0, dropped => 0, delivered => 0, last_ok => null, last_drop => null}},
    self() ! poll,
    {ok, S}.

handle_call(status, _From, #{counts := C, known := K} = S) ->
    {reply, C#{processes => case K of undefined -> 0; _ -> map_size(K) end, poll_ms => maps:get(poll_ms, S)}, S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(poll, #{poll_ms := Ms} = S) ->
    erlang:send_after(Ms, self(), poll),
    {noreply, poll(S)};
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- Polling ------------------------------------------------------------------

poll(#{proc := Root, known := Known, counts := C} = S) ->
    Now = snapshot(Root),
    C1 = C#{polls := maps:get(polls, C) + 1, last_ok := erlang:system_time(millisecond)},
    case Known of
        undefined -> S#{known := Now, counts := C1};          %% the baseline
        _ ->
            New = [P || {Key, P} <- maps:to_list(Now), not maps:is_key(Key, Known)],
            Sorted = lists:keysort(1, [{maps:get(start, P), P} || P <- New]),
            {Take, Drop} = split(Sorted, maps:get(max, S)),
            Records = [record(P, Now, S) || {_, P} <- Take],
            C2 = C1#{started := maps:get(started, C1) + length(Take),
                     dropped := maps:get(dropped, C1) + length(Drop),
                     last_drop := case Drop of [] -> maps:get(last_drop, C1); _ -> erlang:system_time(millisecond) end},
            S#{known := Now, counts := deliver(Records, S, C2)}
    end.

split(L, Max) when length(L) =< Max -> {L, []};
split(L, Max) -> lists:split(Max, L).

deliver([], _S, C) -> C;
deliver(Records, #{sink := {M, F}}, C) ->
    case catch M:F(Records) of
        ok -> C#{delivered := maps:get(delivered, C) + length(Records)};
        Other ->
            logger:warning("[collect_proc] the sink refused ~b records: ~0p", [length(Records), Other]),
            C#{dropped := maps:get(dropped, C) + length(Records), last_drop := erlang:system_time(millisecond)}
    end.

%% All user-space processes: #{{Pid, Start} => Info}.
-spec snapshot(file:filename()) -> map().
snapshot(Root) ->
    Pids = case file:list_dir(Root) of
        {ok, Names} -> [list_to_integer(N) || N <- Names, is_pid_dir(N)];
        _ -> []
    end,
    maps:from_list([{{Pid, maps:get(start, P)}, P} || Pid <- Pids, {ok, P} <- [process(Root, Pid)]]).

process(Root, Pid) ->
    Dir = filename:join(Root, integer_to_list(Pid)),
    case read(filename:join(Dir, "stat")) of
        {ok, Stat} ->
            case stat(Stat) of
                {ok, #{ppid := PPid} = St} ->
                    Cmd = cmdline(read(filename:join(Dir, "cmdline"))),
                    case Cmd =:= <<>> andalso (PPid =:= 2 orelse Pid =:= 2) of
                        true -> skip;                                      %% kernel thread
                        false ->
                            {ok, St#{pid => Pid, cmdline => Cmd, uid => uid(read(filename:join(Dir, "status"))),
                                     exe => exe(filename:join(Dir, "exe"))}}
                    end;
                error -> skip
            end;
        _ -> skip
    end.

%% /proc/PID/stat: "pid (comm) state ppid ... starttime(22) ..."; comm may
%% hold spaces and parentheses, so it runs to the last ')'.
-spec stat(binary()) -> {ok, map()} | error.
stat(B) ->
    case {binary:match(B, <<"(">>), last(B, $))} of
        {{Open, 1}, Close} when is_integer(Close), Close > Open ->
            Name = binary:part(B, Open + 1, Close - Open - 1),
            Rest = binary:split(binary:part(B, Close + 2, byte_size(B) - Close - 2), <<" ">>, [global, trim_all]),
            try
                PPid = binary_to_integer(lists:nth(2, Rest)),
                Start = binary_to_integer(lists:nth(20, Rest)),
                {ok, #{name => Name, ppid => PPid, start => Start}}
            catch _:_ -> error
            end;
        _ -> error
    end.

last(B, C) ->
    case [I || I <- lists:seq(byte_size(B) - 1, 0, -1), binary:at(B, I) =:= C] of
        [I | _] -> I;
        [] -> nomatch
    end.

cmdline({ok, B}) ->
    Clipped = case byte_size(B) > 4096 of true -> binary:part(B, 0, 4096); false -> B end,
    string:trim(binary:replace(Clipped, <<0>>, <<" ">>, [global]), trailing);
cmdline(_) -> <<>>.

uid({ok, B}) ->
    case re:run(B, <<"^Uid:\\s+(\\d+)">>, [multiline, {capture, all_but_first, binary}]) of
        {match, [U]} -> binary_to_integer(U);
        nomatch -> null
    end;
uid(_) -> null.

exe(Link) ->
    case file:read_link_all(Link) of
        {ok, P} -> unicode:characters_to_binary(P);
        _ -> null
    end.

record(#{pid := Pid, ppid := PPid, uid := Uid, name := Name, cmdline := Cmd, exe := Exe}, Now, #{host := Host}) ->
    Parent = case [P || {{Pp, _}, P} <- maps:to_list(Now), Pp =:= PPid] of
        [Par | _] -> Par;
        [] -> #{}
    end,
    User = case Uid of null -> null; _ -> collect_users:name(Uid) end,
    #{source => proc, type => process_started, outcome => null, time => os:system_time(millisecond),
      host => Host, ident => <<"proc">>,
      message => iolist_to_binary([<<"process started: ">>, case Cmd of <<>> -> Name; _ -> Cmd end]),
      fields => #{pid => Pid, ppid => PPid, uid => Uid, user => User, name => Name, cmdline => Cmd, exe => Exe,
                  parent_name => maps:get(name, Parent, null), parent_cmdline => maps:get(cmdline, Parent, null)}}.

read(Path) ->
    file:read_file(Path).

is_pid_dir(N) -> N =/= [] andalso lists:all(fun(C) -> C >= $0 andalso C =< $9 end, N).

host() ->
    {ok, H} = inet:gethostname(),
    list_to_binary(H).

%%% sandbox_runner.erl
%%% One code run, confined with alcove (https://github.com/msantos/alcove).
%%%
%%% The calling process starts its own alcove driver (a small C port; its
%%% messages go to the process that started it) and in it a child that:
%%%   1. is cloned into new user, pid, net, ipc and uts namespaces: no
%%%      network (only a down loopback), sees only its own processes;
%%%   2. maps one id, its namespace uid/gid 1000, to eagent's own uid/gid,
%%%      so it runs as eagent's user and has no other identity;
%%%   3. gets rlimits: address space, CPU time, processes, open files,
%%%      file size, no core dumps;
%%%   4. is chrooted into the runtime root (read-only to it; it owns only
%%%      its work directory there);
%%%   5. sets no_new_privs and a seccomp filter: no new namespaces (so no
%%%      capabilities again, so no way out of the chroot), no mount,
%%%      chroot, ptrace, bpf, keyrings, io_uring, perf;
%%%   6. forks the process that execs the language runtime, with an empty
%%%      environment (no tokens from eagent's), stdin closed. As a non-root
%%%      uid after exec it holds no capabilities at all. The alcove child
%%%      stays as the namespace's PID 1, reaping, so the code gets signals
%%%      the normal way (the kernel ignores SIGXCPU, SIGXFSZ, ... sent to a
%%%      namespace's init).
%%% It is killed at the wall-time limit or when its output passes
%%% max_output_kb; stopping the driver ends whatever it left running (its
%%% pid namespace dies with it).
%%%
%%% Unprivileged: no sudo, no setuid helper. In a container this needs
%%% namespace creation allowed by seccomp (docker/seccomp-sandbox.json);
%%% bind mounts and cgroups are not used.
-module(sandbox_runner).

-include_lib("alcove/include/alcove.hrl").
-include_lib("alcove/include/alcove_seccomp.hrl").

-export([run/1, probe/1, runtimes/0, available/1]).

-define(NS_ID, 1000).
-define(CLONE, [clone_newuser, clone_newpid, clone_newnet, clone_newipc, clone_newuts]).
%% CLONE_NEWNS | NEWCGROUP | NEWUTS | NEWIPC | NEWUSER | NEWPID | NEWNET
-define(NS_FLAGS, 16#7E020000).
-define(EPERM, 1).
-define(ENOSYS, 38).
%% Refused with EPERM inside a run (those this kernel does not have are skipped).
-define(DENY, [sys_unshare, sys_setns, sys_mount, sys_umount2, sys_pivot_root, sys_chroot,
               sys_move_mount, sys_open_tree, sys_fsopen, sys_fsmount, sys_fsconfig,
               sys_ptrace, sys_bpf, sys_perf_event_open, sys_userfaultfd,
               sys_keyctl, sys_add_key, sys_request_key,
               sys_io_uring_setup, sys_io_uring_enter, sys_io_uring_register]).

%% Language => {runtime inside the root, source file extension}.
-spec runtimes() -> #{atom() => {string(), string()}}.
runtimes() ->
    #{erlang => {"/usr/bin/escript", ".erl"},
      elixir => {"/usr/bin/elixir", ".exs"},
      python => {"/usr/bin/python3", ".py"},
      lua    => {"/usr/bin/lua5.4", ".lua"},
      shell  => {"/bin/sh", ".sh"}}.

%% The languages whose runtime exists in this root.
-spec available(string()) -> [atom()].
available(Root) ->
    lists:sort([L || {L, {Bin, _}} <- maps:to_list(runtimes()), exists_in(Root, Bin, 10)]).

%% Spec: root (host path), dir (the work directory as the run sees it, e.g.
%% "/work/<id>"), lang, file (source file name in dir), limits.
%% Result: #{exit => {status, N} | {signal, Sig} | timeout | output_limit,
%%           stdout, stderr, ms} | {error, Reason}.
-spec run(map()) -> map() | {error, term()}.
run(#{root := Root, dir := Dir, lang := Lang, file := File, limits := L}) ->
    {Bin, _} = maps:get(Lang, runtimes()),
    T0 = now_ms(),
    case catch alcove_drv:start_link(drv_opts()) of
        {ok, Drv} ->
            try confine(Drv, Root, Dir, L) of
                {ok, Init} ->
                    case exec(Drv, Init, Bin, [Bin, File], env(Dir)) of
                        {ok, Pids} ->
                            R = collect(Drv, Pids, L, T0),
                            R#{ms => now_ms() - T0};
                        Err ->
                            {error, {exec, Err}}
                    end
            catch
                throw:{setup, Step, Why} -> {error, {setup, Step, Why}}
            after
                catch alcove_drv:stop(Drv)
            end;
        Other ->
            {error, {driver, Other}}
    end.

%% Can runs be confined here? Clones and confines a child without exec.
-spec probe(string()) -> ok | {error, term()}.
probe(Root) ->
    case catch alcove_drv:start_link(drv_opts()) of
        {ok, Drv} ->
            try confine(Drv, Root, "/", #{}) of
                {ok, _} -> ok
            catch
                throw:{setup, Step, Why} -> {error, {Step, Why}}
            after
                catch alcove_drv:stop(Drv)
            end;
        Other ->
            {error, {driver, Other}}
    end.

%% -- Confinement ---------------------------------------------------------------

confine(Drv, Root, Dir, L) ->
    Uid = alcove:getuid(Drv, []),
    Gid = alcove:getgid(Drv, []),
    C = case alcove:clone(Drv, [], ?CLONE) of
        {ok, Pid} -> Pid;
        Err -> throw({setup, clone, Err})
    end,
    P = [C],
    step(setgroups, write(Drv, P, "/proc/self/setgroups", "deny")),
    step(uid_map, write(Drv, P, "/proc/self/uid_map", io_lib:format("~b ~b 1", [?NS_ID, Uid]))),
    step(gid_map, write(Drv, P, "/proc/self/gid_map", io_lib:format("~b ~b 1", [?NS_ID, Gid]))),
    step(sethostname, alcove:sethostname(Drv, P, "sandbox")),
    [step(R, alcove:setrlimit(Drv, P, R, #alcove_rlimit{cur = V, max = hard(R, V)})) || {R, V} <- rlimits(L)],
    step(chroot, alcove:chroot(Drv, P, Root)),
    step(chdir, alcove:chdir(Drv, P, Dir)),
    step(no_new_privs, alcove:prctl(Drv, P, pr_set_no_new_privs, 1, 0, 0, 0)),
    step(seccomp, filter(Drv, P)),
    {ok, C}.

%% Fork from the namespace's init (inheriting all of the above) and exec.
exec(Drv, Init, Bin, Argv, Env) ->
    case alcove:fork(Drv, [Init]) of
        {ok, Pid} ->
            Pids = [Init, Pid],
            case alcove:execve(Drv, Pids, Bin, Argv, Env) of
                ok -> _ = alcove:eof(Drv, Pids), {ok, Pids};    %% no stdin
                Err -> Err
            end;
        Err ->
            Err
    end.

env(Dir) ->
    ["PATH=/usr/local/bin:/usr/bin:/bin", "HOME=" ++ Dir, "TMPDIR=" ++ Dir,
     "LANG=C.UTF-8", "TERM=dumb",
     %% one malloc arena: glibc gives each thread that allocates at once its
     %% own, reserving 64 MB of address space each, so a BEAM run (the JIT's
     %% threads) aborted at random within RLIMIT_AS (GitHub's runner, 0.3.0)
     "MALLOC_ARENA_MAX=1",
     %% BEAM (erlang, elixir) within the rlimits: a small literal area
     %% instead of its 1 GB reservation, JIT code not dual-mapped through a
     %% memfd (growing it trips RLIMIT_FSIZE), few threads (RLIMIT_NPROC
     %% counts them)
     "ERL_FLAGS=+MIscs 64 +JMsingle true +S 2:2 +SDcpu 2:2 +SDio 2 +A 2"].

rlimits(L) when map_size(L) =:= 0 -> [];
rlimits(L) ->
    [{rlimit_as,     maps:get(memory_mb, L) * 1024 * 1024},
     {rlimit_cpu,    maps:get(cpu_time_sec, L)},
     {rlimit_nproc,  maps:get(max_procs, L)},
     {rlimit_nofile, maps:get(max_files, L)},
     {rlimit_fsize,  maps:get(max_filesize_kb, L) * 1024},
     {rlimit_core,   0}].

%% CPU: SIGXCPU at the limit, SIGKILL a second later if it is ignored.
hard(rlimit_cpu, V) -> V + 1;
hard(_, V) -> V.

step(_, ok) -> ok;
step(_, {ok, _, _, _, _, _}) -> ok;                %% prctl
step(Name, Other) -> throw({setup, Name, Other}).

write(Drv, P, Path, Data) ->
    case alcove:open(Drv, P, Path, [o_wronly], 0) of
        {ok, FD} ->
            R = alcove:write(Drv, P, FD, Data),
            _ = alcove:close(Drv, P, FD),
            case R of {ok, _} -> ok; E -> E end;
        E -> E
    end.

%% The run's seccomp filter, on top of the container's.
filter(Drv, P) ->
    Arch = alcove:define(Drv, P, alcove:audit_arch()),
    Nr = fun(S) -> alcove:syscall_constant(Drv, P, S) end,
    Clone = Nr(sys_clone),
    Clone3 = Nr(sys_clone3),
    Arg0 = case <<1:16/native>> of <<1, 0>> -> 16; _ -> 20 end,   %% low word of args[0]
    Insns = lists:flatten([
        ?VALIDATE_ARCHITECTURE(Arch),
        ?EXAMINE_SYSCALL,
        [errno(N, ?EPERM) || S <- ?DENY, is_integer(N = Nr(S))],
        [errno(Clone3, ?ENOSYS) || is_integer(Clone3)],   %% libc falls back to clone
        ?BPF_JUMP(?BPF_JMP + ?BPF_JEQ + ?BPF_K, Clone, 0, 3),
        ?BPF_STMT(?BPF_LD + ?BPF_W + ?BPF_ABS, Arg0),
        ?BPF_JUMP(?BPF_JMP + ?BPF_JSET + ?BPF_K, ?NS_FLAGS, 0, 1),
        ?BPF_STMT(?BPF_RET + ?BPF_K, ?SECCOMP_RET_ERRNO bor ?EPERM),
        ?BPF_STMT(?BPF_RET + ?BPF_K, ?SECCOMP_RET_ALLOW)
    ]),
    Prog = list_to_binary(Insns),
    Pad = (erlang:system_info({wordsize, external}) - 2) * 8,
    alcove:prctl(Drv, P, pr_set_seccomp, seccomp_mode_filter,
                 [<<(byte_size(Prog) div 8):2/native-unsigned-integer-unit:8>>, <<0:Pad>>, {ptr, Prog}],
                 0, 0).

errno(Nr, Errno) ->
    [?BPF_JUMP(?BPF_JMP + ?BPF_JEQ + ?BPF_K, Nr, 0, 1),
     ?BPF_STMT(?BPF_RET + ?BPF_K, ?SECCOMP_RET_ERRNO bor Errno)].

%% -- Output ----------------------------------------------------------------------

collect(Drv, Pids, L, T0) ->
    loop(Drv, Pids, T0 + maps:get(wall_time_ms, L), maps:get(max_output_kb, L) * 1024, 0, [], []).

loop(Drv, P, Deadline, Max, Size, Out, Err) ->
    receive
        {alcove_stdout, Drv, P, D} ->
            more(Drv, P, Deadline, Max, Size + byte_size(D), [D | Out], Err);
        {alcove_stderr, Drv, P, D} ->
            more(Drv, P, Deadline, Max, Size + byte_size(D), Out, [D | Err]);
        {alcove_event, Drv, P, {exit_status, N}} ->
            done({status, N}, Out, Err);
        {alcove_event, Drv, P, {termsig, S}} ->
            done({signal, S}, Out, Err)
    after max(0, Deadline - now_ms()) ->
        kill(Drv, P),
        done(timeout, Out, Err)
    end.

more(Drv, C, _Deadline, Max, Size, Out, Err) when Size > Max ->
    kill(Drv, C),
    done(output_limit, Out, Err);
more(Drv, C, Deadline, Max, Size, Out, Err) ->
    loop(Drv, C, Deadline, Max, Size, Out, Err).

done(Exit, Out, Err) ->
    #{exit => Exit,
      stdout => iolist_to_binary(lists:reverse(Out)),
      stderr => iolist_to_binary(lists:reverse(Err))}.

%% Killing the namespace's init ends everything in it.
kill(Drv, [Init | _]) -> catch alcove:kill(Drv, [], Init, sigkill).

%% -- Helpers ---------------------------------------------------------------------

%% Path exists inside Root, following symlinks as the chrooted run would.
exists_in(_Root, _Path, 0) -> false;
exists_in(Root, Path, Hops) ->
    Host = filename:join(Root, string:trim(Path, leading, "/")),
    case file:read_link(Host) of
        {ok, Target} ->
            Next = case filename:pathtype(Target) of
                absolute -> Target;
                _ -> filename:join(filename:dirname(Path), Target)
            end,
            exists_in(Root, Next, Hops - 1);
        {error, _} ->
            filelib:is_regular(Host)
    end.

%% The port program by absolute path (alcove's default is relative to the
%% code path, which may be relative to a cwd).
drv_opts() ->
    [{progname, filename:absname(filename:join(code:priv_dir(alcove), "alcove"))}].

now_ms() -> erlang:monotonic_time(millisecond).

%% hardware_detector.erl
%%
%% Probes the local machine for GPU VRAM, system RAM, and CPU cores.
%% Results are cached for ?CACHE_TTL_MS milliseconds to avoid hammering
%% nvidia-smi on every model-selection call.
%%
%% Detection strategy (in order, first success wins):
%%   GPU VRAM  - nvidia-smi    /sys/class/drm (AMD)    unknown
%%   RAM       - /proc/meminfo    sysctl (macOS)
%%   CPU cores - /proc/cpuinfo    sysctl (macOS)    erlang:system_info
-module(hardware_detector).
-include("local_runtime.hrl").
-behaviour(gen_server).

-export([start_link/0, get_profile/0, refresh/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-include_lib("agents/include/agent_logging.hrl").

-define(SERVER,        ?MODULE).
-define(CACHE_TTL_MS,  60_000).   %% re-probe every 60 s


-record(state, {
    profile :: #hw{} | undefined
}).

%%=============================================================================
%% Public API
%%=============================================================================

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

%% Returns the cached (or freshly probed) hardware profile.
-spec get_profile() -> #hw{}.
get_profile() ->
    gen_server:call(?SERVER, get_profile).

%% Force a fresh probe, bypassing the cache.
-spec refresh() -> #hw{}.
refresh() ->
    gen_server:call(?SERVER, refresh).

%%=============================================================================
%% gen_server
%%=============================================================================

init([]) ->
    Profile = probe(),
    ?LOG_INFO("[HW] Profile: GPU=~p (~p MiB VRAM), RAM=~p MiB, Cores=~p",
              [Profile#hw.gpu_name, Profile#hw.vram_mb,
               Profile#hw.ram_mb,   Profile#hw.cpu_cores]),
    {ok, #state{profile = Profile}}.

handle_call(get_profile, _From, #state{profile = P} = State) ->
    Now = erlang:monotonic_time(millisecond),
    case P =/= undefined andalso (Now - P#hw.probed_at) < ?CACHE_TTL_MS of
        true  -> {reply, P, State};
        false ->
            Fresh = probe(),
            {reply, Fresh, State#state{profile = Fresh}}
    end;

handle_call(refresh, _From, State) ->
    Fresh = probe(),
    {reply, Fresh, State#state{profile = Fresh}};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast(_Msg, State) -> {noreply, State}.
handle_info(_Msg, State) -> {noreply, State}.
terminate(_,_)            -> ok.
code_change(_,S,_)        -> {ok, S}.

%%=============================================================================
%% Probing
%%=============================================================================

-spec probe() -> #hw{}.
probe() ->
    {VramMb, GpuName} = detect_gpu(),
    RamMb             = detect_ram(),
    Cores             = detect_cores(),
    #hw{
        vram_mb   = VramMb,
        ram_mb    = RamMb,
        cpu_cores = Cores,
        gpu_name  = GpuName,
        has_gpu   = VramMb =/= unknown andalso VramMb > 0,
        probed_at = erlang:monotonic_time(millisecond)
    }.

%% Returns {VramMb, GpuName} | {unknown, none}
detect_gpu() ->
    case nvidia_smi() of
        {ok, V, N} -> {V, N};
        error ->
            case amd_drm() of
                {ok, V} -> {V, <<"AMD GPU">>};
                error   -> {unknown, none}
            end
    end.

nvidia_smi() ->
    Cmd = "nvidia-smi --query-gpu=memory.total,name --format=csv,noheader,nounits 2>/dev/null",
    case string:tokens(string:trim(os:cmd(Cmd)), ",\n") of
        [MbStr, Name | _] ->
            case string:to_integer(string:trim(MbStr)) of
                {V, _} when V > 0 ->
                    {ok, V, list_to_binary(string:trim(Name))};
                _ -> error
            end;
        _ -> error
    end.

amd_drm() ->
    %% Try reading VRAM from sysfs (AMD ROCm / amdgpu driver)
    Paths = filelib:wildcard("/sys/class/drm/card*/device/mem_info_vram_total"),
    case Paths of
        [Path | _] ->
            case file:read_file(Path) of
                {ok, Bin} ->
                    Bytes = string:trim(binary_to_list(Bin)),
                    case string:to_integer(Bytes) of
                        {V, _} when V > 0 -> {ok, V div 1048576};
                        _                 -> error
                    end;
                _ -> error
            end;
        [] -> error
    end.

detect_ram() ->
    case file:read_file("/proc/meminfo") of
        {ok, Bin} ->
            Lines = string:tokens(binary_to_list(Bin), "\n"),
            case lists:dropwhile(fun(L) -> string:prefix(L, "MemTotal:") =:= nomatch end, Lines) of
                [Line | _] ->
                    [_, KbStr | _] = string:tokens(Line, " "),
                    case string:to_integer(KbStr) of
                        {Kb, _} -> Kb div 1024;
                        _       -> unknown
                    end;
                [] ->
                    sysctl_ram()
            end;
        _ ->
            sysctl_ram()
    end.

sysctl_ram() ->
    Out = string:trim(os:cmd("sysctl -n hw.memsize 2>/dev/null")),
    case string:to_integer(Out) of
        {Bytes, _} when Bytes > 0 -> Bytes div 1048576;
        _                         -> unknown
    end.

detect_cores() ->
    case file:read_file("/proc/cpuinfo") of
        {ok, Bin} ->
            Lines   = string:tokens(binary_to_list(Bin), "\n"),
            Procs   = [L || L <- Lines, string:prefix(L, "processor") =/= nomatch],
            max(1, length(Procs));
        _ ->
            Out = string:trim(os:cmd("sysctl -n hw.logicalcpu 2>/dev/null")),
            case string:to_integer(Out) of
                {N, _} when N > 0 -> N;
                _                 -> erlang:system_info(logical_processors)
            end
    end.

%%% sandbox_manager.erl
%%% Code runs for eagent: who runs what, how many at once, and the
%%% persistent sandboxes whose work directory outlives one run. Each run is
%%% confined by sandbox_runner in its own process.
%%%
%%% At start it checks the runtime root and makes one confined probe; if
%%% either fails, runs answer {error, {sandbox_unavailable, Why}} (info/0
%%% says why). Nothing ever runs unconfined.
%%%
%%% Work directories are <root>/work/<id>; <root>/work itself is root-owned
%%% 1733 (built into the image), so a run cannot list the others' and ids
%%% are random.
%%%
%%% Events (created / running / done / timeout / destroyed) go to the
%%% processes registered with register_subscriber/1 (the /sandbox page's
%%% websocket) as {sandbox_event, JSON}. There is no MQTT interface: code
%%% runs only through eagent's authenticated web API and the calls below.
-module(sandbox_manager).
-behaviour(gen_server).

-include("sandbox.hrl").

-export([start_link/0]).
-export([create/2, create/3, execute/3, execute/4, destroy/1, get_status/1, list/0,
         list_for_agent/1, register_subscriber/1, unregister_subscriber/1, info/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(SERVER, ?MODULE).
-define(KEEP_DONE_MS, 300_000).         %% finished one-shot runs stay listed this long
-define(TICK_MS, 60_000).
-define(SHOWN_OUTPUT, 65536).           %% output kept in the status of a run

-record(state, {
    status   :: ok | {unavailable, term()} | disabled,
    root     :: string(),
    langs    = [] :: [atom()],
    max      :: pos_integer(),
    idle_ms  :: pos_integer(),
    boxes    = #{} :: #{binary() => #sandbox{}},
    running  = #{} :: #{reference() => {binary(), gen_server:from(), pid()}},
    subs     = #{} :: #{pid() => reference()}
}).

%% -- API ------------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

%% A persistent sandbox: its work directory (files the code writes) is kept
%% between runs (execute/4 with #{sandbox_id => Id}) until destroy/1 or
%% idle_ms without a run.
-spec create(binary(), atom() | binary()) -> {ok, binary()} | {error, term()}.
create(AgentId, Lang) -> create(AgentId, Lang, #{}).

-spec create(binary(), atom() | binary(), map()) -> {ok, binary()} | {error, term()}.
create(AgentId, Lang, Opts) ->
    gen_server:call(?SERVER, {create, AgentId, Lang, Opts}, 15_000).

%% Run Code. Opts: limits => #{...} (capped by max_limits), sandbox_id => Id
%% (run in that persistent sandbox). Results, kept from the original API:
%%   {ok, Stdout}             exit status 0
%%   {exit, Status, Output}   another exit status; stdout then stderr
%%   {error, timeout | {killed, Signal} | output_limit | busy | ...}
-spec execute(binary(), atom() | binary(), binary()) -> term().
execute(AgentId, Lang, Code) -> execute(AgentId, Lang, Code, #{}).

-spec execute(binary(), atom() | binary(), binary(), map()) -> term().
execute(AgentId, Lang, Code, Opts) ->
    Wall = maps:get(wall_time_ms, limits(maps:get(limits, Opts, #{})), 60_000),
    R = gen_server:call(?SERVER, {execute, AgentId, Lang, Code, Opts}, Wall + 15_000),
    Result = case R of {ok, _} -> ok; {exit, _, _} -> exit; {error, E} when is_atom(E) -> E; _ -> error end,
    catch eagent_metrics:inc(eagent_sandbox_runs_total, [{result, Result}]),
    R.

-spec destroy(binary()) -> ok.
destroy(Id) -> gen_server:cast(?SERVER, {destroy, Id}).

-spec get_status(binary()) -> {ok, map()} | {error, not_found}.
get_status(Id) -> gen_server:call(?SERVER, {status, Id}).

-spec list() -> [map()].
list() -> gen_server:call(?SERVER, list).

-spec list_for_agent(binary()) -> [map()].
list_for_agent(AgentId) -> [S || #{agent_id := A} = S <- list(), A =:= AgentId].

-spec register_subscriber(pid()) -> ok.
register_subscriber(Pid) -> gen_server:cast(?SERVER, {subscribe, Pid}).

-spec unregister_subscriber(pid()) -> ok.
unregister_subscriber(Pid) -> gen_server:cast(?SERVER, {unsubscribe, Pid}).

%% Whether runs are possible here, why not, and which languages.
-spec info() -> map().
info() -> gen_server:call(?SERVER, info).

%% -- gen_server -------------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    Root = case os:getenv("SANDBOX_ROOT") of
        V when is_list(V), V =/= "" -> V;
        _ -> application:get_env(sandbox, root, "/opt/sandbox/root")
    end,
    Enabled = case os:getenv("SANDBOX_ENABLED") of
        "false" -> false;
        _ -> application:get_env(sandbox, enabled, true)
    end,
    S0 = #state{root = Root,
                max = application:get_env(sandbox, max_running, 8),
                idle_ms = application:get_env(sandbox, idle_ms, 1_800_000)},
    S = case Enabled of
        false -> S0#state{status = disabled};
        true  -> check(S0)
    end,
    case S#state.status of
        ok -> logger:notice("[sandbox] ready: ~s, languages ~p", [Root, S#state.langs]);
        St -> logger:notice("[sandbox] code runs off: ~p", [St])
    end,
    erlang:send_after(?TICK_MS, self(), tick),
    {ok, S}.

handle_call(info, _From, S) ->
    {reply, #{status => status_bin(S#state.status), languages => S#state.langs,
              running => map_size(S#state.running), max_running => S#state.max,
              limits => limits(#{}), max_limits => application:get_env(sandbox, max_limits, #{})}, S};
handle_call({create, AgentId, Lang0, Opts}, _From, S) ->
    case usable(S, Lang0) of
        {ok, Lang} ->
            case new_box(S, AgentId, Lang, true, Opts) of
                {ok, Box} ->
                    event(S, <<"sandbox_created">>, Box, #{}),
                    {reply, {ok, Box#sandbox.id}, put_box(S, Box)};
                Err ->
                    {reply, Err, S}
            end;
        Err ->
            {reply, Err, S}
    end;
handle_call({execute, AgentId, Lang0, Code, Opts}, From, S) ->
    case {usable(S, Lang0), map_size(S#state.running) >= S#state.max} of
        {{ok, _}, true} ->
            {reply, {error, busy}, S};
        {{ok, Lang}, false} ->
            case box_for(S, AgentId, Lang, Opts) of
                {ok, Box} -> start_run(S, Box, Code, Opts, From);
                Err -> {reply, Err, S}
            end;
        {Err, _} ->
            {reply, Err, S}
    end;
handle_call({status, Id}, _From, S) ->
    case maps:find(Id, S#state.boxes) of
        {ok, Box} -> {reply, {ok, to_map(Box)}, S};
        error -> {reply, {error, not_found}, S}
    end;
handle_call(list, _From, S) ->
    {reply, [to_map(B) || B <- maps:values(S#state.boxes)], S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast({destroy, Id}, S) ->
    {noreply, remove_box(S, Id)};
handle_cast({subscribe, Pid}, #state{subs = Subs} = S) ->
    case maps:is_key(Pid, Subs) of
        true -> {noreply, S};
        false -> {noreply, S#state{subs = Subs#{Pid => erlang:monitor(process, Pid)}}}
    end;
handle_cast({unsubscribe, Pid}, #state{subs = Subs} = S) ->
    case maps:take(Pid, Subs) of
        {Ref, Rest} -> erlang:demonitor(Ref, [flush]), {noreply, S#state{subs = Rest}};
        error -> {noreply, S}
    end;
handle_cast(_Msg, S) ->
    {noreply, S}.

%% A run finished (its process exits with the result).
handle_info({'DOWN', Ref, process, _, Result}, #state{running = Running} = S)
  when is_map_key(Ref, Running) ->
    {{Id, From, _}, Rest} = maps:take(Ref, Running),
    gen_server:reply(From, reply_of(Result)),
    S1 = S#state{running = Rest},
    case maps:find(Id, S1#state.boxes) of
        {ok, Box} ->
            Box1 = finish(Box, Result),
            event(S1, case Result of #{exit := timeout} -> <<"sandbox_timeout">>; _ -> <<"sandbox_done">> end,
                  Box1, #{exit_code => Box1#sandbox.exit_code, output => clip(output_of(Box1))}),
            case Box1#sandbox.persistent of
                true -> {noreply, put_box(S1, Box1)};
                false ->
                    remove_dir(S1, Id),
                    {noreply, put_box(S1, Box1#sandbox{work = undefined})}
            end;
        error ->
            {noreply, S1}
    end;
handle_info({'DOWN', Ref, process, Pid, _}, #state{subs = Subs} = S) ->
    case maps:find(Pid, Subs) of
        {ok, Ref} -> {noreply, S#state{subs = maps:remove(Pid, Subs)}};
        _ -> {noreply, S}
    end;
handle_info(tick, S) ->
    Now = ts(),
    Old = [Id || {Id, B} <- maps:to_list(S#state.boxes), not busy(S, Id), expired(B, Now, S)],
    erlang:send_after(?TICK_MS, self(), tick),
    {noreply, lists:foldl(fun(Id, Acc) -> remove_box(Acc, Id) end, S, Old)};
handle_info({'EXIT', _, _}, S) ->
    {noreply, S};
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, S) ->
    [remove_dir(S, Id) || Id <- maps:keys(S#state.boxes)],
    ok.

code_change(_OldVsn, S, _Extra) -> {ok, S}.

%% -- Runs ----------------------------------------------------------------------------

start_run(S, Box, Code, Opts, From) ->
    #sandbox{id = Id, lang = Lang} = Box,
    {_, Ext} = maps:get(Lang, sandbox_runner:runtimes()),
    File = "main" ++ Ext,
    case file:write_file(filename:join(Box#sandbox.work, File), source(Lang, Code)) of
        ok ->
            Spec = #{root => S#state.root, dir => "/work/" ++ binary_to_list(Id), lang => Lang,
                     file => File, limits => limits(maps:get(limits, Opts, #{}))},
            {Pid, Ref} = spawn_monitor(fun() -> exit(sandbox_runner:run(Spec)) end),
            Box1 = Box#sandbox{state = running, started_at = ts(), finished_at = undefined,
                               exit_code = undefined, stdout = <<>>, stderr = <<>>,
                               resource_limits = maps:get(limits, Spec)},
            event(S, <<"sandbox_running">>, Box1, #{lang => atom_to_binary(Lang)}),
            {noreply, put_box(S#state{running = (S#state.running)#{Ref => {Id, From, Pid}}}, Box1)};
        {error, Why} ->
            {reply, {error, {write_failed, Why}}, S}
    end.

%% escript always skips the first line (meant for "#!").
source(erlang, <<"#!", _/binary>> = Code) -> Code;
source(erlang, Code) -> <<"#!/usr/bin/env escript\n", Code/binary>>;
source(_, Code) -> Code.

reply_of(#{exit := {status, 0}, stdout := Out}) -> {ok, Out};
reply_of(#{exit := {status, N}, stdout := Out, stderr := Err}) -> {exit, N, <<Out/binary, Err/binary>>};
reply_of(#{exit := {signal, Sig}}) -> {error, {killed, Sig}};
reply_of(#{exit := timeout}) -> {error, timeout};
reply_of(#{exit := output_limit}) -> {error, output_limit};
reply_of({error, _} = E) -> E;
reply_of(Other) -> {error, {runner_crashed, Other}}.

finish(Box, #{exit := Exit, stdout := Out, stderr := Err}) ->
    Box#sandbox{state = case Exit of {status, 0} -> done; _ -> error end,
                exit_code = case Exit of {status, N} -> N; _ -> null end,
                stdout = clip(Out), stderr = clip(Err), finished_at = ts(), last_exit = Exit};
finish(Box, Other) ->
    Box#sandbox{state = error, stderr = clip(to_bin(Other)), finished_at = ts(), last_exit = error}.

%% -- Boxes ---------------------------------------------------------------------------

box_for(S, AgentId, Lang, #{sandbox_id := Id}) ->
    case maps:find(Id, S#state.boxes) of
        {ok, #sandbox{persistent = true, work = W} = B} when W =/= undefined ->
            case busy(S, Id) of
                true -> {error, sandbox_busy};
                false -> {ok, B#sandbox{lang = Lang, agent_id = AgentId}}
            end;
        _ -> {error, {not_found, Id}}
    end;
box_for(S, AgentId, Lang, Opts) ->
    new_box(S, AgentId, Lang, false, Opts).

new_box(S, AgentId, Lang, Persistent, Opts) ->
    Id = binary:encode_hex(crypto:strong_rand_bytes(12), lowercase),
    Work = filename:join([S#state.root, "work", binary_to_list(Id)]),
    case file:make_dir(Work) of
        ok ->
            {ok, #sandbox{id = Id, agent_id = AgentId, lang = Lang, work = Work, state = ready,
                          persistent = Persistent, created_at = ts(),
                          resource_limits = limits(maps:get(limits, Opts, #{}))}};
        {error, Why} ->
            {error, {work_dir, Why}}
    end.

put_box(S, #sandbox{id = Id} = B) -> S#state{boxes = (S#state.boxes)#{Id => B}}.

remove_box(S, Id) ->
    case maps:take(Id, S#state.boxes) of
        {B, Rest} ->
            %% the runner's driver is linked to it: ending the runner ends the run
            [exit(P, kill) || {I, _, P} <- maps:values(S#state.running), I =:= Id],
            remove_dir(S, Id),
            event(S, <<"sandbox_destroyed">>, B, #{}),
            S#state{boxes = Rest};
        error ->
            S
    end.

remove_dir(#state{root = Root}, Id) ->
    case re:run(Id, <<"^[0-9a-f]{24}$">>) of
        {match, _} -> _ = file:del_dir_r(filename:join([Root, "work", binary_to_list(Id)])), ok;
        nomatch -> ok
    end.

busy(S, Id) -> lists:any(fun({I, _, _}) -> I =:= Id end, maps:values(S#state.running)).

expired(#sandbox{persistent = true, created_at = C, finished_at = F}, Now, S) ->
    Now - max(C, case F of undefined -> 0; _ -> F end) > S#state.idle_ms;
expired(#sandbox{finished_at = F}, Now, _S) ->
    is_integer(F) andalso Now - F > ?KEEP_DONE_MS.

%% -- Checks and limits -------------------------------------------------------------

check(S) ->
    Root = S#state.root,
    Work = filename:join(Root, "work"),
    case {filelib:is_dir(Root), sandbox_runner:available(Root), filelib:is_dir(Work)} of
        {false, _, _} -> S#state{status = {unavailable, {no_root, list_to_binary(Root)}}};
        {_, [], _} -> S#state{status = {unavailable, no_runtimes}};
        {_, _, false} -> S#state{status = {unavailable, {no_work_dir, list_to_binary(Work)}}};
        {true, Langs, true} ->
            case sandbox_runner:probe(Root) of
                ok -> S#state{status = ok, langs = Langs};
                {error, Why} -> S#state{status = {unavailable, {cannot_confine, Why}}, langs = Langs}
            end
    end.

usable(#state{status = ok, langs = Langs}, Lang0) ->
    case lang(Lang0) of
        {ok, L} ->
            case lists:member(L, Langs) of
                true -> {ok, L};
                false -> {error, {language_not_installed, atom_to_binary(L)}}
            end;
        error ->
            {error, {unknown_language, to_bin(Lang0)}}
    end;
usable(#state{status = disabled}, _) -> {error, sandbox_disabled};
usable(#state{status = St}, _) -> {error, {sandbox_unavailable, status_detail(St)}}.

lang(L) when is_atom(L) -> lang(atom_to_binary(L));
lang(B) when is_binary(B) ->
    case [K || K <- maps:keys(sandbox_runner:runtimes()), atom_to_binary(K) =:= B] of
        [K] -> {ok, K};
        [] -> case B of <<"sh">> -> {ok, shell}; <<"py">> -> {ok, python}; _ -> error end
    end;
lang(_) -> error.

%% Requested limits over the defaults, each capped by max_limits.
limits(Req) ->
    Def = application:get_env(sandbox, default_limits, #{}),
    Max = application:get_env(sandbox, max_limits, #{}),
    maps:map(fun(K, V) ->
                 R = case maps:get(K, Req, maps:get(atom_to_binary(K), Req, V)) of
                     N when is_integer(N), N > 0 -> N;
                     _ -> V
                 end,
                 min(R, maps:get(K, Max, R))
             end, Def).

status_bin(ok) -> <<"ok">>;
status_bin(disabled) -> <<"disabled">>;
status_bin(St) -> status_detail(St).

status_detail({unavailable, {no_root, Root}}) ->
    %% from source there is no runtime root unless one was made
    <<"unavailable: no sandbox runtime root at ", Root/binary, ". It comes with eagent's Docker image; when eagent "
      "runs from source, make one with `make sandbox-root` (needs Docker; run.sh then uses it), or point SANDBOX_ROOT "
      "at one.">>;
status_detail({unavailable, {cannot_confine, Why}}) ->
    %% e.g. Ubuntu 24.04: AppArmor gives unprivileged user namespaces no rights
    iolist_to_binary([<<"unavailable: this host does not let eagent confine code runs (">>,
                      io_lib:format("~0p", [Why]),
                      <<"). eagent's Docker image can; from source, the host must allow eagent's user to create user "
                        "namespaces: on Ubuntu 24.04 an AppArmor profile for Erlang's beam.smp with 'userns,' "
                        "(see the README, Sandbox).">>]);
status_detail({unavailable, Why}) -> iolist_to_binary(io_lib:format("unavailable: ~0p", [Why]));
status_detail(Other) -> to_bin(Other).

%% -- Events and views --------------------------------------------------------------

event(#state{subs = Subs}, Type, #sandbox{id = Id, agent_id = A}, Data) when map_size(Subs) > 0 ->
    Json = jsx:encode(maps:merge(#{type => Type, sandbox_id => Id, agent_id => A, ts => ts()}, Data)),
    [P ! {sandbox_event, Json} || P <- maps:keys(Subs)],
    ok;
event(_, _, _, _) -> ok.

to_map(#sandbox{} = B) ->
    #{sandbox_id => B#sandbox.id, agent_id => B#sandbox.agent_id,
      lang => atom_to_binary(B#sandbox.lang), state => atom_to_binary(B#sandbox.state),
      persistent => B#sandbox.persistent, created_at => B#sandbox.created_at,
      started_at => null_if_undefined(B#sandbox.started_at),
      finished_at => null_if_undefined(B#sandbox.finished_at),
      exit_code => null_if_undefined(B#sandbox.exit_code),
      exit => exit_bin(B#sandbox.last_exit),
      output => B#sandbox.stdout, error => B#sandbox.stderr,
      limits => B#sandbox.resource_limits}.

output_of(#sandbox{stdout = O, stderr = E}) -> <<O/binary, E/binary>>.

exit_bin(undefined) -> null;
exit_bin({status, N}) -> iolist_to_binary(io_lib:format("exit ~b", [N]));
exit_bin({signal, S}) -> iolist_to_binary(io_lib:format("killed by ~s", [S]));
exit_bin(timeout) -> <<"wall-time limit">>;
exit_bin(output_limit) -> <<"output limit">>;
exit_bin(error) -> <<"error">>.

clip(B) when byte_size(B) =< ?SHOWN_OUTPUT -> B;
clip(B) -> <<(binary:part(B, 0, ?SHOWN_OUTPUT))/binary, "\n[output clipped]">>.

null_if_undefined(undefined) -> null;
null_if_undefined(V) -> V.

ts() -> erlang:system_time(millisecond).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A);
to_bin(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

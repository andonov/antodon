%% ese_model.erl
%% The gate every language-model call goes through (specification §7.9).
%%
%% A model is scarce: a DGX Spark answers a few requests per second, and one
%% anomaly across a large swarm could ask it thousands of questions at once.
%% So:
%%   - MOD-001: every caller passes the answer it will use without a model
%%     (its no-model path). The gate returns it, with the reason, whenever the
%%     model is not used: budget spent, queue full, deadline passed, model
%%     failed, or a level with no budget (satellites).
%%   - MOD-002: each hierarchy level has a budget, from the app env
%%     model_budget: calls per simulated minute (a token bucket refilled by
%%     simulation time, so it means the same at any speed of the run) and
%%     calls at once. A request waits in a bounded queue until a call slot is
%%     free, but no longer than its wall-clock deadline.
%%   - DET-002: every outcome is recorded, model answers with the model, its
%%     version and the request's hash, no-model answers with their reason, in
%%     the disk_log at the app env model_log. With model_mode = replay the gate
%%     answers only from that record, by the request's key, and never calls a
%%     model: a replay sees exactly what the recorded run saw.
%%
%% Asynchronous: ask/5 returns at once, and the caller gets
%% {model_result, Ref, Result} with Result #{path => model | no_model | replayed,
%% reason, answer, model, request_hash, key, level}.
%%
%% The model itself is the app env model_backend:
%%   {fake, DelayMs}   answers after DelayMs with a text derived from the
%%                     request (tests and benchmarks, never a real model)
%%   {module, M}       the domain's own model: M:model_call(Request) -> {Answer, ModelName},
%%                     Request #{key, prompt, sim_ns, level, ...}, run in a worker of its own;
%%                     a crash is the no-model path (model_failed)
-module(ese_model).
-behaviour(gen_server).

-export([start_link/0, ask/5, stats/0, budget/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(LOG, ese_model_log).

%% Per level: calls per simulated minute, calls at once, queue length.
%% The levels a domain needs no say in: an entity asks no model; a cluster manager may (its
%% incidents). Every other level is the domain's own, as model_budget names it (the
%% satellites: plane, shell, constellation); a level it does not name has no budget.
-define(DEFAULT_BUDGET, #{entity => #{per_sim_minute => 0, concurrent => 0, queue => 0},
                          cluster => #{per_sim_minute => 60, concurrent => 4, queue => 200}}).
-define(NO_BUDGET, #{per_sim_minute => 0, concurrent => 0, queue => 0}).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Req: #{key (unique, deterministic), prompt, sim_ns, deadline_ms (wall, from now)}.
%% NoModel: the answer used without a model.
ask(Level, #{key := _, prompt := _, sim_ns := _} = Req, NoModel, ReplyTo, Ref) ->
    gen_server:cast(?MODULE, {ask, Level, Req#{asked_ms => now_ms()}, NoModel, ReplyTo, Ref}).

stats() -> gen_server:call(?MODULE, stats).

budget(Level) -> maps:get(Level, budgets(), ?NO_BUDGET).

%% The defaults, with model_budget's levels over them: a level the domain names is taken as
%% it gives it (a partial one completed from the default, or from no budget).
budgets() ->
    Over = application:get_env(ese, model_budget, #{}),
    maps:fold(fun(L, B, Acc) -> Acc#{L => maps:merge(maps:get(L, Acc, ?NO_BUDGET), B)} end, ?DEFAULT_BUDGET, Over).

%% -- gen_server ---------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    Mode = application:get_env(ese, model_mode, live),
    Log = case application:get_env(ese, model_log) of
        {ok, File} ->
            ok = filelib:ensure_dir(File),
            {ok, _} = disk_log:open([{name, ?LOG}, {file, File}, {type, halt}, {format, internal}]),
            ?LOG;
        undefined -> undefined
    end,
    Replay = case {Mode, Log} of
        {replay, undefined} -> error(replay_needs_model_log);
        {replay, _} -> read_all(Log);
        _ -> #{}
    end,
    {ok, #{mode => Mode, log => Log, replay => Replay, backend => application:get_env(ese, model_backend, {fake, 1000}),
           levels => #{}, workers => #{}, stats => #{}}}.

handle_call(stats, _From, #{stats := St, levels := Lv} = S) ->
    {reply, maps:map(fun(L, X) -> X#{queued_now => queue:len(maps:get(queue, maps:get(L, Lv, #{queue => queue:new()})))} end, St), S}.

handle_cast({ask, Level, #{key := Key} = Req, NoModel, ReplyTo, Ref}, #{mode := replay, replay := R} = S) ->
    Res = case maps:find(Key, R) of
        {ok, Recorded} -> Recorded#{path => replayed, recorded_path => maps:get(path, Recorded)};
        error -> result(Req, Level, no_model, not_recorded, NoModel, null)
    end,
    ReplyTo ! {model_result, Ref, Res},
    {noreply, count(Level, maps:get(path, Res), maps:get(reason, Res, null), S)};
handle_cast({ask, Level, Req, NoModel, ReplyTo, Ref}, S) ->
    #{sim_ns := Now} = Req,
    B = budget(Level),
    L0 = level(Level, S),
    L1 = refill(L0, Now, B),
    S1 = count(Level, asked, null, S),
    Job = {Req, NoModel, ReplyTo, Ref},
    if
        map_get(per_sim_minute, B) =:= 0 ->
            {noreply, done(Level, Job, no_model, no_budget_at_level, null, put_level(Level, L1, S1))};
        map_get(tokens, L1) < 1 ->
            {noreply, done(Level, Job, no_model, budget_exhausted, null, put_level(Level, L1, S1))};
        true ->
            L2 = L1#{tokens := map_get(tokens, L1) - 1},
            case queue:len(map_get(queue, L2)) >= map_get(queue, B) andalso map_get(running, L2) >= map_get(concurrent, B) of
                true -> {noreply, done(Level, Job, no_model, queue_full, null, put_level(Level, L2, S1))};
                false -> {noreply, run(Level, put_level(Level, L2#{queue := queue:in(Job, map_get(queue, L2))}, S1))}
            end
    end;
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info({answer, Pid, Answer, Model}, #{workers := W} = S) ->
    case maps:take(Pid, W) of
        {{Level, Job}, W1} ->
            S1 = free(Level, S#{workers := W1}),
            {noreply, run(Level, done(Level, Job, model, null, {Answer, Model}, S1))};
        error -> {noreply, S}
    end;
handle_info({'EXIT', Pid, Reason}, #{workers := W} = S) when Reason =/= normal ->
    case maps:take(Pid, W) of
        {{Level, Job}, W1} ->
            S1 = free(Level, S#{workers := W1}),
            {noreply, run(Level, done(Level, Job, no_model, model_failed, null, S1))};
        error -> {noreply, S}
    end;
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, #{log := undefined}) -> ok;
terminate(_Reason, #{log := L}) -> disk_log:close(L).

%% -- queue and calls ------------------------------------------------------------

%% Start queued calls while a slot is free; a request past its deadline takes
%% the no-model path instead of a slot.
run(Level, S) ->
    B = budget(Level),
    L = level(Level, S),
    case map_get(running, L) < map_get(concurrent, B) of
        false -> S;
        true ->
            case queue:out(map_get(queue, L)) of
                {empty, _} -> S;
                {{value, {Req, _, _, _} = Job}, Q} ->
                    S1 = put_level(Level, L#{queue := Q}, S),
                    case now_ms() - maps:get(asked_ms, Req) > maps:get(deadline_ms, Req, 60_000) of
                        true -> run(Level, done(Level, Job, no_model, deadline_passed, null, S1));
                        false ->
                            Self = self(),
                            Backend = maps:get(backend, S1),
                            Pid = spawn_link(fun() -> {A, M} = call(Backend, Req#{level => Level}), Self ! {answer, self(), A, M} end),
                            S2 = put_level(Level, (level(Level, S1))#{running := map_get(running, L) + 1}, S1),
                            run(Level, S2#{workers := (maps:get(workers, S2))#{Pid => {Level, Job}}})
                    end
            end
    end.

free(Level, S) ->
    L = level(Level, S),
    put_level(Level, L#{running := max(0, map_get(running, L) - 1)}, S).

call({module, M}, Req) ->
    {Answer, Model} = M:model_call(Req),
    {Answer, Model};
call({fake, Delay}, #{prompt := P}) ->
    timer:sleep(Delay),
    H = binary:encode_hex(crypto:hash(sha256, P), lowercase),
    {<<"Analysis (fake model): ", (binary:part(H, 0, 12))/binary>>, <<"fake-model-1">>}.

%% Answer the caller, record the outcome, count it.
done(Level, {Req, NoModel, ReplyTo, Ref}, Path, Reason, Model, S) ->
    Res = case Model of
        {Answer, M} -> result(Req, Level, Path, Reason, Answer, M);
        null -> result(Req, Level, Path, Reason, NoModel, null)
    end,
    record(Res, S),
    ReplyTo ! {model_result, Ref, Res},
    S1 = count(Level, Path, Reason, S),
    case Path of
        model -> note_latency(Level, now_ms() - maps:get(asked_ms, Req), S1);
        _ -> S1
    end.

result(#{key := Key, prompt := P, sim_ns := T}, Level, Path, Reason, Answer, Model) ->
    #{key => Key, level => Level, path => Path, reason => Reason, answer => Answer, model => Model,
      request_hash => binary:encode_hex(crypto:hash(sha256, P), lowercase), sim_ns => T}.

record(_Res, #{log := undefined}) -> ok;
record(Res, #{log := L}) -> disk_log:log(L, Res).

read_all(Log) -> read_all(Log, start, #{}).
read_all(Log, Cont, Acc) ->
    case disk_log:chunk(Log, Cont) of
        eof -> Acc;
        {Cont1, Terms} -> read_all(Log, Cont1, lists:foldl(fun(#{key := K} = T, A) -> A#{K => T} end, Acc, Terms))
    end.

%% -- budget --------------------------------------------------------------------

level(Level, #{levels := Lv}) ->
    maps:get(Level, Lv, #{tokens => float(map_get(per_sim_minute, budget(Level))), last_ns => undefined,
                          running => 0, queue => queue:new()}).

put_level(Level, L, #{levels := Lv} = S) -> S#{levels := Lv#{Level => L}}.

%% Tokens come back with simulation time, up to one minute's worth.
refill(#{last_ns := undefined} = L, Now, _B) -> L#{last_ns := Now};
refill(#{last_ns := Last, tokens := T} = L, Now, #{per_sim_minute := Rate}) when Now > Last ->
    L#{tokens := min(float(Rate), T + Rate * (Now - Last) / 60.0e9), last_ns := Now};
refill(L, _, _) -> L.

count(Level, Path, Reason, #{stats := St} = S) ->
    X = maps:get(Level, St, #{}),
    K = case Reason of null -> Path; _ -> {Path, Reason} end,
    X1 = X#{K => maps:get(K, X, 0) + 1},
    S#{stats := St#{Level => X1}}.

note_latency(Level, Ms, #{stats := St} = S) ->
    X = maps:get(Level, St, #{}),
    S#{stats := St#{Level => X#{model_ms_max => max(Ms, maps:get(model_ms_max, X, 0)),
                                model_ms_sum => Ms + maps:get(model_ms_sum, X, 0)}}}.

now_ms() -> erlang:monotonic_time(millisecond).

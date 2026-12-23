%%% stem_status_tracker.erl
%%% ETS-backed gen_server that tracks the STEM 8-phase pipeline
%%% status for every agent that has run at least one task.
%%%
%%% Pipeline phases (in order):
%%%   perceive  adapt  skill_match  reason  plan  execute  learn  respond
%%%
%%% For each agent we store:
%%%   - Current phase and its state (idle | running | done | error)
%%%   - Per-phase timing and result summary
%%%   - Task history (last N completions)
%%%   - Aggregate stats: total tasks, success rate, avg duration
%%%
%%% Push model:
%%%   Any process can subscribe (register_subscriber/1).
%%%   On every phase event the tracker pushes:
%%%     {stem_status_update, AgentId, StatusMap}
%%%   to all subscribers - Nova WS handlers and MQTT bridge both subscribe.
-module(stem_status_tracker).
-behaviour(gen_server).

-export([start_link/0]).
-export([
    %% Called by the stem pipeline proxy
    record_event/3,
    %% Queries
    get_status/1,
    get_all_status/0,
    get_history/2,
    %% Subscription for push delivery
    register_subscriber/1,
    unregister_subscriber/1
]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).

-define(SERVER,       ?MODULE).
-define(STATUS_TAB,   stem_agent_status).
-define(HISTORY_TAB,  stem_agent_history).
-define(SUB_TAB,      stem_status_subscribers).
-define(MAX_HISTORY,  50).

-define(PHASES, [perceive, adapt, skill_match, reason, plan, execute, learn, respond]).

-record(state, {dir = undefined :: string() | undefined, dirty = false :: boolean()}).
-define(SAVE_EVERY_MS, 30_000).

%% -- Public API ------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

%% Record a pipeline event for an agent.
%% AgentId: binary id
%% EventType: phase_start | phase_done | response | error
%% Data: map with phase, result, etc.
-spec record_event(binary(), atom(), map()) -> ok.
record_event(AgentId, EventType, Data) ->
    gen_server:cast(?SERVER, {event, AgentId, EventType, Data}).

%% Get current STEM status for one agent.
-spec get_status(binary()) -> {ok, map()} | {error, not_found}.
get_status(AgentId) ->
    case ets:lookup(?STATUS_TAB, AgentId) of
        [{_, Status}] -> {ok, Status};
        []            -> {error, not_found}
    end.

%% Get status for all agents that have been seen.
-spec get_all_status() -> [map()].
get_all_status() ->
    [Status || {_, Status} <- ets:tab2list(?STATUS_TAB)].

%% Get task history for one agent (last N entries).
-spec get_history(binary(), pos_integer()) -> [map()].
get_history(AgentId, N) ->
    case ets:lookup(?HISTORY_TAB, AgentId) of
        [{_, History}] -> lists:sublist(History, N);
        []             -> []
    end.

%% Subscribe to real-time push updates.
-spec register_subscriber(pid()) -> ok.
register_subscriber(Pid) ->
    gen_server:cast(?SERVER, {subscribe, Pid}).

-spec unregister_subscriber(pid()) -> ok.
unregister_subscriber(Pid) ->
    gen_server:cast(?SERVER, {unsubscribe, Pid}).

%% -- gen_server ------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),            %% so terminate/2 saves
    %% status and history survive a restart (eagent's store, or files in the
    %% stats directory); subscribers don't
    Dir = case catch eagent_stats:dir() of
        D when is_list(D) -> ets_snapshot:usable_dir(D);
        _ -> undefined
    end,
    [ets_snapshot:restore(T, Dir, fun() -> ets:new(T, [named_table, public, set]) end)
     || T <- [?STATUS_TAB, ?HISTORY_TAB]],
    ets:new(?SUB_TAB,     [named_table, public, set]),
    erlang:send_after(?SAVE_EVERY_MS, self(), save),
    logger:info("[stem_status_tracker] Started"),
    {ok, #state{dir = Dir}}.

handle_call(_Req, _From, State) ->
    {reply, ok, State}.

handle_cast({event, AgentId, EventType, Data}, State) ->
    handle_event(AgentId, EventType, Data),
    {noreply, State#state{dirty = true}};

handle_cast({subscribe, Pid}, State) ->
    erlang:monitor(process, Pid),
    ets:insert(?SUB_TAB, {Pid, erlang:system_time(millisecond)}),
    {noreply, State};

handle_cast({unsubscribe, Pid}, State) ->
    ets:delete(?SUB_TAB, Pid),
    {noreply, State};

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(save, State) ->
    erlang:send_after(?SAVE_EVERY_MS, self(), save),
    {noreply, save(State)};
handle_info({'DOWN', _Ref, process, Pid, _Reason}, State) ->
    ets:delete(?SUB_TAB, Pid),
    {noreply, State};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, State) -> _ = save(State#state{dirty = true}), ok.

save(#state{dirty = false} = S) -> S;
save(#state{dir = Dir} = S) ->
    _ = catch ets_snapshot:save([?STATUS_TAB, ?HISTORY_TAB], Dir),
    S#state{dirty = false}.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% -- Internal: event handling ----------------------------------------------

handle_event(AgentId, phase_start, #{phase := Phase} = _Data) ->
    Status0 = get_or_create(AgentId),
    Now    = erlang:system_time(millisecond),
    %% a new task: its own start time and fresh phases (the start time used to
    %% be set once, so every "duration" was the time since the agent was first
    %% seen, and an earlier task's phases stayed on show)
    Status = case Phase of
        perceive -> Status0#{task_started_at => Now, phases => empty_phases(), last_error => null};
        _ -> Status0
    end,
    PhaseKey = phase_to_bin(Phase),
    Phases = maps:get(phases, Status),
    UpdatedPhases = Phases#{
        PhaseKey => #{
            state      => <<"running">>,
            started_at => Now,
            duration_ms => null,
            result      => null
        }
    },
    NewStatus = Status#{
        current_phase => PhaseKey,
        pipeline_state => <<"running">>,
        last_activity  => Now,
        phases => UpdatedPhases
    },
    store_status(AgentId, NewStatus),
    push(AgentId, NewStatus);

handle_event(AgentId, phase_done, #{phase := Phase} = Data) ->
    Status = get_or_create(AgentId),
    Now    = erlang:system_time(millisecond),
    PhaseKey = phase_to_bin(Phase),
    Phases   = maps:get(phases, Status),
    PhaseSt  = maps:get(PhaseKey, Phases, #{}),
    StartedAt = maps:get(started_at, PhaseSt, Now),
    Result    = maps:get(result, Data, #{}),
    UpdatedPhases = Phases#{
        PhaseKey => PhaseSt#{
            state       => <<"done">>,
            duration_ms => Now - StartedAt,
            result      => truncate(Result),
            done_at     => Now
        }
    },
    NewStatus = Status#{
        last_activity  => Now,
        phases => UpdatedPhases
    },
    store_status(AgentId, NewStatus),
    push(AgentId, NewStatus);

handle_event(AgentId, response, Data) ->
    Status   = get_or_create(AgentId),
    Now      = erlang:system_time(millisecond),
    TaskStart = maps:get(task_started_at, Status, Now),
    DurMs    = Now - TaskStart,
    Success  = maps:get(success, Data, true),
    %% Update aggregate stats
    Total    = maps:get(total_tasks, Status, 0) + 1,
    Successes = maps:get(successful_tasks, Status, 0) + (if Success -> 1; true -> 0 end),
    TotalMs  = maps:get(total_duration_ms, Status, 0) + DurMs,
    NewStatus = Status#{
        pipeline_state   => <<"idle">>,
        current_phase    => <<"done">>,
        last_activity    => Now,
        total_tasks      => Total,
        successful_tasks => Successes,
        total_duration_ms => TotalMs,
        avg_duration_ms  => TotalMs div max(1, Total),
        success_rate     => round(Successes / max(1, Total) * 100),
        last_task_duration_ms => DurMs,
        last_task_success => Success
    },
    store_status(AgentId, NewStatus),
    %% Append to history
    append_history(AgentId, #{
        task_id    => maps:get(task_id, Data, <<"unknown">>),
        ts         => Now,
        success    => Success,
        duration_ms => DurMs,
        phases     => maps:get(phases, NewStatus)
    }),
    push(AgentId, NewStatus);

handle_event(AgentId, error, Data) ->
    Status   = get_or_create(AgentId),
    Now      = erlang:system_time(millisecond),
    ErrMsg   = maps:get(error, Data, <<"unknown error">>),
    NewStatus = Status#{
        pipeline_state => <<"error">>,
        last_activity  => Now,
        last_error     => to_bin(ErrMsg)
    },
    store_status(AgentId, NewStatus),
    push(AgentId, NewStatus);

handle_event(_AgentId, _EventType, _Data) ->
    ok.

%% -- Internal helpers ------------------------------------------------------

get_or_create(AgentId) ->
    case ets:lookup(?STATUS_TAB, AgentId) of
        [{_, S}] -> S;
        [] ->
            Now = erlang:system_time(millisecond),
            #{
                agent_id         => AgentId,
                pipeline_state   => <<"idle">>,
                current_phase    => <<"none">>,
                phases           => empty_phases(),
                total_tasks      => 0,
                successful_tasks => 0,
                total_duration_ms => 0,
                avg_duration_ms  => 0,
                success_rate     => 0,
                last_activity    => Now,
                task_started_at  => Now,
                last_error       => null,
                last_task_duration_ms => null,
                last_task_success => null
            }
    end.

empty_phases() ->
    maps:from_list([{phase_to_bin(P), #{state => <<"idle">>,
                                        duration_ms => null,
                                        result => null}}
                    || P <- ?PHASES]).

store_status(AgentId, Status) ->
    ets:insert(?STATUS_TAB, {AgentId, Status}).

append_history(AgentId, Entry) ->
    History = case ets:lookup(?HISTORY_TAB, AgentId) of
        [{_, H}] -> H;
        []       -> []
    end,
    New = [Entry | lists:sublist(History, ?MAX_HISTORY - 1)],
    ets:insert(?HISTORY_TAB, {AgentId, New}).

push(AgentId, Status) ->
    Msg = {stem_status_update, AgentId, Status},
    ets:foldl(fun({Pid, _}, _) ->
        Pid ! Msg, ok
    end, ok, ?SUB_TAB).

phase_to_bin(P) when is_atom(P)   -> erlang:atom_to_binary(P, utf8);
phase_to_bin(B) when is_binary(B) -> B.

%% Truncate large results to avoid bloating the status map
truncate(Map) when is_map(Map), map_size(Map) > 20 ->
    maps:with(lists:sublist(maps:keys(Map), 20), Map);
truncate(L) when is_list(L), length(L) > 10 ->
    lists:sublist(L, 10);
truncate(Other) -> Other.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A)   -> erlang:atom_to_binary(A, utf8);
to_bin(T)                   -> list_to_binary(io_lib:format("~p", [T])).

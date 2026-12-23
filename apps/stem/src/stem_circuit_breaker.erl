%%% stem_circuit_breaker.erl - circuit breaker gen_statem
%%%
%%% States: closed (normal)  open (failing)  half_open (probing)  closed
%%%
%%% Usage:
%%%   stem_circuit_breaker:allow(execution)        allow | deny
%%%   stem_circuit_breaker:record_failure(execution)
%%%   stem_circuit_breaker:record_success(execution)

-module(stem_circuit_breaker).
-behaviour(gen_statem).

-export([start_link/1, allow/1, record_failure/1, record_success/1, status/1]).
-export([init/1, callback_mode/0, closed/3, open/3, half_open/3,
         terminate/3, code_change/4]).

-define(OPEN_TIMEOUT_MS, 10_000).  %% 10 s before probing

-record(state, {
    name         :: atom(),
    threshold    :: non_neg_integer(),
    failure_count :: non_neg_integer(),
    success_count :: non_neg_integer()
}).

%% -- Public API ------------------------------------------------------------

start_link(Name) ->
    gen_statem:start_link({local, cb_name(Name)}, ?MODULE, [Name], []).

allow(Name) ->
    gen_statem:call(cb_name(Name), allow, 1000).

record_failure(Name) ->
    gen_statem:cast(cb_name(Name), failure).

record_success(Name) ->
    gen_statem:cast(cb_name(Name), success).

status(Name) ->
    gen_statem:call(cb_name(Name), status, 1000).

%% -- gen_statem callbacks ---------------------------------------------------

callback_mode() -> state_functions.

init([Name]) ->
    Threshold = application:get_env(stem, circuit_breaker_threshold, 3),
    {ok, closed, #state{
        name          = Name,
        threshold     = Threshold,
        failure_count = 0,
        success_count = 0
    }}.

%% -- State: closed (normal operation) -------------------------------------

closed({call, From}, allow, _State) ->
    {keep_state_and_data, [{reply, From, allow}]};

closed(cast, failure, State) ->
    NewState = State#state{failure_count = State#state.failure_count + 1},
    case NewState#state.failure_count >= NewState#state.threshold of
        true ->
            logger:warning("Circuit breaker [~p] OPEN after ~p failures",
                          [State#state.name, NewState#state.failure_count]),
            {next_state, open, NewState#state{success_count = 0},
             [{state_timeout, ?OPEN_TIMEOUT_MS, probe}]};
        false ->
            {keep_state, NewState}
    end;

closed(cast, success, State) ->
    {keep_state, State#state{failure_count = 0, success_count = 0}};

closed({call, From}, status, State) ->
    {keep_state_and_data, [{reply, From, #{
        state         => closed,
        failure_count => State#state.failure_count,
        threshold     => State#state.threshold
    }}]};

closed(_, _, _) -> keep_state_and_data.

%% -- State: open (rejecting all requests) ---------------------------------

open({call, From}, allow, _State) ->
    {keep_state_and_data, [{reply, From, deny}]};

open(state_timeout, probe, State) ->
    logger:info("Circuit breaker [~p] HALF-OPEN - probing", [State#state.name]),
    {next_state, half_open, State#state{failure_count = 0, success_count = 0}};

open({call, From}, status, _State) ->
    {keep_state_and_data, [{reply, From, #{
        state    => open,
        timeout  => ?OPEN_TIMEOUT_MS
    }}]};

open(cast, _, _) -> keep_state_and_data;
open(_, _, _)    -> keep_state_and_data.

%% -- State: half_open (one trial request allowed) -------------------------

half_open({call, From}, allow, _State) ->
    {keep_state_and_data, [{reply, From, allow}]};

half_open(cast, success, State) ->
    logger:info("Circuit breaker [~p] CLOSED - probe succeeded", [State#state.name]),
    {next_state, closed, State#state{failure_count = 0, success_count = 0}};

half_open(cast, failure, State) ->
    logger:warning("Circuit breaker [~p] re-OPEN - probe failed", [State#state.name]),
    {next_state, open, State,
     [{state_timeout, ?OPEN_TIMEOUT_MS, probe}]};

half_open({call, From}, status, State) ->
    {keep_state_and_data, [{reply, From, #{
        state         => half_open,
        failure_count => State#state.failure_count
    }}]};

half_open(_, _, _) -> keep_state_and_data.

terminate(_Reason, _State, _Data) -> ok.
code_change(_Vsn, State, Data, _Extra) -> {ok, State, Data}.

%% -- Helpers ---------------------------------------------------------------

cb_name(Name) ->
    list_to_atom("cb_" ++ atom_to_list(Name)).

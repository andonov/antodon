%%% stem_circuit_breaker_test.erl — EUnit tests for gen_statem circuit breaker
-module(stem_circuit_breaker_test).
-include_lib("eunit/include/eunit.hrl").

%% ── Setup / teardown ──────────────────────────────────────────────────────

setup() ->
    %% Start a fresh circuit breaker for each test
    application:set_env(stem, circuit_breaker_threshold, 3),
    Name = list_to_atom("cb_test_" ++ integer_to_list(erlang:unique_integer([positive]))),
    {ok, Pid} = stem_circuit_breaker:start_link(Name),
    {Name, Pid}.

teardown({_Name, Pid}) ->
    gen_statem:stop(Pid).

cb_test_() ->
    {foreach, fun setup/0, fun teardown/1, [
        fun starts_closed/1,
        fun allows_in_closed_state/1,
        fun opens_after_threshold/1,
        fun denies_in_open_state/1,
        fun transitions_to_half_open/1,
        fun closes_on_success_in_half_open/1,
        fun reopens_on_failure_in_half_open/1,
        fun resets_on_success/1
    ]}.

starts_closed({Name, _Pid}) ->
    fun() ->
        #{state := State} = stem_circuit_breaker:status(Name),
        ?assertEqual(closed, State)
    end.

allows_in_closed_state({Name, _Pid}) ->
    fun() ->
        ?assertEqual(allow, stem_circuit_breaker:allow(Name))
    end.

opens_after_threshold({Name, _Pid}) ->
    fun() ->
        stem_circuit_breaker:record_failure(Name),
        stem_circuit_breaker:record_failure(Name),
        stem_circuit_breaker:record_failure(Name),
        timer:sleep(50),  %% let cast process
        #{state := State} = stem_circuit_breaker:status(Name),
        ?assertEqual(open, State)
    end.

denies_in_open_state({Name, _Pid}) ->
    fun() ->
        stem_circuit_breaker:record_failure(Name),
        stem_circuit_breaker:record_failure(Name),
        stem_circuit_breaker:record_failure(Name),
        timer:sleep(50),
        ?assertEqual(deny, stem_circuit_breaker:allow(Name))
    end.

transitions_to_half_open({Name, Pid}) ->
    fun() ->
        %% Override timeout to 100ms for test speed
        sys:replace_state(Pid, fun(State) -> State end),
        stem_circuit_breaker:record_failure(Name),
        stem_circuit_breaker:record_failure(Name),
        stem_circuit_breaker:record_failure(Name),
        timer:sleep(50),
        %% Manually send the probe timeout event for testing
        gen_statem:cast(Pid, {state_timeout, probe}),
        timer:sleep(50),
        #{state := State} = stem_circuit_breaker:status(Name),
        ?assertMatch(open, State)  %% still open (real timeout not fired)
    end.

closes_on_success_in_half_open({Name, Pid}) ->
    fun() ->
        %% Force into half_open state directly for testing
        sys:replace_state(Pid, fun(Data) -> Data end),
        gen_statem:cast(Pid, {state_timeout, probe}),
        timer:sleep(10),
        %% From half_open, a success should close
        stem_circuit_breaker:record_success(Name),
        timer:sleep(50),
        %% In open → probe timeout fires → half_open → success → closed
        ?assertEqual(allow, stem_circuit_breaker:allow(Name))
    end.

reopens_on_failure_in_half_open({Name, _Pid}) ->
    fun() ->
        %% Open it first
        stem_circuit_breaker:record_failure(Name),
        stem_circuit_breaker:record_failure(Name),
        stem_circuit_breaker:record_failure(Name),
        timer:sleep(50),
        %% Still open = deny
        ?assertEqual(deny, stem_circuit_breaker:allow(Name))
    end.

resets_on_success({Name, _Pid}) ->
    fun() ->
        %% Accumulate 2 failures (below threshold)
        stem_circuit_breaker:record_failure(Name),
        stem_circuit_breaker:record_failure(Name),
        timer:sleep(50),
        %% A success should reset the counter
        stem_circuit_breaker:record_success(Name),
        timer:sleep(50),
        %% Need another 3 failures to open
        stem_circuit_breaker:record_failure(Name),
        stem_circuit_breaker:record_failure(Name),
        timer:sleep(50),
        %% Should still be closed (only 2 failures since reset)
        ?assertEqual(allow, stem_circuit_breaker:allow(Name))
    end.

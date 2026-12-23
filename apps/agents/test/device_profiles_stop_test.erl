-module(device_profiles_stop_test).
-include_lib("eunit/include/eunit.hrl").

%% Stopping a busy agent never blocks the caller: the agent is stopped within
%% about 5 s even while it sits in a long call (it is killed then).
-behaviour(gen_server).
-export([init/1, handle_call/3, handle_cast/2]).

init([]) -> {ok, #{}}.
handle_call(block, _From, S) -> timer:sleep(60_000), {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

busy_agent_test_() ->
    {timeout, 30, fun() ->
        {ok, Pid} = gen_server:start(?MODULE, [], []),
        spawn(fun() -> catch gen_server:call(Pid, block, infinity) end),
        timer:sleep(100),
        T0 = erlang:monotonic_time(millisecond),
        ok = device_profiles:stop_in_background(Pid),
        ?assert(erlang:monotonic_time(millisecond) - T0 < 100),        %% returns at once
        Ref = monitor(process, Pid),
        receive {'DOWN', Ref, process, Pid, _} -> ok after 8000 -> error(still_alive) end,
        ?assertNot(is_process_alive(Pid))
    end}.

idle_agent_test() ->
    {ok, Pid} = gen_server:start(?MODULE, [], []),
    Ref = monitor(process, Pid),
    ok = device_profiles:stop_in_background(Pid),
    receive {'DOWN', Ref, process, Pid, Why} -> ?assertEqual(shutdown, Why) after 2000 -> error(not_stopped) end.

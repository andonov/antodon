%%% sandbox_examples.erl
%%% Runnable sandbox examples (the /sandbox page and /api/v2/sandbox/examples).
%%%
%%% Examples:
%%%   1.  hello_erlang      - basic Erlang escript in sandbox
%%%   2.  hello_python      - Python3 in sandbox
%%%   3.  hello_shell       - shell script in sandbox
%%%   4.  fibonacci_race    - concurrent Erlang processes computing fib
%%%   5.  security_probe    - verify isolation: network, filesystem, PIDs
%%%   6.  resource_limits   - hit memory/CPU limits intentionally
%%%   7.  agent_codegen     - agent generates code, sandbox executes it
%%%   8.  multi_lang        - same algorithm in 3 languages, compare output
%%%   9.  persistent_sandbox - create sandbox, run multiple snippets, destroy
%%%   10. pipeline_test     - stdout of one execution feeds next (chain)
-module(sandbox_examples).

-export([list/0, run/1, run/2]).

%% -- Catalogue -------------------------------------------------------------

-spec list() -> [map()].
list() ->
    [
        #{
            id          => <<"hello_erlang">>,
            title       => <<"Hello Erlang Sandbox">>,
            description => <<"Run a simple Erlang escript inside an isolated "
                             "alcove sandbox. Shows basic execution, stdout "
                             "capture, and exit code handling.">>,
            category    => <<"basics">>,
            lang        => <<"erlang">>,
            tags        => [<<"sandbox">>, <<"erlang">>, <<"beginner">>]
        },
        #{
            id          => <<"hello_python">>,
            title       => <<"Hello Python Sandbox">>,
            description => <<"Execute Python3 code in an isolated sandbox. "
                             "Demonstrates language selection and output capture.">>,
            category    => <<"basics">>,
            lang        => <<"python">>,
            tags        => [<<"sandbox">>, <<"python">>, <<"beginner">>]
        },
        #{
            id          => <<"hello_shell">>,
            title       => <<"Hello Shell Sandbox">>,
            description => <<"Run a POSIX shell script. Demonstrates env "
                             "isolation - the sandbox hostname differs from "
                             "the host.">>,
            category    => <<"basics">>,
            lang        => <<"shell">>,
            tags        => [<<"sandbox">>, <<"shell">>, <<"beginner">>]
        },
        #{
            id          => <<"fibonacci_race">>,
            title       => <<"Fibonacci - Concurrent Erlang">>,
            description => <<"Spawn multiple Erlang processes inside the sandbox "
                             "to compute fibonacci numbers in parallel. "
                             "Tests PID-namespace isolation.">>,
            category    => <<"computation">>,
            lang        => <<"erlang">>,
            tags        => [<<"sandbox">>, <<"erlang">>, <<"concurrency">>, <<"intermediate">>]
        },
        #{
            id          => <<"security_probe">>,
            title       => <<"Security Isolation Probe">>,
            description => <<"Verify sandbox isolation: attempt network access, "
                             "read /proc, create files, and list processes. "
                             "All should fail or show only sandbox contents.">>,
            category    => <<"security">>,
            lang        => <<"shell">>,
            tags        => [<<"sandbox">>, <<"security">>, <<"isolation">>, <<"advanced">>]
        },
        #{
            id          => <<"resource_limits">>,
            title       => <<"Resource Limit Enforcement">>,
            description => <<"Intentionally exceed CPU time and process limits "
                             "to verify that rlimit enforcement "
                             "terminates the sandbox correctly.">>,
            category    => <<"security">>,
            lang        => <<"erlang">>,
            tags        => [<<"sandbox">>, <<"limits">>, <<"rlimits">>, <<"advanced">>]
        },
        #{
            id          => <<"agent_codegen">>,
            title       => <<"Agent Generates & Executes Code">>,
            description => <<"An AI agent writes an Erlang function based on a "
                             "prompt, then the sandbox compiles and runs it. "
                             "The full generate, execute, verify loop.">>,
            category    => <<"agent_integration">>,
            lang        => <<"erlang">>,
            tags        => [<<"sandbox">>, <<"agent">>, <<"codegen">>, <<"advanced">>]
        },
        #{
            id          => <<"multi_lang">>,
            title       => <<"Multi-Language Comparison">>,
            description => <<"Run the same prime-sieve algorithm in Erlang, "
                             "Python and Shell. Compare outputs and execution "
                             "times across language runtimes.">>,
            category    => <<"computation">>,
            lang        => <<"multi">>,
            tags        => [<<"sandbox">>, <<"polyglot">>, <<"benchmark">>, <<"intermediate">>]
        },
        #{
            id          => <<"persistent_sandbox">>,
            title       => <<"Persistent Sandbox - Multiple Runs">>,
            description => <<"Create one sandbox, execute three successive "
                             "code snippets sharing the same isolated environment, "
                             "then explicitly destroy it.">>,
            category    => <<"advanced">>,
            lang        => <<"erlang">>,
            tags        => [<<"sandbox">>, <<"lifecycle">>, <<"intermediate">>]
        },
        #{
            id          => <<"pipeline_test">>,
            title       => <<"Execution Pipeline - Chained Sandboxes">>,
            description => <<"Run two sandboxes in sequence: the first generates "
                             "a dataset, the second consumes its output. "
                             "Demonstrates chained sandbox workflows.">>,
            category    => <<"advanced">>,
            lang        => <<"python">>,
            tags        => [<<"sandbox">>, <<"pipeline">>, <<"advanced">>]
        }
    ,
        #{
            id          => <<"self_replica">>,
            title       => <<"System Self-Replication Test">>,
            description => <<"Recreates the complete agents-erl system inside an "
                             "alcove sandbox: agent_registry, agent_instance, "
                             "collaboration, LLM selector, STEM pipeline (8 phases), "
                             "vector store, and collab hub. Runs 22 tests across all "
                             "subsystems and reports full operational status. "
                             "The ultimate sandbox proof-of-concept.">>,
            category    => <<"system">>,
            lang        => <<"erlang">>,
            tags        => [<<"sandbox">>, <<"replica">>, <<"system-test">>,
                            <<"all-subsystems">>, <<"advanced">>]
        }
    ].

%% -- Dispatch --------------------------------------------------------------

-spec run(binary()) -> {ok, map()} | {error, binary()}.
run(Id) -> run(Id, #{}).

-spec run(binary(), map()) -> {ok, map()} | {error, binary()}.
run(<<"hello_erlang">>,      P) -> ex_hello_erlang(P);
run(<<"hello_python">>,      P) -> ex_hello_python(P);
run(<<"hello_shell">>,       P) -> ex_hello_shell(P);
run(<<"fibonacci_race">>,    P) -> ex_fibonacci_race(P);
run(<<"security_probe">>,    P) -> ex_security_probe(P);
run(<<"resource_limits">>,   P) -> ex_resource_limits(P);
run(<<"agent_codegen">>,     P) -> ex_agent_codegen(P);
run(<<"multi_lang">>,        P) -> ex_multi_lang(P);
run(<<"persistent_sandbox">>,P) -> ex_persistent_sandbox(P);
run(<<"pipeline_test">>,     P) -> ex_pipeline_test(P);
run(<<"self_replica">>,     P) -> ex_self_replica(P);
run(Unknown, _) ->
    {error, <<"Unknown sandbox example: ", Unknown/binary>>}.

%% =========================================================================
%% Example implementations
%% =========================================================================

%% -- 1. Hello Erlang -------------------------------------------------------
ex_hello_erlang(_) ->
    T0   = ts(),
    Code = <<"#!/usr/bin/env escript\n"
             "main(_) ->\n"
             "    io:format(\"Hello from Erlang sandbox!~n\"),\n"
             "    io:format(\"Node:    ~p~n\", [node()]),\n"
             "    io:format(\"PID:     ~p~n\", [self()]),\n"
             "    io:format(\"OTP:     ~s~n\", [erlang:system_info(otp_release)]),\n"
             "    io:format(\"Procs:   ~p~n\", [erlang:system_info(process_count)]).\n">>,
    case exec(<<"demo">>, erlang, Code, #{}) of
        {ok, Out} ->
            {ok, #{example => <<"hello_erlang">>, output => Out,
                   duration_ms => ts() - T0, status => <<"ok">>}};
        {exit, N, Out} ->
            {ok, #{example => <<"hello_erlang">>, output => Out, exit_code => N,
                   duration_ms => ts() - T0, status => <<"failed">>}};
        {error, R} -> {error, to_bin(R)}
    end.

%% -- 2. Hello Python -------------------------------------------------------
ex_hello_python(_) ->
    T0   = ts(),
    Code = <<"import sys, os\n"
             "print('Hello from Python sandbox!')\n"
             "print(f'Python: {sys.version.split()[0]}')\n"
             "print(f'PID:    {os.getpid()}')\n"
             "print(f'CWD:    {os.getcwd()}')\n"
             "# Verify network isolation\n"
             "try:\n"
             "    import socket\n"
             "    socket.setdefaulttimeout(1)\n"
             "    socket.create_connection(('8.8.8.8', 53))\n"
             "    print('WARNING: network accessible!')\n"
             "except Exception as e:\n"
             "    print(f'Network isolated: {type(e).__name__}')\n">>,
    case exec(<<"demo">>, python, Code, #{}) of
        {ok, Out} ->
            {ok, #{example => <<"hello_python">>, output => Out,
                   duration_ms => ts() - T0, status => <<"ok">>}};
        {exit, N, Out} ->
            {ok, #{example => <<"hello_python">>, output => Out, exit_code => N,
                   duration_ms => ts() - T0, status => <<"failed">>}};
        {error, R} -> {error, to_bin(R)}
    end.

%% -- 3. Hello Shell --------------------------------------------------------
ex_hello_shell(_) ->
    T0   = ts(),
    Code = <<"#!/bin/sh\n"
             "echo 'Hello from Shell sandbox!'\n"
             "echo \"PID:      $$\"\n"
             "echo \"Hostname: $(hostname 2>/dev/null || echo 'sandboxed')\"\n"
             "echo \"User:     $(id 2>/dev/null || echo 'unknown')\"\n"
             "echo \"Dir:      $(pwd)\"\n"
             "echo \"Files:    $(ls / 2>/dev/null | tr '\\n' ' ')\"\n"
             "# Try network\n"
             "ping -c1 -W1 8.8.8.8 >/dev/null 2>&1 \\\n"
             "    && echo 'WARNING: network up' \\\n"
             "    || echo 'Network isolated (ping failed)'\n">>,
    case exec(<<"demo">>, shell, Code, #{}) of
        {ok, Out} ->
            {ok, #{example => <<"hello_shell">>, output => Out,
                   duration_ms => ts() - T0, status => <<"ok">>}};
        {exit, N, Out} ->
            {ok, #{example => <<"hello_shell">>, output => Out, exit_code => N,
                   duration_ms => ts() - T0, status => <<"failed">>}};
        {error, R} -> {error, to_bin(R)}
    end.

%% -- 4. Fibonacci Race -----------------------------------------------------
ex_fibonacci_race(_) ->
    T0   = ts(),
    Code = <<"#!/usr/bin/env escript\n"
             "fib(0) -> 0;\n"
             "fib(1) -> 1;\n"
             "fib(N) -> fib(N-1) + fib(N-2).\n\n"
             "main(_) ->\n"
             "    Parent = self(),\n"
             "    Inputs = [30, 31, 32, 33, 34],\n"
             "    T0 = erlang:monotonic_time(millisecond),\n"
             "    Pids = [spawn_link(fun() ->\n"
             "        Parent ! {N, fib(N)}\n"
             "    end) || N <- Inputs],\n"
             "    Results = [receive {N, R} -> {N, R} end || _ <- Pids],\n"
             "    T1 = erlang:monotonic_time(millisecond),\n"
             "    Sorted = lists:sort(Results),\n"
             "    [io:format(\"fib(~p) = ~p~n\", [N, R]) || {N, R} <- Sorted],\n"
             "    io:format(\"~p workers, ~p ms~n\",\n"
             "              [length(Inputs), T1 - T0]).\n">>,
    case exec(<<"demo">>, erlang, Code, #{limits => #{cpu_time_sec => 15}}) of
        {ok, Out} ->
            {ok, #{example => <<"fibonacci_race">>, output => Out,
                   duration_ms => ts() - T0, status => <<"ok">>}};
        {exit, N, Out} ->
            {ok, #{example => <<"fibonacci_race">>, output => Out, exit_code => N,
                   duration_ms => ts() - T0, status => <<"failed">>}};
        {error, R} -> {error, to_bin(R)}
    end.

%% -- 5. Security Isolation Probe -------------------------------------------
ex_security_probe(_) ->
    T0   = ts(),
    Code = <<"#!/bin/sh\n"
             "echo '=== Security Isolation Probe ==='\n"
             "echo ''\n"
             "echo '1. Network isolation:'\n"
             "ping -c1 -W1 8.8.8.8 >/dev/null 2>&1 \\\n"
             "  && echo '  FAIL: can reach 8.8.8.8' \\\n"
             "  || echo '  PASS: cannot reach 8.8.8.8'\n"
             "wget -q --timeout=1 http://example.com -O /dev/null 2>&1 \\\n"
             "  && echo '  FAIL: HTTP works' \\\n"
             "  || echo '  PASS: HTTP blocked'\n\n"
             "echo ''\n"
             "echo '2. Filesystem isolation:'\n"
             "ls /etc/passwd >/dev/null 2>&1 \\\n"
             "  && echo \"  /etc/passwd: $(cat /etc/passwd 2>/dev/null | head -1)\" \\\n"
             "  || echo '  PASS: /etc/passwd missing'\n"
             "ls /home >/dev/null 2>&1 \\\n"
             "  && echo \"  /home contents: $(ls /home)\" \\\n"
             "  || echo '  PASS: /home inaccessible'\n\n"
             "echo ''\n"
             "echo '3. Process namespace:'\n"
             "echo \"  Process count: $(ls /proc 2>/dev/null | grep -c '^[0-9]')\"\n"
             "echo \"  My PID: $$\"\n\n"
             "echo ''\n"
             "echo '4. Resource limits:'\n"
             "ulimit -a 2>/dev/null | grep -E 'open files|processes' \\\n"
             "  || echo '  (ulimit not available)'\n"
             "echo ''\n"
             "echo '=== Probe complete ==='\n">>,
    case exec(<<"demo">>, shell, Code, #{limits => #{wall_time_ms => 10000}}) of
        {ok, Out} ->
            {ok, #{example => <<"security_probe">>, output => Out,
                   duration_ms => ts() - T0, status => <<"ok">>}};
        {exit, _, Out} ->
            {ok, #{example => <<"security_probe">>, output => Out,
                   duration_ms => ts() - T0, status => <<"ok">>}};
        {error, R} -> {error, to_bin(R)}
    end.

%% -- 6. Resource Limit Enforcement -----------------------------------------
ex_resource_limits(_) ->
    T0   = ts(),
    %% Tight limits: 256 MB address space (BEAM needs ~200), 3 s CPU, 8 processes
    Limits = #{
        limits => #{
            memory_mb    => 256,
            cpu_time_sec => 3,
            max_procs    => 8,
            wall_time_ms => 5000
        }
    },
    Code = <<"#!/usr/bin/env escript\n"
             "%% This code tries to allocate a lot of memory.\n"
             "%% The sandbox should kill it before it succeeds.\n"
             "main(_) ->\n"
             "    io:format(\"Starting memory allocation test...~n\"),\n"
             "    try\n"
             "        Chunk = binary:copy(<<0>>, 1024 * 1024),  %% 1 MB chunk\n"
             "        Chunks = [binary:copy(Chunk, 32) || _ <- lists:seq(1, 100)],\n"
             "        io:format(\"Allocated ~p MB (should not reach here)~n\",\n"
             "                  [length(Chunks) * 32]),\n"
             "        exit(limit_not_enforced)\n"
             "    catch\n"
             "        _:_ ->\n"
             "            io:format(\"Caught allocation error~n\")\n"
             "    end.\n">>,
    case exec(<<"demo">>, erlang, Code, Limits) of
        {ok, Out} ->
            {ok, #{example => <<"resource_limits">>, output => Out,
                   limits_applied => Limits, duration_ms => ts() - T0,
                   note => <<"Completed within limits">>, status => <<"ok">>}};
        {exit, Code2, Out} ->
            {ok, #{example => <<"resource_limits">>, output => Out,
                   exit_code => Code2, limits_applied => Limits,
                   duration_ms => ts() - T0,
                   note => <<"Terminated by limit enforcement">>,
                   status => <<"enforced">>}};
        {error, timeout} ->
            {ok, #{example => <<"resource_limits">>,
                   limits_applied => Limits, duration_ms => ts() - T0,
                   note => <<"Wall-time limit killed the sandbox">>,
                   status => <<"enforced_timeout">>}};
        {error, R} ->
            {ok, #{example => <<"resource_limits">>, error => to_bin(R),
                   note => <<"Sandbox terminated by OS limit">>,
                   duration_ms => ts() - T0, status => <<"enforced">>}}
    end.

%% -- 7. Agent Generates & Executes Code ------------------------------------
ex_agent_codegen(Params) ->
    T0     = ts(),
    Prompt = maps:get(<<"prompt">>, Params,
        <<"Write a short Erlang escript that computes the sum of squares "
          "from 1 to 10 and prints the result.">>),

    %% Step 1: Agent generates code
    {Source, GeneratedCode} =
        case create_temp_agent(<<"codegen">>) of
            {ok, APid} ->
                SysPrompt = <<"You are an Erlang expert. Write ONLY runnable "
                              "escript code, no explanations. Start with "
                              "#!/usr/bin/env escript on the first line; the entry "
                              "point is main(_) (one argument).">>,
                FullPrompt = <<SysPrompt/binary, "\n\nTask: ", Prompt/binary>>,
                %% agent:chat/2 answers a string, "Error: ..." when the model failed
                Result = case catch agent:chat(APid, FullPrompt) of
                    [_ | _] = S ->
                        case lists:prefix("Error", S) orelse lists:prefix("Unexpected", S) of
                            true  ->
                                logger:warning("[sandbox_examples] codegen model call failed: ~ts",
                                               [secret_redact:redact(unicode:characters_to_binary(S))]),
                                {<<"fallback (model failed)">>, default_codegen_code()};
                            false -> {<<"model">>, extract_code(unicode:characters_to_binary(S))}
                        end;
                    _ -> {<<"fallback (model failed)">>, default_codegen_code()}
                end,
                catch agent_supervisor:stop_agent(APid),
                Result;
            _ ->
                {<<"fallback (no agent)">>, default_codegen_code()}
        end,

    %% Step 2: Execute generated code in sandbox
    T1 = ts(),
    ExecResult = exec(<<"codegen_agent">>, erlang, GeneratedCode, #{}),
    T2 = ts(),

    %% Step 3: Verify output looks correct
    {Status, Output} = case ExecResult of
        {ok, Out}      -> {<<"ok">>, Out};
        {exit, _, Out} -> {<<"failed">>, Out};
        {error, ExecR} -> {<<"error">>, to_bin(ExecR)}
    end,

    {ok, #{
        example          => <<"agent_codegen">>,
        prompt           => Prompt,
        generated_code   => GeneratedCode,
        code_from        => Source,
        execution_output => Output,
        codegen_ms       => T1 - T0,
        execution_ms     => T2 - T1,
        total_ms         => T2 - T0,
        status           => Status
    }}.

%% -- 8. Multi-Language Comparison -----------------------------------------
ex_multi_lang(_) ->
    T0 = ts(),
    %% Prime sieve of Eratosthenes up to 50
    ErlCode = <<"#!/usr/bin/env escript\n"
                "sieve(Max) ->\n"
                "    Arr = array:new(Max+1, {default, true}),\n"
                "    sieve(2, Max, Arr).\n"
                "sieve(I, Max, Arr) when I*I > Max ->\n"
                "    [N || N <- lists:seq(2, Max),\n"
                "          array:get(N, Arr)];\n"
                "sieve(I, Max, Arr) ->\n"
                "    Arr2 = case array:get(I, Arr) of\n"
                "        true ->\n"
                "            lists:foldl(fun(J,A) -> array:set(J,false,A) end,\n"
                "                        Arr,\n"
                "                        lists:seq(I*I, Max, I));\n"
                "        false -> Arr\n"
                "    end,\n"
                "    sieve(I+1, Max, Arr2).\n"
                "main(_) ->\n"
                "    T0 = erlang:monotonic_time(microsecond),\n"
                "    Primes = sieve(100),\n"
                "    T1 = erlang:monotonic_time(microsecond),\n"
                "    io:format(\"Erlang primes up to 100: ~p~n\", [Primes]),\n"
                "    io:format(\"Count: ~p, Time: ~p us~n\",\n"
                "              [length(Primes), T1-T0]).\n">>,

    PyCode = <<"def sieve(n):\n"
               "    is_prime = [True] * (n + 1)\n"
               "    is_prime[0] = is_prime[1] = False\n"
               "    for i in range(2, int(n**0.5) + 1):\n"
               "        if is_prime[i]:\n"
               "            for j in range(i*i, n+1, i):\n"
               "                is_prime[j] = False\n"
               "    return [i for i in range(2, n+1) if is_prime[i]]\n\n"
               "import time\n"
               "t0 = time.perf_counter()\n"
               "primes = sieve(100)\n"
               "t1 = time.perf_counter()\n"
               "print(f'Python primes up to 100: {primes}')\n"
               "print(f'Count: {len(primes)}, Time: {(t1-t0)*1e6:.0f} us')\n">>,

    ShCode = <<"#!/bin/sh\n"
               "# Simple trial division for primes up to 100\n"
               "is_prime() {\n"
               "  n=$1; [ $n -lt 2 ] && return 1\n"
               "  i=2\n"
               "  while [ $((i*i)) -le $n ]; do\n"
               "    [ $((n%i)) -eq 0 ] && return 1\n"
               "    i=$((i+1))\n"
               "  done\n"
               "  return 0\n"
               "}\n"
               "primes=''\n"
               "for n in $(seq 2 100); do\n"
               "  is_prime $n && primes=\"$primes $n\"\n"
               "done\n"
               "count=$(echo $primes | wc -w)\n"
               "echo \"Shell primes up to 100:$primes\"\n"
               "echo \"Count: $count\"\n">>,

    Results = lists:map(fun({Lang, Code}) ->
        T = ts(),
        Out = case exec(<<"demo">>, Lang, Code, #{}) of
            {ok, O}    -> O;
            {exit, _, O} -> O;
            {error, R} -> <<"error: ", (to_bin(R))/binary>>
        end,
        #{lang => erlang:atom_to_binary(Lang, utf8), output => Out, ms => ts() - T}
    end, [{erlang, ErlCode}, {python, PyCode}, {shell, ShCode}]),

    {ok, #{
        example     => <<"multi_lang">>,
        algorithm   => <<"Sieve of Eratosthenes (primes up to 100)">>,
        results     => Results,
        total_ms    => ts() - T0
    }}.

%% -- 9. Persistent Sandbox ------------------------------------------------
ex_persistent_sandbox(_) ->
    T0 = ts(),

    %% Create one sandbox
    {ok, SbId} = sandbox_manager:create(<<"demo">>, erlang, #{}),

    Snippets = [
        {<<"step1">>,
         <<"#!/usr/bin/env escript\n"
           "main(_) ->\n"
           "    io:format(\"Step 1: sandbox ~s ready~n\", [node()]),\n"
           "    io:format(\"Processes: ~p~n\",\n"
           "              [erlang:system_info(process_count)]).\n">>},
        {<<"step2">>,
         <<"#!/usr/bin/env escript\n"
           "main(_) ->\n"
           "    Nums = lists:seq(1, 100),\n"
           "    Sum  = lists:sum(Nums),\n"
           "    io:format(\"Step 2: sum(1..100) = ~p~n\", [Sum]).\n">>},
        {<<"step3">>,
         <<"#!/usr/bin/env escript\n"
           "main(_) ->\n"
           "    io:format(\"Step 3: final check~n\"),\n"
           "    io:format(\"Memory: ~p bytes~n\",\n"
           "              [erlang:memory(total)]).\n">>}
    ],

    StepResults = lists:map(fun({Label, Code}) ->
        T = ts(),
        Out = case exec(<<"demo">>, erlang, Code, #{sandbox_id => SbId}) of
            {ok, O}    -> O;
            {exit, _, O} -> O;
            {error, R} -> <<"error: ", (to_bin(R))/binary>>
        end,
        #{label => Label, output => Out, ms => ts() - T}
    end, Snippets),

    %% Explicitly destroy the sandbox
    sandbox_manager:destroy(SbId),

    {ok, #{
        example    => <<"persistent_sandbox">>,
        sandbox_id => SbId,
        steps      => StepResults,
        total_ms   => ts() - T0,
        note       => <<"Sandbox destroyed after 3 executions">>
    }}.

%% -- 10. Pipeline - Chained Sandboxes -------------------------------------
ex_pipeline_test(_) ->
    T0 = ts(),

    %% Stage 1: Generate a dataset as CSV
    Stage1Code = <<"import math, csv, io\n"
                   "output = io.StringIO()\n"
                   "writer = csv.writer(output)\n"
                   "writer.writerow(['n', 'square', 'cube', 'sqrt'])\n"
                   "for n in range(1, 11):\n"
                   "    writer.writerow([n, n**2, n**3, round(math.sqrt(n), 4)])\n"
                   "print(output.getvalue().strip())\n">>,

    {Stage1Out, Stage1Ms} = timed_exec(<<"pipeline_s1">>, python, Stage1Code, #{}),

    %% Stage 2: Consume the CSV, compute statistics
    Stage2Code = iolist_to_binary([
        <<"import sys, csv, io\n">>,
        <<"data = '''\n">>,
        Stage1Out,
        <<"\n'''\n">>,
        <<"reader = csv.DictReader(io.StringIO(data.strip()))\n">>,
        <<"rows = list(reader)\n">>,
        <<"squares = [int(r['square']) for r in rows]\n">>,
        <<"cubes   = [int(r['cube'])   for r in rows]\n">>,
        <<"print(f'Pipeline stage 2: consumed {len(rows)} rows')\n">>,
        <<"print(f'Sum of squares: {sum(squares)}')\n">>,
        <<"print(f'Sum of cubes:   {sum(cubes)}')\n">>,
        <<"print(f'Max sqrt:       {max(float(r[\"sqrt\"]) for r in rows)}')\n">>
    ]),

    {Stage2Out, Stage2Ms} = timed_exec(<<"pipeline_s2">>, python, Stage2Code, #{}),

    {ok, #{
        example   => <<"pipeline_test">>,
        stage1    => #{output => Stage1Out, ms => Stage1Ms,
                       description => <<"Generate CSV dataset">>},
        stage2    => #{output => Stage2Out, ms => Stage2Ms,
                       description => <<"Compute statistics from stage 1 output">>},
        total_ms  => ts() - T0
    }}.


%% -- 11. System Self-Replication ------------------------------------------
ex_self_replica(Params) ->
    T0 = ts(),
    AgentId = maps:get(<<"agent_id">>, Params, <<"demo">>),

    %% Read the replica escript from priv
    ScriptPath = filename:join([
        code:priv_dir(sandbox),
        "agents_erl_replica.erl"
    ]),

    Code = case file:read_file(ScriptPath) of
        {ok, Bin} -> Bin;
        {error, _} -> default_replica_code()
    end,

    %% Execute with generous limits - it runs 22 tests
    Limits = #{limits => #{
        memory_mb    => 256,
        cpu_time_sec => 120,
        max_procs    => 128,
        wall_time_ms => 90000
    }},

    case exec(AgentId, erlang, Code, Limits) of
        {ok, Output} ->
            %% Parse the test report from output
            Report = parse_report(Output),
            {ok, #{
                example     => <<"self_replica">>,
                output      => Output,
                report      => Report,
                duration_ms => ts() - T0,
                status      => maps:get(status, Report, <<"unknown">>)
            }};
        {exit, Code2, Output} ->
            {ok, #{
                example     => <<"self_replica">>,
                output      => Output,
                exit_code   => Code2,
                duration_ms => ts() - T0,
                status      => case Code2 of 0 -> <<"ok">>; _ -> <<"failed">> end
            }};
        {error, timeout} ->
            {error, <<"Replica test suite timed out (90s)">>};
        {error, R} ->
            {error, to_bin(R)}
    end.

parse_report(Output) ->
    Lines = binary:split(Output, <<"\n">>, [global]),
    %% Find total/passed/failed counts
    Passed = extract_count(Lines, <<"Passed: ">>),
    Failed = extract_count(Lines, <<"Failed: ">>),
    Total  = extract_count(Lines, <<"Total: ">>),
    Status = case Failed of
        0 -> <<"REPLICA FULLY OPERATIONAL">>;
        _ -> <<"PARTIAL">>
    end,
    #{total => Total, passed => Passed, failed => Failed, status => Status}.

extract_count(Lines, Prefix) ->
    Matches = [L || L <- Lines, binary:match(L, Prefix) =/= nomatch],
    case Matches of
        [Line | _] ->
            %% Extract the number after the prefix
            case re:run(Line, <<"(\\d+)">>, [{capture, [1], binary}]) of
                {match, [N]} -> binary_to_integer(N);
                _            -> 0
            end;
        [] -> 0
    end.

default_replica_code() ->
    %% Minimal fallback if priv file not found
    <<"#!/usr/bin/env escript\n"
      "main(_) ->\n"
      "    io:format(\"agents-erl replica script not found in priv dir.\n\"),\n"
      "    io:format(\"Please ensure apps/sandbox/priv/agents_erl_replica.erl exists.\n\").\n">>.

%% =========================================================================
%% Internal helpers
%% =========================================================================

exec(AgentId, Lang, Code, Opts) ->
    case whereis(sandbox_manager) of
        undefined ->
            {error, <<"sandbox_manager not running - is the sandbox app enabled?">>};
        _ ->
            sandbox_manager:execute(AgentId, Lang, Code, Opts)
    end.

timed_exec(AgentId, Lang, Code, Opts) ->
    T0  = ts(),
    Out = case exec(AgentId, Lang, Code, Opts) of
        {ok, O}    -> O;
        {exit, _, O} -> O;
        {error, R} -> <<"[error] ", (to_bin(R))/binary>>
    end,
    {Out, ts() - T0}.

%% The model is the instances' default (LLM_MODEL).
create_temp_agent(Name) ->
    Opts = #{name => Name,
             system_prompt => <<"You are an expert programmer. Answer with code only.">>,
             tools => []},
    case catch agent_supervisor:start_agent(Opts#{type => ai}) of
        {ok, Pid} -> {ok, Pid};
        _         -> {error, no_agent}
    end.

extract_code(Response) when is_binary(Response) ->
    %% Extract code block if present
    case re:run(Response, <<"```erlang\n(.*?)```">>,
                [{capture, [1], binary}, dotall]) of
        {match, [Code]} -> Code;
        _ ->
            case re:run(Response, <<"```\n(.*?)```">>,
                        [{capture, [1], binary}, dotall]) of
                {match, [Code]} -> Code;
                _               -> Response
            end
    end;
extract_code(Other) -> to_bin(Other).

default_codegen_code() ->
    <<"#!/usr/bin/env escript\n"
      "%% Default: sum of squares 1..10\n"
      "main(_) ->\n"
      "    N = 10,\n"
      "    SumSq = lists:sum([X*X || X <- lists:seq(1, N)]),\n"
      "    io:format(\"Sum of squares 1..~p = ~p~n\", [N, SumSq]).\n">>.

ts() -> erlang:system_time(millisecond).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A)   -> erlang:atom_to_binary(A, utf8);
to_bin(T)                   -> list_to_binary(io_lib:format("~p", [T])).

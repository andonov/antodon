# eAgent, Claude Code and Hermes on the same coding tasks

Can eAgent be the coding agent of FVLLMP's development teams, on a local model? To find out, we gave the same
Erlang tasks to three agents on the same local model, and let one program judge them all. These are the results of
that local comparison, from 2026-11-26 to 2026-11-27.

## How it was run

- **The tasks ("cards"):** eight real changes to eAgent itself, each with a stated acceptance:

  | card | task | kind |
  |---|---|---|
  | t1 | `calculate`: the constant pi and the functions ln and exp | feature |
  | t2 | `agent_instance`: count tool calls in the context estimate | change inside a 1,000-line module |
  | t3 | eunit tests for `vector_compression` (a module of the vector store of the time) | tests for untested code |
  | t4 | jobs: DELETE a finished job | feature across two modules |
  | t5 | `eagent_formal`: clipped messages are always valid UTF-8 | bug |
  | t6 | jobs: cancel a running job | concurrency |
  | t7 | jobs: prune finished jobs on a timer | OTP timers |
  | t8 | `code_mcp`: a timed-out command's whole process group killed | operating-system knowledge |

- **The model:** the same for all three agents, Qwen3-Coder-Next, running locally on FVLLMP. No agent had memory
  injected.
- **The agents:**
  - **eAgent** takes a card through fixed stages: *locate* (where to change), *edit* (one location per request,
    with a fresh context), *check* (run by the program, not judged by the model) and *commit* (by the program). It
    gets up to three fix rounds with the failing output. Its coding tools run in the card's own container, with no
    network.
  - **Claude Code** (Anthropic's CLI) gets the same card and the same rules, in one run, as FVLLMP's development
    teams run it. Its tools are read, edit, write, search, `rebar3`, `git status` and `git diff`.
  - **Hermes** (NousResearch's hermes-agent, commit 818c13be1d) gets the same card and rules, in one run, in its
    own container.
- **The judge is one program, the same for all:** something changed; code changed together with a test; the build
  files untouched (put back if changed); `rebar3 compile`; `rebar3 eunit` of the modules touched.
- **The limit:** 45 minutes per run.
- **Shadow only:** every result was committed on a branch of its own and never merged. A person read the diffs.

## Results

### Round 2: eight cards, three runs per card and agent

| card | eAgent | time | Claude Code | time | Hermes | time |
|---|---|---|---|---|---|---|
| t1 pi, ln, exp | 0 of 3 | 9 min | 3 of 3 | 14 min | 3 of 3 | 11 min |
| t2 tool calls in the context estimate | 1 of 3 | 8 min | 3 of 3 | 14 min | 1 of 3 | 37 min |
| t3 tests for vector_compression | 3 of 3 | 4 min | 3 of 3 | 7 min | 3 of 3 | 3 min |
| t4 DELETE a finished job | 1 of 3 | 10 min | 2 of 3 | 22 min | 3 of 3 | 6 min |
| t5 valid UTF-8 | 1 of 3 | 11 min | 1 of 3 | 45 min | 3 of 3 | 11 min |
| t6 cancel a running job | 1 of 3 | 14 min | 2 of 3 | 25 min | 2 of 3 | 4 min |
| t7 prune on a timer | 2 of 3 | 7 min | 1 of 3 | 25 min | 3 of 3 | 7 min |
| t8 process group killed | 0 of 3 | 12 min | 0 of 3 | 45 min | 0 of 3 | 34 min |
| **all** | **9 of 24** | **226 min** | **15 of 24** | **593 min** | **18 of 24** | **336 min** |

Times are the mean per run; the totals are all runs together.

**Why eAgent did worst here:** its `run` tool could only compile, not run the tests. Each fix round saw the last
80 lines of eunit's log, which often cut the failure off. One fix round answered: "I need to see the test results
to understand what's failing." Claude Code and Hermes ran the tests themselves, again and again.

### Round 3: eAgent with the tools it lacked

Between rounds 2 and 3, eAgent got tools to run its tests and try code (`test`, `eval`, `callers`, `history`,
`os_doc`), and a fix stage that runs the failing tests itself until they pass. Nothing else changed: same model,
same cards, same judge. **Only eAgent was run again;** Claude Code's and Hermes' figures are their round 2 runs.

| card | eAgent, round 3 | time | eAgent, round 2 | Claude Code, round 2 | Hermes, round 2 |
|---|---|---|---|---|---|
| t1 pi, ln, exp | **3 of 3** | 9 min | 0 of 3 | 3 of 3 | 3 of 3 |
| t2 tool calls in the context estimate | **3 of 3** | 10 min | 1 of 3 | 3 of 3 | 1 of 3 |
| t3 tests for vector_compression | 3 of 3 | 4 min | 3 of 3 | 3 of 3 | 3 of 3 |
| t4 DELETE a finished job | **3 of 3** | 15 min | 1 of 3 | 2 of 3 | 3 of 3 |
| t5 valid UTF-8 | 1 of 3 | 9 min | 1 of 3 | 1 of 3 | 3 of 3 |
| t6 cancel a running job | 2 of 3 | 20 min | 1 of 3 | 2 of 3 | 2 of 3 |
| t7 prune on a timer | **3 of 3** | 9 min | 2 of 3 | 1 of 3 | 3 of 3 |
| t8 process group killed | 0 of 3 | 18 min | 0 of 3 | 0 of 3 | 0 of 3 |
| **all** | **18 of 24** | **282 min** | 9 of 24 | 15 of 24 | 18 of 24 |

**eAgent doubled its result, from 9 to 18 of 24.** That's ahead of Claude Code's 15 and level with Hermes' 18, in
about half Claude Code's time (282 minutes against 593) and less than Hermes' (336). In round 3 it made 311 `test`
calls and 185 `eval` calls, beside 715 reads and 233 edits.

### Round 1: five cards, one run each

The first look, with t1 to t5:
- **eAgent:** 3 of 5 passed, both with generic tools (read, search, edit, write, run) and with Erlang tools;
- **Claude Code:** 4 of 5 passed, and ran out of time on the fifth.

The Erlang tools made t2 pass: `outline` and `read_function` found the function in the 1,000-line module in one
call, where the generic `read` (400 lines at most) never reached it.

## What it showed

- **Structure beats freedom on a local model, once the structure has the right tools.** eAgent's program does what
  a smaller model is bad at: it finds the lines, keeps the context small, checks and commits. With tools to run its
  tests and try code, eAgent passed as often as the best free-running agent.
- **eAgent is the fastest,** in every round, and **its failures are clean:** the program never leaves work
  uncommitted or a build broken. With the free-running agents that depends on the model's own discipline.
- **Claude Code's failures were mostly the clock:** 6 of its 9 failed runs in round 2 ran out of the 45 minutes.
- **Hermes was the strongest of the free-running agents,** and the only one to pass t5 every time.
- **The model's knowledge is the limit the tools can't lift.** t8 needs operating-system knowledge (`setsid`,
  killing a process group by its negative pid) and failed for every agent in every run. On t5 the model invented
  Erlang functions that don't exist; checks catch that, but can't cure it.
- **Single runs are noisy.** eAgent passed t1 in round 1 and failed it 3 of 3 times in round 2. Read one run as a
  direction, three as a result.

## What to keep in mind

- **Eight cards, one code base, one model.** It's a local comparison for our own decision, not a general benchmark.
- **Round 3 re-ran eAgent only.** The others' figures are from round 2, on the same cards, model and judge.
- **One of eAgent's tools had a bug in round 3:** with no locale set, `eval` crashed on output containing invalid
  UTF-8. 91 of its 185 `eval` calls failed, mostly on t5, where it mattered most. It has been fixed since; t5 hasn't
  been run again with the fix.
- **The setup matters as much as the agent.** Runs spoiled by the setup (stale dependencies in a card's container,
  a driver bug, the model router refusing a token) were set aside, the cause fixed, and the runs repeated.

The per-run records and the trial's driver are kept with FVLLMP's development-team (L2) tools.

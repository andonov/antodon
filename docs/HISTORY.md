# How eAgent came to be

eAgent wasn't designed as a general agent framework. It grew in three steps, each one driven by what the step before
it needed. It was developed on the infrastructure of the **FVLLMP federation,** a local AI stack where every model
runs on its owners' own hardware, and it is the stack's layer 3 (L3), its owner agents
([FVLLMP.md](FVLLMP.md)).

## 1. An owner agent for a device

It began as an **owner agent for a device**, such as a pump, a vending machine or a reactor. The idea: one long-lived
agent per device, that knows that device the way an experienced engineer does, and stays with it for its whole life.

Such an agent:

- **knows the device's documentation:** its manuals and notes are in a knowledge base it searches, by words and by
  meaning;
- **remembers its history of exploitation:** what was asked, what was done, what happened afterwards;
- **collects its metrics:** readings sent over HTTP or MQTT, each with a unit and a normal range;
- **monitors it by itself:** when a reading leaves its range, an alert opens without calling a model, and the model
  is asked once what is going on;
- **proposes maintenance actions:** what to check, what to change. Anything that would act on the device waits for
  a person's approval.

Its design started from the concepts of the **STEM Agent** paper by Alfred Shen and Aaron Shen
([arXiv:2603.22359](https://arxiv.org/abs/2603.22359)): an eight-phase cognitive pipeline for every request, and
skills that mature like differentiating stem cells. How eAgent follows it today, and where it differs:
[STEM.md](STEM.md).

From the start, the agent **learns from outcomes:** when an answer proves right (the metrics after it, or a person's
verdict), it becomes a procedure. Routine questions are then answered from procedures in milliseconds, without a
model. The model is kept for what needs thinking.

This first version consisted of two projects, agents-erl (the agents) and agentlearn (the learning). agents-erl began
from **[agents.erl](https://github.com/arthurcolle/agents.erl) by Arthur M. Collé**, which gave us agents, tools and
knowledge retrieval in Erlang to build on. Its knowledge base stood on **[ErlVectorDB](https://github.com/Modzer0/Erlvectordb)**
by the ErlVectorDB Contributors. We reworked it for speed and keyword search, and in the end replaced it with a store
of our own, vecstore, which still reads what ErlVectorDB wrote. On 2026-10-20 the two projects
were merged into one Erlang/OTP project, eAgent.

## 2. An owner agent for a software component

The same idea fits a **software component**, such as a service, a simulation manager or an API. So instances got
kinds (`device`, `software`, `component`, `person`). A component's owner agent does what a device's does:

- it **knows the component's documentation** and its history;
- it **monitors the component:** its metrics, its health, and the components it depends on;
- it **creates proposals:** improvements, and new functionality;
- **after its owner approves,** the work goes to a **development team,** which implements it. The agent itself
  doesn't write the code.

This is how eAgent is used for real in **TechUPGRADE** ([digitaltwin.quanterall.com](https://digitaltwin.quanterall.com)),
an engineering project:
- **device owners** for the hardware of a 5 kW reactor and its reactor room (reactors, condenser, evaporator, vacuum
  pump, evacuation valves), for a wind turbine's parts, an autoclave and a solar refrigerator;
- **component owners** for its software: the Scenario Manager, the turbine controller's firmware and the
  turbine's digital twin.

As soon as there were several owners, they needed to work together:
- **an instance can ask another,** when a cause lies outside its own target (`consults`, `depends_on`);
- **teams got their own client tokens,** each limited to its own instances;
- **owners decide on the dashboard,** where approvals wait for them.

## 3. eAgent replaces Hermes and Claude Code

The development teams on FVLLMP were run by two agents:
- **Hermes** for project management;
- **Claude Code's harness** for development and audit.

Both ran on the local model. **They proved too heavy for FVLLMP.** Each is a large general-purpose runtime, built
for a strong cloud model, and gives the model a lot of freedom. On a local model, that freedom showed:
- work was finished but not committed;
- broad changes were judged badly;
- large files were never seen whole.

The owner's decision on 2026-11-26: **eAgent itself becomes the teams' agent.** It's a small Erlang node already
running on the stack, and it gives the model **structure instead of freedom:** the program does what a smaller model
is bad at (finding the right lines, keeping the context small, checking, committing), and the model only edits.

For that, eAgent needed abilities an owner agent never had:

- **A sandbox the agent uses itself.** The isolated code runner, built for the dashboard on
  **[alcove](https://github.com/msantos/alcove) by Michael Santos**, became the agent's `run_code` tool. The agent can try code before it answers:
  - no network, and no access to the host's files;
  - its own user, process and network namespaces;
  - a read-only root, limits, and a seccomp filter.
- **Coding tools,** as an MCP server (`code_mcp`):
  - list, read, search, diff, edit, write, run;
  - for Erlang: an outline, reading and replacing a single function, compiling in memory, eunit and Common Test,
    xref, dialyzer, evaluating an expression, callers, a file's history, and OTP's documentation.
- **Lean 4 proofs.** With `formal_check`, an instance proves the steps of its reasoning with Lean 4 and Mathlib,
  through lean-check ([erlang-lean4](https://github.com/quanterall/erlang-lean4)):
  - it checks a proof the model wrote, or searches for one, or for a counterexample;
  - an answer that claims a proof Lean didn't confirm gets a note saying so.
- **Distribution across machines.** Over Erlang distribution, model calls go to the freer node, and instances to
  the node with the most room.
- **A command-line prompt,** with a load view per node, for working with eAgent from a terminal.

**The measure was a benchmark:** the same Erlang tasks given to all three agents, three runs each, with the same
local model. In round 3, eAgent passed 18 of 24 runs, Claude Code 15, and Hermes 18 (their round 2 runs, on the
same cards). The whole comparison: [BENCHMARK.md](BENCHMARK.md).

## Finally: a small chat, as a courtesy

Last, we added a small ChatGPT-like interface, **as a courtesy to the people who will download the repository and
try it.** One `docker compose up` gives them a private assistant: a chat page, their own documents to ask about, and
a local model. Nothing leaves their computer. It's the quickest way to see eAgent answer, learn from documents and
check its work, without setting up owner agents first.

**We don't need it ourselves.** We use eAgent for our own development, through the owner agents, the coding agent
and the admin dashboard. The chat is an addition for newcomers: it uses only eAgent's read-only tools, learns
nothing from what it's asked, and changes nothing else in eAgent.

eAgent owes its start to the people whose work it builds on; they're named in the README's credits and in
[NOTICE](../NOTICE).

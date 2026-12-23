# Coding agent: eAgent changes a project, the program checks and commits

eAgent as a developer. A card (`card.md`) asks for a change to a small Erlang project (`sample/`, a `tank` module and
its eunit tests). `run_card.py` takes the card through stages, each one an eAgent job:

1. **locate:** where the change goes, as a structured answer;
2. **edit:** each location in a request of its own, with a fresh, small context;
3. **check:** by the program: `rebar3 eunit`, with the failures handed back to the model, at most three times;
4. **commit:** by the program.

The model only reads and edits. It uses eAgent's coding tools (`code_mcp`, built into eAgent's image), which eAgent
starts for this card alone, on `work/<name>` (`task_tools`):

- generic tools: `list`, `read`, `search`, `diff`, `edit`, `write`, `run`;
- Erlang tools: `outline`, `read_function`, `replace_function`, `add_function` and `compile_module`. They work
  function by function, and every change is parsed and compiled at once.

```sh
cd examples/quickstart
docker compose -f compose.yml -f ../coding-agent/compose.yml up -d --build
cd ../coding-agent
./run_card.py card.md --name tank-drain
```

A run, with a coding model (Qwen3-Coder) behind the quickstart's eAgent:

```
plan: src/tank.erl: line 3: add drain_time/3 to the -export() list; src/tank.erl: line 14: insert drain_time/3 ...;
      test/tank_test.erl: line 11: insert drain_time_test/0 ...
edit 1: True
edit 2: True
edit 3: True
check 0: passed

PASSED in 193 s; the change:
 src/tank.erl       | 12 +++++++++++-
 test/tank_test.erl |  9 +++++++++

+%% Minutes to drain Litres (litres) when Outflow litres per minute leave and Inflow enter.
+%% Returns minutes if Outflow > Inflow, otherwise 'never'.
+-spec drain_time(number(), number(), number()) -> float() | atom().
+drain_time(Litres, Outflow, Inflow) when Litres >= 0, Outflow >= 0, Inflow >= 0 ->
+    case Outflow > Inflow of
+        true -> Litres / (Outflow - Inflow);
+        false -> never
+    end.
```

**The model matters.** Coding needs a coding model. Point the quickstart at one with `LLM_BASE_URL` and `LLM_MODEL`
in its `.env`. With the default 3B model on a CPU, the card fails: the model uses the tools, but can't plan the change.

**Isolation.** Here the tools run inside eAgent's own container, on the card's directory only, and a path can't leave
it. For untrusted work, run them per card in a container of their own, with no network and only the card's directory
mounted: `EAGENT_TASK_TOOLS` can start any command, such as `docker run -i ... code_mcp`.

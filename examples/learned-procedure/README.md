# A learned procedure: a routine question answered without the model

An instance answers a routine question with the model once. When a person confirms the answer, eAgent keeps the
model's tool calls as a **procedure**, and answers the same question from it the next time: the same tool calls
replayed, the readings of the moment filled in, **no model, in milliseconds**. A reading outside its normal range
sends the question back to the model, because a routine answer must never hide an abnormal case.

It runs on the [quickstart](../quickstart)'s two containers, so start that first (`docker compose up -d` there).

```sh
cd examples/learned-procedure
./try.sh          # a minute or two: a question, a confirmation, the question again, an abnormal reading
```

- `profile.json`: a water tank's instance, with its level and temperature and their normal ranges.
- `try.sh`: sends the tank's readings (`POST /api/devices/tank-01/metrics`), asks the same question four times, and
  confirms the first answer (`POST /api/v1/instances/tank-01/feedback` with `"helpful": true`).

A run (Qwen3-Coder-Next):

```
== 1. a routine question, the first time: the model reads the metrics and answers
   readings now: level 55 %, temperature 21 °C
   answered by: the model, in 8941 ms
   learned a procedure from it: proc_c7569403c4640d1d
   answer: The tank level is **55%** and the water temperature is **21°C**, both within their normal ranges
           (level_pct: 20–90%, temp_c: 5–40°C).
== 2. the operator confirms the answer: the procedure is trusted
   procedure proc_c7569403c4640d1d: committed, steps: ['device_metrics']
== 3. the same question with new readings: answered without the model
   readings now: level 61 %, temperature 23 °C
   answered by: a learned procedure, no model, in 0 ms
   answer: The tank level is **61%** and the water temperature is **23°C**, both within their normal ranges
           (level_pct: 20–90%, temp_c: 5–40°C).
== 4. a reading outside its normal range (level 96 %, normal 20..90): back to the model
   readings now: level 96 %, temperature 23 °C
   answered by: the model, in 6607 ms
   sent back to the model: a reading outside its normal range
   answer: The current tank level is **96%**, which is **outside the normal range (20–90%)**, indicating the tank
           is nearly full and possibly overfilling. The water temperature is **23°C**, which is within the normal
           range (5–40°C). ...
```

## What happens

1. **The model answers** and its tool calls (here one `device_metrics` read) all succeed, so eAgent keeps them as a
   new procedure. It isn't trusted yet: until it is, the model keeps answering.
2. **A confirmation makes it trusted** (*committed*). A person's "helpful" does it at once; without one, the device's
   readings settling in range after the answer count as a confirmation too. Where an owner approves procedures,
   it also waits for that approval.
3. **The procedure answers:** the same tool calls with the readings of the moment, in the wording of the model's
   answer. No model is called.
4. **Anything abnormal goes back to the model:** a reading outside its normal range, a step that fails. A procedure
   whose answer is marked wrong is retired.

The same question in other words, or with another number ("over the last 45 minutes" instead of 30), matches the
procedure too, by meaning when embeddings are available. How skills mature, and how this compares with the STEM
Agent paper: [docs/STEM.md](../../docs/STEM.md).

**With the quickstart's small model** (Qwen2.5-3B on the CPU), the first answer may not read the metrics with
`device_metrics`. Then there's nothing to learn: only an answer whose tool calls all succeeded becomes a procedure.
Ask again, or use a more capable model.

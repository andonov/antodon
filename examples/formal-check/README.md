# Formal check: claims proved with Lean

[lean-check](https://github.com/quanterall/erlang-lean4) (Apache-2.0) checks Lean 4 proofs with Lean's kernel and
Mathlib, as a service. This example adds it to the [quickstart](../quickstart):

- **lean-check sits on an internal network** shared with eAgent only: no way out, and no port on your machine.
- **It uses its own HTTP front,** with a token from a file.
- **eAgent's `formal_check` tool uses it two ways:**
  - the model gives a theorem with its proof, and Lean checks it;
  - or the model gives only the statement, and lean-check searches for a proof itself (its tactics, `exact?`
    included), or for a counterexample when the statement is false.

  The verdict goes back to the model: valid, or Lean's errors with the goals left open and hints on outdated syntax.

```sh
cd examples/formal-check
./up.sh       # once: lean-check's image from GitHub (Lean, Mathlib: about 12 GB, 10-30 minutes)
```

## 1. lean-check by itself (no model)

`check.sh` posts `.lean` files to lean-check; `prove.sh` gives it a statement to prove. Both run without any model.

```
$ ./check.sh lean-files/*.lean
drain-time.lean          valid    a model of the coding example's drain_time: never drains when outflow <= inflow,
                                  never negative, the card's cases
interlock.lean           valid    a pump/valve interlock: every command keeps every safe state safe
                                  (each of the four states checked; no axioms at all)
interlock-broken.lean    valid    a broken command refuted by its counterexample
units.lean               valid    36 m³/h = 10 L/s, 6000 Wh / 250 W = 24 h, exactly
sorry.lean               invalid  reason: sorry (an unfinished proof never counts)
forbidden.lean           invalid  reason: {forbidden: #eval} (refused before Lean runs it)

$ ./prove.sh "theorem t (n : ℕ) : Even (n * (n + 1))"
valid    proof: by exact Nat.even_mul_succ_self n          (found by exact?, 2 s)
$ ./prove.sh "theorem t (x : ℝ) : x ^ 2 - 6 * x + 10 > 0" "sq_nonneg (x - 3)"
valid    proof: by nlinarith [sq_nonneg (x - 3)]
$ ./prove.sh "theorem t (n : ℕ) : n * n ≠ 4"
invalid  no_proof_found    counterexample: n := 2
```

## 2. An instance that proves its claims

`./try.sh <scenario>` creates an instance with `formal_check` and asks a scenario's questions (`scenarios/*.json`).
It is told to prove every claim that carries weight before stating it, and to quote what was proved.

| scenario | what is proved | lean-check 0.1 | lean-check 0.2.0 |
|---|---|---|---|
| `bounds` | inequalities under conditions | 3 of 3 | 2 of 3 with 1 check each; the third answered without a check, and noted |
| `units` | exact unit conversions | 2 of 3 | **3 of 3**, mostly 1 check each |
| `refute` | false claims refuted with counterexamples | 3 of 3 | 3 of 3 |
| `interlock` | a safety rule over every state of a small state machine | 0 of 2 | **1 of 2**: both commands proved safe; the second question answered rightly but unproven, and noted |
| `algorithm` | properties of a Lean model of an Erlang function | 0 of 1 | 0 of 1: twelve attempts refused, noted |

These runs used Qwen3-Coder-Next. A good answer:

```
== Is it true that for all natural numbers a and b, (a - b) + b = a?
The claim is false. Lean verified the negation: ¬ ∀ (a b : ℕ), (a - b) + b = a. A concrete counterexample is
a = 2, b = 5: (2 - 5) + 5 = 0 + 5 = 5 ≠ 2. So the identity fails whenever b > a, due to truncated subtraction.
```

**Where it falls short:** proofs about functions and types the question defines (the algorithm, parts of the
interlock). The model writes Lean that doesn't elaborate, and lean-check's proof search can't take definitions yet.
The hand-written files above show these properties are provable in about 2 s.

## 3. An answer can't claim what Lean didn't prove

eAgent records each `formal_check` verdict of a request. If an answer claims a proof when every check was refused, or
claims Lean verified it without a single check, eAgent adds a note:

```
(Note: Lean verified none of the statements in this answer: all 12 formal checks were refused. Treat every claim
above as unproven.)
```

The model did write "I have successfully proven…" after twelve refused checks; the note is why such an answer can't
mislead.

**The model matters.** Writing Lean needs a capable model. Point the quickstart at one with `LLM_BASE_URL` and
`LLM_MODEL` in its `.env`; the default 3B model on a CPU is not enough.

**What "valid" means:** Lean proved exactly the stated theorem, from Lean's standard axioms. It doesn't show that the
statement says what was meant. That is why answers quote what was proved, and why each verdict carries the statement
as Lean understood it.

# The learn app's proofs

Lean 4 proofs of the learn app's protocols, checked by lean-check
([erlang-lean4](https://github.com/quanterall/erlang-lean4)), as eAgent's `formal_check` tool uses it.

| File | What it proves | Its Erlang side |
|---|---|---|
| `kstore_protocol.lean` | the store's write protocol: a write answered ok is saved; saved never goes back; an acknowledgement is never taken back; `unsaved` is reported exactly when some write isn't saved; all of it over any sequence of writes and snapshots, failed or not | `learn_kstore_protocol` (the model transcribed), followed by `learn_kstore`; `learn_kstore_protocol_test` runs every sequence of events up to length 8 against the same invariant |

**What is proved, and what is tested:** Lean proves the model. That the Erlang code follows it is tested
(every short sequence), not proved.

**Checked:**
- `./check.sh`, with `LEAN_CHECK_URL` and `LEAN_CHECK_TOKEN_FILE`.
- **20 December 2026:** `kstore_protocol.lean` valid, 5 of 5 theorems, on the standard axioms only (`propext`,
  `Quot.sound`), 4.5 s, on a lean-check server.

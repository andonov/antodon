# FWEM: the concept, and what it would give eAgent

**Status: background for a decision, 20 December 2026.** It explains the idea behind Fast Weight External Memory and
what it would really change for eAgent. The assessment and the plan are in
[agents-verification-memory.md](agents-verification-memory.md) (section 3.3).

**The paper:** Yuan, Wang, Benti, *Fast Weight External Memory* (FWEM),
[arXiv 2612.27029](https://arxiv.org/abs/2612.27029) ([PDF](https://arxiv.org/pdf/2612.27029)). **The authors'
repository:** [github.com/sdkyuanpanda/FWEM](https://github.com/sdkyuanpanda/FWEM). The code and weights are
announced, not yet released, as of 20 December 2026.

## 1. The problem it addresses

A language model remembers only what is in its context window.
- **Long work outgrows the window:** a coding agent's months on a project, an owner agent's history with its device.
- **The usual answers have costs:**
  - **A larger context:** memory and time grow with every token kept.
  - **Retrieval:** text kept outside the model, searched and put back into the prompt. It finds what matches the
    question's words or meaning, not what the model would have found useful.
  - **Summaries:** the model rewrites its history shorter, and loses what the summary leaves out.

## 2. The idea: memory held in weights

A network has two kinds of weights:
- **Slow weights** are learned in training and fixed afterwards. They hold what the model knows in general.
- **Fast weights** change while the model runs. They hold what it has just seen.

Fast weights are an old idea. FWEM applies it to a large model's memory: **the memory is the weights of a small
network beside the model**, a 52.4M-parameter MLP, about 200 MiB per memory stream in fp32.

The model reads and writes this memory in two steps:
1. **Writing.** When context has to leave the window, a trained *writer* turns it into an update of the memory's
   weights in one step, with no gradient descent while the model runs. The text is gone; what it meant is in the weights.
2. **Reading.** At each step a trained *reader* asks the memory with the model's current hidden state, and puts what
   comes back into the model's own token stream as *memory tokens*. A *gate* decides how much the answer counts.

**The memory's size never grows.** Each write changes the same weights rather than adding to them. The window's
content is folded into a fixed-size store, so a long history costs as much as a short one.

## 3. What the paper shows, and what it doesn't

**What it shows:**
- **On BABILong at 512K tokens,** FWEM matches a model given the whole context (YaRN), with under half the GPU memory.
- **Against other fixed-memory methods,** it leads on 4 of 6 benchmarks.

**Its limits, as the paper states them:**
- **Interference:** after hundreds of writes, new content blurs old.
- **Training horizon:** about 1M tokens (256 writes) per episode.
- **Exact lookup is weak** (RULER): it remembers the gist, not a precise value.
- **Scale:** modest model sizes only.
- **No agent benchmark:** it's measured on long-context question answering only, although 75% of its training data
  is coding-agent trajectories.

## 4. What it would give eAgent, really

**At best: a few long-lived agents with a better memory of their own history.** A team leader or coding agent working
on one project for months could recall *"we tried this before and it failed"* or *"this kind of card is always
sent back"*, without re-reading logs, and without anyone having written the lesson down.

**It would not make eAgent's agents smarter, for these reasons:**
1. **It changes the model, and only one model.** The reader and writer are trained for Qwen3.5-4B (about 290M
   parameters plus a LoRA, about 521 B200 GPU-hours and a 120B teacher). Retraining them for eAgent's reasoning
   model is out of reach. FWEM could only run as a separate 4B **recall service**: an agent asks it what it
   remembers, and gets text back for its own prompt.
2. **As a recall service, it competes with retrieval.** It is worth having only where it beats a store of notes and
   a search over them, on eAgent's own work.
3. **Exact facts stay in explicit records.** Signatures, numbers and decisions need exact recall, which FWEM doesn't
   give.
4. **It's unproven for agents,** and not yet available.
5. **Its code is AGPL-3.0** (the weights are MIT). It can run only as a separate service, never linked into
   Apache-2.0 eAgent, and changes made to it while it serves must be published.
6. **Cost:** about 200 MiB per agent. That suits a few agents with long histories, not thousands of light owners.

**It also wouldn't fix judgement.** In L2's round 7j, a team leader wrote a card that contradicted itself and
weakened the goal's test. That failed within one round; memory across rounds wouldn't have prevented it. Program
checks do.

## 5. What eAgent does instead, and when FWEM would come in

1. **Now: explicit lessons.** The program records what it finds wrong in an agent's work (a card's mistakes, a
   reviewer's objections that stand, a developer's failed checks). It gives them back with the agent's next request,
   as the kinds most often found, with counts and the latest instance. This approach is exact, readable by a person,
   and works on the current model. L2 has had it since 20 December 2026.
2. **Measure it** on L2's rounds: do the same mistakes come back less often, and do rounds finish sooner? That's the
   baseline.
3. **FWEM, once released:** the recall service on Qwen3.5-4B, behind eAgent's memory manager as its neural backend,
   supervised from Erlang. It's adopted only if it beats step 2's baseline on the same rounds.

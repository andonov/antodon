# A neural network in Erlang, written by eAgent

eAgent, as a developer, writes a small neural network in plain Erlang in four cards, and the network then learns
XOR. Each card goes through the [coding agent](../coding-agent): eAgent finds where the change goes, makes it one
location at a time with its coding tools, the program runs the tests and hands failures back, and the program
commits. The cards build on each other in one project.

It's also a short how-to: what a feed-forward network is, step by step, in about 80 lines of Erlang.

```sh
cd examples/quickstart
docker compose -f compose.yml -f ../coding-agent/compose.yml up -d --build    # with a coding model (below)
cd ../neural-network
./demo.sh
```

- `project/`: where it starts. An empty `nn` module whose comment says how a network is represented, and an
  empty test module.
- `cards/`: the four steps, each saying what to build.
- `tests/`: each card's eunit tests. `run_card.py --tests` puts a card's file in the project before eAgent starts and
  puts it back as given before every check, so eAgent has to make *these* tests pass, not tests of its own.
- `demo.sh`: the four cards in order (`../coding-agent/run_card.py`), then `xor.escript`, which trains the network
  eAgent wrote and shows its answers. It pauses a few seconds between steps for a screen recording (`PAUSE=0`
  for none); `CHECK=local` runs the tests and the last step on this machine instead of in eAgent's container.

**The model matters.** Coding needs a coding model: point the quickstart at one with `LLM_BASE_URL` and
`LLM_MODEL` in its `.env`. The quickstart's default small model on a CPU can't plan these changes.

## The network, step by step

A **neuron** takes inputs x₁…xₙ, multiplies each by its weight, adds its bias, and squashes the sum with the
sigmoid, 1 / (1 + e⁻ˣ), into a number between 0 and 1. In Erlang it's the term `{Weights, Bias}`.

**Card 1, a neuron and a layer.** `sigmoid/1`, `activate/2` (one neuron's output) and `layer/2` (a list of
neurons on the same inputs: the list of their outputs).

**Card 2, a network.** A network is a list of layers, each one's outputs the next one's inputs. `new([2, 4, 1],
Seed)` makes one with 2 inputs, 4 hidden neurons and 1 output, its weights random between -1 and 1 but the same for
the same seed (`rand:seed_s/2`, the state passed along, nothing in the process). `forward/2` runs inputs through
every layer.

**Card 3, the error, and card 4, learning.** A new network's outputs are noise. Backpropagation makes them right,
one sample at a time (card 3 writes the error terms of one layer, card 4 puts them together and learns):
1. run the sample forward, keeping every layer's outputs;
2. the output neurons' error terms: (output − target) · output · (1 − output), the error times the sigmoid's slope;
3. back through the network: a hidden neuron's error term is the sum of the next layer's error terms weighted by
   its connections, times its own slope;
4. every weight moves against its gradient, by −rate · error term · the input it multiplies.

`train/4` repeats that over all the samples for a number of epochs. XOR is the classic test: no single neuron can
learn it, since its two classes can't be split by one straight line; a hidden layer can.

## A run

With Qwen3-Coder-Next as the coding model, each card passed its given tests, in one to six minutes each, and the
network eAgent wrote learns XOR:

```
== The network eagent wrote learns XOR
a new network: 2 inputs, 4 hidden neurons, 1 output; its loss on XOR: 0.2528
after  1000 epochs: loss 0.0052
after  2000 epochs: loss 0.0015
...
after 10000 epochs: loss 0.0002

its answers:
  0 xor 0 -> 0.010  (0)
  0 xor 1 -> 0.987  (1)
  1 xor 0 -> 0.986  (1)
  1 xor 1 -> 0.015  (0)
```

**What it took.** The cards are as precise as a careful colleague would write them, and that matters with a local
model:
- Backpropagation in one card was too much: it is two cards here, and the error terms of every layer (`deltas/3`)
  are described as a recursion on the layers, which the model writes correctly; described as a fold, it didn't.
- Card 2 shows how to use `rand:seed_s/2` and `rand:uniform_s/1`: without that, the model took the random state
  apart and passed half of it on.
- Each card's tests are given (`tests/`). When eAgent wrote its own, it once wrote too few, and a wrong `new/2`
  passed its check.

**A card doesn't pass every time.** A local model usually passes each card, but over four cards one may fail: in
our runs, a card now and then needed its second try (once the model swapped `loss/2`'s arguments). So `demo.sh` tries
a failed card once more, from where the card before left the project (`TRIES`, default 2), and stops if it fails
again; `FROM=3 ./demo.sh` then carries on from card 3.

## Recording the video

`./demo.sh` prints each card before eAgent works on it, eAgent's plan and edits, the program's checks, what changed,
and finally the network learning. A run takes 15 to 30 minutes with a local coding model; the slow parts are the
model's, and `PAUSE` adds a few seconds before each step for the viewer. Record it in pieces if you like: `FROM=n`
starts at card n, on the project as the cards before left it.

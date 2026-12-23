#!/usr/bin/env bash
# eagent writes a small neural network in Erlang, card by card, then the network learns XOR.
#
#   ./demo.sh                 # with the quickstart and the coding-agent overlay (see README.md)
#   CHECK=local ./demo.sh     # tests and the final run on this machine (needs Erlang and rebar3 here)
#   PAUSE=0 ./demo.sh         # no pauses between the steps (they're there for a screen recording)
#   FROM=3 ./demo.sh          # carry on from card 3, on the project as the cards before left it
#   TRIES=1 ./demo.sh         # don't try a failed card again (default 2 tries)
#
# Each card goes through eagent as a developer (../coding-agent/run_card.py): locate, edit, check by the
# program, commit by the program. The cards build on each other in work/nn.
set -euo pipefail
cd "$(dirname "$0")"
CHECK=${CHECK:-quickstart}
PAUSE=${PAUSE:-3}
RUN=../coding-agent/run_card.py
WORK=../coding-agent/work/nn

FROM=${FROM:-1}
TRIES=${TRIES:-2}

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; sleep "$PAUSE"; }

# card N TITLE FILE TEST: show the card, then eagent works on it. A local model doesn't pass every card every
# time: a failed card is tried again from where the card before left the project.
card() {
    local n=$1 title=$2 file=$3 test=$4 try base
    [ "$n" -lt "$FROM" ] && return 0
    say "Card $n: $title"
    sed -n '/^## What/,/^## Acceptance/p' "cards/$file" | sed '$d'
    # where the card before left the project: the latest commit whose checks passed
    base=$(git -C "$WORK" log --format=%H --grep='(checks passed)' -1 2>/dev/null || true)
    for try in $(seq 1 "$TRIES"); do
        [ "$try" -gt 1 ] && say "Card $n again (try $try): from where card $((n - 1)) left the project"
        if [ "$n" -eq 1 ]; then
            $RUN "cards/$file" --tests "tests/$test" --name nn --project ../neural-network/project --check "$CHECK" && return 0
        else
            [ -n "$base" ] && git -C "$WORK" reset -q --hard "$base"
            $RUN "cards/$file" --tests "tests/$test" --name nn --continue --check "$CHECK" && return 0
        fi
    done
    echo "card $n failed $TRIES times: run FROM=$n ./demo.sh to carry on from it"
    exit 1
}

say "The project: an empty module, and the plan in its comment"
sed -n '1,12p' project/src/nn.erl

card 1 "a neuron and a layer" 1-neuron.md nn_neuron_test.erl
card 2 "a network and its forward pass" 2-network.md nn_network_test.erl
card 3 "how wrong it is, and the error terms" 3-error.md nn_error_test.erl
card 4 "learning, by backpropagation" 4-learning.md nn_learning_test.erl

say "What eagent wrote, card by card"
git -C "$WORK" log --format='%h %s' | cat
git -C "$WORK" diff --stat "$(git -C "$WORK" rev-list --max-parents=0 HEAD)" HEAD -- src test

say "The network eagent wrote learns XOR"
cp xor.escript "$WORK/xor.escript"
if [ "$CHECK" = local ]; then
    # the build run_card.py --check local made (the project's own _build is eagent's container user's)
    BUILD=../coding-agent/work/.nn-build
    (cd "$WORK" && REBAR_BASE_DIR="$OLDPWD/$BUILD" rebar3 compile >/dev/null &&
     ERL_LIBS="$OLDPWD/$BUILD/default/lib" escript xor.escript)
else
    (cd ../quickstart && docker compose -f compose.yml -f ../coding-agent/compose.yml exec -T eagent \
        sh -c 'cd /work/nn && rebar3 compile >/dev/null && ERL_LIBS=_build/default/lib escript xor.escript')
fi

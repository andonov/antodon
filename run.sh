#!/usr/bin/env bash
# run.sh — Antodon for development: one Erlang node from the build tree
# (the agents, their web API and dashboard, and learn). Installed systems
# start the release with bin/antodon-start instead.
#
#   ./run.sh            build, then run in the foreground
#   ./run.sh --no-build run what was built last
#
# Settings: environment variables, or an env file named by ANTODON_CONF
# (as packaging/antodon.conf); directories in scripts/antodon-env.sh.
#
# Model (optional; none: procedures and template explanations only):
#   ANTODON_MODEL_URL, ANTODON_MODEL, ANTODON_MODEL_KEY   the agents' model
#     (eagent's VLLM_BASE_URL, LLM_MODEL, VLLM_API_KEY still work)
#   AGENTLEARN_LLM_BASE_URL, _API_KEY, _MODEL    learn's own (else the agents')
#   EMBEDDINGS_BASE_URL, EMBEDDINGS_MODEL        knowledge bases, procedures
# Optional:
#   AGENTS_PORT (9440), AGENTS_BIND (127.0.0.1), AGENTS_API_TOKEN (random +
#     logged if unset)
#   ANTODON_DATA_DIR (./data) — vector store, profiles, metrics, learned
#     procedures, the dashboard's run log and alerts, learn's runs; mnesia/
#     there (AGENTS_DB_DIR) is the durable store of the agents' state
#   METRICS_SETTLE_MS (60000), METRICS_BASELINE_MS (300000)
#   PROFILE_LEARN_THRESHOLD (10) — unanalyzed runs that trigger a learn cycle
#
# The node runs without Erlang distribution: no epmd, no distribution port.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ "${1:-}" != "--no-build" ]]; then
    echo "==> building"
    (cd "$ROOT" && rebar3 compile)
fi

export ANTODON_DATA_DIR="${ANTODON_DATA_DIR:-$ROOT/data}"
# shellcheck source=scripts/antodon-env.sh
. "$ROOT/scripts/antodon-env.sh"
RUN_DIR="${ANTODON_RUN_DIR:-$ROOT/_run}"
mkdir -p "$RUN_DIR"

int_or_default() {   # $1 value, $2 default — refuse non-integers early
    local v="${1:-$2}"
    [[ "$v" =~ ^[0-9]+$ ]] || { echo "not a number: $v" >&2; exit 1; }
    echo "$v"
}
SETTLE=$(int_or_default "${METRICS_SETTLE_MS:-}" 60000)
BASELINE=$(int_or_default "${METRICS_BASELINE_MS:-}" 300000)
THRESHOLD=$(int_or_default "${PROFILE_LEARN_THRESHOLD:-}" 10)

# config/sys.config, then the overrides above.
CONFIG="$RUN_DIR/sys.config"
cat > "$CONFIG" <<EOF
[
  "$ROOT/config/sys.config",
  {learn, [
    {metrics_settle_ms, $SETTLE},
    {metrics_baseline_ms, $BASELINE},
    {profile_learn_threshold, $THRESHOLD}
  ]}
].
EOF

PA=()
for d in "$ROOT"/_build/default/lib/*/ebin; do
    PA+=(-pa "$d")
done

echo "==> starting (port $AGENTS_PORT on $AGENTS_BIND, data in $ANTODON_DATA_DIR)"
exec erl -noshell -config "${CONFIG%.config}" "${PA[@]}" \
    +A 64 +K true \
    -eval '
        Apps = [jsx, thoas, cowboy, gun,
                audit, models, vecstore, agents, stem, web, learn, tools, evstore, ocsf, detect, collect,
                respond, netaudit, knock, integrity, fleet, posture, averato, antodon],
        lists:foreach(fun(A) ->
            case application:ensure_all_started(A) of
                {ok, _} -> ok;
                {error, R} ->
                    io:format(standard_error, "failed to start ~p: ~p~n", [A, R]),
                    halt(1)
            end
        end, Apps),
        {module, _} = code:ensure_loaded(learn_profile_runner),
        %% start the learning engine now: resumes runs left pending at shutdown
        _ = learn_profile_runner:engine(),
        logger:notice("[antodon] running").'

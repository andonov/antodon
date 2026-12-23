# SPDX-FileCopyrightText: 2026 The Antodon authors
# SPDX-License-Identifier: Apache-2.0
#
# antodon-env.sh — sourced by run.sh (development) and bin/antodon-start
# (the release): reads the configuration file and derives every data
# directory from ANTODON_DATA_DIR, then creates them.
#
#   ANTODON_CONF       env file to read (KEY=value lines), if set; the release
#                      launcher sets /etc/antodon/antodon.conf
#   ANTODON_DATA_DIR   where all state lives; the caller sets a default
#
# Each directory can still be set on its own (AGENTS_*_DIR, as in eagent).

if [ -n "${ANTODON_CONF:-}" ]; then
    if [ -r "$ANTODON_CONF" ]; then
        set -a
        # shellcheck disable=SC1090
        . "$ANTODON_CONF"
        set +a
    else
        echo "antodon: cannot read $ANTODON_CONF" >&2
        exit 1
    fi
fi

: "${ANTODON_DATA_DIR:?ANTODON_DATA_DIR is not set}"
export ANTODON_DATA_DIR
export AGENTS_DATA_DIR="$ANTODON_DATA_DIR"
export AGENTS_VECTORDB_DIR="${AGENTS_VECTORDB_DIR:-$ANTODON_DATA_DIR/vectordb}"
export AGENTS_PROFILES_DIR="${AGENTS_PROFILES_DIR:-$ANTODON_DATA_DIR/profiles}"
export AGENTS_METRICS_DIR="${AGENTS_METRICS_DIR:-$ANTODON_DATA_DIR/metrics}"
export AGENTS_PROCEDURES_DIR="${AGENTS_PROCEDURES_DIR:-$ANTODON_DATA_DIR/procedures}"
export AGENTS_STATS_DIR="${AGENTS_STATS_DIR:-$ANTODON_DATA_DIR/stats}"
export AGENTLEARN_DATA_DIR="${AGENTLEARN_DATA_DIR:-$ANTODON_DATA_DIR/agentlearn}"
export AGENTS_DB_DIR="${AGENTS_DB_DIR:-$ANTODON_DATA_DIR/mnesia}"   # the durable store (Mnesia)
export ANTODON_EVENTS_DIR="${ANTODON_EVENTS_DIR:-$ANTODON_DATA_DIR/events}"   # the event store (evstore)
export ANTODON_COLLECT_DIR="${ANTODON_COLLECT_DIR:-$ANTODON_DATA_DIR/collect}"  # collectors' cursors
export ANTODON_RESPOND_DIR="${ANTODON_RESPOND_DIR:-$ANTODON_DATA_DIR/respond}"  # kill switch, pause
export ANTODON_AUDIT_DIR="${ANTODON_AUDIT_DIR:-$ANTODON_DATA_DIR/audit}"        # the audit log

# The web UI and API: loopback only unless the owner opts in (FR-UA-04).
# "/" opens the security console (eAgent's home page setting)
export EAGENT_HOME="${EAGENT_HOME:-/antodon}"
export AGENTS_PORT="${AGENTS_PORT:-9440}"
export AGENTS_BIND="${AGENTS_BIND:-127.0.0.1}"

mkdir -p "$AGENTS_VECTORDB_DIR" "$AGENTS_PROFILES_DIR" "$AGENTS_METRICS_DIR" \
         "$AGENTS_PROCEDURES_DIR" "$AGENTS_STATS_DIR" "$AGENTLEARN_DATA_DIR" "$ANTODON_EVENTS_DIR" "$ANTODON_COLLECT_DIR" \
         "$ANTODON_RESPOND_DIR" "$ANTODON_AUDIT_DIR"

# eagent — one Erlang node (run.sh): the instances, their API and dashboard,
# and agentlearn.
#
#   docker build -t eagent:0.1.0 .
#
# Code runs (apps/sandbox) need namespace creation, which Docker's default
# seccomp profile blocks: run with --security-opt
# seccomp=docker/seccomp-sandbox.json (the compose service does), else the
# sandbox stays off and everything else works.
#
# Every setting is an env var; see run.sh and the compose service. State
# lives in /data (AGENTS_DATA_DIR).

# ── Build ─────────────────────────────────────────────────────────────────────
FROM erlang:27 AS builder

# emqtt's optional QUIC NIF is not needed.
ENV BUILD_WITHOUT_QUIC=1

WORKDIR /app

COPY rebar.config rebar.lock ./
RUN rebar3 get-deps
COPY apps apps
COPY config config
RUN rebar3 compile
# the coding tools (apps/tools/src/code_mcp.erl) as one escript: /app/_build/code_mcp
RUN erl -noshell -pa _build/default/lib/tools/ebin -eval 'ok = code_mcp:build("/app/_build/code_mcp"), halt().'
COPY run.sh ./

# ── Sandbox runtime root (apps/sandbox) ──────────────────────────────────────
# What code runs see after chroot: the language runtimes, nothing of eagent.
# Root-owned, so read-only to the runs; work/ (1733) holds each run's
# directory. Fewer languages: --build-arg SANDBOX_PACKAGES="busybox python3".
FROM erlang:27-alpine AS sandbox-root

ARG SANDBOX_PACKAGES="busybox python3 lua5.4 erlang elixir"
RUN R=/opt/sandbox/root && mkdir -p $R \
 && apk add --no-cache --root $R --initdb --no-scripts --keys-dir /etc/apk/keys \
      --repositories-file /etc/apk/repositories $SANDBOX_PACKAGES \
 && chroot $R /bin/busybox --install -s \
 && rm -rf $R/lib/apk $R/etc/apk $R/var/cache/apk \
 && mkdir -p $R/work $R/tmp $R/dev $R/etc \
 && printf 'root:x:0:0::/:/sbin/nologin\nsandbox:x:1000:1000::/work:/bin/sh\n' > $R/etc/passwd \
 && printf 'root:x:0:\nsandbox:x:1000:\n' > $R/etc/group \
 && printf '127.0.0.1 localhost sandbox\n::1 localhost sandbox\n' > $R/etc/hosts \
 && printf 'nameserver 127.0.0.1\noptions timeout:1 attempts:1\n' > $R/etc/resolv.conf \
 && for d in null:3 zero:5 full:7 random:8 urandom:9; do \
      mknod -m 666 $R/dev/${d%:*} c 1 ${d#*:}; done \
 && chown -R root:root $R && chmod 1733 $R/work && chmod 0555 $R/tmp

# ── Run ───────────────────────────────────────────────────────────────────────
FROM erlang:27-slim

# uid 100 / gid 101 as in the earlier Alpine image: /data keeps its owner.
RUN apt-get update && apt-get install -y --no-install-recommends bash curl ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd -g 101 eagent && useradd -u 100 -g 101 -d /app -M -s /usr/sbin/nologin eagent \
 && mkdir -p /data /app/_run && chown eagent:eagent /data /app/_run

WORKDIR /app
# rebar3 links each app's priv/ into _build, so the sources come along.
COPY --from=builder --chown=eagent:eagent /app /app
COPY --from=sandbox-root /opt/sandbox/root /opt/sandbox/root

USER eagent

ENV AGENTS_DATA_DIR=/data \
    AGENTS_PORT=8080 \
    AGENTS_BIND=0.0.0.0 \
    MQTT_ENABLED=false

EXPOSE 8080

HEALTHCHECK --interval=15s --timeout=5s --start-period=30s --retries=3 \
    CMD curl -sf http://127.0.0.1:8080/api/health || exit 1

ENTRYPOINT ["/app/run.sh", "--no-build"]

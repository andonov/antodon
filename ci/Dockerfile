# The image Antodon's CI jobs run in (runner labels eagent, eagent-docker):
# Erlang/OTP 27 as in the Dockerfile's builder, Node 20 for the actions
# (checkout), Python for ci/smoke.sh, reuse for the licence check, the
# Docker CLI for the package job; systemd-analyze and apparmor_parser so
# make packaging-check checks the units and profiles instead of skipping.
#   docker build -t antodon-ci:erlang27 ci/
FROM docker:27-cli AS docker-cli
FROM node:20-bookworm-slim AS node

FROM erlang:27
RUN apt-get update && apt-get install -y --no-install-recommends python3 python3-venv curl ca-certificates \
        systemd apparmor git \
    && rm -rf /var/lib/apt/lists/* \
    && python3 -m venv /opt/reuse && /opt/reuse/bin/pip install --no-cache-dir reuse==6.2.0 \
    && ln -s /opt/reuse/bin/reuse /usr/local/bin/reuse \
    && curl -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path --profile minimal --component clippy
ENV PATH="/root/.cargo/bin:${PATH}"
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=node /usr/local/bin/node /usr/local/bin/node

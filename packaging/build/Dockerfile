# SPDX-FileCopyrightText: 2026 The Antodon authors
# SPDX-License-Identifier: Apache-2.0
#
# The build image for Antodon's packages (R0 W10.1): Ubuntu 22.04, the
# oldest Ubuntu Antodon supports, so the Erlang runtime bundled in the
# release (and the helper) link against its glibc 2.35 and run on 22.04
# and every later release. Everything is pinned by version and checksum.
#   docker build -t antodon-build:jammy packaging/build
FROM ubuntu:22.04

ARG OTP_VERSION=27.3.4.12
ARG OTP_SHA256=bed9b6f89b3a4b4ae8c0bfb0ef64547680bda18012c918a10e7ed5d81f6ebbf0
ARG REBAR3_VERSION=3.28.0
ARG REBAR3_SHA256=5a28b1cca082d3b023ec0f5df9d9f9d52557036c6f2a21c1ffa11b93a984dd42
ARG RUST_VERSION=1.99.1

ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential autoconf ca-certificates curl git libssl-dev libncurses-dev \
        dpkg-dev fakeroot python3 \
    && rm -rf /var/lib/apt/lists/*

# Erlang/OTP from source, without what Antodon does not use
RUN curl -sSfL -o /tmp/otp.tar.gz \
        "https://github.com/erlang/otp/releases/download/OTP-${OTP_VERSION}/otp_src_${OTP_VERSION}.tar.gz" \
    && echo "${OTP_SHA256}  /tmp/otp.tar.gz" | sha256sum -c - \
    && mkdir /tmp/otp && tar -xzf /tmp/otp.tar.gz -C /tmp/otp --strip-components=1 \
    && cd /tmp/otp \
    && ./configure --prefix=/opt/otp --without-javac --without-wx --without-odbc --without-debugger \
                   --without-observer --without-et --without-megaco --without-jinterface --without-docs \
    && make -j"$(nproc)" && make install \
    && cd / && rm -rf /tmp/otp /tmp/otp.tar.gz
ENV PATH="/opt/otp/bin:${PATH}"

RUN curl -sSfL -o /usr/local/bin/rebar3 \
        "https://github.com/erlang/rebar3/releases/download/${REBAR3_VERSION}/rebar3" \
    && echo "${REBAR3_SHA256}  /usr/local/bin/rebar3" | sha256sum -c - \
    && chmod 755 /usr/local/bin/rebar3

# Rust for the helper, in /opt so any build user can run it
ENV RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo PATH="/opt/cargo/bin:${PATH}"
RUN curl -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path --profile minimal \
        --default-toolchain "${RUST_VERSION}" \
    && chmod -R a+rX /opt/rustup /opt/cargo

# Go for the Averato Messenger's companion (tools/peer: WebRTC, which has no
# Erlang implementation to rely on), pinned and checked
ARG GO_VERSION=1.24.13
ARG GO_SHA256_AMD64=1fc94b57134d51669c72173ad5d49fd62afb0f1db9bf3f798fd98ee423f8d730
ARG GO_SHA256_ARM64=74d97be1cc3a474129590c67ebf748a96e72d9f3a2b6fef3ed3275de591d49b3
RUN ARCH=$(dpkg --print-architecture) \
    && case "$ARCH" in amd64) SUM="$GO_SHA256_AMD64" ;; arm64) SUM="$GO_SHA256_ARM64" ;; *) echo "no Go for $ARCH" >&2; exit 1 ;; esac \
    && curl -sSfL -o /tmp/go.tgz "https://go.dev/dl/go${GO_VERSION}.linux-${ARCH}.tar.gz" \
    && echo "${SUM}  /tmp/go.tgz" | sha256sum -c - \
    && tar -C /opt -xzf /tmp/go.tgz && rm /tmp/go.tgz
ENV PATH="${PATH}:/opt/go/bin" GOTOOLCHAIN=local

RUN erl -noshell -eval 'io:format("OTP ~s~n", [erlang:system_info(otp_release)]), halt().' \
    && rebar3 version && rustc --version && go version && ldd --version | head -1

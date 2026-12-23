# Contributing

Thank you for helping. Antodon is one Erlang/OTP 27 rebar3 project, a Rust
helper (`helper/`) and a Go companion (`tools/peer/`); the README says how to
build and run it.

## Before you open a pull request

```sh
make ci                                # Erlang: warnings as errors, xref, eunit, Common Test, smoke
(cd helper && cargo test)              # the helper
(cd tools/peer && go vet ./... && go test ./...)   # the companion
```

- **Add a test with every change,** and check that it fails without it.
- **Write like the code around you:** its naming, its comment density, its
  idioms. Comments say why, not what.
- **One change per pull request,** saying what changed, why, and how you
  checked it.
- **No secrets, internal addresses or private data** in code, tests or
  documents. Tests use the documentation ranges (192.0.2.0/24,
  198.51.100.0/24, 203.0.113.0/24, 198.18.0.0/15, 2001:db8::/32).
- **The helper runs as root:** a change there gets a test and a sentence on
  why it cannot be done in the node.

## Sign your commits (DCO)

Add a `Signed-off-by` line (`git commit -s`): it certifies the
[Developer Certificate of Origin](https://developercertificate.org/), that you
may contribute the change under the project's licence.

## Reporting a bug

Open an issue: what you did, what you expected, what happened, and
Antodon's version (`dpkg -s antodon`). Security problems: [SECURITY.md](SECURITY.md),
never a public issue.

## Licence

Antodon is licensed under the Apache License 2.0; your contribution is too
(section 5 of the licence).

# Security

## Reporting a vulnerability

Please report security problems **privately**, through GitHub's private
vulnerability reporting: the repository's **Security** tab → **Report a
vulnerability**. Do not open a public issue.

Tell us what you found, how to reproduce it, and the version or commit. We
answer within a week and agree a date with you before anything is disclosed.
Fixes go to the latest release.

## What Antodon trusts, and what it protects

**The parts and their rights.**
- **The node** (`antodon.service`) runs as `_antodon`: no capabilities, a
  read-only system, private `/tmp`, no home directories, a system call
  filter, AppArmor. It reads the journal and logs; it never changes the
  system itself.
- **The helper** (`antodon-helper.service`) is the only root part:
  - `CAP_NET_ADMIN` and `CAP_DAC_READ_SEARCH` only, and an enforcing
    AppArmor profile;
  - a Unix socket only the node's group may use, with a fixed list of
    actions: Antodon's own nftables table; reading the files the integrity
    and configuration checks need, with secrets reduced to hashes;
  - its paths are fixed in its code, never taken from a request.
- **The companion** (`antodon-peer.service`) runs only once a phone is
  paired:
  - a user made at start, with the node's token as a systemd credential;
  - it may not read the node's files; an enforcing AppArmor profile;
  - outbound only (the Averato meeting point, STUN, the phone).

**What it guards against in its own actions.**
- **Locking the owner out:** it never blocks the address of a live session
  of the owner, a connected VPN client, or the never-block list.
- **Running away:** a rate guard (an hourly budget, and a separate one for
  floods) pauses automation. A kill switch and holds stop it for everything
  or for one part.
- **Acting without the owner:** nothing is automatic until the owner says so
  for a component. Every action and decision is in a hash-chained audit log
  (`antodon verify-audit`).

**The API.**
- It listens on `127.0.0.1:9440` only.
- Every request needs a token, compared in constant time; the operator's is
  `/etc/antodon/cli.token` (0640, root and the node).
- The Messenger's path (`/averato-agent/`) takes only its own keys.

**Models.** Local-only by default: model, embedding and tool endpoints may
only be loopback or private addresses. Without a model, findings are
explained from prepared texts.

## Out of scope

- **An attacker who is already root** on the server: Antodon can report
  what it sees, but root can stop it.
- **What a never-block entry or an approval lets through:** those are the
  owner's decisions.

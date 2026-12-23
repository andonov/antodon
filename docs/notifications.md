<!--
SPDX-FileCopyrightText: 2026 The Antodon authors
SPDX-License-Identifier: Apache-2.0
-->
# Notifications: the owner's phone (Averato Messenger) and mail

Antodon tells its owner what needs them, in the Averato Messenger (a chat
with the host's agent) and by mail. Not every attacker: Antodon blocks about
150 a day on one exposed server by itself, and a message for each would bury
the ones that need you.

## What is sent

| Sent | Why |
|---|---|
| A block waiting for your approval | the policy leaves it to you |
| Automatic actions paused | the guard's limit was reached: nothing is blocked by itself until you resume |
| A changed system file | `integrity`: binaries, `/etc/passwd`, `authorized_keys`, ... |
| A coordinated attack | `detect_campaign`: one password list, one network, several services |
| Lateral movement | the fleet: a connection between assets the system's graph does not allow |
| A critical detection | a rule of level critical (an indicator of compromise) |
| The firewall audit, severity 3 or more | an open forward, IPv6 without a firewall, ... |
| A component's health | eAgent's own alerts on its readings |

Not sent: each brute force, scan, flood or spray that was blocked by itself
(the console and `antodon status` count them). The filter is
`antodon_notify` (eAgent's `notify_filters`). In each chat: at most one
message per alert in 5 minutes, and 20 an hour; past that, one line says
more wait on the console.

## The chat

One chat, with the host's agent (`os-linux`), gets every component's
notifications (eAgent's `notify_for: ["*"]`: those added later too, such as
a critical asset's owner on the fleet controller), and you can ask it about
them.

```sh
sudo antodon messenger pair AV2-XXXX-...   # the code the Messenger shows (Chats, AI agent, pair)
sudo antodon messenger                     # the phones paired, the keys
sudo antodon messenger revoke avp_...      # a phone no longer
sudo antodon messenger all avp_...         # a phone paired before: every component's, those added later too
```

## Groups

Invite the agent into a group in the Messenger; it is not told there by
default. In **your own chat** with it:

```
/notify                  where notifications go, and the groups it is in
/notify group 2 on       to the group numbered 2 too (or by its name)
/notify group 2 off
/notify here off         not to this chat (only to the groups turned on)
```

Everyone in the group, people and their agents, sees what is sent there.
This is never turned on from inside a group: anyone writes in a group, and
a member's name is only a name.

## Connecting the phone

The Messenger reaches the agent one of two ways:
- **Paired (version 2), the default:** the companion `eagent-peer`
  (`antodon-peer.service`, installed with Antodon, started by `antodon
  messenger pair`: nothing connects to Averato before a phone is paired) connects out
  to Averato's meeting point; the phone and the host talk over WebRTC.
  Nothing is opened on the host. It keeps one connection to the meeting
  point (`wss://averato.com/ws/rv`) and asks the node every 30 seconds for
  the pairings; it meets a phone only under a pairing's meeting ID. It runs as a user of its own made
  at start, with the node's token as a systemd credential and an enforcing
  AppArmor profile: it cannot read the node's files nor run a program. The
  companion is eAgent's, in Go: WebRTC has no Erlang implementation to rely
  on. Its Go modules' licences are in
  `/usr/share/doc/antodon/LICENSES/eagent-peer/`.
- **A key (version 1):** `sudo antodon messenger key <person>` gives a key,
  shown once; the phone calls the node over HTTPS at `/averato-agent/`
  (`EAGENT_AVERATO_URL`), so that path must be published (nginx). It takes
  only its own keys and at most 30 messages a minute.

## What of eAgent's Averato app is in Antodon

Only the Messenger (`antodon_messenger_ext`): the chat API, the owner's
keys and pairings, notifications. Not the agent network: Antodon's agents
get no `call_agent` tool and no membership or publication routes; they
reach nothing beyond the host. Without Averato's key backend, none of its
other processes run and nothing calls out.

## Mail

With `EAGENT_SMTP_HOST` set (eAgent's `eagent_notify`), the same events go
to the owner's address (`owner.contact` in an instance's profile).

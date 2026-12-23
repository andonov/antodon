# Antodon's eAgent base

Antodon is built on [eAgent](https://github.com/quanterall/eagent)
(Copyright 2026 Quanterall, Apache-2.0) and includes
[eSE, the eagent Swarm Engine](https://github.com/quanterall/eagent-swarm-engine)
(Copyright 2026 Quanterall, Apache-2.0). Their notices are in `NOTICE`.

| | |
|---|---|
| eAgent | 0.8.0, and the changes Antodon proposed and eAgent took after it: the Messenger's notification targets, `notify_filters` and `notify_for` (eAgent pull requests 164 and 165) |
| eSE | 0.7.0, in `apps/ese` |

Antodon follows eAgent's releases by merging them; what Antodon changes in
eAgent goes back to eAgent as pull requests.

## Antodon as an extension (eAgent 0.6.0)

Since 0.6.0 eAgent's core is domain-agnostic: domains are extensions
(`eagent_ext`, eAgent's `docs/extensions.md`). Antodon's release is
`eagent_core`'s applications plus Antodon's own, and its extension is the only
ones listed (`config/sys.config`, `agents` / `extensions`: `[antodon_ext,
antodon_messenger_ext]`).
Through it, with no change to the core:

| What | How |
|---|---|
| The tools `events_query`, `ioc_lookup`, `firewall_state`, `request_action`, `asset_action` | `antodon_tools`, extension `tools` (the first three `read_only`: the fast path learns from them) |
| The `fleet` approval kind (a critical asset's owner's proposal) | `fleet_owner`, extension `approval_kinds` |
| Which events reach the owner (not each attacker blocked by itself) | `antodon_notify`, extension `notify_filters` |
| The `action` approval kind (block_ip / unblock_ip the owner decides) | `antodon_ext:approved/2` (with who decided), `rejected/1`; it expires as a write does |
| The profile sections `criticality`, `exposure`, `response_policy`, `explanations` | extension `profile_sections` |
| The console (`/antodon`), its API (`/api/antodon/...`, and `/api/v1/overview`, `/findings`, ...), the owner's sign-in (`/auth/owner/...`) | extension `routes`, `v1_paths`, `sign_in`; the handlers (`antodon_handler`, `antodon_login_handler`) and the page (`priv/static/antodon`) in Antodon's own app |
| The audit log of approvals, verdicts and profile changes | extension `event_handlers` (`approval.*`, `alert.verdict`, `profile.changed`, `instance.deleted`) |
| Findings (eAgent's kind `finding`, with `verdict/4` and `monitor.judge`) | Antodon's fields (ATT&CK, entity, detection, OCSF uid) in the finding's `data`; the console's API flattens them |
| `/` opens the console | eAgent's own setting `EAGENT_HOME=/antodon` (`scripts/antodon-env.sh`) |

eAgent's `averato` app is in the release kept to the Averato Messenger: the
owner's chat and notifications (`antodon_messenger_ext`: not the agent
network, no `call_agent` tool). Not in Antodon's tree or release: eAgent's
`commerce`, `market` and `ncm` apps. The sandbox and the MQTT bridge are in
the tree, not in the release.

## What is still patched in eAgent's core, and why

Against eAgent's core, Antodon now only removes code (and makes `agents`
start after its `audit` app).

| Patch | Where | Its way out |
|---|---|---|
| eAgent's example scenarios removed (`eagent_examples`, its endpoints); NCM's tool left out of a default tool list | `apps/agents`, `apps/web` | to raise with eAgent (extension-aware defaults) |

Not in Antodon's tree, as eAgent's domains are not (commerce, the market,
the Averato network, NCM): `files` (#154: local files organized, archived,
sent over ssh), with its CLI (`tools/cli/eagent-files`) and its test
(`apps/files/test`, since eAgent #162).
`model_select` (#155: eAgent's own model choice, local runtimes, cost
tracking) is in the tree but not in Antodon's release.

eAgent's core release (`eagent_core`, eAgent's own app list) is defined in
Antodon's `rebar.config` too, so `ci/core_release.sh` checks that Antodon's
tree keeps the core domain-agnostic (`make ci` runs it). The script adds
the node name to `vm.args` when there is none (eAgent #161: Antodon's node
runs without distribution).

Antodon's model is its policy for eAgent: `models` / `endpoint_policy` =
`{antodon_model, endpoint}` (`config/sys.config`; `antodon_model` in
Antodon's own app): one endpoint, or none, for chat, embeddings and learning.
Antodon sets `agents` / `template_on_model_failure` to `true` (`config/sys.config`):
a failed model call ends in a prepared explanation, as when there is no model.

The five patches of 0.6.0 (approval expiry and error text, the sign-in page, the
fast path's read-only list, the v1 paths) and the quadratic index are gone:
eAgent built the extension points for them (PR #143).


## eSE, the eagent Swarm Engine

`apps/ese` is eSE, vendored as a squashed git subtree, without its `test/`
(its stand-ins for eAgent's `device_profiles` and `device_metrics` would
clash with the real ones here; eSE's own CI tests it). Antodon uses it for
the protection simulation (`apps/psim`, `docs/sim/`); it is not in the
release.

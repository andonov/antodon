# Extending eAgent: domains as extensions

eAgent's core is domain-agnostic: owner agents, the pipeline, the monitor, learned procedures, approvals and the
dashboard. A domain (commerce, the AVER and AVERa market, the Averato network, a security product's own actions)
is an **extension**: a module the core asks, never names. A release has the domains it includes. One that leaves a
domain's app out simply has none of it: no tools, routes, public paths or processes of that domain.

## An extension module

```erlang
-module(my_domain_ext).
-behaviour(eagent_ext).
-export([extension/0]).

extension() ->
    #{tools            => [{Name, Schema, {M, F}}],
      approval_kinds   => [{<<"kind">>, Module}],
      profile_sections => [{<<"section">>, {M, F}, <<"what it takes">>}],
      routes           => [{"/path/:x", Handler, Opts}],
      public_prefixes  => [<<"/public-path/">>],
      client_paths     => [{[<<"api">>, <<"mine">>], [<<"GET">>]}],
      children         => [ChildSpec]}.
```

Every key is optional.

| key | what the core does with it |
|---|---|
| `tools` | Offers the tool to instances. `M:F(Name, Args)` runs it in the caller; the schema is in the built-in tools' form. A fourth element, `#{read_only => true}`, says it only reads: the fast path may then learn procedures from it. |
| `approval_kinds` | A decided approval of that kind calls `Module:approved(Action)` (`{ok, Result}`, else failed) or `Module:rejected(Action)`; when the module exports `approved/2` or `rejected/2`, those get the whole approval (instance, who decided, when) as the second argument. An `{error, Text}` is kept as the text. Like a write, the request expires (the owner's `expire_ms`). |
| `profile_sections` | Accepts the section in a profile when `M:F(Value)` is true, else refuses it with the description. |
| `routes` | Serves them, matched before the core's routes. |
| `public_prefixes` | Paths needing no eAgent token: the handler checks its own credentials. |
| `client_paths` | Paths (as their first segments) a client token may use with those methods; the handler keeps to the client's instances. |
| `children` | Started under the `agents` supervisor, after the core's processes. |
| `public_tools` | Its tools a public chat (anyone, not signed in) may use: they only read, and reach no person. |
| `sign_in` | `{M, F}`: the sign-in page for a browser without a session, `M:F(Req)` returning a path or `default` (`/login`). |
| `v1_paths` | `[{Top, Internal}]`: `/api/v1/<Top>/...` reaches the handlers' `Internal/...` path. |

## Listing and registering extensions

- **At start:** the app env `agents`, `extensions`, lists the modules. The default is
  `[eagent_ext_averato, eagent_ext_market, eagent_ext_commerce, eagent_ext_sandbox, eagent_ext_ncm]`. A listed module that isn't in the release is skipped,
  with a line in the log.
- **At run time:** `eagent_ext:register(Module)`. Its tools, approval kinds and profile sections take effect at once;
  its routes and children when the node starts again.

## Two releases

- **`eagent`:** everything, as before: the core, the three domains and the optional apps.
- **`eagent_core`:** eAgent's core alone. No domain (commerce, the market, the Averato network) and none of the
  optional apps (the code sandbox, NCM, the MQTT bridge, model selection). A product built on eAgent takes it and adds its own apps,
  with their extensions listed in `agents`/`extensions`. `ci/core_release.sh` (part of `make ci`) builds and boots
  it, and checks that it carries none of them and makes none of their paths public.

The MQTT bridge is optional without an extension: the core publishes to it only when it is running. So is model
selection (`model_select`: `llm_selector`, `model_selection_strategy`, the local runtimes, cost tracking): an
instance's agent uses it only when it runs, else the configured endpoint (`VLLM_*`) or the product's model policy
(`models:endpoint/2`, `docs/design/model-endpoint.md`).

## The built-in extensions

| module | brings |
|---|---|
| `eagent_ext_averato` (app `averato`) | The Averato Messenger's API and the agent network (`/averato-agent/`), memberships, pairings and keys; with Averato's key backend, the key process, revocation feeds, agent-to-agent sessions and membership upkeep. |
| `eagent_ext_market` (app `market`) | The AVER and AVERa market: the agents' `market_*` tools and the owner API's market routes. |
| `eagent_ext_sandbox` (app `sandbox`) | The code sandbox: the `run_code` tool, the sandbox's web socket and its examples. |
| `eagent_ext_ncm` (app `ncm`) | NCM, a small local German-English model: the `translate_de_en` tool and the NCM API. |
| `eagent_ext_commerce` (app `commerce`) | What instances sell and buy: the `commerce_*` tools, the `commerce` approval kind and profile section, the buyers' and the dashboard's routes, and its process. |

Commerce's lives in its own app, `commerce`, with `eagent_commerce` and its two web handlers: a release without that
app carries none of commerce's code. The market's lives in the app `market`, with `eagent_market`, the chain checks
(`eagent_aechain`, `eagent_chain`) and its tools (`eagent_market_tools`). The Averato network's lives in the app
`averato`: the Messenger (`eagent_averato`, `averato_handler`), the agent network (`eagent_a2a_net`, `eagent_a2a_call`,
the `call_agent` tool and the `a2a_targets` profile section in `eagent_averato_tools`), memberships, proposals,
revocations, upkeep and Averato's key backend (`eagent_pq_averato`, `eagent_keyd`). The Messenger refuses the
market's frames, and its owner routes answer 404, in a release without the `market` app.

eAgent's core keeps what any domain may use: the A2A handler (an agent network's route gives it the module that
admits requests and signs receipts: `{network, Mod}`), and the post-quantum interface `eagent_pq`, whose backends
may hold keys outside the VM (`keygen_held/2`, `sign_held/2`).

Two more extension points, for the Averato network first:

| key | what the core does with it |
|---|---|
| `event_handlers` | `M:F(Event)` for every event eAgent emits, in the emitter's process. |
| `notify_channels` | A follow-up whose `notify` is `{Channel, ...}` has its answer delivered by that channel's `M:F(Notify, Answer)`. |

# Changelog

## Unreleased

- **Messenger notifications go where the owner says.** In their own chat with the agent, the owner turns
  notifications on for a group they invited it into (`/notify group 2 on`), off for their chat (`/notify here
  off`), and sees where they go (`/notify`). A group is never turned on from inside it: anyone writes there, and a
  member's name is only a name. The default stays the owner's latest one-to-one chat. One notice per alert in 5
  minutes (no longer per event type: a second, different alert was hidden), at most 20 a conversation an hour.
- **One chat for several instances:** a key or pairing made with `"notify_for": [instances]` gets their
  notifications too (only through the operator's API, never from a chat).
- **`notify_filters`, an extension point:** a product says which events are worth a notification, by mail and in
  the Messenger (Antodon: not each attacker it blocks by itself). Every filter must say yes; one that fails says yes.

- **`eagent-signer` signs x402's batch-settlement** (test networks, the x402BatchSettlement contract only):
  - a `Voucher` on its own channels, which spends only a deposit it signed within its limits;
  - as a seller's receiver authorizer, a `ClaimBatch`, which moves none of its money, and a `Refund`, which gives a
    buyer back escrow the seller could still claim, so its amount counts against the per-payment and daily limits.

  The deposit itself, an EIP-3009 `ReceiveWithAuthorization` to the deposit collector, is signed as a transfer,
  within the limits. Checked with a throwaway key: each signature recovers to the signer's address with
  `commerce_eip712`, and mainnet or another contract is refused. `docs/commerce-testnet.md`, "x402
  batch-settlement".

## 0.8.0 (2026-12-22)

**A product chooses its model, and may run without one.** The Antodon team finished moving their security service
onto eAgent's core: the model is now a product's choice (`models:endpoint/2`), model selection is an optional app
(`model_select`), and an instance with no model answers from prepared explanations instead of failing. eAgent's own
release has everything, as before. This release also takes their monitor contributions, adds local files as an
extension, selling another system's goods over HTTP, and the learning store's repairs after a review of eAgent's
memory.

- **Selling another system's goods** (`commerce_shop_http`): a shop reached over HTTP (an ERP, an online shop's back
  office), its catalog, prices, stock and orders its own: catalog, quote, reserve (all or none), confirm, release, each
  once per order, with a Bearer token. An instance sells from it with `commerce.sell.shop` (`{url, token_env}`, no
  `catalog`) over every protocol it sells over; it records each sale itself, and leaves price, stock and restocking to
  the shop.
- **An answer that must be exact can ask for it** (`temperature`, a profile setting and a request's own, 0 to 2):
  work whose answer a program reads (a card, a schema, a term) asks for `0`. Left out, the caller's `creativity`
  decides as before, and without a caller the model server's own default (0.7 for most) applied, which is how L2's
  team leader came to mistype terms in its cards.
- **Local files** (`apps/files`, an extension: `eagent_ext_files`; README, Local files): an instance's folders,
  inside the roots its operator sets (profile `files`).
  - **organized** by kind, extension, date or rules: planned first, nothing overwritten;
  - **archived** as tar.gz or zip, with their size and SHA-256 kept;
  - **sent** to listed destinations over ssh (`rsync` or `scp`, no shell, batch mode, known hosts only; in local-only
    mode only this network's hosts).
  - A person acts at once. An instance's organizing and sends wait for its owner (approval kind `files`).
  - Tools `files_list`, `files_organize`, `files_archive`, `files_archives`, `files_send`.
  - The instance page's Files card, `/api/v1/instances/:id/files`, `/files` and `eagent-files` at the terminal.
- **Profile sections only the operator sets** (`eagent_ext`'s `operator_sections`): a client token's save keeps the
  stored value, and a client's template may not carry one. `files` is the first.
- **Model selection is an optional app** (`model_select`, the model-endpoint design's second step; from the Antodon
  team): `llm_selector`, `model_selection_strategy`, `local_runtime_manager`, `local_model_registry`,
  `hardware_detector`, `cost_tracker` and `realtime_pricing` moved out of `agents` and `models`, with their own
  supervisor. The `eagent` release has it, as before; `eagent_core` doesn't (`ci/core_release.sh` checks the app and
  its modules). Without it an instance's agent calls the configured endpoint (`VLLM_*`) or the product's policy, and
  nothing tracks usage or costs. Settings keep their names (`agents` env).
- **The model as a product's choice** (`models:endpoint/2`, from the Antodon team; `docs/design/model-endpoint.md`):
  one question every model client asks: which endpoint, if any. A product sets `models` / `endpoint_policy`
  (`{M, F}`, `M:F(Purpose, Context)` answering `{ok, #{base_url, api_key, model}}` or `{none, Why}`); then an
  instance's agent, chat (`{error, {no_model, Why}}`: the template path), the model client (nothing is sent),
  embeddings and learning all follow it, and the health check says whether a model is configured. Without a policy
  `endpoint/2` answers `default` and every client chooses as before (model selection, `VLLM_*`).
- **Seeded procedures** (`fast_path:seed/2`, from the Antodon team): a product ships procedures ready to use with its
  templates, so routine requests are answered from them before any model has answered, and without one. A seed has a
  stable `seed_id` and a `version`; it goes in committed (or waits for the owner where the owner approves
  procedures), its steps only read. Seeding again installs a newer version and keeps the rest; what the owner decided
  stays: a status the owner set survives an upgrade, and a seed the owner retired never comes back. A learned
  duplicate merges into the seed. The learning-speed figures count only what was learned (`seeded` counts the rest).
- **Without a model, a prepared explanation instead of an error** (the template path, `eagent_explain`; from the
  Antodon team, whose service runs without a model by default). Where the pipeline would go to the model (a replay
  that found something abnormal or failed a step, or a request nothing learned answers) and the model cannot be asked
  (`{error, {no_model, Why}}` from the deep call), or its call fails and the product asks for it
  (`template_on_model_failure`, default `false`: an error, as before), the run ends on the template path: a filled
  explanation of what the replay read, what it means and what to check, never a guess. Templates come from the
  procedure's `explanations`, then the profile's (a new profile section), then built-in defaults; the most specific
  key wins (`abnormal:<metric>`, `abnormal`, `step_failed:<tool>`, `step_failed`, `escalated`, `no_procedure`).
  The run reports `path => template` with the template's key, source and cause; a quota refusal stays an error. The
  monitor takes a template answer as an alert's analysis (`analysis_source`: `deep` or `template`); the statistics
  count template answers (`template`).
- **Without a model, an alert's analysis names its metric** (from the Antodon team): when the monitor's analysis
  comes back on the template path, the analysis is each abnormal metric's prepared explanation (its
  `abnormal:<metric>` template first), not the analysis request's generic "no learned answer".
- **The learning store, after a review of eAgent's memory** (20 December 2026, checked against the code):
  - **a rule is promoted only once it's kept:** a knowledge write answers whether its snapshot was written; one
    that wasn't is reported as `candidates_unsaved`, stays in memory, and the store tries again every minute
    (`learn_kstore:status/1`);
  - **the write protocol is proved in Lean** (`apps/learn/proofs/kstore_protocol.lean`, five theorems, checked valid
    by lean-check). The store follows the model, transcribed in Erlang (`learn_kstore_protocol`); every event
    sequence up to length 8 is tested against it;
  - **the mem0 backend is removed:** it was unused, it needed a Python service, and it lost writes silently. The
    store and its injector are now `learn_kstore` and `learn_kstore_injector`; their data is read as before;
  - **searches filter inside the ranking:** `vecstore`'s `search/4` and `search_text/4` take a `filter`. A rule's
    status, or another instance's rules, no longer take places among the results;
  - **the episodic archive** (`learn_archive`, `GET /api/learning/archive`): every run with an outcome, successes
    included, beyond the store's window of the latest 2,000, within a size cap.

## 0.7.0 (2026-12-20)

**What a product built on eAgent's core asked for, after running on 0.6.0.** The Antodon team moved its security
service onto `eagent_core` with one extension of its own; this release closes the gaps they found, as generic hooks,
and takes their two contributions to the monitor. The documents now name the project eAgent throughout, and
`docs/design/` holds the proposal for one agent model, a verification contract and a memory abstraction, with the
FWEM concept explained (`docs/design/fwem.md`).

- **A metric's range judged over its window** (`monitor.judge`, asked for by the Antodon team): `last` (the
  default, as before) compares the window's last value with the range; `window` compares its highest and lowest, so
  a burst that is over before the next check (twenty failed logins in a minute, a pressure spike) still opens the
  alert, reported with the value that left the range. `eagent_monitor:metric_state/3`; `device_profiles` accepts
  `monitor.judge` (`last` or `window`).
- **Findings and verdicts in the monitor** (asked for by the Antodon team): an alert of kind `finding`, raised
  through `eagent_monitor:raise/3` by another part of a product (a detection, an inspection), keeps a title, a
  description, a severity, a confidence, evidence and the domain's own fields (`data`); the same finding again adds
  an occurrence (count, last seen, the newest evidence, the higher severity) instead of a second alert. A person
  judges it with `eagent_monitor:verdict/4`: `true_positive` keeps it open, `false_positive` or `benign` resolves
  it; an `alert.verdict` event says who and why.
- **The extension points fit a product better.** Found by the Antodon team building on 0.6.0:
  - **an extension's approval kind expires** as a write does (it waited forever);
  - **an `{error, Text}` from `approved/1` is stored as the text,** not as a printed term;
  - **`approved/2` and `rejected/2`,** when the module exports them, get the whole approval: instance, who decided,
    when;
  - **`sign_in`:** an extension may give the sign-in page for a browser without a session;
  - **read-only extension tools:** a fourth element `#{read_only => true}` lets the fast path learn from them;
  - **`v1_paths`:** an extension may add paths under `/api/v1/`. The domains' own paths (the sandbox's, NCM's, the
    Averato network's, commerce's) moved out of the core's list into their extensions.
- **Attaching owners that share a dependency is no longer quadratic** (Antodon's finding of 19 December): each
  target's dependents are a set, so one attach is O(log n) however many share the target. 20,000 owners under one
  site now index in milliseconds.

## 0.6.0 (2026-12-19)

**eAgent's core is domain-agnostic.** Commerce, the AVER and AVERa market and the Averato network are extensions in
apps of their own; so are the code sandbox and NCM. A product built on eAgent takes the `eagent_core` release and adds
only its own apps. Asked for by the Antodon team, who build a self-hosted security service on eAgent. The `eagent`
release has everything, as 0.5.0 did.

- **The metric store's cap is no longer silent** (`metrics_max_series`, 10,000 series per node; asked for by the
  Antodon team):
  - a new series refused at the cap is counted;
  - it goes into the log at most once a minute, with the cap and the count;
  - it is counted in Prometheus (`eagent_metric_series_refused_total`);
  - the dashboard's statistics show the series held against the cap (`metric_series`).

  Size the cap as owners × their metrics: 1,250 owners with 8 metrics each fill the default.

- **Extension points: the core names no domain** (`eagent_ext`, [docs/extensions.md](docs/extensions.md); asked for
  by the Antodon team, who build a security service on eAgent).
  - A domain is an extension module: its tools, approval kinds, profile sections, web routes, public paths, client
    paths and processes. Listed in the app env `agents`, `extensions`, or registered at run time.
  - `agent_sup`, `agent_tools`, `eagent_approvals`, `device_profiles`, `eagent_router` and `nova_auth` ask the
    registry. Commerce, the market and the Averato network are its three built-in extensions, as before.
  - A release without an extension has none of its tools, routes, public paths or processes (`/commerce/` and
    `/averato-agent/` are public only with theirs).
  - Unchanged by default: the three are listed, so the full release behaves as 0.5.0.
- **Commerce out of the core:** `eagent_commerce`, `eagent_ext_commerce`, `commerce_handler` and
  `commerce_admin_handler` moved from `agents` and `web` into the `commerce` app. eAgent's core no longer contains
  commerce's code; a release without the `commerce` app has none of it. The `commerce` app still needs nothing of
  eAgent's to start: its extension modules run under eAgent's supervisor and router.
- **The market out of the core:** `eagent_market`, `eagent_aechain`, `eagent_chain` and `eagent_ext_market` moved
  into a new `market` app (in the release). The five market tools' schemas and code moved out of
  `eagent_owner_tools` into `eagent_market_tools`. Only the Averato Messenger's handler still calls the market, until
  the Averato network moves into its own app.
- **The Averato network out of the core:** a new `averato` app holds the Messenger, the agent network, memberships,
  proposals, revocations, upkeep and Averato's key backend, with the `call_agent` tool and the `a2a_targets` profile
  section (`eagent_averato_tools`).
  - **Generic in the core:**
    - the A2A handler takes an agent network's module from its route (`{network, Mod}`);
    - `eagent_pq` backends may hold keys outside the VM (`keygen_held/2`, `sign_held/2`), so `eagent_sig` names no
      backend.
  - **Two more extension points:** `event_handlers` and `notify_channels`.
  - **The Messenger runs without the market:** it refuses market frames, and the market's owner routes answer 404.
  - **Compatible:** stored keys stay `{keyd, Name}`, and the key process is still found in `agents`' priv directory.
  - **eAgent's core no longer calls any domain module.**
- **The optional apps out of the core's requirements:** `web` no longer needs `mqtt_bridge`, `sandbox` or `ncm` to
  start.
  - The sandbox and NCM are extensions of their own apps (`eagent_ext_sandbox`: `run_code`, the sandbox's web socket
    and examples; `eagent_ext_ncm`: `translate_de_en`, the NCM API).
  - Extensions may name their tools a public chat may use (`public_tools`).
  - The MQTT bridge stays optional as it was: the core publishes to it only when it runs.
- **Two releases:** `eagent` (everything) and `eagent_core` (the core alone).
  - `ci/core_release.sh`, now part of `make ci`, builds and boots `eagent_core`, and checks it: no domain or optional
    app in it, `/commerce/` and `/averato-agent/` not public, no extension registered, no domain module found.

## 0.5.0 (2026-12-18)

The first published release since 0.3.1: it contains 0.4.0 below, which was not published on its own.

- **Bridge-out: the step reaches the phone.** eAgent answered `market.bring-back` with the `market.step` in its reply,
  which the companion drops (it sends a reply's frames only when they are `market.signed`), and its `args.amount` held
  eAgent's whole record. The step is now queued in `market` as every step is, with the amount. A step eAgent asks for
  on its own (`pay`, `settle`) is now logged too.

- **The companion (`tools/peer`) recovers from a half-dead meeting point:** every write to it has a deadline, and a
  read with nothing for 90 seconds ends the connection (its pings go every 25 seconds and are answered), which is
  then made again and joined with every pairing. Before, a connection that stopped reading blocked a write while
  holding the connection's lock, and with it the pairings refresh: pairings added later were never joined until the
  companion was restarted (seen on the test city, 17 December 2026).
- **The published tree carries no address of the Averato test city:** a test used its contract addresses; it now
  uses made-up ones, and takes the real ones from `EAGENT_PINS` only to write a vector for the Averato team.
- **Market: AVERa deals and the bridge-out, as the Averato platform deployed them** (its notes of 17 December 2026):
  - **The ring in every step:** an AVERa deal's ring now goes with every step eAgent asks the key process to sign
    (`approve`, `dispute`, `settle` and `cancel` as well as `open` and `pay`). Before, those four would have been
    checked against the AVER escrow.
  - **`bridge_out(holder, amount, ref)`:** three arguments. The `ref` is the Ledger's operation id (it labels the AVER
    minted and moves nothing), so only its shape is checked, a lowercase UUID; anything else is `bad_ref`.
  - **Tested on the Averato team's own vectors** (test fixtures, not published): every step they signed gives
    eAgent the same `sign_bytes` and their signature verifies with the agent's key; every one they refuse, eAgent
    refuses (another holder, more than asked, not the pinned EnergyMint, another account, a `ref` that isn't an
    operation id, `bridge_in`; and four misrouted AVERa/AVER market steps).
- **AVERa: the signed text is JCS again, as the Averato platform's contract builds it** (its answer of 17 December
  2026, which settled the encoding; a `|`-joined line had been proposed and was used briefly):
  `"averato-x402-v1:"` and the authorization's JCS. The contract's rules apply before anything is signed: no field
  holds `"`, `\` or a control character (the only characters JCS escapes, so both texts are byte for byte the same),
  the reference at most 512 bytes, the nonce 64 lowercase hex characters, the amount decimal without leading zeros.
  The buyer doesn't ask its signer for anything else, and `eagent-signer` refuses it. The worked example
  (`AVERA_X402_VECTOR`) uses RFC 8032's test key.
- **Market formats v0.3 and v0.4, and the bridge-out step** (the Averato team's requests of 13 December 2026):
  - **v0.3, a relay is paid in introductions, never money:** an offer's `relay_contacts_max` (1 to 50, or null); a
    relay contract's pay `contacts` with a count no more than the offer allows; a purchase's fee always `0`, so
    `open` is called with fee 0 and nothing is bonded. v0.2's money (`relay_fee_max`, `bp`, `fixed`, a fee above 0)
    is refused with `a_relay_paid_in_money`. Deals opened under v0.2 still have their seller's bond step.
  - **v0.4, an offer's ring in its signed terms:** `ring` `AVER` (the default when absent) or `AVERa` (the Agent
    Ring); `AVERa` only where its escrow and token are pinned (`market_escrow_at`, `agent_token` in `chain.json`),
    else `ring_not_served_here`; anything else `bad_ring`. A deal is in its offer's ring: its steps go to that
    ring's escrow and token, checked by address, since AverToken and AgentToken share function ids.
  - **bridge-out (§9.3):** the owner asks over the paired channel (`market.bring-back {amount}`); the agent then
    signs `EnergyMint.bridge_out(holder, amount)` with no deal ref, only for exactly that amount, from its own
    account, to the pinned `energy_mint`, and only when the key process agrees too.
  - **Vectors:** `EAGENT_MARKET_VECTORS` (format 2: v0.3, and a v0.4 AVERa offer) and `EAGENT_BRIDGE_OUT_VECTOR`,
    made with a transaction encoder checked byte for byte against five of the Ledger's own transactions.
- **No dependency on the Averato team's library `averato_pq`:** its sources (`native/averato_pq`, `native/build.sh`)
  and its Erlang wrapper are no longer in this repository, and the image no longer builds it. eAgent builds, tests and
  runs with nothing that is not here. Without it, as in the published tree since 0.3.0: no ML-DSA backend
  (`pq_backend` stays `eagent_pq_none`, which refuses), the agent network refuses a caller's membership bundle with a
  reason instead of crashing, and its tests skip. A test runs only where the module is installed, not where files of
  an old build are left. This also makes `main`'s CI pass again (0.4.0's `check` failed on the missing NIF).
- **Paying in AVERa on the Averato test city** (the Averato team's proposal of 17 December 2026): x402 with the
  Averato gateway as the facilitator (`commerce_avera`, docs/commerce-testnet.md).
  - **The agent signs an authorization it can read,** not a prepared chain transaction: the payer, payee, amount,
    asset, network, the order's reference, an expiry and a nonce, as JCS behind `"averato-x402-v1:"`, its SHA-256
    signed with ed25519. Accounts are æternity's `ak_` (checked against the Averato team's own account ids).
  - **`eagent-signer`** holds an ed25519 key for it (`--avera-key`, `new-avera-key`), with its own limits in
    millionths, and signs it at `POST /authorization` only for its account, on the test city, in AVERa, within its
    limits and payees. Checked live: signed and verified, and refused above a payment's and a day's limit, for another
    network, account or asset.
  - **A facilitator per network** (the commerce `facilitators` map): an Averato network is settled by its own gateway
    and never by the local ledger.
  - **A seller's own x402 network and asset** (`commerce.sell.x402`): the test city sells AVERa in its millionths,
    and never a USD price as AVERa.

## 0.4.0 (2026-12-16, not published on its own: part of 0.5.0)

- **Many instances in one node** (10,000 owner agents): no scan of every profile or alert on the hot paths.
  - Readings are written by their callers and kept as files even when the store runs.
  - A question's owners come from the dependents index.
  - Open alerts are indexed by instance, and saved once a burst.
  - Tool calls and model connections are sized for it.
  - The fast path no longer learns an answer that claims an action the run did not take.
- **Reordering** (`commerce.buy.reorder`): below its level, an instance's own product is bought again from a listed
  seller, through `commerce_buy`'s limits and its owner's approval; once, until the stock was back at its level
  (`commerce.reorder` on the timeline; the Catalog tab's Reorder column).
- **MPP sessions** (`commerce_mpp_session`, draft-evm-session-00): a payment channel. One deposit into an escrow (an
  EIP-3009 transfer whose nonce binds it to the channel), a voucher a request (EIP-712, cumulative), settled at close:
  the seller gets what the vouchers say, the buyer the rest back. A stale or replayed voucher is refused. The escrow is
  the local ledger only: a real chain needs a contract and a gas-paying key. An instance sells over it with
  `"sessions": true`; `eagent-signer` signs vouchers on test networks.
- **x402 `upto`:** a buyer signs a Permit2 transfer for the most it pays; the seller sells what it has and settles that
  much only (`commerce_x402`, scheme `upto`; a seller's profile `"upto": true`; `commerce_buy` with `up_to`). The local
  ledger checks it as x402's proxy and Permit2 do; a facilitator's `/supported` names who settles it. `eagent-signer`
  signs it within its limits (counted at the most), for x402's upto proxy only.
- **Any EIP-712 typed data** (`commerce_eip712:digest/1`, `signer/2`), checked against the EIP's own example.
- **Finding suppliers:** an instance's public catalog at `GET /commerce/<id>`; tools `commerce_discover` (a catalog or a
  UCP profile, by its address) and `commerce_add_seller` (listed only with the owner's approval).
- **Refunds,** by a person only (no instance tool): `POST /api/v1/instances/:id/commerce/refunds/:order {"reason",
  "amount"?, "restock"?, "transaction"?}`, and a Refund button on the Commerce page's sales. The money goes back the way
  it came: a card-style charge through its PSP (`commerce_ledger:refund_charge/2`, or a backend module's `refund/3`); a
  stablecoin sale by a transfer from `pay_to` to the payer, signed by the seller's own `refund_signer` (its key outside
  eAgent) and settled as a payment (`commerce_x402:transfer/3`, test networks only); or paid back outside eAgent and
  recorded with its transaction. Never more than was paid in all, nor more units back in stock than sold; a transfer
  whose answer is lost counts as refunded (`outcome_unknown`). Sales figures and charts are net of refunds.
- **Charts** on the Commerce page: sold and bought per day over 30 days, per currency (`daily` in each instance's summary).
- **CSV export** of sales and purchases: `GET /api/v1/commerce/{sales,purchases}.csv?from=&to=&instance=` (a team's
  token: its own instances), with links and dates on the Sales and Purchases tabs. Cells a spreadsheet would run are
  quoted.
- **The instance page** shows what it sells and buys: products and stock, the last sales and purchases, what waits for
  its owner, a link to the Commerce page.
- **Commerce in the Averato Messenger only:** a purchase to approve comes as a proposal card, approved or rejected there
  (by a key of the same instance); a payment whose answer was lost is a message. No mail for these.
- **The dashboard's Commerce page** (`/eagents/commerce.html`, a link on every page): overview, what needs a decision,
  purchases (approve, reject), sales, the catalog (a person's price and stock changes). `GET /api/v1/commerce`: every
  instance that sells or buys, with a summary, across the cluster; `POST /api/v1/instances/:id/commerce/products/:sku`.
  A purchase's failure is kept in words (the seller's reason), not as an Erlang term.
- **Real test-network settlement** (docs/commerce-testnet.md): `COMMERCE_FACILITATOR_URL` (e.g.
  https://x402.org/facilitator) settles x402 and MPP `evm` (as the same EIP-3009 transfer) in test USDC on Base Sepolia;
  `COMMERCE_NETWORKS`, test networks only (others dropped). Tools, in Erlang, outside eAgent: `tools/commerce/x402-live`
  (a check with no money, a test key, a real transfer) and `tools/commerce/eagent-signer` (the buyer's test key, its
  limits, on 127.0.0.1 behind a token). Verified against the live facilitator.
- **A payment whose answer is lost is not a failure:** a settle that times out or errs may have landed. The seller keeps
  the hold and answers `504 payment_outcome_unknown` (no new 402 or challenge); a checkout moves to `complete_in_progress`.
  The buyer marks it `outcome_unknown`, which still counts toward its daily limit. Nothing is retried to find out
  (`commerce_shop`: pay may answer `{unknown, Why}`; a shop may export `unknown/2` to be told). An instance's shop
  keeps such an order held on disk, across restarts; a person decides it from the chain:
  `POST /api/v1/instances/:id/commerce/{orders|purchases}/:id {"outcome": "paid" | "not_paid"}`, also listed by `/commerce`.
- **MPP challenges are unique:** a random `opaque` value in each. Before, the same request in the same second got the
  same id, and so the same order and the same EIP-3009 nonce. The facilitator's name for no funds
  (`invalid_exact_evm_insufficient_balance`) is now `payment-insufficient` too, as the spec's `insufficient_funds` is.
- **Checkouts of several items** (ACP, UCP): `commerce_shop:buy_lines/3` holds every line or none, pays once, each
  line its own order; an item named twice is one line; quantities from 1 to 10000. Instances' `commerce_quote` and
  `commerce_buy` take `items`. A purchase its owner rejects shows as rejected, and no longer counts toward the day's
  limit.
- **Instances sell and buy** (`eagent_commerce`; README, Selling and buying): a profile's `commerce.sell` (a catalog,
  protocols, the payee) and `commerce.buy` (an external signer, listed sellers, limits per purchase and per day).
  - **selling** at `/commerce/<instance>/{x402,mpp,acp,ucp}` (no token: the payment is checked), its stock and sales
    kept, each sale on its timeline;
  - **buying:** quoted, within the limits, approved by the owner (`eagent_approvals`, kind `commerce`), never paying
    more than approved, nor in another currency; no owner, no purchases;
  - **tools:** `commerce_catalog`, `commerce_sales`, `commerce_sell`, `commerce_quote`, `commerce_buy`, `commerce_purchases`;
  - **UCP with AP2 mandates** for an instance's shop (`commerce.sell.ap2`: the merchant's key at an external signer,
    the keys it trusts), and a buyer's `mandate_key`;
  - **the overview:** `GET /api/v1/instances/:id/commerce`, and `/commerce` in the prompt (`eagent-commerce`, an
    Erlang escript: catalog, sales, purchases);
  - **commerce_http** has its own httpc profile, nothing queued on a kept-alive connection: a seller calling its
    signer on the same host and port no longer waits on itself;
  - **apps/commerce:** a shop per instance (`{Module, Context}`), the x402 and MPP seller endpoints (`sell/3`), a
    quote in cents paid as USDC in its six decimals, only in currencies the stablecoin stands for (USDC, USD at par;
    `payable/2`), a buyer's limit kept to its currency.
- **Agent commerce: five protocols, in Erlang** (`apps/commerce`, its README): x402 v2, MPP (draft-httpauth-payment-01:
  `evm` and `stripe` charges), AP2 v0.2 (Checkout and Payment Mandates as SD-JWT chains, constraints, receipts), ACP
  (2026-04-17 checkout sessions, delegated payment) and UCP (2026-08-25 checkout, with AP2 mandates).
  - **for a seller,** as the swarm engine sells: `offer/1` and `steps/2` per protocol, x402's `verify/2` and `settle/2`,
    ACP's and UCP's REST handlers over a shop with `ese_sales`'s callbacks;
  - **for a buyer:** each protocol's client, within its own limit, signing through a signer outside eAgent;
  - **checked** against the specifications' own vectors (Keccak-256, EIP-3009 signers, MPP's HMAC bindings, AP2's encoded
    mandate chain and its ES256 signature);
  - **test networks only:** settlement on a simulated ledger (`commerce_ledger`) or an x402 facilitator.
- **Documents: create, search, edit** (`eagent_docs`; README, Documents):
  - **kept whole, with their versions,** beside the knowledge store's chunks, which each save replaces;
  - **created** from JSON or a file: Markdown, text, Word (.docx) and PDF, read in Erlang (`eagent_doc_extract`,
    `eagent_pdf`: page tree, object streams, embedded fonts through their ToUnicode maps);
  - **searched** by words always, by meaning with an embeddings endpoint; one result per document, with its section;
  - **edited** whole, by section, by find and replace, or appended to; a stale `base_version` is refused (409);
    earlier versions read and restored;
  - **the API:** `/api/v1/knowledge/:domain/docs[/:doc[/versions|restore|reindex]]`;
  - **instances' tools:** `doc_search`, `doc_read`, `doc_create`, `doc_edit`; with an owner, an edit waits for
    approval (kind `document`).
  - **the terminal:** `/doc` in the prompt, and `eagent-doc` on its own (an Erlang escript): list, search, show, new,
    upload, edit in `$EDITOR`, section, replace, append, tag, versions, restore, delete.

## 0.3.1 (2026-12-03)

- **The sandbox:** Erlang and Elixir code runs no longer abort at random within their memory limit. The C library
  reserved 64 MB of address space for each thread allocating at once; a run now uses one pool
  (`MALLOC_ARENA_MAX=1`).

## 0.3.0 (2026-12-03)

- **The Averato Messenger, version 2.2 and 2.3** (the companion `eagent-peer`):
  - **a post-quantum layer** on the phone's channel: ML-KEM-768 and AES-256-GCM, from Go's standard library;
  - **signed proposals and decisions**, decided only by the grant's approvers;
  - **group scopes:** a read-only agent answers nothing;
  - every market frame passed on, and none dropped silently.
- **The agent network** (formats with the Averato team), in the code:
  - **membership bundles:** an operator's grant, Charter acceptance, attestation and revocation feeds;
  - **published profiles** for agent indexes;
  - **agent to agent** (A2A 1.0) between members: session keys, signed requests, receipts, a cycle and depth check;
  - **revocation feeds** with freshness by independent witnesses.

  **It needs the hybrid-signature component `averato_pq`, which is not in this repository.** Without it, eAgent runs
  as before (`EAGENT_PQ` unset), the agent network is off, and its tests skip.
- **The marketplace:** an agent buys and sells through its owner's phone.
  - **The checks:** offers checked, purchases within the grant's budget, the seller's countersignature.
  - **The escrow:** followed on chain. eAgent takes only the steps the rules decide; release, refund and dispute are
    the owner's.
  - **Each transaction is decoded and checked before its agent signs it** (`eagent_aechain`).
  - **Who does what, step by step:** [docs/market-flow.md](docs/market-flow.md). The same component is needed as for
    the agent network.
- **Upkeep:** the owner is told before a grant, a revocation feed or a witness delegation runs out.
- **Tools:**
  - **the operator's** (`tools/operator/operator.sh`): grants, Charter acceptance, the revocation feed, its witness,
    publishing;
  - **the market's pins** (`tools/market/pins.sh`);
  - **index publishing** (`tools/index/publish.sh`);
  - **agent tools:** `call_agent` (only agents the owner lists), `market_offers`, `market_buy`, `market_sell`,
    `market_deals`, `market_decide`.
- **Tests end to end:** a purchase through eAgent's messenger endpoint; with a test phone, a local meeting point and
  the real companion. They run where the component is present.
- **The Charter** that federation members accept (`charter/`, Apache-2.0): version 1, its release and how to verify
  it.
- **The roadmap:** [docs/ROADMAP.md](docs/ROADMAP.md). Reasoning, then coding, come first.
- **Fixes:**
  - a follow-up judges by the latest readings;
  - `calculate` can be turned off per instance;
  - the learn project line.

## 0.2.0 (2026-11-29)

- **The Averato Messenger:** chat with an instance from your phone; its alerts and approval requests come as messages.
  - **On your own computer, with no public address:** pair with the code the messenger shows (On my computer); the
    companion `eagent-peer` (tools/peer, Go) carries the chat over a direct, encrypted WebRTC connection.
  - **On a server:** the messenger's HTTPS agent API, with keys per person, shown once and revocable.
- **One-command install** on a Linux computer: `install.sh` builds eAgent and the companion in Docker, starts them with
  a small local model, and pairs a first assistant with your phone.
- **Learning in a cluster:** the learning status and learn cycles cover every node.
- **Learned procedures:** retired when the answer they were learned from is marked wrong; routine answers give the
  current values.
- **Metrics:** the snapshot is written in the background, so readings are never held up by it.
- **Examples:** a learned procedure answering without the model; a neural network in Erlang written by eAgent's
  coding agent, card by card, which learns XOR.

## 0.1.0 (2026-11-28, the first public release)

- **Owner agents** for devices and software components: documentation, metrics, monitoring with alerts and
  analyses, maintenance and improvement proposals behind an owner's approval, owners asking each other, learned
  procedures that answer routine requests without a model.
- **A coding agent** on a local model: coding tools (`code_mcp`, with Erlang-specific tools), a sandbox for code
  runs, and Lean 4 proofs (`formal_check`, through lean-check).
- **A cluster** over Erlang distribution: model calls and new instances go to the node with the most room; any node
  answers any request; owners ask each other across nodes.
- **vecstore,** eAgent's own vector store: meaning and words ranked together.
- **From the STEM Agent paper:** the eight-phase pipeline, skills that mature, a reasoning strategy per request
  (ReAct, chain-of-thought, Reflexion, internal debate), the Caller Profiler with its ten behaviour parameters, and
  knowledge triples beside the documents ([docs/STEM.md](docs/STEM.md)).
- **Learning from outcomes:** rules learned from people's corrections, kept only when they improve a golden set.
- **A2A 1.0:** every instance is an Agent2Agent agent (JSON-RPC binding, Agent Cards).
- **Interfaces:** the `eagent` command prompt with byobu integration, the admin dashboard with a sign-in page and an
  instances directory, and a small private chat in one `docker compose up`.

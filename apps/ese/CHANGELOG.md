# Changelog

## 0.7.0

Two more things a domain now chooses itself, both found by the Antodon team (a security service on eAgent):
- **The model budget's levels are the domain's.**
  - Before, `ese_model` knew the satellites' levels (`satellite`, `plane`, `shell`, `constellation`), and ignored any
    other level a domain gave in `model_budget`.
  - Now the defaults are `entity` (no model) and `cluster` (60 calls a simulated minute, 4 at once, 200 waiting).
    Any level `model_budget` names is taken as it gives it; a partial one is completed from the default, or from no
    budget. A level not named has no budget.
  - The managers' goal timeouts are scaled per level by `goal_timeout_factors` (default `#{cluster => 0.7}`, any
    other level 1.0), no longer by the satellites' names.
- **The owner agent's monitor settings are the domain's too.** A domain's profile part (`ese_agent:profile/1`) may
  give `monitor`, eAgent's monitor section: the window, the judge, the cooldown. It is merged over eSE's defaults
  (every 1 minute, a 1-minute window, a 10-minute cooldown). A security domain judges its metrics over a window.
- **For a domain upgrading with levels beyond `entity` and `cluster`:** set `model_budget` and `goal_timeout_factors`
  for them in its own config. The satellites' were:
  - `model_budget => #{plane => #{per_sim_minute => 10, concurrent => 1, queue => 20}, shell => #{per_sim_minute => 2,
    concurrent => 1, queue => 5}, constellation => #{per_sim_minute => 1, concurrent => 1, queue => 2}}`;
  - `goal_timeout_factors => #{cluster => 0.7, plane => 0.8, shell => 0.9}`.

## 0.6.0

Two things a domain could not choose before, both kept generic (the satellites' behaviour is unchanged):
- **The domain's own model** (`model_backend => {module, M}`): the gate calls `M:model_call(Request)` for each call
  it lets through, in a worker of its own, with the request's level in it; the domain decides which model and how
  (eagent, a gateway, a local server). A crash takes the no-model path (`model_failed`). Until now the gate had only
  its fake model.
- **The incident's words** (optional entity callbacks): a cluster manager whose aggregate first shows degraded or
  held entities asks `incident_prompt(MgrId, Agg)` for what to ask the model, and `incident_rules(Agg)` for the
  no-model path's analysis. Without them the texts are as before (written for entities that actuate).



**eSE is domain-agnostic again: the commerce domain is in its own repository,
[commerce-swarm-eagents](https://github.com/averato/commerce-swarm-eagents).** The engine knows entities, owners,
managers, rules and a clock, never what an entity is; domains are built on it, as the satellites are.
- **Moved out** (renamed `ese_*` → `cse_*` there, with their tests, benchmarks, tools and the guide's chapters):
  the sellers and the sales desk, fair drops, the operators' API, x402 (server, client, the HTTP fronts), A2A, the
  ACP, UCP and MPP shops, wallets, signers and the chain's reconciliation, everything 0.4.0 added for selling. Their
  settings are app env `cse` there.
- **Kept, for any domain:** the write-ahead log store (`store_backend => wal`), `restore_on_start`,
  `action_rejected/4`, and the static checks.
- **New:** `ese_mgr:epoch/1`, a manager's current epoch, so a domain need not read the engine's tables.
- **For upgrading from 0.4.0:** a node that sold with eSE adds `cse` (commerce-swarm-eagents) beside it, renames
  the modules, and moves `sales`, `sales_nodes`, `wallet_scope`, `wallet_nodes`, `x402`, `commerce`, `admin_token`
  and `metrics_token` from app env `ese` to `cse`.

## 0.4.0

**Selling at a peak**, a domain that comes with eSE, for a product company's server: many sellers per product, a
sales desk that sheds a peak at the door, and selling to agents over x402, on HTTP and over A2A. Opt-in; satellites
behave as before.
- **Sellers** (`ese_sales_entity`, `ese_sales_rules`): a product's stock split over N sellers, each an eSE entity
  with its own owner, so no single process is in the way of every order. The Safety Validator's rules: no stock sold
  that is not there, only at the seller's own price, a bounded number of unpaid holds, prices within a floor, a
  ceiling and a largest step. Books that do not add up put a seller in safe hold. Unpaid holds go back to stock on
  the clock (`hold_ttl_s`).
- **The sales desk** (`ese_sales`): orders run in the caller's process, with no queue in front of the sellers.
  - **Admission:** at most `max_in_flight` orders at once, `buyer_rate_per_s` per buyer; beyond them,
    `{busy, RetryAfterMs}` at once.
  - **Per order:** a buyer's quota of a product (`max_per_buyer`); an order gathered from several sellers when no
    single one has it, all or none; sold out answered without asking any seller.
  - **One outcome per order id;** a payment taken for a hold that is gone is kept for a refund, never charged twice.
  - **Its parts for an external checkout:** `reserve/1`, `confirm/2`, `release/1`; products, prices and restocking.
- **x402** (`ese_x402`, version 2): a catalog and `POST /orders` with `PAYMENT-REQUIRED`, `PAYMENT-SIGNATURE` and
  `PAYMENT-RESPONSE`; a facilitator's `/verify` and `/settle` over HTTP (or a module). Wire-compatible with eagent's
  x402 example: its wallet proxy bought from an eSE node with real EIP-712 signatures through its facilitator.
  `ese_x402_httpd` serves it with OTP's inets.
  - **The amount is in the asset's units:** a price in USD cents is scaled to USDC's 6 decimals. Only USDC and USD at
    par are sold over x402. Before, a cents price was asked as USDC units, 10,000 times too little; eagent's commerce
    had the same fault and fixed it, which is how it was found.
- **A2A, paid with x402** (`ese_a2a`): the desk as an A2A agent (A2A 1.0 and 0.3), its Agent Card declaring the A2A
  x402 extension (`https://github.com/google-a2a/a2a-x402/v0.1`).
  - **A purchase is a task:** input-required with `x402.payment.required`, then the buyer's `x402.payment.payload`.
  - **Its end:** completed with `x402.payment.receipts` and the order as an artifact; or failed with
    `x402.payment.error`; or rejected when sold out.
  - **A task decides its payment once.**
  - **Checked live** with real signatures against eagent's example facilitator.
- **ACP, UCP and MPP through eagent's commerce** (`ese_commerce`, `ese_shop_acp`, `ese_shop_ucp`, `ese_shop_mpp`):
  - **Served when eagent's `apps/commerce` is on the node;** answered 404 when it is not. There is no dependency.
  - **Its checkouts are paid through the desk:** `ese_sales:buy/2`, with admission, sold out at once, and an order
    paid once.
  - **Only the products whose `protocols` list the protocol** are sold over it.
  - **Their rate counts the request's peer;** an MPP buyer that names no `source` is known by its peer.
  - **Checked:** eagent's own ACP, UCP and MPP clients bought from eSE over HTTP (`ese_commerce_test`, with
    `ESE_COMMERCE_EBIN`). MPP was paid both ways: evm, an EIP-3009 authorization settled in eagent's ledger (80 USDC
    for 2 × 40 USD), and stripe, a payment token.
- **Buying:** any entity or process of a node may pay, within its wallet.
  - **`ese_wallet`:** a buyer's limits, checked before anything is signed:
    - per payment, per period;
    - networks (a test network by default), assets, payees;
    - an approver above an amount.

    The budget is reserved atomically, refunded when a payment is not settled, and kept with a durable store.
  - **`ese_signer`:** whoever signs; eSE never holds a key. `ese_signer_http` asks a signer service.
  - **`ese_x402_client`** (x402 over HTTP) and **`ese_a2a_client`** (A2A with x402).
  - **A payment whose answer was lost stays spent,** and is sent again unchanged.
  - **Checked live:** an eSE node bought from another over HTTP, with real signatures and the example facilitator.
  - **And on Base Sepolia,** through the public facilitator x402.org: a genuine signature was verified and refused
    only for the test key's empty balance; a tampered one was refused as invalid.
- **A restart:** with a durable `store_dir` and `restore_on_start`, the desk sells again as before. It keeps:
  - its products, prices and managers (`sales-products.dets`);
  - its held and final orders (16 files), so a paid order is never sold twice and a held one can still be confirmed;
  - the buyers' quotas.

  On disk, about 11,000 to 17,000 orders a second (8 to 32 sellers); the desk's part costs 5 to 13%.
- **eagent owners for sellers:** their profile (stock with its minimum, held, sold, revenue), readings, and two
  device-API commands, `restock` and `set_price`, each after its owner's approval.
- **The engine, two additions for any domain:**
  - **`unversioned_actions/0`** (an optional `ese_entity` callback): actions that commute may come without an
    `expected_state_version` and are decided at the current one. Many callers reserving from one stock would
    otherwise refuse each other as stale.
  - **The validator's `figures`** in a command's outcome.
  - **`validator_state/3`** (optional): what an actuation is decided on, for that action only. Before, a seller's
    whole holds were copied into every decision, and one seller with 1,000 orders at once sold 5,700 a second; now
    11,600.
  - **`validator_route/0`** (optional): `entity` decides each entity's actuations by its own validator shard. The
    default stays `cluster`. A product's sellers had all gone through one shard.
- **Under load** (`tools/bench_sales.sh`, results in `docs/results/bench_sales.jsonl`): about 120,000 orders a
  second on one 20-core node (16-32 sellers). 10,000 items in a drop sold out in under a second to 20,000 buyers,
  never more sold.
  See the guide's "Measured".
- **A review of the branch, its findings fixed** (each with a test):
  - **One charge per order:**
    - an order that finished while a second request for it was in its check was paid again;
    - a settlement that did not answer was taken for a failure (the order is now kept, `unsettled`);
    - a seller command that timed out was taken as refused (it is now asked again with its key).
  - **Budgets:** a buyer resending a payment still settling was refunded (409 `in_progress`, 429, and A2A's
    task now shown `working`).
  - **Robustness:**
    - the desk crashed on a held order whose product was not registered after a restart;
    - quotas on disk could be written out of order;
    - the per-buyer rate was keyed on x402's unverified payer;
    - ACP and UCP answers had two Content-Type headers;
    - x402's settings were merged on every call.
- **The warehouse's events** (`stock_event/2`, `stock_report/1`): goods received restocked, goods lost withdrawn from
  free stock (the sellers' new `withdraw`), a shortfall reported, each event once by its ref; also over the
  operators' API and the sellers' agents.
- **Fair drops** (`ese_drop`): entries in a window, a random draw as large as the stock, a claim window for the
  winners (each once, proved by the payment's payer), then the rest to everyone. The desk enforces it for every
  protocol; x402 has entry endpoints.
- **A write-ahead log for the store** (`store_backend => wal`, `ese_wal`): the partitions' tables in memory, each
  change appended to a log first, one group commit per partition, replayed at start and compacted. Durable selling
  went from 11,000–17,000 orders a second to 28,000–52,000, and p99 from 290–680 ms to 60–340 ms. dets stays the
  default.
- **One product sold from several nodes** (`sales_nodes`): each desk sells its own slice, then holds an order on a
  peer's; the sale is kept where the stock is, and a confirm the peer does not answer is kept unsettled.
- **Budget shares** (`wallet_scope => shares`): each node spends its share of a buyer's budget and asks its peers for
  theirs, so a cluster never exceeds a budget, even in a partition. Spending is summed from each node's own reports.
- **An operators' API and Prometheus metrics** (`ese_admin`): stats, products, prices, restocking, orders,
  reconciliation and refunds over HTTP behind a Bearer token (closed until one is set); `/metrics` in Prometheus'
  format.
- **Refunds paid back:** a paid order not delivered is kept as a refund and paid by the desk's `refund_with`
  (`ese_x402:refund/1`: the seller's signer pays the payer through the facilitator). A refund payment is sent again
  unchanged until settled, so it is never paid twice. `refunds/0`, and `refunded/2` for one paid elsewhere.
- **Unsettled orders decided by the chain** (`ese_chain`, x402's `chain_rpc`): a nonce used by a transfer to us is
  paid; used elsewhere, or unused past its window, not paid. Checked read only on Base Sepolia against a real EIP-3009
  payment: its transaction found for its payee and amount, nothing for another.
- **`ese_signer_typed`:** a signer that signs EIP-712 typed data (eagent's `eagent-signer`). eSE makes the EIP-3009
  authorization. Checked on Base Sepolia: the signature is accepted, and only an unfunded key's balance is missing.
  `tools/x402-testnet` makes one real purchase once the key is funded.
- **Static checks and CI:** xref (undefined calls, unused locals, deprecated calls) and dialyzer are clean; a GitHub
  Actions workflow runs compile, xref, dialyzer and the tests. Dialyzer found two dead `case` clauses in
  `ese_procedures`, from 0.1.0, which are removed.
- **Measured through HTTP** (`tools/bench_http.sh`, two VMs): about 20,000 to 30,000 orders a second over x402. The
  node is CPU-bound, and inets and Cowboy sell as many. **`ese_x402_cowboy`** is an optional Cowboy front.
- **A checkout of several lines** (`ese_sales:buy_lines/2`, exported by the ACP and UCP shops for eagent's
  commerce). Admission, sold out and the check happen once; every line is held or none; one payment pays all;
  an unknown payment keeps every line, resolved together.
- **One budget for a cluster** (`wallet_scope => cluster`): one wallet leads under a global name and decides every
  reservation; the others keep copies and take over when it is gone. Checked with two nodes paying at once and the
  leader's node stopped.
- **Reconciliation of unsettled orders:**
  - **x402 does it itself:** the same authorization is settled again (it settles once). Paid: sold. Refused: released.
    "Already used": left to a person, since only the chain can tell.
  - **A person:** `ese_sales:unsettled/0` lists them, `reconcile/2` resolves one.
- **A second review, its findings fixed** (each with a test):
  - **Reconciliation:**
    - a refusal of the second settle ("expired", "insufficient funds") was taken for "not paid", although the first
      settle may have taken the money; now only "settled now" is concluded, the rest left for a person;
    - `reconcile/2` claims an order atomically and checks its outcome first;
    - a crashed check is retried;
    - unknown orders back off, and the round reads only the unsettled ones.
  - **ACP and UCP:** the rate's peer went through the process dictionary, which their session process never saw;
    it is now the shop's context.
  - **Multi-line checkouts:** a decided one is replayed in its first shape; a refused check is `invalid_payment`.
  - **The cluster wallet:**
    - hold ids are unique in the cluster, and a refund names its very hold;
    - a joining wallet takes the leader's copy, a new leader merges every node's;
    - the name-conflict message is matched as `global` sends it.
- **Tests:** 50, thirty-five new (the commerce test buys through ACP and UCP when eagent's commerce is loaded, else
  checks the 404).

## 0.3.0

Two additions for domains beyond the satellites, from the first one: a software-development flow whose goals and
tasks are eSE entities. Both are opt-in; satellites behave as before.
- **`restore_on_start`** (app env, with a durable `store_dir`): when the node starts again, each keeper brings back
  the owners its partition's store holds, from their snapshots (before, an owner came back after its own crash, but
  not after the node's). New: `ese_store:ids/1`.
- **`action_rejected/4`** (an optional `ese_entity` callback): an action that an entity's procedure proposed and the
  Safety Validator refused is told to the domain, with the reasons, which may change its state on it (committed as a
  new version). Before, only the procedure registry heard, and the entity proposed it again at every step.
- **Tests:** 15, two new.

## 0.2.0

- **Full eagent owners for any entity:** the generic part of satellite-swarm-eagents' eagent owner moves into eSE.
  - `ese_agent`: a new optional behaviour for the domain's part (profile, readings, device API commands).
  - `ese_eagent`: registers owner and group agents and records readings after every step.
  - `ese_device_api`: the device API's logic, which the domain serves over HTTP.
- **Settings:** `agent`, `eagent_owners`, `eagent_device_api`, `eagent_owner_name`, `eagent_analyze` (app env `ese`).
- **Tests:** 13, three of them for eagent owners, with stand-ins for eagent's API.

## 0.1.0

- **Origin:** eSE, separated from [satellite-swarm-eagents](https://github.com/quanterall/satellite-swarm-eagents)
  0.7.0. There it ran up to 1,000,000 light owners of simulated satellites on one node.
- **What moves out:**
  - the owner (`ese_owner`) and its domain behaviour (`ese_entity`);
  - the Safety Validator (`ese_safety`, `ese_safety_shard`) and its domain behaviour (`ese_rules`);
  - the clock and steppers;
  - the managers and their supervisors;
  - partitions, keepers and the store;
  - procedures, the model budget, events and metrics.
- **Configuration:** a domain sets `entity` and `safety_rules`; without them eSE refuses instead of assuming
  satellites.
- **Tests:** eSE's own, on a test entity (a point on a line with fuel).

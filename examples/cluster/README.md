# Cluster: eAgent on more than one node

eAgent can run as several nodes that share their work. Each node decides where work goes by what each node has free
at that moment. There's no central coordinator: every node knows the others and asks them for their load every 5
seconds.

## What moves, and how it's decided

**Model calls** go to the node with the most free model slots. A call from an instance on node a may run on node b,
with b's own model server and credentials, when a's model is clearly busier: by more than a quarter of its slots, so
calls don't hop back and forth over small differences. If the other node fails, the call runs locally. Only nodes
serving the same model qualify. An instance with its own model server, or the fallback model, always stays local.

**Instances** each live on one node, their home, which holds their profile, metrics, documents, procedures and
learning.
- **Any node accepts any request:** one for an instance on another node is forwarded there and answered as if it were
  local. The answer's `x-eagent-node` header says which node gave it.
- **A new instance goes to the node with the most room:** the fewest jobs and model calls in use, the lowest load per
  CPU, enough memory (under 2 GB counts heavily against a node), the fewest instances.
- **To choose a node yourself:** `PUT /api/v1/instances/<id>?node=eagent@<host>`.

**What every node shows:**
- **The instance list** contains all the cluster's instances, each with its `node`.
- **`GET /api/v1/cluster`** (operator level) shows each node's load and where the next new instance would go.
- **In the eAgent prompt,** `/cluster` shows the same table, and byobu's status line shows how many nodes are up.

```
$ eagent cluster
node              state  instances  model calls  jobs  load/cpus  mem free  model             score
*eagent@a.eagent  up     10         0/2          0/8   10.6/20    15 GB     Qwen3-Coder-Next  0.63
 eagent@b.eagent  up     1          0/2          0/8   10.6/20    15 GB     Qwen3-Coder-Next  0.54
(* this node; lower score = more room; the next new instance goes to eagent@b.eagent)
```

**When a node is down,** the others carry on. Model calls stay where they are, new instances go to the nodes that are
up, and requests for the missing node's instances answer `503` ("the instance's node is not reachable now", with
`Retry-After`) until it's back. The down node is noticed at once, from Erlang's own connection monitoring.

## Try it on one machine

The example adds a second eAgent, node b with its own data, to the [quickstart](../quickstart). `try.py` then shows
the distribution through eAgent's own API. Everything goes through node a, because any node accepts any request:

```sh
cd examples/cluster
./up.sh                 # a shared cookie (once, never printed), then both nodes
./try.py --failover     # placement, six questions at once, where the work ran; then node b stopped and started
```

A run here, with both nodes on the local coder model (2 model slots each):

```
== 1. The nodes, as node a sees them
  node         state instances  model calls   jobs   score
  a.eagent     up            5          0/2    0/8    1.05
  b.eagent     up            0          0/2    0/8    0.93

== 2. Six new instances, all created through node a; eagent places each where there's more room
  dist-1  -> b.eagent   (HTTP 200; node a expected b.eagent)
  ...
  dist-6  -> b.eagent   (HTTP 200; node a expected b.eagent)

== 3. One question to each, all at once, through node a
  dist-1  answered by b.eagent   after  32 s: First, we calculate $ 11 \times 37 $, which equals 407. Adding 1 gives
  dist-2  answered by b.eagent   after  12 s: First, multiply 22 by 37, which equals 814. Then, add 2 to get the fin
  ...

== 4. Where the model calls ran during step 3
  node          model calls run  of them for the other    sent to the other
  a.eagent                    4                      4                    0
  b.eagent                    8                      0                    4

== 5. Node b stopped
  dist-1 (on b) -> HTTP 503: the instance's node is not reachable now (retry after 30 s)
  a new instance now goes to: a.eagent
== 6. Node b started again
  dist-1 (on b) -> HTTP 200
```

What it shows:
- **Placement:** node b had no instances and node a had five, so all six new instances went to b. Each answer's
  `x-eagent-node` header says where it was placed.
- **Forwarding:** the questions went to node a, and node b answered them.
- **Model calls follow free capacity:** b's six instances all worked at once and filled b's two model slots, so b
  sent 4 of its 8 model calls to node a, whose model was idle. Node a ran them with its own model.
- **A node down:** with b stopped, its instances answered 503 with a retry time, and new instances went to a. When b
  came back, everything answered again; b rejoined by itself.

The counters in step 4 come from `GET /api/v1/cluster`: per node, the model calls run since it started, those run
for the other node, and those sent to the other node.

## On real machines

Each node is an eAgent container started with:

| variable | example | meaning |
| --- | --- | --- |
| `EAGENT_CLUSTER` | `eagent@10.0.0.1,eagent@10.0.0.2` | every node of the cluster, this one included |
| `EAGENT_NODE_NAME` | `eagent@10.0.0.1` | this node's name: the address the others reach it at |
| `EAGENT_COOKIE_FILE` | `/run/eagent/cookie` | the shared secret, the same file on every node (mode 644 inside a mode-700 directory, never printed) |
| `EAGENT_CLUSTER_URL` | `http://10.0.0.1:8080` | this node's HTTP API, as the other nodes reach it (for forwarding) |
| `EAGENT_DIST_PORT` | `9370` (default) | the one distribution port: the same on every node, no epmd |
| `EAGENT_MODEL_SLOTS` | `4` (default) | model calls this node's model server takes at once |
| `EAGENT_JOB_SLOTS`, `EAGENT_INSTANCE_SLOTS` | `8`, `100` (defaults) | how many jobs and instances count as full |
| `EAGENT_DIST_TLS_CONF` | `/run/eagent/dist-tls.conf` | optional: TLS distribution (below) |

Publish the distribution port and the API port only on the network the nodes share, for example a VPN address
(`ports: ["10.0.0.1:9370:9370", "10.0.0.1:8080:8080"]`), never on a public one.

**The nodes share their tokens:** `AGENTS_API_TOKEN`, client tokens and person tokens must be the same on every node,
because a forwarded request is authenticated by the node that answers it. A cluster is one eAgent.

### Security: what the cookie gives

The nodes form an Erlang cluster. **Whoever holds the cookie and reaches the distribution port can run any code on
every node.** So:
- keep the cookie file private: it's never on a command line or in the environment, and `run.sh` passes it to Erlang
  through an args file with mode 600;
- publish the port only on the private network the nodes share;
- for more than that, use TLS distribution with certificates, so a node must also hold a certificate your CA
  signed. Set `EAGENT_DIST_TLS_CONF` to a file such as:

```erlang
[{server, [{certfile, "/run/eagent/node.pem"}, {keyfile, "/run/eagent/node.key"},
           {cacertfile, "/run/eagent/ca.pem"}, {verify, verify_peer}, {fail_if_no_peer_cert, true},
           {secure_renegotiate, true}]},
 {client, [{certfile, "/run/eagent/node.pem"}, {keyfile, "/run/eagent/node.key"},
           {cacertfile, "/run/eagent/ca.pem"}, {verify, verify_peer}, {secure_renegotiate, true}]}].
```

### An existing node joining a cluster

eAgent keeps its state in Mnesia, and a Mnesia store belongs to the node name it was made under: started under a new
name, it would wait forever for its tables. `run.sh` handles this by itself. When the name in the store's
`schema.DAT` differs from `EAGENT_NODE_NAME`, it does three things:
1. backs the store up under the old name (kept as `<store>.before-<new name>`);
2. renames the node in the backup;
3. lets eAgent install the backup at start.

The same happens when a node leaves a cluster. Here, node a's existing store went from `nonode@nohost` to
`eagent@a.eagent` with all 19 tables.

## What it doesn't do (yet)

- **Instances don't move by themselves.** A node that becomes busy keeps its instances; only new instances, and model
  calls, go elsewhere. Moving an instance means exporting its profile and data and creating it on the other node.
- **Alerts, approvals, statistics and the dashboard are per node.** Ask the node an instance lives on; the instance
  list and `/cluster` are the cluster-wide views.
- **No copies:** an instance is on one node only, so when that node is down, its instances are unavailable.
- **Jobs live in their node's memory,** as before: if a node restarts, its running jobs are lost.

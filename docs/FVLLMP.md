# eAgent and FVLLMP

eAgent was developed on the infrastructure of the **FVLLMP federation**, and it's part of the FVLLMP stack. It runs
on its own (see the README), but its full potential needs an FVLLMP node underneath it.

## What FVLLMP is

**FVLLMP's website: [fvllmp.quanterall.com](https://fvllmp.quanterall.com).**

FVLLMP (Federated Virtual Large Language Models with Memory and Pearl) is a local AI stack that runs on its owners'
own hardware, such as NVIDIA DGX Sparks. Every model runs on those machines, and no request goes to a cloud service.

Its nodes form a **federation:**
- **No central point.** It's a graph of independent nodes. Each link is an agreement between two owners, and each
  node keeps its own lists of peers and whom it trusts. There's no registry, hub or shared certificate authority.
- **Pinned-certificate TLS** between paired nodes.
- **No money.** Owners lend their free capacity and get the same compute back, kept in a two-sided record.
- **A charter every owner signs,** based on the Universal Declaration of Human Rights. Work that violates it is
  refused, locally as well as federated.

Today the federation is a pilot of two owners' nodes. eAgent runs on both of them as one cluster.

## The layers

FVLLMP is the physical layer, L0, and the software layers above it, as on [FVLLMP's website](https://fvllmp.quanterall.com). Each runs as its own Linux user and can be operated and audited on its own. The application being developed, L4, runs on top of them: the first was [TechUPGRADE](https://digitaltwin.quanterall.com).

| layer | what it is | what eAgent gets from it |
|---|---|---|
| **L0** | the machines: hosts, drivers, Docker, network, firewall | the hardware the models need, and the network eAgent's nodes join over as one cluster |
| **L1** | **FVLLMP itself:** the models, the router (pearl), memory, embeddings, the federation | models through one router with per-client tokens; embeddings for its documents; a second node's capacity; Lean proofs on another node |
| **L2** | **development teams and an independent audit:** agents that plan, code and review, and a quality gate that grades their work | someone to build what an owner agent proposes, once its owner approves |
| **L3** | **component owner agents:** one agent per software component, device or plant component, which knows it, watches it and proposes what it needs | **this is eAgent** |
| **L4** | **the application being developed:** the system the layers below develop and run | the components and devices eAgent's instances own: in TechUPGRADE, the reactor, the wind turbine and the platform's software |

eAgent belongs to **L3:** each instance is the owner agent of one component or device. It also serves L2, as the
coding agent of its development teams. See [HISTORY.md](HISTORY.md).

## What you need for what

| you want | you need |
|---|---|
| to try eAgent, or a private chat with your documents | **eAgent alone**, with a local model (the README's one command) |
| owner agents for your components and devices, on capable local models, with documents, monitoring and learning | **an FVLLMP node: L0 and L1**, then eAgent on it |
| to automate the development process: proposals that become implemented, tested and audited changes | **L0, L1 and L2**, then eAgent |

**Without FVLLMP,** eAgent still works: one machine, one model server, no federation. You lose:
- the router in front of several models, with per-client tokens and limits;
- the shared memory and embeddings services;
- capacity borrowed from other nodes;
- development teams that act on the owner agents' proposals.

## Getting an FVLLMP node

FVLLMP is installed per node by its owner. An installer brings a DGX Spark to a running node in one command: models
download from their public sources at pinned revisions, and nothing is controlled from outside. Joining the
federation is a separate step that both owners approve: certificates exchanged, and the charter signed by the new
node's owner.

FVLLMP isn't published yet. Until it is, eAgent runs on its own as described in the README.

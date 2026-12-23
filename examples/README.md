# Examples

Each runs on your machine, with no account and no service outside it.

| example | shows | needs |
|---|---|---|
| [quickstart](quickstart) | eAgent and a small local model in two containers; one instance, one question | Docker; about 3 GB of disk |
| [device-owner](device-owner) | a pump that sends its readings; its instance answers from them and raises alerts on its own | the quickstart |
| [learned-procedure](learned-procedure) | a routine question answered by the model once, then from the learned procedure without it, in milliseconds; an abnormal reading goes back to the model | the quickstart |
| [coding-agent](coding-agent) | eAgent changes an Erlang project; the program checks and commits | the quickstart, with a coding model |
| [neural-network](neural-network) | eAgent writes a small neural network in Erlang in four cards, each with its given tests; then it learns XOR | the quickstart, with a coding model |
| [averato-call-demo](averato-call-demo) | a pump's owner agent in a group call in the Averato Messenger: it answers, listens, proposes, and follows the approved fix through (simulated readings) | eAgent with the companion and a speech-to-text server; two phones |
| [formal-check](formal-check) | an instance proves its claims with Lean before stating them | the quickstart, with a capable model; about 12 GB for Lean |
| [sandbox](sandbox) | an instance tests things before answering, in eAgent's sandbox: no network, no host files, limits | the quickstart, with a capable model |
| [cluster](cluster) | eAgent on two nodes: model calls go to the freer node, instances to the node with most room; requests forwarded to an instance's node | the quickstart |

# eAgent at the terminal

`eagent` is a prompt for eAgent's instances. It's one file using Python's standard library only; its document commands
are `eagent-doc`, in Erlang.

```
$ eagent
eagent at http://127.0.0.1:8080: 33 instances. /help for commands.
eagent:ex-pump> why could the outlet pressure be high?
High outlet pressure is almost always a restriction downstream: a partly closed or sticking outlet valve, or a
blocked line (X200 manual). Check the outlet valve position first; don't raise the pump speed.
(9 s; knowledge_base_retrieval, device_metrics)
eagent:ex-pump> /good
recorded: suggested as golden case case_5966cdfb1e
```

Plain text is a question for the current instance. Lines starting with `/` are commands, listed below.

## Setting up

```sh
tools/cli/install.sh http://127.0.0.1:8080      # eagent's address
# the token, never printed: the operator's, a person's or a team's
install -m 600 /dev/null ~/.config/eagent/token && $EDITOR ~/.config/eagent/token
```

- **`install.sh`** links `~/.local/bin/eagent`, writes `~/.config/eagent/cli.env`, and sets up byobu (see below).
- **`~/.config/eagent/cli.env`** holds `EAGENT_URL`. The environment variables `EAGENT_URL`, `EAGENT_TOKEN_FILE` and
  `EAGENT_INSTANCE` (the instance to start with) take precedence over it.
- **The prompt's history** is in `~/.config/eagent/history`. Line editing works as in bash (arrows, Ctrl-R).

**What a token can do:**
- **The operator's token** reaches every command.
- **A team's token** reaches its own instances only. It can't use `/prove` or `/run`, and can only read alerts and
  approvals.
- **A team person's token** can also acknowledge its team's alerts and decide its team's approvals.

## Asking

| command | what it does |
| --- | --- |
| *any text* | Asks the current instance. The question runs as a job: a timer counts while it works. **Ctrl-C** stops waiting, and the job goes on. Under the answer: how long it took and the tools it used. |
| `/list` | The instances; `*` marks the current one. |
| `/use <id>` | Talk to another instance. A unique prefix is enough (`/use ex-p`). It starts a new conversation. |
| `/new` | A new conversation with the same instance: earlier questions are forgotten. |
| `/jobs` | This instance's recent jobs: when they started, how long they took, and who asked. |
| `/job <id>` | Wait for a job and show its answer: for one you stopped waiting for with Ctrl-C. |
| `/rounds <n>` \| `/rounds off` | Limit (1–30) the tool rounds of the following questions, or go back to the instance's default. |
| `/schema <file.json>` \| `/schema off` | The following answers must match this JSON schema (the API's `output_schema`). |

## The last answer

| command | what it does |
| --- | --- |
| `/good` | The answer was right. It goes into the instance's learning, and the question becomes a *suggested* golden case. |
| `/bad [the right answer]` | The answer was wrong. With the right answer, the question becomes a golden case that expects it. |
| `/why` | How the answer was reached: the path (fast, from a learned procedure, or deep, through the model), the run id, the quality signals (read live data, used documentation, cited a source, an unfounded value), each phase with its time, and the tools called, failed ones marked. Tool arguments and results aren't recorded by eAgent, so they aren't shown. |
| `/again` | Ask the same question again in a fresh conversation, to compare the answers. |

`/good` and `/bad` apply to the last answer of this session, even after `/use`.

## The instance

| command | what it does |
| --- | --- |
| `/profile` | Name, kind, owner, tools, declared metrics with their normal ranges, monitoring, dependencies, documentation domain; whether its agent is running and its documents indexed; declared metrics that report nothing; its instructions. |
| `/prompt` | The system prompt its model actually gets. |
| `/history [days]` | Its timeline (default 90 days): alerts, profile changes, learned rules, golden runs, newest first. |
| `/metrics` | Its device's metrics: last value, unit, samples, last reading. |
| `/metrics <metric> [minutes]` | One metric over a window (default 60 minutes): last, min, mean, max, standard deviation, slope per minute, sample count. |
| `/rules` | The rules it has learned. `/rules approve <id>` makes one active; `/rules retire <id>` deprecates it. |
| `/procedures` | Its procedures, the answers it learned to give without the model. `/procedures approve <id>` (committed), `retire <id>`, `reset <id>` (back to progenitor), `forget <id>` (deleted). |
| `/golden` | Its golden test cases with what each expects, how many are suggested, and the last run. |
| `/golden run` | Run the golden set now and show the result: passed, total and regressions. |
| `/pipeline` | STEM's view of the instance's last request: its 8 phases (perceive, adapt, skill_match, reason, plan, execute, learn, respond) with state, time and result, and totals (requests, success rate, mean time, last error). |

## Documentation

| command | what it does |
| --- | --- |
| `/docs <query>` | Search the instance's documentation directly, without the model: the five best passages with their score and source. |
| `/ingest <file>` | Add a document to the instance's documentation domain; `.md` files are split by their headings. Ingesting a file with the same name again replaces it. |

## Documents

The instance's documents, kept whole with their versions: created, read, searched and edited. `/doc` runs
**`eagent-doc`**, beside `eagent`, written in Erlang (an escript; it needs Erlang/OTP 27 on this computer). It also
runs on its own, with `-i <instance>` or `-d <domain>`.

| command | what it does |
| --- | --- |
| `/doc list [tag]` | The documents, newest change first: id, version, when, by whom, title, tags. |
| `/doc search <words>` | The best documents for the words, one line each: score, id, the section, the passage. By the words, and by their meaning when eAgent has an embeddings model. |
| `/doc show <doc> [-s <heading>] [-v <n>]` | The text: all of it, one section, or an earlier version. |
| `/doc new <title> [file]` | A new Markdown document, from the file or typed (end with a line holding only `.`). |
| `/doc upload <file> [doc]` | A file as a new document: Markdown, text, Word (.docx) or PDF, kept as its text. With `<doc>`, a new version of that one. |
| `/doc edit <doc>` | Opens the text in `$EDITOR` (else `$VISUAL`, else vi); saving it saves a new version. If someone saved one while you edited, nothing is overwritten: you're told, and your text is kept in the file named. |
| `/doc section <doc> <heading> [file]` | Rewrite the body under a heading (from the file, or typed). |
| `/doc replace <doc> <find> <with> [--all]` | Replace a passage exactly as written; one that occurs more than once needs `--all`. |
| `/doc append <doc> <text> [-s <heading>]` | Add text at the end, or at the end of a section. |
| `/doc tag <doc> <tag,tag>` | Set its tags. |
| `/doc versions <doc>`, `/doc restore <doc> <n>` | Its versions with who, when and why; version n saved again as the newest. |
| `/doc delete <doc>` | Delete it, its versions and its passages in the documentation. |

Edits take `-m <note>`: why, kept with the version. Quote what has spaces: `/doc replace pump.md "6 bar" "7 bar"`.

```
eagent:pump-x200> /doc section bearing-log.md Findings -m "first finding"
(the section's new body; end with a line holding only a dot, or Ctrl-D)
Bearing 2 runs 8 °C warmer.
.
saved bearing-log.md, version 2
eagent:pump-x200> /doc versions bearing-log.md
v2   2026-12-15 15:18  anna                   55 B  first finding
v1   2026-12-15 15:18  anna                   37 B  created
```

## Commerce

What the instance sells and buys. `/commerce` runs **`eagent-commerce`**, in Erlang beside `eagent`. It only reads: an
instance buys with its `commerce_buy` tool, and each purchase waits for its owner, who decides it with `/approvals`
and `/approve <id>`.

| command | what it does |
| --- | --- |
| `/commerce` | What it sells (each product's price and stock), and its last sales and purchases. |
| `/commerce catalog` | Its products: price, stock, how many are held for payments in progress, and where buyers buy (x402, MPP, ACP, UCP). |
| `/commerce sales [n]` | Its last n sales: when, what, the total, the buyer. |
| `/commerce purchases [n]` | Its last n purchases and their state; one awaiting approval shows the `/approve` to run. |

## Files

An instance's local folders, inside the roots its profile's `files` sets. `/files` runs **`eagent-files`**, in Erlang
beside `eagent`. You act at once, as a person; an instance's own tools wait for its owner.

| command | what it does |
| --- | --- |
| `/files` | Its roots, where archives go, its destinations, the last archives and sends. |
| `/files ls <root/path> [size\|mtime\|type]` | A folder, sorted (by name unless asked). |
| `/files plan <root/path> <by>` | What organizing would move: by `type`, `extension` or `date`. |
| `/files organize <root/path> <by>` | The plan, then `proceed? [y/N]`; nothing is overwritten. |
| `/files archive <root/path>... [--name N] [--zip]` | An archive (tar.gz unless `--zip`), its size and SHA-256. |
| `/files send <archive> <destination>` | Sends it to a listed host over ssh, in the background; `/files` shows how it went. |

## Operations

| command | what it does |
| --- | --- |
| `/alerts` | Open alerts: id, instance, metric or kind, value, normal range, since when. |
| `/ack <alert>` | Acknowledge an alert, in your user name. |
| `/approvals [pending\|all]` | Writes waiting for an owner's decision (default: pending), such as device commands. |
| `/approve <id> [note]` | Approve one: the write runs now. |
| `/reject <id> [note]` | Reject one. |
| `/templates` | The instance templates. |
| `/create <template> <id> [name=value ...]` | A new instance from a template, with values for its `{placeholders}`. |
| `/stats [1h\|24h\|7d\|30d]` | Totals over the window (default 24 h), and per instance: runs, fast and deep answers, the share answered locally, unfounded values. |
| `/whoami` | Whose token this is, and whether it may decide approvals. |
| `/status` | eAgent's health: up how long, how many open alerts. |
| `/cluster` | The eAgent nodes ([examples/cluster](../../examples/cluster)): each node's state, instances, model calls and jobs in use, load per CPU, free memory, model and score, and where the next new instance would go. |
| `/top [seconds]` | Every node's load, live, redrawn every 2 s (or the given interval) until `q` or Ctrl-C: state, score, instances, model; model calls in use against the node's slots, with the rate of calls run, run for other nodes and sent away; jobs; CPU load; free memory; where the next new instance goes. |

## Without an instance

These two use eAgent's tools directly, without a model. They need the operator's token.

| command | what it does |
| --- | --- |
| `/prove <statement> [-- lemma; lemma]` | lean-check's proof search for a Lean statement: `valid` with the statement as Lean understood it and the proof found, or `not proved` with a counterexample when one is found. Lemmas are hint terms for the search. Takes from a few seconds up to about two minutes. |
| `/run <language> [file]` | Run a program in eAgent's sandbox: python, erlang (an escript with `main(_)`), elixir, lua or shell. Without a file, type the program and end it with a line holding only `.`. You get the output, exit status and time. The sandbox has no network and no host files, and limits of 256 MB, 60 s and 1 MB of output. |

```
eagent:-> /prove theorem t (x : ℝ) : x ^ 2 - 6 * x + 10 > 0 -- sq_nonneg (x - 3)
valid
  statements     [{"name": "t", "statement": "∀ (x : ℝ), x ^ 2 - 6 * x + 10 > 0"}]
  proof          by nlinarith [sq_nonneg (x - 3)]
eagent:-> /prove theorem t (n : ℕ) : n * n ≠ 4
not proved (no_proof_found)
  counterexample n := 2
eagent:-> /run shell
echo hi; wget -T 3 http://1.1.1.1 2>&1 | tail -1
.
hi
wget: can't connect to remote host (1.1.1.1): Network unreachable
(exit 0, 20 ms, in eagent's sandbox)
```

The counterexample search is random testing: it can miss one that exists, so a second try may find it.

`/help` lists the commands; `/quit` (or Ctrl-D) leaves.

## One-shot, for scripts

Every command also works once, from the shell, without its slash. `-i <id>` picks the instance:

```sh
eagent ask ex-pump "is the pressure in range?"     # one question, the answer on stdout
eagent alerts
eagent -i ex-pump metrics pressure_bar 30
eagent -i ex-pump golden run
eagent -i ex-pump doc search seal kit                 # its documents (eagent-doc, also on its own: eagent-doc -d <domain> ...)
eagent -i ex-pump commerce purchases                  # what it bought, and what waits for approval
eagent prove "theorem t (n : ℕ) : Even (n * (n + 1))"
eagent run python check.py
eagent status                                      # one line: eagent:✓ ⛁.6█ .1▁ 12⚠ (byobu uses it)
eagent top                                         # every node's load, live (q to leave)
```

Errors give exit status 1 with a message such as `eagent: GET /devices/x/metrics -> HTTP 404 unknown device`; an unknown command gives 2.

## byobu

`install.sh` adds two things to byobu (tmux backend):

- **prefix + e** opens the prompt in a new window named `eagent`;
- **prefix + E** opens the cluster's live load (`eagent top`) in a new window named `eagent-top`;
- **a status-line item** shows eAgent's health and the number of open alerts, refreshed every 30 s: `eagent:✓`,
  `eagent:✓ 3⚠` with alerts, `eagent:✗` when eAgent can't be reached. In a cluster it adds each node's load as one
  bar, its score from empty to full: `eagent:✓ ⛁.6█ .1▁ 3⚠` (node `…@10.0.0.1` busy, `…@10.0.0.2` idle; a down
  node shows `✗`).

It switches on the status line's `custom` slot, keeping a backup of your status file. Press F5 in byobu to reload.

`tools/cli/install.sh --remove` undoes all of it: the link, the keys, the status item and the status file. Running
`install.sh` again after an update brings new keys.

## The API behind each command

The prompt only calls eAgent's public API (`/api/v1`, described in `/api/v1/openapi.json`), so a team's limits and
scopes apply to it as to any client:

| commands | API |
| --- | --- |
| questions, `/jobs`, `/job` | `POST`/`GET /instances/:id/jobs[/:job]` |
| `/good`, `/bad` | `POST /instances/:id/feedback` |
| `/profile`, `/prompt`, `/history`, `/pipeline` | `GET /instances/:id[/prompt\|/timeline\|/pipeline]` |
| `/rules`, `/procedures` | `GET`/`PUT`/`DELETE /instances/:id/rules\|procedures[/:id]` |
| `/golden` | `GET /instances/:id/golden`, `POST .../golden/run` |
| `/metrics` | `GET /devices/:device/metrics` |
| `/docs`, `/ingest` | `POST /knowledge/search`, `POST /knowledge/ingest` |
| `/doc` | `GET`/`POST /knowledge/:domain/docs`, `GET`/`PUT`/`PATCH`/`DELETE …/docs/:doc`, `…/versions`, `…/restore` |
| `/commerce` | `GET /instances/:id/commerce` |
| `/alerts`, `/ack` | `GET /alerts`, `POST /alerts/:id/ack` |
| `/approvals`, `/approve`, `/reject` | `GET /approvals`, `POST /approvals/:id/approve\|reject` |
| `/templates`, `/create` | `GET /templates`, `POST /templates/:tid/instances` |
| `/stats`, `/whoami`, `/status` | `GET /stats`, `/whoami`, `/health` |
| `/cluster`, `/top` | `GET /cluster` (operator level) |
| `/prove`, `/run` | `POST /prove`, `POST /run_code` (operator level) |

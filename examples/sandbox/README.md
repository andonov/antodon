# Sandbox: an instance that tests things in isolation

eAgent has its own sandbox (`apps/sandbox`). Each program runs in a fresh, lightweight Linux container made with the
kernel's own mechanisms, without Docker:

- **its own namespaces:** user, processes, network, IPC and host name;
- **a chroot** into a read-only runtime root, owning only its own work directory;
- **no network:** only a loopback interface, which is down;
- **a seccomp filter:** no mount, no `ptrace`, no `bpf`, no new namespaces;
- **resource limits:** 256 MB, 60 s, 1 MB of output by default;
- **an empty environment.**

Languages: Python, Erlang (escript), Elixir, Lua, and a busybox shell.

An instance whose profile lists the `run_code` tool can use it while it answers. Before it states a fact it can
check, it writes a short program, runs it in the sandbox, and answers from the output.

It runs on the [quickstart](../quickstart)'s containers (their `compose.yml` already gives eAgent the seccomp profile
the sandbox needs). Then:

```sh
cd examples/sandbox
./try.sh
```

A run, with a coding model (Qwen3-Coder) behind the quickstart's eAgent:

```
== Run exactly this Python program (probe.py) with run_code and report its output ...
1. internet 1.1.1.1:443 -> blocked (OSError)
2. the model server llm:8080 -> blocked (gaierror)
3. user id: 1000 | host name: sandbox
4. environment variables: ['ERL_FLAGS', 'HOME', 'LANG', 'PATH', 'TERM', 'TMPDIR']
5. / contains: ['bin', 'dev', 'etc', 'lib', 'sbin', 'tmp', 'usr', 'var', 'work']
6. /etc contains: ['busybox-paths.d', 'group', 'hosts', ..., 'passwd', 'resolv.conf', ...]
7. /etc/passwd: root:x:0:0::/:/sbin/nologin | sandbox:x:1000:1000::/work:/bin/sh
The program ran in a sandboxed Linux environment named `sandbox` ... where external and internal ports are
unreachable and /proc is not accessible.

== Is the regular expression ^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$ right for dates YYYY-MM-DD? ...
2026-11-27 accepted, 2026-13-01 rejected, 2026-02-30 accepted, 1999-12-31 accepted, 2026-1-05 rejected,
2026-00-10 rejected. 2026-02-30 is incorrectly accepted: the regex checks the format, not the calendar.

== Is 2^61 - 1 a prime number? Check it by running a program, not from memory.
2^61 - 1 = 2305843009213693951; is prime: True (a deterministic Miller–Rabin test).

== In Erlang, what does lists:sublist([1,2,3], 2, 5) return, and what does lists:nth(4, [1,2,3]) do? ...
lists:sublist([1,2,3], 2, 5) returns [2,3]; lists:nth(4, [1,2,3]) raises function_clause.
```

What the probe shows:
- the program could reach neither the internet nor the model server running next to eAgent;
- it ran as an unprivileged user in a filesystem of a few directories, with its own `/etc/passwd`;
- it saw six harmless environment variables, none of eAgent's;
- it had no `/proc`, so no other process to see.

**What the sandbox checks, and what it doesn't:** the program's output is a fact. Everything the model adds around it
is not. In the run above, the 2⁶¹ − 1 answer adds history from memory ("discovered by Ivan Panshin in 1883"), which is
wrong: the program checked primality, not history. Trust the output, and read the rest as the model's.

**The model matters.** Writing and running programs needs a model that uses tools well. Point the quickstart at one
with `LLM_BASE_URL` and `LLM_MODEL` in its `.env`.

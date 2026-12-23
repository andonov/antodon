# Journal fixtures (auth, sudo, su, logind, accounts)

`journalctl -o json` lines as the collector receives them, each with two
test-only fields: `EXPECT` (the type `collect_auth` must give) and
`EXPECT_FIELDS` (fields the record must carry).

| File | Release | OpenSSH | Notes |
|---|---|---|---|
| `ubuntu-22.04-auth.jsonl` | 22.04 | 8.9p1 | older pam_unix "session opened for user X by" form |
| `ubuntu-24.04-auth.jsonl` | 24.04 | 9.6p1 | identifier `sshd`; message forms checked against a live 24.04 journal |
| `ubuntu-newer-auth.jsonl` | 24.10+, 26.04 | 9.8+ | `sshd-session` and PerSourcePenalties lines, written from the OpenSSH sources; to be checked against a captured journal |

All lines are written for these tests, not captured: addresses are from
the documentation ranges (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24,
2001:db8::/32) and the users are made up. The everyday forms (sshd
publickey/password logins, sessions and disconnects, sudo with and
without TTY and its continued lines, pam_unix sessions, logind,
useradd/usermod/groupadd/passwd) were checked against a real 24.04
journal (R0 week 4: 244,436 entries, one unknown form left). The attack
forms that host never saw (failed passwords, invalid users, scanners,
sudo and su failures, penalties) follow the OpenSSH, sudo and pam sources.

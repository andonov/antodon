# Changelog

Antodon's changes. eAgent's own: [docs/eagent-changelog.md](docs/eagent-changelog.md).

## 0.1.0 (unreleased)

The first public release:

- **Detection:** Sigma rules over OCSF events (journald, nginx, the kernel's
  firewall log, Postfix, Dovecot), coordinated-attack detection, indicators
  of compromise, rules in shadow before they act.
- **Recurring attackers:** actors recognised across addresses and waves, and
  the indicators of where they come from (download servers, scanners).
- **Response:** blocks of addresses and /24 ranges in Antodon's own nftables
  table through a privileged helper; lock-out protection, a rate guard with a
  separate budget for floods, a kill switch, holds, approvals.
- **Integrity:** watched files and system programs against their packages.
- **Configuration:** a baseline and its drift; permissions against a policy;
  setuid programs.
- **Firewall audit, port knocking.**
- **Several hosts:** the fleet controller, the dependency graph, rule
  rollouts, owner agents for critical assets.
- **Notifications:** the Averato Messenger (one chat, groups chosen by the
  owner), mail.
- **The protection simulation** on eSE, with Antodon's real detection.

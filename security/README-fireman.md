# Fireman: firewall inspection and snapshots

[Security utilities](README.md) | [Script](fireman.sh)

Fireman detects firewall tools, reports their status, displays runtime rules,
and saves and compares rule snapshots. It does **not** change firewall rules or
services. Manage the firewall with its native tools.

## Requirements

Linux, Bash 4.2+, standard Linux utilities and the firewall tools being inspected
are required. `diff` is needed for comparisons. Fireman supports `nft`,
`iptables`/`iptables-save`, `ip6tables`/`ip6tables-save`, `ufw` and
`firewall-cmd`. Install the appropriate packages using your distribution's
package manager; Fireman does not install them.

Some runtime queries require root. Fireman never invokes `sudo` itself:

```bash
bash fireman.sh detect
sudo bash fireman.sh status
sudo bash fireman.sh rules
sudo bash fireman.sh snapshot
sudo bash fireman.sh snapshot
sudo bash fireman.sh diff
```

`detect` shows installed tools, not whether they are protecting traffic.
`status` reports UFW and firewalld as enabled or disabled when their own status
commands provide a definite answer. An error is reported as unknown, not
disabled. nftables, iptables and ip6tables are kernel interfaces without a
single meaningful global enabled/disabled switch; Fireman reports them as
available rather than guessing. Several tools can be installed or active at
once, and their output may represent overlapping rules.

`rules` displays each installed tool's native runtime output in a labelled,
line-numbered table. It queries the nftables ruleset, IPv4 and IPv6
`iptables-save` output, active UFW status and running firewalld zones. Disabled
managers are labelled rather than queried for inactive configuration. nftables
and iptables output can overlap when iptables uses the nftables backend.
Firewalld's zone output and UFW's status are not complete exports of their
configuration; inspect native tools for policies, permanent settings and
additional details. Dynamic state can change during collection, so a report is
not an atomic view of all tools.

## Snapshots and comparison

Each successful `snapshot` saves the same rule report in a private directory:
`${XDG_STATE_HOME:-$HOME/.local/state}/fireman/snapshots`. Running under `sudo`
normally uses root's state directory, which is distinct from your user's.
Use the **same effective user and state directory** for both snapshots and
the comparison. Snapshot files can reveal firewall policy; restrict access.
Existing snapshot directories must be owned by the caller and private.

If any installed tool cannot be queried, Fireman reports the failure and does
not publish a partial snapshot. A snapshot is an inspection report, **not a
restorable backup**. Counters are suppressed where supported, and
iptables-save generation timestamps are omitted to avoid spurious differences.
Other dynamic output may still change between captures.

`diff` compares the two most recently created successful snapshots in that
directory, displaying a unified diff and their IDs. It returns 0 when equal,
1 when different and 2 for an error (including fewer than two snapshots).
Other commands return nonzero on errors. Retain or remove snapshots manually.

## Upgrading from Fireman 1.x

Version 2 removes staging, profiles, apply, on/off, rollback and confirmation
commands. **Upgrading does not remove or disable existing firewall rules,
`fireman.service`, scheduled rollback timers, recovery files or old versions.**
The previously installed service can continue to restore its saved rules at
boot, and an existing timer can still roll back a pending change. Review those
with your administrator and native systemd/nftables tools before changing them;
do not remove recovery files while they are needed. Plan a safe migration with
console access before disabling any service or changing firewall rules.

The old `/var/lib/fireman/versions` files remain untouched. They are not
included in the new snapshot history or `diff`; inspect them separately.

## Testing

```bash
bash tests/fireman-test.sh
shellcheck fireman.sh tests/fireman-test.sh
shfmt -d -i 4 -ci fireman.sh tests/fireman-test.sh
```

Tests use mocked firewall commands and temporary state; they do not modify the
host firewall.

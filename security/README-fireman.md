# Fireman: dedicated nftables firewall

[Security utilities](README.md) | [Script](fireman.sh)

`fireman.sh` is a Bash TUI and CLI for a **dedicated nftables firewall** on
Debian/Ubuntu, RHEL/Fedora and derivatives, SUSE/openSUSE, and Arch-based Linux.
It does not translate or administer UFW/firewalld configurations.

## Installation

Install the prerequisites using your distribution's package manager:

| Distribution | Packages |
| --- | --- |
| Debian / Ubuntu | `sudo apt install nftables util-linux diffutils` |
| RHEL / Fedora / Rocky / AlmaLinux | `sudo dnf install nftables util-linux diffutils` |
| SUSE / openSUSE | `sudo zypper install nftables util-linux diffutils` |
| Arch | `sudo pacman -S nftables util-linux diffutils` |

Bash 4.2+, nftables 0.9.3+, coreutils, awk and a **running systemd 219+** are
required for changes.
On older RHEL derivatives use `yum` instead of `dnf`. Do not enable competing
firewall managers or loaders. Fireman refuses changes while UFW/firewalld is
active. Choose a manager deliberately; Fireman never disables another for you.

Install a trusted, root-owned copy (required for independent recovery):

```bash
sudo install -o root -g root -m 0755 fireman.sh /usr/local/sbin/fireman
fireman help
sudo fireman
```

Status attempts a read-only kernel query without elevation. If the kernel denies
it, use `sudo fireman status`. Help and the built-in profile catalogue do not
require root. Private history, staging, previews and changes require explicit
root privileges; the script never invokes sudo or installs packages itself.

## Policy and multi-role profiles

Fireman owns **only `table inet fireman`**:

- Default-deny inbound traffic; allow loopback, established/related connections
  and ICMP/ICMPv6 (including IPv6 neighbour discovery).
- Explicit TCP/UDP exceptions limited to the client CIDRs you enter.
- No outbound or forwarding chain: client profiles open **no inbound ports**.
- All other nftables tables remain intact. They may independently block allowed
  traffic; Fireman cannot override a drop in another table.

Enabling the default-deny table can also block services previously permitted by
other tables. Review *all* inbound requirements before enabling it. Disabling
Fireman removes only its table; it is **not** a global firewall shutdown.
Neither action changes UFW/firewalld or flushes the entire ruleset.

```bash
sudo fireman stage ssh-server web-server grafana prometheus
sudo fireman preview
sudo fireman commit
```

Staging replaces the candidate, not the live rules. Selecting multiple roles
unions their rules; duplicate rules are deduplicated. Each inbound definition
prompts for space-separated IPv4/IPv6 **CIDRs**, for example `192.0.2.0/24` or
`2001:db8::/64`. Use `public` only when both IPv4 and IPv6 should be unrestricted.
Even a single host requires `/32` or `/128`. nftables validates address semantics.
An empty source is rejected; profiles never default to exposing a port publicly.

The catalogue includes SSH server/client, web server/client, DNS, SMB, NFSv4,
SFTP, Grafana, Prometheus, node exporter, Alertmanager, PostgreSQL, MySQL, Redis,
SMTP/submission/IMAPS, LDAPS, NTP, WireGuard, OpenVPN, TLS syslog, TLS MQTT, RDP
and DHCP server/client. Ports are conventional defaults, not auto-detected services.
TLS-labelled profiles open ports, **not enforce TLS**. Configure authentication,
TLS and service bind addresses separately. NFS is NFSv4 on TCP 2049, not NFSv3's
dynamic RPC ports. Redis, databases, dashboards and exporters should normally
be restricted to trusted clients. **Select `dhcp-client` for dynamically addressed
systems**, with the DHCP servers' source networks; DHCP replies are not always
recognised as established traffic. DHCP uses UDP 68/546 for clients and 67/547
for servers (IPv4/IPv6). ICMP remains deliberately allowed.

### Custom profiles

Create `/etc/fireman` as a root-owned directory with no group/other write access.
Write `/etc/fireman/profiles.tsv` as root, mode `0640` or `0600`.
Its format is **tab-separated data**, not executable shell:

```text
ssh-custom	tcp	2222
internal-app	tcp	8080,8443
```

Profile names use lowercase letters, digits and hyphens (start with a letter).
Protocols are `tcp` or `udp`; ports are comma-separated integers, 1–65535.
Repeat a profile name on multiple lines for multiple protocols. Use distinct
names from built-ins; same-name lines add to that built-in's definitions.
Run `fireman profiles` to review the resulting catalogue.

## Transactions, confirmation and boot persistence

Every `commit`, `on`, `off` and `rollback ID`:

1. Checks the candidate using `nft -c`.
2. Saves the current owned table, including an empty snapshot if disabled.
3. Sets up root-owned recovery and boot persistence of the previous rules.
4. Arms a separate systemd rollback timer for **30 seconds**.
5. Replaces only Fireman's table in one atomic nftables batch.

Test a **new** SSH connection before typing `KEEP`. Existing connections are
accepted by conntrack and are not proof that new connections will work.
For non-default SSH ports create and select an appropriate custom profile.
Keep console access available for the first deployment.

The terminal also shows an ID so another session can confirm:

```bash
sudo fireman confirm 20261230T120000-1234
```

Without a terminal the command returns with recovery still armed. It does not
implicitly commit. No confirmation, disconnection, termination or a failed
apply triggers restoration. If immediate restoration fails, the timer remains
armed; inspect the journal and log. Expired confirmations are rejected even if
the timer has been delayed. The next mutation recovers unresolved changes.

Confirmed rules are stored privately and restored at boot by `fireman.service`.
A reboot during a pending change restores the old configuration, not the
unconfirmed one. This protects Fireman's own rules only: simultaneous changes
by another administrator or firewall loader are outside the transaction.

`on` and `commit` both apply the staged candidate. `off` is itself a transaction
requiring confirmation, so disabling protection is auditable and reversible.

## Backups, versions, differences and logging

`fireman status` reports the owned table's state and lists other tables.
`fireman rules` lists **all** native nftables rules, including allow/drop verdicts,
comments, counters and handles. The owned input chain labels allowances by
profile and counts unmatched packets before the default drop policy. Rules in
other tables are visible, not editable through Fireman.

```bash
sudo fireman backup
sudo fireman versions
sudo fireman diff OLD_ID NEW_ID
sudo fireman rollback OLD_ID
```

Backups and confirmed versions live under `/var/lib/fireman/versions` and cover
only the owned table plus the staged selections and custom profile file when
available. Custom profile files are saved for reference, not automatically
restored by a firewall rollback. They
are not full-system firewall backups. Rolling back restores the saved live rules,
not the current candidate; a subsequent `commit` still uses the staged candidate.
`diff` compares saved nft configurations, including allowances and drop policy.
Counters are excluded from snapshots. No automatic version deletion is performed.

The private `/var/log/fireman/events.log` records UTC timestamps, process ID,
root UID, original sudo UID, actions, command results, backups, confirmations
and rollbacks. It rotates to `events.log.1` at 5 MiB on the next invocation.
Logs and state are not group/other writable; symlinked state/log files are
refused. Changes stop if private logging fails. Optional `logger` duplicates
events to `auth.notice`; a syslog failure is reported, not concealed.
Emergency rollback still attempts to restore the old live rules if logging
fails, reporting that auditability was lost; otherwise an exhausted log disk
could prevent recovery. If writing boot recovery state fails, the pending
transaction is retained for a later retry.
Local root can alter local logs: forward syslog externally for tamper resistance.

## Testing

```bash
bash tests/fireman-test.sh
shellcheck fireman.sh tests/fireman-test.sh
shfmt -d -i 4 -ci fireman.sh tests/fireman-test.sh
```

Tests use mock nft/systemd functions in temporary directories and never modify
the host firewall. Real deployment should first be tested in a disposable VM
with console access, including new SSH connections and timer-based recovery.

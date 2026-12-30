# Blart: Linux security audit and hardening

[Security utilities](README.md) | [Script](blart.sh)

`blart.sh` audits Linux security settings and optionally offers individual
hardening changes. It supports the Debian/Ubuntu, RHEL/Fedora and derivatives,
SUSE/openSUSE and Arch families, detected from `os-release`.

## Requirements

Run with **Bash 4.2+**, not `sh` or Bash POSIX mode. GNU coreutils and find,
awk, grep and sed are required. Checks also use available native tools such as
sshd, systemctl or pgrep, sysctl, UFW/firewalld, iptables/nftables, fail2ban,
usermod, rpm/dpkg-query/pacman and logger.

A non-root audit is possible but some checks are skipped. Use root for a complete
audit and for applying hardening. The script does not invoke sudo for you.
Unsupported distributions are refused unless `--allow-unsupported` is supplied
for an **audit only**; hardening remains unavailable there.

## Usage

Run examples from this directory:

```bash
bash blart.sh --help
sudo bash blart.sh audit
sudo bash blart.sh audit --report audit.txt --max 0
sudo bash blart.sh audit --profile stig --no-scan
sudo bash blart.sh harden --dry-run
sudo bash blart.sh harden
```

`audit` is the default. It reports SSH configuration, firewall state, accounts,
shadow-file permissions, fail2ban, potentially unnecessary services, kernel
network settings, world-writable files, SUID files and orphaned files. It does
not change system settings, but writes activity logs and an optional report.
Filesystem scan findings and extra UID-0 accounts require manual review; they
are not automatically repaired. Hardening skips the filesystem scan.

| Option | Purpose |
| --- | --- |
| `-p, --profile stig` | Add report-only checks from the DISA RHEL 10 STIG V1R1 |
| `-r, --report FILE` | Also write the report to FILE; existing content is replaced |
| `-m, --max N` | Listed files per scan category: default 20, or 0 for all |
| `--no-scan` | Skip the filesystem scan |
| `-n, --dry-run` | Preview hardening without applying changes |
| `-y, --yes` | Apply offered hardening changes without individual prompts |
| `--force` | Override SSH lock-out and container safeguards; use with extreme care |
| `--log FILE` | Select the activity log |
| `--no-log` | Explicitly disable file logging |
| `--no-syslog` | Disable system-log events |
| `--allow-unsupported` | Permit an audit on an unsupported Linux distribution |
| `-h, --help` | Display command help |

The STIG profile is a **subset, not compliance certification**, and its additional
findings are not fixed by `harden`. Some values are stricter than the standard
checks, so the two sets can report different expectations.

## Hardening and recovery

Review a dry run before applying changes, especially on remote systems.
Hardening audits first, then offers changes to SSH, firewall, accounts, services
and kernel network settings. A service or forwarding setting that is unnecessary
on one machine may be essential to another machine's applications or routing.
Keep console/recovery access and an existing SSH session open; test a **new**
login afterwards.

Disabling root/password SSH login requires a detected non-root administrator
with an authorised SSH key, unless `--force` overrides the safeguard. This is
not a substitute for testing that administrator's login. Proposed SSH
configuration is validated before installation. Where SUSE uses vendor
configuration under `/usr/etc`, overrides go to
`/etc/ssh/sshd_config.d/00-blart.conf`.

Original edited files are copied to a per-run directory under
`/var/backups/blart`. These are recovery copies, **not an automatic rollback or
full-system backup**. Changes are sequential; earlier changes can remain after a
later failure. Re-run the audit after hardening.

Blart can enable UFW/firewalld. Do not combine that with
[Fireman's dedicated nftables management](README-fireman.md); choose the
firewall manager deliberately.

## Logging, reports and exit status

The default owner-only activity log is `/var/log/blart/blart.log` for root, or
`${XDG_STATE_HOME:-$HOME/.local/state}/blart/blart.log` otherwise. At startup,
an existing log over 5 MiB is moved to `blart.log.1`. Logs include the caller,
arguments, platform, findings, approvals, changes and outcomes. Start/change/
error/end events also use the system log when logger is available, unless
`--no-syslog` is selected.

If log initialisation fails, applying hardening is refused unless file logging
was explicitly disabled with `--no-log`. Reports are mode 600 and can contain
sensitive system details. Root can alter local logs; forward system logs
externally if tamper resistance is required.

| Status | Meaning |
| --- | --- |
| 0 | Audit found no failures, or no hardening change failed |
| 1 | Audit found failures, or a hardening change failed |
| 2 | Invalid usage, error or unexpected early termination |
| 3 | Unsupported system, shell or shell mode |
| 130 | Interrupted |

A successful hardening exit does not mean every finding was resolved: some
changes may have been declined or were report-only.

## Validation

There is currently no dedicated Blart regression suite in this directory.
Static checks can be run without changing system settings:

```bash
bash -n blart.sh
shellcheck blart.sh
shfmt -d -i 4 -ci blart.sh
```

Test actual hardening in a disposable VM before production deployment.
`NO_COLOR` disables coloured output. `BLART_ROOT` redirects filesystem paths for
testing; it is not a sandbox and must not be relied on to isolate live commands.

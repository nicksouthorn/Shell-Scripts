# Massh: user SSH-key management

[Security utilities](README.md) | [Script](massh.sh)

`massh.sh` manages **the current account's user keys**, without sudo, package
installation, sshd configuration changes or automatic agent startup. It implements
the approved functions 1-17:

| Commands | Purpose |
| --- | --- |
| `doctor` | Diagnose required tools and managed-state consistency |
| `inventory [DIRECTORY]`, `inspect ID_OR_PATH [--verify-pair]` | Nonrecursive inventory, fingerprints, protection and optional pair verification |
| `generate ID`, `import ID FILE [--private]`, `recover-public ID` | Create/import identities or recover a missing public half |
| `document [ID [OPTIONS]]` | Purpose, owner, destinations, creation/registration dates, rotation reminder and status |
| `passphrase ID` | Change encryption on a staged copy, after an encrypted recovery backup |
| `agent list`, `agent add ID`, `agent remove ID` | Use an existing agent; selected identities only, never flush the agent |
| `permissions [--fix] [PATH...]` | Check/repair owned files/directories, without following links or recursive traversal |
| `known-hosts list/scan/add/remove` | Inspect host trust; require independently verified fingerprints for imports |
| `list-access USER@HOST` | Report authorised keys, fingerprints and restrictions |
| `distribute ID USER@HOST` | Add a public key without loosening matching existing entries |
| `restrict ID USER@HOST [RESTRICTIONS]` | Replace **all** matching entries with the explicitly selected restrictions |
| `remove-access ID USER@HOST` | Remove all matching authorisations, not unrelated keys |
| `test ID USER@HOST` | Authenticate one selected identity, without password fallback |
| `rotate OLD NEW USER@HOST` | Add/test a replacement while retaining old access and restrictions |
| `backup FILE`, `restore FILE` | Encrypted private-key backup and validated, non-overwriting restore |
| `retire ID` | Mark retired; optional archived local deletion, **not global revocation** |

Fleet/batch operations, hardware-key provisioning, SSH CAs/certificates, server
host-key lifecycle, SSH-config editing and a TUI are not included.

## Requirements and storage

Linux with Bash 4.2+, OpenSSH client tools 7.7+, GNU coreutils 8.22+, awk,
diffutils and util-linux flock 2.23+ are required. GnuPG 2.2.7+ is needed for
encrypted backup/restore, passphrase recovery backups and archived retirement.
Remote accounts need Bash, OpenSSH `ssh-keygen`, GNU coreutils, grep, diffutils
and flock. Server-side expiry restrictions additionally require identifiable
OpenSSH sshd 7.7+; unsupported/unverifiable servers are refused.

| Distribution | Packages |
| --- | --- |
| Debian / Ubuntu | `sudo apt install openssh-client gnupg coreutils gawk diffutils util-linux` |
| RHEL / Fedora / Rocky / AlmaLinux | `sudo dnf install openssh-clients gnupg2 coreutils gawk diffutils util-linux` |
| SUSE / openSUSE | `sudo zypper install openssh gnupg2 coreutils gawk diffutils util-linux` |
| Arch | `sudo pacman -S openssh gnupg coreutils gawk diffutils util-linux` |

Run `bash massh.sh help` for exact arguments. Global options (`--yes`,
`--dry-run`, `--port N`, `--state-dir /absolute/path`) precede the command.
Changes otherwise require a terminal and the exact confirmation `APPLY`.

Managed state defaults to `${XDG_STATE_HOME:-$HOME/.local/state}/massh`:
`keys/ID[.pub]`, a ten-column `catalog.tsv`, `backups/` and per-run `logs/`.
Directories must be owned by the current user and mode 700; managed files are
mode 600, regular and not symbolic/hard links. Unsafe writable ancestors and
symlink/dot path components are refused; root-owned sticky parents such as
`/tmp` are supported. Existing state permissions are **not silently repaired**.
Use a safe alternate `--state-dir` to run `permissions --fix /specific/path`
if the original state cannot initialise. Permission repair sets public files
to 600 too; it never changes ownership.

Existing SSH identities are inventoried, not moved or overwritten. Managed IDs
are 1-48 letters/digits/underscores/hyphens, beginning with a letter/digit.
Ed25519 is the generation default; `--type rsa` explicitly selects RSA-4096
(including when local policy disallows Ed25519). There is no silent fallback.
Ordinary Ed25519, RSA and NIST ECDSA public-key imports are supported.
Native OpenSSH prompts handle passphrases; no production passphrase
argument/environment interface is provided. Unprotected generation/import
requires explicit `--allow-unencrypted`; public-only imports need no private key.
Imported creation dates remain **unknown**, never inferred from modification time.

```bash
bash massh.sh doctor
bash massh.sh inventory
bash massh.sh generate admin-laptop --purpose "Application administration"
bash massh.sh document admin-laptop --owner "Operations" \
  --hosts "admin@server.example.net" --rotate-on 2027-06-01
bash massh.sh inspect admin-laptop --verify-pair
bash massh.sh agent add admin-laptop --lifetime 3600 --confirm
```

Agent lifetimes are 1-86400 seconds, default 3600; `--confirm` requests native
agent confirmation before signing. An existing current-user socket is required.
`agent remove ID` removes only that identity. Catalogue destinations are
operator-maintained, not a discovery/revocation database. Rotation reminders do
not make ordinary keys expire.

## Host trust and remote changes

Connections deliberately ignore client/system SSH configuration, aliases,
ProxyJump, global known-host files and multiplexed sessions. Supply a real DNS/IP
address (optionally `user@host`) and `--port`; only `~/.ssh/known_hosts` is trusted.
Host-key checking is always strict, and forwarding/local-command hooks are
disabled. Trust paths support spaces/literal percent signs; `${...}` expansion
tokens in HOME are refused for SSH connections. Management connections use
existing agent/default identities or native authentication prompts; load the appropriate managed identity into your agent
when needed. Only `test` pins the selected identity and forbids password fallback.
A scan is **unverified observation**, never an instruction to trust it.
Obtain each expected SHA256 fingerprint independently, such as via the server
console, and import the corresponding ordinary public-key file:

```bash
bash massh.sh known-hosts scan server.example.net
bash massh.sh known-hosts add server.example.net server-ed25519.pub \
  --fingerprint SHA256:REPLACE_WITH_INDEPENDENTLY_VERIFIED_FINGERPRINT
bash massh.sh --dry-run distribute admin-laptop admin@server.example.net
bash massh.sh distribute admin-laptop admin@server.example.net \
  --from "192.0.2.0/24" --no-forwarding --no-pty
bash massh.sh list-access admin@server.example.net
```

Remote mutations affect only that account's `~/.ssh/authorized_keys`, with a
lock, owner-only backups under `~/.ssh/massh-backups`, a public diff and atomic
replacement. Existing unrelated keys/comments remain; malformed entries or
unsafe ownership/permissions/links block editing. Only public data is sent.
An SSH success without the backend completion receipt is reported as unconfirmed.
Keep an independent recovery session/access method.

Restrictions are `--from PATTERNS`, `--command TEXT`, `--no-forwarding`,
`--no-pty` and `--expiry YYYYMMDDHHMMSSZ`. `restrict` replaces all matching
duplicates with the supplied policy, so include **every restriction you want
to retain**. `distribute` leaves existing matching policies unchanged.

```bash
bash massh.sh test admin-laptop admin@server.example.net
bash massh.sh rotate admin-laptop admin-next admin@server.example.net
# Inspect/test all required uses before these separately confirmed operations:
bash massh.sh remove-access admin-laptop admin@server.example.net
bash massh.sh retire admin-laptop
```

Rotation preserves **each old entry's options**, adds the replacement and tests
that exact identity, without removing old authorisations or local files. Failed
distribution/probes retain replacement material for inspection; explicitly use
`rotate OLD NEW HOST --reuse-existing` to reuse a staged replacement. Existing
new remote entries are refused, not silently trusted/loosened. The probe prints
a fixed marker; forced commands may replace it, reject it **or have their own
effects**. A failed probe is not proof authentication failed. `--dry-run test`
makes no connection. Dry-run changes still initialise private state/audit logs;
they never modify keys, trust or authorisations, and restore dry runs do not
decrypt/validate bundle contents.

## Backup, recovery, retirement and logging

Create backup destinations in an existing, owned mode-700 directory with trusted
ancestors. New files are published mode 600 without overwriting existing objects.
Private-key bundles **always use native GnuPG encryption**; the default uses
symmetric encryption/native pinentry, or `--recipient FULL_GPG_FINGERPRINT` uses
an existing trusted local recipient key. Retain the GPG secret key/passphrase
separately and test recovery before relying on any backup. GnuPG uses the user's
keyring/agent; Massh does not start, configure or kill agents.

```bash
mkdir -m 700 "$HOME/ssh-recovery"
bash massh.sh backup "$HOME/ssh-recovery/keys.gpg"
bash massh.sh backup "$HOME/ssh-recovery/public.bundle" --public-only
bash massh.sh --state-dir "$HOME/ssh-restored" restore "$HOME/ssh-recovery/keys.gpg"
bash massh.sh passphrase admin-laptop
bash massh.sh retire admin-laptop --delete-local \
  --archive "$HOME/ssh-recovery/retired.gpg"
```

The versioned, terminated base64 bundle is data, never sourced shell code or a
tar archive. Restore refuses traversal, duplicate/unknown paths, plaintext private
records, invalid fingerprints/pairs, corrupt decryption and **all existing IDs
or files**. GnuPG success is required before parsing decrypted data. Limits:
64 MiB input/plaintext, 4096 file records, 64 KiB per key and a 45 MiB decoded
source budget. Restoring protected pairs may prompt for their SSH passphrases.
Validate restores in a new private state directory first. There is no global
transaction: a later filesystem/log failure can leave partial changes, which
are reported; never blindly overwrite/retry.

Passphrase changes first create an encrypted recovery bundle under
`backups/passphrase-ID.XXXXXXXX/keys.gpg`, operate on a scratch copy and verify
the unchanged fingerprint before replacing the private file. Local deletion
requires a **new successful encrypted archive** first; the retired catalogue row
remains, and the ID cannot be reused. Archives record pre-retirement state.
Retirement/deletion does not unload agents, remove remote authorisations, revoke
unknown copies or guarantee secure erasure; encrypted disks/backups remain your
responsibility.

Every valid command writes a distinct mandatory mode-600 UTC activity log.
Logs contain actor IDs, command metadata and outcomes, **not private key data,
passphrases or report payloads**. Audit failure stops further changes but cannot
undo an earlier operation. Logs/backups are local, owner-editable and not
automatically rotated/expired. Normal exit removes invocation-owned plaintext
scratch; a crash/power loss/SIGKILL may leave private `.work.*` recovery data.

## Massh tests

```bash
bash tests/massh-test.sh
shellcheck -x massh.sh tests/massh-test.sh
shfmt -d -i 4 -ci massh.sh tests/massh-test.sh
```

Run without sudo. Tests use disposable HOME/GNUPGHOME/state and retain only a
private test log. Native OpenSSH/GnuPG cover generation, import/recovery,
fingerprints, selected agent operations and encrypted round trips. The actual
remote backend runs against temporary homes, not live SSH accounts; transport,
interactive prompts and selected failure paths use the native-tool adapter.
Native key rewrapping is exercised with a disposable test-only passphrase;
GnuPG symmetric pinentry is replaced by test-recipient encryption for this
noninteractive case. Test-owned agent PIDs are cleaned up. CI runs the suite;
no live server connectivity or multi-distribution certification is implied.

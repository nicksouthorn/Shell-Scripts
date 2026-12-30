# Mackle: ACLs, extended attributes and file capabilities

[Security utilities](README.md) | [Script](mackle.sh)

`mackle.sh` wraps **getfacl, getfattr, getcap, setfacl and setcap** on Linux.
It prints clearly headed reports with English explanations of owner/named-user/
group/other entries, masks, effective permissions, directory inheritance, xattr
namespaces and file capability flags. It uses numeric UID/GID values to avoid
ambiguous account names. It is not a Windows/NFSv4 ACL editor or `chattr` wrapper.

## Requirements

Bash **4.2+**, GNU coreutils **8.22+**, acl **2.2.51+**, attr **2.4.46+** and
libcap **2.48+**. Only the native tools needed for the chosen command are checked.
Install packages yourself; Mackle never installs packages or invokes `sudo`:

| Distribution | Packages |
| --- | --- |
| Debian / Ubuntu | `sudo apt install acl attr libcap2-bin` |
| RHEL / Fedora / Rocky / AlmaLinux | `sudo dnf install acl attr libcap` |
| SUSE / openSUSE | `sudo zypper install acl attr libcap-progs` |
| Arch | `sudo pacman -S acl attr libcap` |

## Usage

Run these examples from this directory:

```bash
bash mackle.sh show /srv/application
bash mackle.sh acl /srv/application /srv/application/config
bash mackle.sh attrs /srv/application/config
bash mackle.sh caps /usr/local/bin/server
bash mackle.sh --dry-run set-acl 'u:1001:r-x,m::r-x' /srv/application
bash mackle.sh set-acl 'd:u:1001:rwx,d:m::rwx' /srv/application
bash mackle.sh remove-acl 'u:1001' /srv/application
bash mackle.sh clear-default-acl /srv/application
sudo bash mackle.sh set-cap 'cap_net_bind_service=ep' /usr/local/bin/server
sudo bash mackle.sh --yes clear-cap /usr/local/bin/server
```

Options precede the command; an optional `--` precedes filenames. File paths
with spaces or leading hyphens are supported. Only existing regular files and
directories are accepted; final symlinks are refused and there is no recursion.
Parent symlinks follow normal pathname resolution. File capabilities do not apply
to directories. Metadata belongs to the inode: changing one hard link also
affects other hard links to the same inode.

Changes prompt for **APPLY** on a terminal; automation must explicitly pass
`--yes`. `--dry-run` prints native commands but never runs a mutator. ACL changes
use **`--no-mask`**: existing masks are preserved, so an added entry may have fewer
effective permissions than its requested bits. Include an explicit `m::...` or
`d:m::...` to change that ceiling, knowing it also affects other group-class
entries. Default ACLs affect **new** children, limited by creation mode; without a
default ACL, normal creation-mode/umask rules apply.

All targets are checked before changes begin, and successful changes are queried
again. Operations are **sequential, not a transaction**, with no automatic backup
or rollback; earlier targets may already be changed if a later operation fails.
Take native `getfacl` exports and record `getcap` output before important changes.
Use trusted, stable paths: pathname-based tools cannot prevent concurrent target
replacement. Do not run privileged changes in directories writable by untrusted
users. Reads need normal access; ACL changes require ownership or suitable
privilege, and file-capability changes require `CAP_SETFCAP`.

Reports are metadata, not an access test: parent traversal, ACL selection/masks,
security policy and mount settings still matter. The capability `e` bit is a
**file-wide** effective flag; `p` and `i` identify permitted/inheritable sets.
Namespaces, capability bounding sets, `no_new_privs` and `nosuid` can change or
prevent execution-time privilege gains. An explicit empty capability record is
different from removing the record.

Xattrs are shown only as visible to the caller. Values have escaped-text and
hex previews of the **first 64 bytes**, with total sizes and truncation markers;
binary/control bytes are never emitted directly. Names retain `getfattr` octal
escaping. Unknown/application-specific attributes are identified without inventing
their meaning. These previews are **not backup exports**; use native tools for
complete values. Metadata may contain private information.

## Logging and tests

Each valid operation, including dry runs, creates a distinct mode-600 activity log
under `/var/log/mackle` for root, or
`${XDG_STATE_HOME:-$HOME/.local/state}/mackle` otherwise. Override this with
`--log-dir /absolute/private/directory`. The final directory must be owned by the
caller and mode 700; symlink/dot components and unsafe writable ancestors are
refused (root-owned sticky parents such as `/tmp` are supported). Existing
permissions are never silently changed. Logs record UTC time, effective/sudo
actor IDs, quoted native arguments, diagnostics and outcomes, **not report values**.
Logging is mandatory, including dry runs; a logging failure prevents further
changes but cannot undo a change already applied. Logs are local, owner-editable
and not automatically expired.

```bash
bash tests/mackle-test.sh
shellcheck -x mackle.sh tests/mackle-test.sh
shfmt -d -i 4 -ci mackle.sh tests/mackle-test.sh
```

Run tests **without sudo**. The Bash test runner writes a private persistent test
log and removes its disposable fixtures. Mocks cover confirmation, dry runs,
backend/logging failures, argument boundaries, interpretation and capability
changes. When acl/attr/getcap are installed, native integration also modifies
owner ACLs/default ACLs and binary xattrs on temporary test-owned files and reads
their capabilities. **No real file capabilities are assigned.** CI installs the
test prerequisites and runs this suite.

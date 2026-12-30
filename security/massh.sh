#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : massh.sh
# Description  : Manage the lifecycle of user SSH keys with OpenSSH and GnuPG
#
# Author       : Nick Southorn
# Created      : 2026-12-30
# Version      : 1.0.0
# Last Updated : 2026-12-30
#
# =============================================================================
# ENVIRONMENT & DEPENDENCIES
# =============================================================================
# Language     : Bash
# Runtime      : Bash 4.2+
# Platform     : Linux: Debian/Ubuntu, RHEL derivatives, SUSE/openSUSE and Arch
# Dependencies : OpenSSH 7.7+, GNU coreutils 8.22+, awk, diffutils, flock 2.23+;
#                GnuPG 2.2.7+ for encrypted backup, passphrase recovery backups
#                and encrypted restore. Remote accounts need Bash, OpenSSH,
#                GNU coreutils and flock. Expiry restrictions are feature-gated.
# Permissions  : Current user only; never invokes sudo or changes sshd settings
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# Implement user-key inventory, generation/import, public-key recovery,
# documentation, passphrases, agent operations, permission auditing, host trust,
# public-only distribution/restrictions/removal, testing, rotation, encrypted
# backup/restore and retirement. No CA, server-host-key, fleet, FIDO provisioning,
# SSH-config editing or TUI features are implemented.
#
# Managed keys, a TSV catalogue, recovery copies and private audit logs live under
# XDG_STATE_HOME/massh (default ~/.local/state/massh). Existing identities are
# inventoried, not moved or overwritten. Native prompts handle secrets; private
# material and passphrases are never printed or written to activity logs.
# Unprotected private keys require --allow-unencrypted on generation/import.
#
# Changes require confirmation or --yes. --dry-run never runs a mutator.
# Remote operations use explicit user@host/port, not client config aliases or
# ProxyJump, to make identity selection deterministic. Host checking is strict;
# only ~/.ssh/known_hosts is trusted, never an automatically accepted scan.
# Remote edits are locked and backed up, preserve unrelated entries and replace
# authorized_keys atomically. Multiple machines/operations are not a transaction.
#
# Ordinary keys do not inherently expire. Catalogue dates are reminders.
# Deleting a local key does not revoke unknown copies or authorisations.
# Backups are owner-editable, not tamper-proof; there is no secure-erase promise.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   bash massh.sh [--state-dir DIR] [--port N] [--yes] [--dry-run] COMMAND [ARGS]
# Arguments:
#   help, doctor, inventory, inspect, generate, import, recover-public, document,
#   passphrase, agent, permissions, known-hosts, list-access, distribute,
#   restrict, remove-access, test, rotate, backup, restore, retire
# Examples:
#   bash massh.sh doctor
#   bash massh.sh generate workstation --purpose "Administration"
#   bash massh.sh document workstation --hosts "admin@example.net"
#   bash massh.sh --dry-run distribute workstation admin@example.net
#   bash massh.sh rotate workstation workstation-next admin@example.net
#   bash massh.sh backup /safe/location/ssh-keys.gpg
# Input        : Explicit IDs/paths, public host keys and approved destinations
# Output       : Headed reports, managed keys/catalogue and private activity logs
# Exit Status  : 0 success; 1 operation/audit failure; 2 usage; 3 missing tools;
#                native failures retain status; 130 interrupted; 143 terminated
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
# 1.0.0    2026-12-30  Nick Southorn   Implement approved lifecycle functions 1-17
#
# =============================================================================

if [ -z "${BASH_VERSION-}" ]; then
    echo 'massh: run with Bash, not sh' >&2
    exit 3
fi
MASSH_VERSION=1.0.0

# Describe the complete CLI without creating state or contacting a remote system.
massh_usage() {
    cat <<'EOF'
Usage: massh.sh [--state-dir DIR] [--port N] [--yes] [--dry-run] COMMAND [ARGS]
Options precede COMMAND. IDs use 1-48 letters/digits/underscores/hyphens.

  doctor
  inventory [DIRECTORY]           Nonrecursive; default ~/.ssh and managed keys
  inspect ID_OR_PATH [--verify-pair]
  generate ID [--type ed25519|rsa] [--purpose TEXT] [--allow-unencrypted]
  import ID FILE [--private] [--allow-unencrypted]
  recover-public ID               Rebuild a missing managed public key
  document [ID [--purpose TEXT] [--owner TEXT] [--hosts TEXT]
                    [--rotate-on YYYY-MM-DD] [--status active|retired]]
  passphrase ID [--allow-unencrypted]
  agent list | add ID [--lifetime SECONDS] [--confirm] | remove ID
  permissions [--fix] [PATH...]    Defaults to managed files and ~/.ssh files
  known-hosts list [HOST] | scan HOST
  known-hosts add HOST PUBLIC_KEY_FILE --fingerprint SHA256:EXPECTED
  known-hosts remove HOST
  list-access USER@HOST
  distribute ID USER@HOST [--from PATTERNS] [--command TEXT]
                    [--no-forwarding] [--no-pty] [--expiry YYYYMMDDHHMMSSZ]
  restrict ID USER@HOST [same restrictions]  Replace ALL matching entries
  remove-access ID USER@HOST       Remove ALL matching entries, not other keys
  test ID USER@HOST                Explicit identity; no password fallback
  rotate OLD_ID NEW_ID USER@HOST [--type ed25519|rsa] [--allow-unencrypted]
                    [--reuse-existing]  Retry an explicitly selected staged key
  backup FILE [--public-only] [--recipient GPG_FINGERPRINT]
  restore FILE                    No overwrites; validates the whole bundle
  retire ID [--delete-local --archive NEW_ENCRYPTED_BACKUP]
  help | --help | --version

Native prompts handle passphrases; there is no passphrase argument/environment
option. Generated/imported private keys are encrypted unless explicitly opted out.
Agent lifetime defaults to 3600 seconds (1..86400). No agents are auto-started.
RSA generation uses 4096 bits; unsupported algorithms never silently fall back.

Only public keys are distributed. Remote edits target the logged-in account's
~/.ssh/authorized_keys. Existing matching keys are not loosened by distribute.
restrict replaces every matching entry with one explicitly restricted entry.
Rotation leaves the OLD key active until a separate remove-access confirmation.

Connections deliberately ignore client SSH config/ProxyJump, multiplexing and
global host files. Supply a real host/address and --port; verify/import host keys
first. known-hosts scan is UNVERIFIED output and never changes trust.
Raw keys have no inherent expiry; document --rotate-on is only a reminder.

Backups containing private keys always use GnuPG encryption; --public-only emits
a plaintext public/catalogue bundle. Restore accepts only the strict Massh data
format, never a tar archive or executable configuration. Limit: 64 MiB plaintext.
Private passphrase changes first make an encrypted recovery backup.
Logs contain arguments/metadata/outcomes, not report payloads or private keys.
Use trusted, stable paths. No root escalation, sshd changes or secure erasure.
EOF
}

# Report sanitised errors and include them in an available private audit log.
massh_error() {
    local message=${*//[[:cntrl:]]/?}
    printf 'massh: %s\n' "$message" >&2
    if [ "${MASSH_LOG_READY:-0}" -eq 1 ]; then massh_log ERROR "$message" || return 1; fi
    return 1
}

# Fail closed on audit failure, including timestamp failures and full disks.
massh_log() {
    local stamp message=${2//[[:cntrl:]]/?}
    if ! stamp=$(command date -u +%FT%TZ) ||
        ! printf '%s level=%s pid=%s uid=%s actor=%s %s\n' "$stamp" "$1" "$$" "$EUID" \
            "$MASSH_ACTOR" "$message" >&"$MASSH_LOG_FD"; then
        MASSH_LOG_FAILED=1
        printf 'massh: audit unavailable; no further changes will run\n' >&2
        return 1
    fi
}

# Check just the dependencies needed by the selected operation.
massh_require() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null 2>&1 || {
            massh_error "required command not found: $tool"
            return 3
        }
    done
}

# Validate safe directory ancestors; never repair an unsafe state path implicitly.
massh_private_dir() {
    local path=$1 current='' part uid mode
    local -a parts
    [[ $path = /* && $path != *[[:cntrl:]]* ]] || {
        massh_error 'state paths must be absolute and printable'
        return 1
    }
    IFS=/ read -r -a parts <<<"$path"
    for part in "${parts[@]}"; do
        [ -n "$part" ] || continue
        [[ $part != . && $part != .. ]] || {
            massh_error 'dot components in state path'
            return 1
        }
        current=$current/$part
        [ ! -L "$current" ] || {
            massh_error "symlink in private path: $current"
            return 1
        }
        if [ ! -e "$current" ]; then command mkdir -m 700 -- "$current" || return; fi
        [ -d "$current" ] || {
            massh_error "not a directory: $current"
            return 1
        }
        uid=$(command stat -c %u -- "$current") || return
        mode=$(command stat -c %a -- "$current") || return
        if { [ "$uid" != 0 ] && [ "$uid" != "$EUID" ]; } ||
            { (((8#$mode & 0022) != 0)) && { [ "$uid" != 0 ] || (((8#$mode & 01000) == 0)); }; }; then
            massh_error "unsafe private-path ancestor: $current"
            return 1
        fi
    done
    if [ -z "$current" ] || [ "$uid" != "$EUID" ] || [ "$mode" != 700 ]; then
        massh_error "private directory must be owned by you and mode 700: $path"
        return 1
    fi
}

# Require managed files to be private, user-owned, regular and not hard/symbolic links.
massh_private_file() {
    local mode links
    [ -f "$1" ] && [ ! -L "$1" ] && [ -O "$1" ] || {
        massh_error "unsafe managed file: $1"
        return 1
    }
    mode=$(command stat -c %a -- "$1") || return
    links=$(command stat -c %h -- "$1") || return
    [ "$mode" = 600 ] && [ "$links" = 1 ] || {
        massh_error "managed file must be mode 600 with one link: $1"
        return 1
    }
}

# Initialise isolated storage, serialisation and an owner-only per-invocation log.
massh_init() {
    local directory
    massh_private_dir "$MASSH_STATE" || return
    for directory in keys backups logs; do massh_private_dir "$MASSH_STATE/$directory" || return; done
    if [ ! -e "$MASSH_STATE/lock" ] && [ ! -L "$MASSH_STATE/lock" ]; then
        (
            set -C
            : >"$MASSH_STATE/lock"
        ) || return
    fi
    massh_private_file "$MASSH_STATE/lock" || return
    exec {MASSH_LOCK_FD}>"$MASSH_STATE/lock" || return
    command flock -w 10 "$MASSH_LOCK_FD" || {
        massh_error 'another Massh invocation holds the state lock'
        return 1
    }
    MASSH_LOG_FILE=$(command mktemp "$MASSH_STATE/logs/run.XXXXXXXX.log") || return
    exec {MASSH_LOG_FD}>>"$MASSH_LOG_FILE" || return
    MASSH_LOG_READY=1
    MASSH_WORK=$(command mktemp -d "$MASSH_STATE/.work.XXXXXXXX") || return
    if [ ! -e "$MASSH_STATE/catalog.tsv" ] && [ ! -L "$MASSH_STATE/catalog.tsv" ]; then
        (
            set -C
            : >"$MASSH_STATE/catalog.tsv"
        ) || return
    fi
    massh_private_file "$MASSH_STATE/catalog.tsv" || return
    massh_validate_catalog "$MASSH_STATE/catalog.tsv" || return
    printf 'Activity log: %s\n' "$MASSH_LOG_FILE" >&2
}

# Preserve failures, remove only this run's private scratch tree, and audit completion.
massh_finish() {
    local result=$?
    trap - EXIT INT TERM
    if [ "${MASSH_LOG_READY:-0}" -eq 1 ]; then
        if ! massh_log END "status=$result"; then [ "$result" -ne 0 ] || result=1; fi
    fi
    if [ -n "${MASSH_WORK-}" ] && [[ $MASSH_WORK = "$MASSH_STATE"/.work.* ]]; then
        if ! command rm -rf -- "$MASSH_WORK"; then
            printf 'massh: private scratch cleanup failed\n' >&2
            [ "$result" -ne 0 ] || result=1
        fi
    fi
    printf '\n=== RESULT: %s ===\n' "$result"
    [ "$result" -eq 0 ] || printf 'Review diagnostics; earlier local/remote changes may already be applied.\n' >&2
    exit "$result"
}

# Isolate native tools so tests can mock transport without production test switches.
massh_native() { command "$@"; }

# Audit arguments and status only; never capture a command's payload in the audit log.
massh_run() {
    local quoted result=0
    [ "$MASSH_LOG_FAILED" -eq 0 ] || return 1
    printf -v quoted '%q ' "$@"
    massh_log COMMAND "$quoted" || return
    massh_native "$@" || result=$?
    if ! massh_log RESULT "tool=$1 status=$result"; then [ "$result" -ne 0 ] || result=1; fi
    return "$result"
}

# Render untrusted native report text without terminal control characters.
massh_display() {
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        printf '%s\n' "${line//[[:cntrl:]]/?}" || return
    done <"$1"
}

# Require explicit approval; callers stop after the plan when dry-run is selected.
massh_approve() {
    local reply
    printf '\n=== PLANNED CHANGE ===\n%s\n' "${*//[[:cntrl:]]/?}"
    if [ "$MASSH_DRY" -eq 1 ]; then
        printf 'DRY RUN: no keys, authorisations or trust records will change.\n'
    elif [ "$MASSH_YES" -eq 0 ]; then
        [ -t 0 ] || {
            massh_error 'use a terminal to confirm, or explicitly pass --yes'
            return 2
        }
        printf 'Type APPLY to continue: ' >&2
        IFS= read -r reply || {
            massh_error 'cannot read confirmation'
            return 1
        }
        [ "$reply" = APPLY ] || {
            massh_error 'cancelled'
            return 1
        }
    fi
    massh_log APPROVAL "dry_run=$MASSH_DRY yes_option=$MASSH_YES"
}

# Restrict managed IDs to short, non-traversing filenames.
massh_id() { [[ ${1-} =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,47}$ ]]; }

# Bound printable, nonempty catalogue cells without embedded separators.
massh_cell() { [[ -n ${1-} && ${#1} -le 512 && $1 != *[[:cntrl:]]* ]]; }

# Validate bounded decimal counts before arithmetic conversion.
massh_count() { [[ ${1-} =~ ^[0-9]{1,6}$ ]] && [ "$1" -gt 0 ] && [ "$1" -le "$2" ]; }

# Validate all registry rows before any row is used to select a key or restoration path.
massh_validate_catalog() {
    command awk -F '\t' '
        NF != 10 { exit 1 }
        $1 !~ /^[A-Za-z0-9][A-Za-z0-9_-]*$/ || length($1)>48 || seen[$1]++ { exit 1 }
        $3 !~ /^SHA256:[A-Za-z0-9+\/]+$/ { exit 1 }
        $10 != "active" && $10 != "retired" { exit 1 }
        { for(i=1;i<=NF;i++) if($i=="" || length($i)>512 || $i ~ /[[:cntrl:]]/) exit 1 }
    ' "$1" || {
        massh_error 'invalid catalogue (expected ten bounded TSV fields and unique IDs)'
        return 1
    }
}

# Read exactly one ordinary public key, discarding untrusted comments/options.
massh_read_public() {
    local file=$1 line type blob rest count=0 size _
    [ -f "$file" ] && [ ! -L "$file" ] || {
        massh_error "not a regular public-key file: $file"
        return 2
    }
    size=$(command stat -c %s -- "$file") || return
    [ "$size" -le 65536 ] || {
        massh_error 'public-key input exceeds 64 KiB'
        return 2
    }
    while IFS= read -r line || [ -n "$line" ]; do
        [[ -n $line && $line != \#* ]] || continue
        count=$((count + 1))
        [ "$count" -eq 1 ] || {
            massh_error 'one public key per input file is required'
            return 2
        }
        read -r type blob rest <<<"$line"
        case $type in
            ssh-ed25519 | ssh-rsa | ecdsa-sha2-nistp256 | ecdsa-sha2-nistp384 | ecdsa-sha2-nistp521) ;;
            *)
                massh_error 'expected an ordinary public key, not options, a certificate or private material'
                return 2
                ;;
        esac
        [[ $blob =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || {
            massh_error 'invalid public-key encoding'
            return 2
        }
        MASSH_PUBLIC="$type $blob" MASSH_TYPE=$type
    done <"$file"
    [ "$count" -eq 1 ] || {
        massh_error 'empty public-key file'
        return 2
    }
    printf '%s\n' "$MASSH_PUBLIC" >"$MASSH_WORK/public" || return
    massh_run ssh-keygen -l -E sha256 -f "$MASSH_WORK/public" >"$MASSH_WORK/fingerprint" || return
    read -r _ MASSH_FP _ <"$MASSH_WORK/fingerprint"
    [[ $MASSH_FP =~ ^SHA256:[A-Za-z0-9+/]+$ ]] || {
        massh_error 'unexpected OpenSSH fingerprint output'
        return 1
    }
}

# Resolve only registered identities and detect public-key/catalogue tampering.
massh_key() {
    massh_id "${1-}" || {
        massh_error 'invalid managed ID'
        return 2
    }
    MASSH_ROW=$(command awk -F '\t' -v id="$1" '$1==id' "$MASSH_STATE/catalog.tsv") || return
    [ -n "$MASSH_ROW" ] || {
        massh_error "unknown managed ID: $1"
        return 2
    }
    MASSH_KEY=$MASSH_STATE/keys/$1
    massh_private_file "$MASSH_KEY.pub" || return
    local expected
    expected=$(command awk -F '\t' '{print $3}' <<<"$MASSH_ROW") || return
    massh_read_public "$MASSH_KEY.pub" || return
    [ "$MASSH_FP" = "$expected" ] || {
        massh_error 'public key no longer matches registered fingerprint'
        return 1
    }
}

# Publish an explicitly named output without replacing any pre-existing object.
massh_publish() {
    local source=$1 destination=$2 parent stage
    [[ $destination = /* ]] || destination=$PWD/$destination
    parent=${destination%/*}
    [ -d "$parent" ] && [ ! -L "$destination" ] && [ ! -e "$destination" ] ||
        {
            massh_error "output exists or parent is unavailable: $destination"
            return 1
        }
    massh_private_dir "$parent" || return
    stage=$(command mktemp "$parent/.massh-publish.XXXXXXXX") || return
    if ! command cp -- "$source" "$stage" || ! command ln -- "$stage" "$destination"; then
        command rm -f -- "$stage"
        massh_error "cannot publish without overwriting: $destination"
        return 1
    fi
    command rm -- "$stage"
}

# Keep a private recovery copy before atomically replacing mutable public metadata.
massh_replace() {
    local source=$1 destination=$2 backup
    massh_log CHANGE "replace=$destination" || return
    if [ -e "$destination" ] || [ -L "$destination" ]; then
        massh_private_file "$destination" || return
        backup=$(command mktemp "$MASSH_STATE/backups/metadata.XXXXXXXX") || return
        command cp -- "$destination" "$backup" || return
        command diff -u -- "$destination" "$source" || {
            [ "$?" -eq 1 ] || return 1
        }
    fi
    command chmod 600 -- "$source" || return
    command mv -T -- "$source" "$destination"
}

# Add/replace one validated catalogue row under the invocation's state lock.
massh_catalog_row() {
    local id=$1 row=$2
    command awk -F '\t' -v id="$id" '$1!=id' "$MASSH_STATE/catalog.tsv" >"$MASSH_WORK/catalog" || return
    printf '%s\n' "$row" >>"$MASSH_WORK/catalog" || return
    massh_validate_catalog "$MASSH_WORK/catalog" || return
    massh_replace "$MASSH_WORK/catalog" "$MASSH_STATE/catalog.tsv"
}

# Register a newly published identity; unknown creation times are never inferred from mtime.
massh_register() {
    local id=$1 created=$2 purpose=$3 stamp row
    stamp=$(command date -u +%FT%TZ) || return
    printf -v row '%s\t%s\t%s\t%s\t%s\t%s\tuid:%s\t-\t-\tactive' \
        "$id" "$MASSH_TYPE" "$MASSH_FP" "$created" "$stamp" "$purpose" "$EUID"
    massh_catalog_row "$id" "$row"
}

# Test for an unprotected valid private key using only an empty, non-secret probe.
massh_unencrypted() {
    massh_native ssh-keygen -y -P '' -f "$1" >/dev/null 2>&1
}

# Validate a private key by deriving its public half through native secure prompts.
massh_derive() {
    massh_private_file "$1" || return
    massh_run ssh-keygen -y -f "$1" >"$MASSH_WORK/derived" || return
    massh_read_public "$MASSH_WORK/derived"
}

# Generate into private scratch space; reject accidental blank passphrases before publication.
massh_generate_into() {
    local id=$1 algorithm=$2 allow=$3 purpose=$4 stamp
    local -a args=(ssh-keygen -q -o -a 64 -t "$algorithm" -C "massh:$id" -f "$MASSH_WORK/new")
    [ "$algorithm" != rsa ] || args+=(-b 4096)
    [ "$allow" -eq 0 ] || args+=(-N '')
    massh_run "${args[@]}" || return
    command chmod 600 -- "$MASSH_WORK/new" "$MASSH_WORK/new.pub" || return
    if [ "$allow" -eq 0 ] && massh_unencrypted "$MASSH_WORK/new"; then
        massh_error 'blank passphrase refused; no managed key was published'
        return 1
    fi
    massh_read_public "$MASSH_WORK/new.pub" || return
    massh_log CHANGE "publish_generated_id=$id" || return
    command ln -- "$MASSH_WORK/new" "$MASSH_STATE/keys/$id" || return
    if ! command ln -- "$MASSH_WORK/new.pub" "$MASSH_STATE/keys/$id.pub"; then
        command rm -- "$MASSH_STATE/keys/$id"
        return 1
    fi
    # Remove scratch hard links before enforcing the one-link managed-file policy.
    command rm -- "$MASSH_WORK/new" "$MASSH_WORK/new.pub" || return
    stamp=$(command date -u +%FT%TZ) || return
    massh_register "$id" "$stamp" "$purpose" || {
        massh_error 'key files exist but catalogue update failed; inspect before retrying'
        return 1
    }
    printf 'Generated %s: %s\nPrivate file: %s\n' "$id" "$MASSH_FP" "$MASSH_STATE/keys/$id"
}

# Refuse ID reuse even when a retired identity has no remaining local files.
massh_new_id() {
    massh_id "${1-}" || {
        massh_error 'ID must be 1-48 letters/digits/underscores/hyphens'
        return 2
    }
    if command awk -F '\t' -v id="$1" '$1==id {found=1} END{exit !found}' "$MASSH_STATE/catalog.tsv" ||
        [ -e "$MASSH_STATE/keys/$1" ] || [ -L "$MASSH_STATE/keys/$1" ] ||
        [ -e "$MASSH_STATE/keys/$1.pub" ] || [ -L "$MASSH_STATE/keys/$1.pub" ]; then
        massh_error "ID already exists: $1"
        return 2
    fi
}

# Generate one explicitly named identity, with no silent algorithm downgrade.
massh_generate() {
    [ "$#" -ge 1 ] || {
        massh_error 'generate needs ID'
        return 2
    }
    local id=$1 algorithm=ed25519 purpose=- allow=0
    shift
    while [ "$#" -gt 0 ]; do
        case $1 in
            --type | --purpose)
                [ "$#" -ge 2 ] || {
                    massh_error "$1 needs a value"
                    return 2
                }
                if [ "$1" = --type ]; then algorithm=$2; else purpose=$2; fi
                shift 2
                ;;
            --allow-unencrypted)
                allow=1
                shift
                ;;
            *)
                massh_error "unknown generate option: $1"
                return 2
                ;;
        esac
    done
    if ! { [[ $algorithm = ed25519 || $algorithm = rsa ]] && massh_cell "$purpose"; }; then
        massh_error 'unsupported algorithm or invalid purpose'
        return 2
    fi
    massh_new_id "$id" || return
    massh_approve "Generate $algorithm identity $id (unencrypted opt-in=$allow)" || return
    [ "$MASSH_DRY" -eq 0 ] || return 0
    massh_generate_into "$id" "$algorithm" "$allow" "$purpose"
}

# Import a public key or copy/validate a private identity without touching its source.
massh_import() {
    [ "$#" -ge 2 ] || {
        massh_error 'import needs ID FILE [--private] [--allow-unencrypted]'
        return 2
    }
    local id=$1 file=$2 private=0 allow=0
    shift 2
    while [ "$#" -gt 0 ]; do
        case $1 in --private) private=1 ;; --allow-unencrypted) allow=1 ;; *)
            massh_error "unknown import option: $1"
            return 2
            ;;
        esac
        shift
    done
    massh_new_id "$id" || return
    if [ "$private" -eq 1 ]; then
        massh_private_file "$file" || return
    else massh_read_public "$file" || return; fi
    massh_approve "Import identity $id (private=$private; unencrypted opt-in=$allow); source is not changed" || return
    [ "$MASSH_DRY" -eq 0 ] || return 0
    if [ "$private" -eq 1 ]; then
        command cp -- "$file" "$MASSH_WORK/import" || return
        command chmod 600 -- "$MASSH_WORK/import" || return
        massh_derive "$MASSH_WORK/import" || return
        if [ "$allow" -eq 0 ] && massh_unencrypted "$MASSH_WORK/import"; then
            massh_error 'unprotected private import needs --allow-unencrypted'
            return 2
        fi
    fi
    printf '%s\n' "$MASSH_PUBLIC" >"$MASSH_WORK/import.pub" || return
    massh_log CHANGE "publish_import_id=$id" || return
    command ln -- "$MASSH_WORK/import.pub" "$MASSH_STATE/keys/$id.pub" || return
    command rm -- "$MASSH_WORK/import.pub" || return
    if [ "$private" -eq 1 ]; then
        if ! command ln -- "$MASSH_WORK/import" "$MASSH_STATE/keys/$id"; then
            command rm -- "$MASSH_STATE/keys/$id.pub"
            return 1
        fi
        command rm -- "$MASSH_WORK/import" || return
    fi
    massh_register "$id" unknown - || {
        massh_error 'import files exist but registration failed; inspect before retrying'
        return 1
    }
}

# Recover only a missing sidecar, verifying the registered identity before publishing.
massh_recover_public() {
    if ! { [ "$#" -eq 1 ] && massh_id "$1"; }; then
        massh_error 'recover-public needs ID'
        return 2
    fi
    local id=$1 expected
    expected=$(command awk -F '\t' -v id="$id" '$1==id {print $3}' "$MASSH_STATE/catalog.tsv") || return
    [ -n "$expected" ] || {
        massh_error 'ID is not registered'
        return 2
    }
    [ ! -e "$MASSH_STATE/keys/$id.pub" ] && [ ! -L "$MASSH_STATE/keys/$id.pub" ] ||
        {
            massh_error 'public file already exists; it will not be overwritten'
            return 2
        }
    massh_private_file "$MASSH_STATE/keys/$id" || return
    massh_approve "Derive and recover missing public half of $id" || return
    [ "$MASSH_DRY" -eq 0 ] || return 0
    massh_derive "$MASSH_STATE/keys/$id" || return
    [ "$MASSH_FP" = "$expected" ] || {
        massh_error 'private key does not match registered fingerprint'
        return 1
    }
    massh_log CHANGE "recover_public=$id" || return
    command ln -- "$MASSH_WORK/public" "$MASSH_STATE/keys/$id.pub" || return
    command rm -- "$MASSH_WORK/public"
}

# Inspect metadata without exposing private contents; pair verification is explicitly prompted.
massh_inspect() {
    [ "$#" -ge 1 ] && [ "$#" -le 2 ] || {
        massh_error 'inspect needs ID_OR_PATH [--verify-pair]'
        return 2
    }
    local path=$1 verify=${2-} first expected
    [[ -z $verify || $verify = --verify-pair ]] || {
        massh_error 'unknown inspect option'
        return 2
    }
    if massh_id "$path" && [ -f "$MASSH_STATE/keys/$path.pub" ]; then
        path=$MASSH_STATE/keys/$path
        [ -f "$path" ] || path+=.pub
    fi
    [ -f "$path" ] && [ ! -L "$path" ] || {
        massh_error 'inspect requires a regular non-symlink file'
        return 2
    }
    printf '\n=== KEY: %q ===\n' "$path"
    command stat -c 'Owner UID: %u; mode: %a; modified (NOT creation): %y' -- "$path" || return
    # Copy without a sidecar so OpenSSH cannot substitute a neighbouring .pub file.
    command cp -- "$path" "$MASSH_WORK/inspect" || return
    massh_run ssh-keygen -l -E sha256 -f "$MASSH_WORK/inspect" >"$MASSH_WORK/inspect-info" || return
    massh_display "$MASSH_WORK/inspect-info" || return
    IFS= read -r first <"$path" || [ -n "$first" ]
    if [[ $first = *'PRIVATE KEY'* ]]; then
        if massh_unencrypted "$path"; then
            printf 'Private-key protection: NO passphrase.\n'
        else printf 'Private-key protection: empty passphrase cannot unlock this file; inspect errors separately.\n'; fi
        if [ "$verify" = --verify-pair ]; then
            massh_read_public "$path.pub" || return
            expected=$MASSH_FP
            massh_derive "$path" || return
            [ "$MASSH_FP" = "$expected" ] || {
                massh_error 'public/private pair mismatch'
                return 1
            }
            printf 'Public/private pair: verified by OpenSSH derivation.\n'
        else printf 'Pair verification: not attempted; use --verify-pair (may prompt).\n'; fi
    fi
}

# Inventory only one directory level and never interpret modification time as key creation.
massh_inventory() {
    [ "$#" -le 1 ] || {
        massh_error 'inventory accepts at most one directory'
        return 2
    }
    local directory path first found=0 result=0
    local -a dirs
    if [ "$#" -eq 1 ]; then dirs=("$1"); else dirs=("$HOME/.ssh" "$MASSH_STATE/keys"); fi
    for directory in "${dirs[@]}"; do
        if [ ! -d "$directory" ] || [ -L "$directory" ]; then
            if [ "$#" -eq 1 ]; then
                massh_error "not a non-symlink directory: $directory"
                return 2
            fi
            printf 'Directory unavailable: %q\n' "$directory"
            continue
        fi
        for path in "$directory/"* "$directory/".[!.]* "$directory/"..?*; do
            [ -f "$path" ] && [ ! -L "$path" ] || continue
            [ -r "$path" ] || {
                massh_error "unreadable inventory file: $path"
                result=1
                continue
            }
            first=''
            IFS= read -r first <"$path" || [ -n "$first" ] || continue
            case $first in '-----BEGIN '*PRIVATE\ KEY----- | ssh-ed25519\ * | ssh-rsa\ * | ecdsa-sha2-*) ;;
                *) continue ;;
            esac
            found=1
            massh_inspect "$path" || result=$?
        done
    done
    [ "$found" -ne 0 ] || printf 'No recognised keys in the selected nonrecursive inventory.\n'
    return "$result"
}

# Render or update documentation; rotation dates are reminders, never enforced key expiry.
massh_document() {
    if [ "$#" -eq 0 ]; then
        printf 'ID\tTYPE\tSHA256_FINGERPRINT\tCREATED\tREGISTERED\tPURPOSE\tOWNER\tDESTINATIONS\tROTATE_ON\tSTATUS\n'
        command cat -- "$MASSH_STATE/catalog.tsv"
        printf '\nRotation dates are reminders only. Unknown creation dates are not inferred.\n'
        return
    fi
    local id=$1 key value row date_value
    local -a fields
    shift
    massh_id "$id" || {
        massh_error 'invalid document ID'
        return 2
    }
    row=$(command awk -F '\t' -v id="$id" '$1==id' "$MASSH_STATE/catalog.tsv") || return
    [ -n "$row" ] || {
        massh_error 'unknown catalogue ID'
        return 2
    }
    if [ "$#" -eq 0 ]; then
        printf '%s\n' "$row"
        return 0
    fi
    IFS=$'\t' read -r -a fields <<<"$row"
    while [ "$#" -gt 0 ]; do
        if ! { [ "$#" -ge 2 ] && massh_cell "$2"; }; then
            massh_error 'documentation options need printable nonempty values, up to 512 bytes'
            return 2
        fi
        key=$1 value=$2
        case $key in
            --purpose) fields[5]=$value ;;
            --owner) fields[6]=$value ;;
            --hosts) fields[7]=$value ;;
            --rotate-on)
                [[ $value =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] ||
                    {
                        massh_error 'rotation reminder needs YYYY-MM-DD'
                        return 2
                    }
                date_value=$(command date -d "$value" +%F) || return 2
                [ "$date_value" = "$value" ] || {
                    massh_error 'invalid rotation date'
                    return 2
                }
                fields[8]=$value
                ;;
            --status)
                [[ $value = active || $value = retired ]] || {
                    massh_error 'status must be active or retired'
                    return 2
                }
                fields[9]=$value
                ;;
            *)
                massh_error "unknown document option: $key"
                return 2
                ;;
        esac
        shift 2
    done
    printf -v row '%s\t' "${fields[@]}"
    row=${row%$'\t'}
    massh_approve "Update catalogue metadata for $id (no key or remote changes)" || return
    [ "$MASSH_DRY" -eq 0 ] || return 0
    massh_catalog_row "$id" "$row"
}

# Validate explicit network targets; never accept an SSH option as a hostname.
massh_target() {
    local target=$1 user host
    [[ -n $target && $target != -* && $target != *[[:cntrl:]]* ]] ||
        {
            massh_error 'invalid SSH target'
            return 2
        }
    host=$target
    if [[ $target = *@* ]]; then
        user=${target%@*} host=${target##*@}
        [[ $user =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ ]] || {
            massh_error 'invalid remote account'
            return 2
        }
    fi
    [[ -n $host && $host != -* && $host != *[!A-Za-z0-9._:%-]* ]] ||
        {
            massh_error 'use a real DNS name/IP, without SSH-config aliases, brackets or shell syntax'
            return 2
        }
    if [ "$MASSH_PORT" = 22 ]; then
        MASSH_HOST_TOKEN=$host
    else MASSH_HOST_TOKEN="[$host]:$MASSH_PORT"; fi
}

# Use strict, non-multiplexed connections with no forwarding or client configuration hooks.
massh_ssh_args() {
    local known=$HOME/.ssh/known_hosts
    [[ $known != *[[:cntrl:]]* && $known != *"\${"* ]] || {
        massh_error 'SSH trust paths cannot contain control characters or environment-expansion tokens'
        return 2
    }
    known=${known//%/%%}
    known=${known//\\/\\\\}
    known=${known//\"/\\\"}
    MASSH_SSH=(ssh -F /dev/null -p "$MASSH_PORT"
        -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=\"$known\""
        -o GlobalKnownHostsFile=/dev/null -o UpdateHostKeys=no -o VerifyHostKeyDNS=no
        -o ControlMaster=no -o ControlPath=none -o ForwardAgent=no
        -o ClearAllForwardings=yes -o PermitLocalCommand=no -o RequestTTY=no
        -o ConnectTimeout=10 -o ConnectionAttempts=1
        -o ServerAliveInterval=15 -o ServerAliveCountMax=2)
}

# Render a fixed remote program; inputs arrive only as safely quoted/base64 data.
massh_remote_program() {
    cat <<'REMOTE'
#!/usr/bin/env bash
# Inputs are supplied by the fixed client preamble, never sourced from a file.
# shellcheck disable=SC2154
set -uo pipefail
export LC_ALL=C
PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077
# Stop remote processing with an explicit diagnostic.
fail() { printf 'massh remote: %s\n' "$*" >&2; exit 1; }
for tool in stat id mktemp cp mv rm rmdir mkdir chmod cat tail grep base64 ssh-keygen flock diff; do
    command -v "$tool" >/dev/null || fail "missing dependency: $tool"
done
[[ $M_ACTION = list || $M_ACTION = add || $M_ACTION = restrict ||
   $M_ACTION = remove || $M_ACTION = rotate ]] || fail 'unsupported action'
uid=$(id -u) || exit 1
home=$(cd -- "$HOME" && pwd -P) || exit 1
[[ $(stat -c %u -- "$home") = "$uid" ]] || fail 'home is not owned by this account'
mode=$(stat -c %a -- "$home") || exit 1
(((8#$mode & 0022) == 0)) || fail 'home is group/other writable'
directory=$home/.ssh
auth=$directory/authorized_keys
work=''
# Remove only this backend invocation's explicitly named scratch files.
cleanup() {
    local result=$?
    trap - EXIT
    if [ -n "$work" ]; then
        rm -f -- "$work/current" "$work/result" "$work/line" "$work/new"
        rmdir -- "$work" || result=1
    fi
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [ "$M_ACTION" = list ] && [ ! -e "$directory" ] && [ ! -L "$directory" ]; then
    printf 'No .ssh directory for this account.\n'
    printf 'MASSH_OK action=list fingerprint=- matched=0 changed=0\n'
    exit 0
fi
if [ ! -e "$directory" ] && [ ! -L "$directory" ]; then mkdir -m 700 -- "$directory" || exit 1; fi
[ -d "$directory" ] && [ ! -L "$directory" ] &&
    [ "$(stat -c %u -- "$directory")" = "$uid" ] || fail 'unsafe .ssh directory'
mode=$(stat -c %a -- "$directory") || exit 1
(((8#$mode & 0022) == 0)) || fail '.ssh is group/other writable'
if [ -e "$auth" ] || [ -L "$auth" ]; then
    [ -f "$auth" ] && [ ! -L "$auth" ] &&
        [ "$(stat -c %u -- "$auth")" = "$uid" ] &&
        [ "$(stat -c %h -- "$auth")" = 1 ] || fail 'unsafe authorized_keys'
    mode=$(stat -c %a -- "$auth") || exit 1
    (((8#$mode & 0022) == 0)) || fail 'authorized_keys is group/other writable'
fi
if [ "$M_ACTION" != list ]; then
    lock=$directory/.massh.lock
    if [ ! -e "$lock" ] && [ ! -L "$lock" ]; then (set -C; : >"$lock") || exit 1; fi
    [ -f "$lock" ] && [ ! -L "$lock" ] &&
        [ "$(stat -c %u -- "$lock")" = "$uid" ] &&
        [ "$(stat -c %a -- "$lock")" = 600 ] &&
        [ "$(stat -c %h -- "$lock")" = 1 ] || fail 'unsafe remote lock'
    exec 9>"$lock" || exit 1
    flock -w 10 9 || fail 'remote edit is locked'
fi
work=$(mktemp -d "$directory/.massh.XXXXXXXX") || exit 1
if [ -f "$auth" ]; then cp -- "$auth" "$work/current" || exit 1
else : >"$work/current" || exit 1; fi
: >"$work/result" || exit 1

# Preserve quoted forced commands/options as one field; do not eval authorisations.
split_first() {
    local input=$1 token='' c quoted=0 escaped=0 i
    input=${input#"${input%%[!$' \t']*}"}
    for ((i=0;i<${#input};i++)); do
        c=${input:i:1}
        if [ "$escaped" -eq 1 ]; then escaped=0
        elif [ "$c" = "\\" ]; then escaped=1
        elif [ "$c" = '"' ]; then quoted=$((1-quoted))
        elif [[ $c = ' ' || $c = $'\t' ]] && [ "$quoted" -eq 0 ]; then
            FIRST=$token REST=${input:i+1}; return 0
        fi
        token+=$c
    done
    [ "$quoted" -eq 0 ] && [ "$escaped" -eq 0 ] || return 1
    FIRST=$token REST=''
}
# Separate a supported public key from its untouched options and comment.
line_parts() {
    local input=$1
    split_first "$input" || return 1
    OPTIONS=''
    case $FIRST in ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521)
        TYPE=$FIRST ;;
        *) OPTIONS=$FIRST; split_first "$REST" || return 1; TYPE=$FIRST ;;
    esac
    case $TYPE in ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521) ;;
        *) return 1 ;;
    esac
    read -r BLOB COMMENT <<<"$REST"
    [[ $BLOB =~ ^[A-Za-z0-9+/]+={0,2}$ ]]
}

if [ "$M_ACTION" != list ]; then
    printf '%s' "$M_ENTRY" | base64 --decode >"$work/new" || fail 'bad entry encoding'
    if [ "$M_ACTION" != remove ]; then
        info=$(ssh-keygen -l -E sha256 -f "$work/new") || fail 'invalid new public entry'
        read -r _ fingerprint _ <<<"$info"
        [ "$fingerprint" = "$M_FP" ] || fail 'new entry fingerprint mismatch'
        if grep -q 'expiry-time=' "$work/new"; then
            command -v sshd >/dev/null || fail 'cannot verify server expiry-time support'
            if version=$(sshd -V 2>&1); then :; else :; fi
            [[ $version =~ OpenSSH_([0-9]+)\.([0-9]+) ]] || fail 'cannot identify server version for expiry-time'
            (( BASH_REMATCH[1] > 7 || (BASH_REMATCH[1] == 7 && BASH_REMATCH[2] >= 7) )) ||
                fail 'server too old for expiry-time'
        fi
    fi
fi
matched=0 new_matches=0 number=0 unparsed=0
while IFS= read -r line || [ -n "$line" ]; do
    number=$((number+1))
    if [[ $line =~ ^[[:space:]]*(#|$) ]]; then
        printf '%s\n' "$line" >>"$work/result" || exit 1
        continue
    fi
    printf '%s\n' "$line" >"$work/line" || exit 1
    if info=$(ssh-keygen -l -E sha256 -f "$work/line" 2>/dev/null); then
        read -r _ fingerprint _ <<<"$info"
    else
        unparsed=1
        printf 'Entry %s cannot be interpreted; preserved.\n' "$number"
        printf '%s\n' "$line" >>"$work/result" || exit 1
        continue
    fi
    if [ "$M_ACTION" = list ]; then
        printf 'Entry %s: %s\n' "$number" "$info"
        if line_parts "$line"; then printf '  Restrictions: %s\n' "${OPTIONS:-<none>}"
        else printf '  Restrictions: unrecognised format, not guessed.\n'; fi
    fi
    [ "$fingerprint" != "$M_FP" ] || new_matches=$((new_matches+1))
    match_fp=$M_FP
    [ "$M_ACTION" != rotate ] || match_fp=$M_OLD_FP
    if [ "$fingerprint" = "$match_fp" ]; then
        matched=$((matched+1))
        case $M_ACTION in
            remove | restrict) continue ;;
            rotate)
                line_parts "$line" || fail 'cannot preserve old entry restrictions safely'
                printf '%s%s%s %s\n' "$OPTIONS" "${OPTIONS:+ }" "$M_NEW_PUBLIC" "$COMMENT" >>"$work/new" || exit 1
                ;;
        esac
    fi
    printf '%s\n' "$line" >>"$work/result" || exit 1
done <"$work/current"
if [ "$M_ACTION" = list ]; then
    printf 'MASSH_OK action=list fingerprint=- matched=0 changed=0\n'
    exit 0
fi
[ "$unparsed" -eq 0 ] || fail 'will not edit a file containing unparsed non-comment entries'
changed=1
case $M_ACTION in
    add)
        if [ "$matched" -gt 0 ]; then
            printf 'Key already present; existing restrictions are unchanged.\n'; changed=0
        else cat -- "$work/new" >>"$work/result" || exit 1; fi ;;
    restrict)
        [ "$matched" -gt 0 ] || fail 'cannot restrict a key that is not authorised'
        cat -- "$work/new" >>"$work/result" || exit 1 ;;
    remove) [ "$matched" -gt 0 ] || changed=0 ;;
    rotate)
        [ "$matched" -gt 0 ] || fail 'old key is not authorised'
        [ "$new_matches" -eq 0 ] || fail 'new key already exists; inspect its restrictions before retrying'
        # work/new begins with the validated bare new key; drop that first line.
        tail -n +2 -- "$work/new" >>"$work/result" || exit 1 ;;
esac
if [ "$changed" -eq 1 ]; then
    backups=$directory/massh-backups
    if [ ! -e "$backups" ] && [ ! -L "$backups" ]; then mkdir -m 700 -- "$backups" || exit 1; fi
    [ -d "$backups" ] && [ ! -L "$backups" ] &&
        [ "$(stat -c %u -- "$backups")" = "$uid" ] &&
        [ "$(stat -c %a -- "$backups")" = 700 ] || fail 'unsafe backup directory'
    backup=$(mktemp "$backups/authorized_keys.XXXXXXXX") || exit 1
    cp -- "$work/current" "$backup" || exit 1
    diff -u -- "$work/current" "$work/result" || { [ "$?" -eq 1 ] || exit 1; }
    chmod 600 -- "$work/result" || exit 1
    mv -T -- "$work/result" "$auth" || exit 1
    printf 'Remote backup: %s\n' "$backup"
fi
printf 'MASSH_OK action=%s fingerprint=%s matched=%s changed=%s\n' "$M_ACTION" "$M_FP" "$matched" "$changed"
REMOTE
}

# Send public data plus the fixed program; require both transport success and its receipt.
massh_remote() {
    local action=$1 target=$2 fp=$3 entry=$4 old_fp=${5--} new_public=${6-}
    local encoded line receipt=0 result=0
    local -a statuses
    massh_target "$target" || return
    massh_require ssh base64 || return
    massh_ssh_args || return
    encoded=$(printf '%s\n' "$entry" | command base64 -w 0) || return
    massh_log REMOTE "action=$action target=$target port=$MASSH_PORT fingerprint=$fp" || return
    if {
        printf 'M_ACTION=%q\nM_FP=%q\nM_ENTRY=%q\nM_OLD_FP=%q\nM_NEW_PUBLIC=%q\n' \
            "$action" "$fp" "$encoded" "$old_fp" "$new_public"
        massh_remote_program
    } | massh_native "${MASSH_SSH[@]}" "$target" 'bash -s' >"$MASSH_WORK/remote-output"; then
        statuses=("${PIPESTATUS[@]}")
    else
        statuses=("${PIPESTATUS[@]}")
    fi
    [ "${statuses[0]}" -eq 0 ] || result=${statuses[0]}
    [ "${statuses[1]}" -eq 0 ] || result=${statuses[1]}
    while IFS= read -r line || [ -n "$line" ]; do
        printf '%s\n' "${line//[[:cntrl:]]/?}"
        if [[ $line = "MASSH_OK action=$action fingerprint=$fp "* &&
            $line =~ matched=[0-9]+[[:space:]]changed=[01]$ ]]; then receipt=1; fi
    done <"$MASSH_WORK/remote-output"
    if [ "$result" -eq 0 ] && [ "$receipt" -eq 0 ]; then
        massh_error 'remote command returned no valid completion receipt; changes are unconfirmed'
        result=1
    fi
    if ! massh_log REMOTE_RESULT "action=$action target=$target status=$result"; then [ "$result" -ne 0 ] || result=1; fi
    return "$result"
}

# Build only documented authorised-key options; quotes/backslashes remain data.
massh_restrictions() {
    local option value escaped expanded canonical stamp now
    MASSH_OPTIONS=''
    while [ "$#" -gt 0 ]; do
        option=$1
        shift
        case $option in
            --no-forwarding)
                value=no-agent-forwarding,no-port-forwarding,no-X11-forwarding
                ;;
            --no-pty) value=no-pty ;;
            --from | --command | --expiry)
                if ! { [ "$#" -gt 0 ] && massh_cell "$1"; }; then
                    massh_error "$option needs a printable value"
                    return 2
                fi
                value=$1
                shift
                case $option in
                    --from)
                        [[ $value != *[!A-Za-z0-9.:/*?@!%,-]* ]] || {
                            massh_error 'unsupported from pattern'
                            return 2
                        }
                        value="from=\"$value\""
                        ;;
                    --command)
                        escaped=${value//\\/\\\\}
                        escaped=${escaped//\"/\\\"}
                        value="command=\"$escaped\""
                        ;;
                    --expiry)
                        [[ $value =~ ^[0-9]{14}Z$ ]] || {
                            massh_error 'expiry needs YYYYMMDDHHMMSSZ'
                            return 2
                        }
                        expanded="${value:0:4}-${value:4:2}-${value:6:2} ${value:8:2}:${value:10:2}:${value:12:2} UTC"
                        canonical=$(command date -u -d "$expanded" +%Y%m%d%H%M%SZ) || return 2
                        stamp=$(command date -u -d "$expanded" +%s) || return
                        now=$(command date -u +%s) || return
                        [ "$canonical" = "$value" ] && [ "$stamp" -gt "$now" ] ||
                            {
                                massh_error 'expiry must be a valid future UTC time'
                                return 2
                            }
                        value="expiry-time=\"$value\""
                        ;;
                esac
                ;;
            *)
                massh_error "unknown restriction: $option"
                return 2
                ;;
        esac
        MASSH_OPTIONS+="${MASSH_OPTIONS:+,}$value"
    done
}

# Distribute only public data; normal distribution never relaxes an existing entry.
massh_access() {
    local action=$1
    shift
    if [ "$action" = list ]; then
        [ "$#" -eq 1 ] || {
            massh_error 'list-access needs USER@HOST'
            return 2
        }
        massh_remote list "$1" - ''
        return
    fi
    [ "$#" -ge 2 ] || {
        massh_error 'access change needs ID USER@HOST'
        return 2
    }
    local id=$1 target=$2 entry
    shift 2
    massh_target "$target" || return
    massh_key "$id" || return
    if [ "$action" != remove ]; then
        [[ $MASSH_ROW != *$'\tretired' ]] || {
            massh_error 'retired key cannot be authorised'
            return 2
        }
    fi
    massh_restrictions "$@" || return
    if [ "$action" = remove ] && [ -n "$MASSH_OPTIONS" ]; then
        massh_error 'remove-access accepts no restriction flags'
        return 2
    fi
    if [ "$action" = restrict ] && [ -z "$MASSH_OPTIONS" ]; then
        massh_error 'restrict needs at least one explicit restriction'
        return 2
    fi
    entry="${MASSH_OPTIONS}${MASSH_OPTIONS:+ }$MASSH_PUBLIC massh:$id"
    massh_approve "$action $id ($MASSH_FP) on $target:$MASSH_PORT; restrictions=${MASSH_OPTIONS:-none}. Keep alternative access." || return
    [ "$MASSH_DRY" -eq 0 ] || return 0
    massh_remote "$action" "$target" "$MASSH_FP" "$entry"
}

# Test one exact identity without configuration, multiplexing or password fallback.
massh_test() {
    [ "$#" -eq 2 ] || {
        massh_error 'test needs ID USER@HOST'
        return 2
    }
    local id=$1 target=$2 result=0
    massh_key "$id" || return
    massh_private_file "$MASSH_KEY" || return
    massh_target "$target" || return
    massh_require ssh || return
    massh_ssh_args || return
    printf 'Testing only %s; a forced command may replace/reject the harmless probe.\n' "$MASSH_FP"
    if [ "$MASSH_DRY" -eq 1 ]; then
        printf 'DRY RUN: would authenticate the selected identity; no connection made.\n'
        return 0
    fi
    massh_run "${MASSH_SSH[@]}" -o IdentitiesOnly=yes -o CertificateFile=none \
        -o PreferredAuthentications=publickey -o PasswordAuthentication=no \
        -o KbdInteractiveAuthentication=no -i "$MASSH_KEY" "$target" \
        "printf '%s\n' MASSH_AUTH_OK" >"$MASSH_WORK/probe" || result=$?
    if [ "$result" -eq 0 ] && [ "$(<"$MASSH_WORK/probe")" != MASSH_AUTH_OK ]; then
        massh_error 'authentication/probe not confirmed; a forced command may have rejected the probe'
        return 1
    fi
    [ "$result" -ne 0 ] || printf 'Selected identity authenticated and the remote probe completed.\n'
    return "$result"
}

# Inspect, explicitly verify/import, or remove one host/port trust entry.
massh_known_hosts() {
    [ "$#" -ge 1 ] || {
        massh_error 'known-hosts needs list|scan|add|remove'
        return 2
    }
    local action=$1 host=${2-} file expected result=0 token
    local known=$HOME/.ssh/known_hosts
    shift
    case $action in
        list)
            [ "$#" -le 1 ] || {
                massh_error 'known-hosts list accepts at most one host'
                return 2
            }
            if [ ! -e "$known" ] && [ ! -L "$known" ]; then
                printf 'No user known_hosts file.\n'
                return 0
            fi
            [ -f "$known" ] && [ ! -L "$known" ] && [ -O "$known" ] ||
                {
                    massh_error 'unsafe known_hosts file'
                    return 1
                }
            if [ -n "$host" ]; then
                massh_target "$host" || return
                [[ $host != *@* ]] || {
                    massh_error 'use a host without username'
                    return 2
                }
                massh_run ssh-keygen -F "$MASSH_HOST_TOKEN" -f "$known" >"$MASSH_WORK/host-list" || result=$?
                massh_display "$MASSH_WORK/host-list" || return
                if [ "$result" -eq 1 ] && [ "$MASSH_LOG_FAILED" -eq 0 ]; then
                    printf 'No entry for this host/port.\n'
                    return 0
                fi
                return "$result"
            fi
            massh_display "$known"
            return
            ;;
        scan)
            [ "$#" -eq 1 ] || {
                massh_error 'known-hosts scan needs HOST'
                return 2
            }
            massh_target "$host" || return
            [[ $host != *@* ]] || {
                massh_error 'use a host without username'
                return 2
            }
            massh_require ssh-keyscan || return
            printf 'UNVERIFIED observed host keys. Verify fingerprints independently; nothing is trusted automatically.\n'
            massh_run ssh-keyscan -T 10 -p "$MASSH_PORT" "$host" >"$MASSH_WORK/scanned" || return
            massh_display "$MASSH_WORK/scanned" || return
            massh_run ssh-keygen -l -E sha256 -f "$MASSH_WORK/scanned"
            return
            ;;
        add)
            [ "$#" -eq 4 ] && [ "$3" = --fingerprint ] ||
                {
                    massh_error 'known-hosts add HOST PUBLIC_KEY_FILE --fingerprint SHA256:EXPECTED'
                    return 2
                }
            file=$2 expected=$4
            [[ $expected =~ ^SHA256:[A-Za-z0-9+/]+$ ]] || {
                massh_error 'expected fingerprint must be SHA256:...'
                return 2
            }
            # Accept a public-key file, not unverified multi-key scan output.
            massh_read_public "$file" || return
            [ "$MASSH_FP" = "$expected" ] || {
                massh_error 'host key does not match independently supplied fingerprint'
                return 1
            }
            ;;
        remove)
            [ "$#" -eq 1 ] || {
                massh_error 'known-hosts remove needs HOST'
                return 2
            }
            ;;
        *)
            massh_error 'unknown known-hosts action'
            return 2
            ;;
    esac
    massh_target "$host" || return
    [[ $host != *@* ]] || {
        massh_error 'use a host without username'
        return 2
    }
    token=$MASSH_HOST_TOKEN
    massh_approve "$action host trust for $token; independent verification is YOUR responsibility" || return
    [ "$MASSH_DRY" -eq 0 ] || return 0
    massh_private_dir "$HOME/.ssh" || return
    if [ -e "$known" ] || [ -L "$known" ]; then
        massh_private_file "$known" || return
        command cp -- "$known" "$MASSH_WORK/known" || return
    else : >"$MASSH_WORK/known" || return; fi
    massh_run ssh-keygen -R "$token" -f "$MASSH_WORK/known" || return
    if [ "$action" = add ]; then printf '%s %s\n' "$token" "$MASSH_PUBLIC" >>"$MASSH_WORK/known" || return; fi
    massh_replace "$MASSH_WORK/known" "$known"
}

# List/load/remove only selected agent identities, never start or flush an agent.
massh_agent() {
    [ "$#" -ge 1 ] || {
        massh_error 'agent needs list|add|remove'
        return 2
    }
    massh_require ssh-add || return
    [ -n "${SSH_AUTH_SOCK-}" ] && [ -S "$SSH_AUTH_SOCK" ] && [ -O "$SSH_AUTH_SOCK" ] ||
        {
            massh_error 'no current-user agent socket; start/configure your agent separately'
            return 1
        }
    local action=$1 id result=0 lifetime=3600 confirm=0
    local -a args
    shift
    if [ "$action" = list ]; then
        [ "$#" -eq 0 ] || {
            massh_error 'agent list accepts no IDs'
            return 2
        }
        massh_run ssh-add -l -E sha256 >"$MASSH_WORK/agent-list" || result=$?
        massh_display "$MASSH_WORK/agent-list" || return
        if [ "$result" -eq 1 ] && [ "$MASSH_LOG_FAILED" -eq 0 ] &&
            [ "$(<"$MASSH_WORK/agent-list")" = 'The agent has no identities.' ]; then
            printf 'Agent reports no loaded identities.\n'
            return 0
        fi
        return "$result"
    fi
    [ "$#" -ge 1 ] || {
        massh_error 'agent change needs ID'
        return 2
    }
    id=$1
    shift
    massh_key "$id" || return
    case $action in
        add)
            massh_private_file "$MASSH_KEY" || return
            [[ $MASSH_ROW != *$'\tretired' ]] || {
                massh_error 'cannot load a retired identity'
                return 2
            }
            while [ "$#" -gt 0 ]; do
                case $1 in
                    --lifetime)
                        if ! { [ "$#" -ge 2 ] && massh_count "$2" 86400; }; then
                            massh_error 'agent lifetime must be 1..86400 seconds'
                            return 2
                        fi
                        lifetime=$((10#$2))
                        shift 2
                        ;;
                    --confirm)
                        confirm=1
                        shift
                        ;;
                    *)
                        massh_error "unknown agent option: $1"
                        return 2
                        ;;
                esac
            done
            args=(ssh-add -t "$lifetime")
            [ "$confirm" -eq 0 ] || args+=(-c)
            args+=("$MASSH_KEY")
            ;;
        remove)
            [ "$#" -eq 0 ] || {
                massh_error 'agent remove accepts only ID'
                return 2
            }
            args=(ssh-add -d "$MASSH_KEY.pub")
            ;;
        *)
            massh_error 'unknown agent action'
            return 2
            ;;
    esac
    massh_approve "$action only agent identity $id (lifetime=$lifetime, confirmation=$confirm)" || return
    [ "$MASSH_DRY" -eq 0 ] || return 0
    massh_run "${args[@]}"
}

# Audit one-level SSH permissions; repairs never change ownership or follow symlinks.
massh_permissions() {
    local fix=0 path mode expected links result=0
    local -a paths
    if [ "${1-}" = --fix ]; then
        fix=1
        shift
    fi
    if [ "$#" -gt 0 ]; then
        paths=("$@")
    else
        paths=("$MASSH_STATE" "$MASSH_STATE/keys")
        for path in "$MASSH_STATE/keys/"* "$HOME/.ssh" "$HOME/.ssh/"* "$HOME/.ssh/".[!.]* "$HOME/.ssh/"..?*; do
            [ -e "$path" ] || [ -L "$path" ] || continue
            paths+=("$path")
        done
    fi
    for path in "${paths[@]}"; do
        if ! { [ ! -L "$path" ] && [ -O "$path" ] && { [ -f "$path" ] || [ -d "$path" ]; }; }; then
            massh_error "permissions requires owned regular files/directories, not links: $path"
            return 2
        fi
        if [ -f "$path" ]; then
            links=$(command stat -c %h -- "$path") || return
            [ "$links" = 1 ] || {
                massh_error "refusing permissions changes/assumptions on hard-linked file: $path"
                return 2
            }
        fi
        if [ -d "$path" ]; then expected=700; else expected=600; fi
        mode=$(command stat -c %a -- "$path") || return
        printf '%q mode=%s expected=%s\n' "$path" "$mode" "$expected"
    done
    if [ "$fix" -eq 1 ]; then
        massh_approve "Set owned directories to 700 and files (including public keys) to 600; no recursion" || return
    fi
    for path in "${paths[@]}"; do
        if [ -d "$path" ]; then expected=700; else expected=600; fi
        mode=$(command stat -c %a -- "$path") || return
        if [ "$mode" != "$expected" ]; then
            if [ "$fix" -eq 1 ] && [ "$MASSH_DRY" -eq 0 ]; then
                massh_log PERMISSIONS "path=$path old=$mode new=$expected" || return
                massh_run chmod "$expected" -- "$path" || return
            elif [ "$fix" -eq 0 ]; then result=1; fi
        fi
    done
    return "$result"
}

# Validate catalogue/file relationships; private derivation on restore proves key pairs.
massh_validate_tree() {
    local root=$1 verify=$2 path name id type fp status first expected total=0 size count=0 _
    massh_validate_catalog "$root/catalog.tsv" || return
    while IFS=$'\t' read -r id type fp _ _ _ _ _ _ status || [ -n "$id" ]; do
        if [ ! -e "$root/keys/$id.pub" ] && [ ! -L "$root/keys/$id.pub" ]; then
            [ "$status" = retired ] && [ ! -e "$root/keys/$id" ] && [ ! -L "$root/keys/$id" ] ||
                {
                    massh_error "missing public half for $id"
                    return 1
                }
            continue
        fi
        massh_private_file "$root/keys/$id.pub" || return
        massh_read_public "$root/keys/$id.pub" || return
        [ "$MASSH_FP" = "$fp" ] && [ "$MASSH_TYPE" = "$type" ] ||
            {
                massh_error "catalogue/public mismatch for $id"
                return 1
            }
        expected=$fp
        if [ -e "$root/keys/$id" ] || [ -L "$root/keys/$id" ]; then
            massh_private_file "$root/keys/$id" || return
            IFS= read -r first <"$root/keys/$id" || [ -n "$first" ]
            [[ $first = '-----BEGIN '*PRIVATE\ KEY----- ]] || {
                massh_error "not a private key: $id"
                return 1
            }
            if [ "$verify" -eq 1 ]; then
                massh_derive "$root/keys/$id" || return
                [ "$MASSH_FP" = "$expected" ] || {
                    massh_error "restored private/public mismatch: $id"
                    return 1
                }
            fi
        fi
    done <"$root/catalog.tsv"
    for path in "$root/catalog.tsv" "$root/keys/"*; do
        [ -e "$path" ] || [ -L "$path" ] || continue
        count=$((count + 1))
        [ "$count" -le 4096 ] || {
            massh_error 'source exceeds 4096 bundle files'
            return 1
        }
        massh_private_file "$path" || return
        name=${path##*/}
        if [ "$path" != "$root/catalog.tsv" ]; then
            id=${name%.pub}
            massh_id "$id" || {
                massh_error 'invalid identity filename in bundle/tree'
                return 1
            }
            command awk -F '\t' -v id="$id" '$1==id{found=1} END{exit !found}' "$root/catalog.tsv" ||
                {
                    massh_error "unregistered key file: $name"
                    return 1
                }
            [ -f "$root/keys/$id.pub" ] || {
                massh_error 'private key has no public half'
                return 1
            }
        fi
        size=$(command stat -c %s -- "$path") || return
        if [ "$path" != "$root/catalog.tsv" ] && [ "$size" -gt 65536 ]; then
            massh_error 'key file exceeds 64 KiB'
            return 1
        fi
        total=$((total + size))
        [ "$total" -le 47185920 ] || {
            massh_error 'bundle source exceeds 45 MiB budget'
            return 1
        }
    done
}

# Emit a strict data-only base64 bundle, never an executable or tar archive.
massh_backup_stream() {
    local public_only=$1 path rel encoded
    printf 'MASSH-BACKUP-1\n' || return
    for path in "$MASSH_STATE/catalog.tsv" "$MASSH_STATE/keys/"*; do
        [ -f "$path" ] || continue
        rel=${path#"$MASSH_STATE/"}
        if [ "$public_only" -eq 1 ] && [[ $rel = keys/* && $rel != *.pub ]]; then continue; fi
        encoded=$(command base64 -w 0 -- "$path") || return
        printf 'F\t%s\t%s\n' "$rel" "${encoded:--}" || return
    done
    printf 'END\n'
}

# Use native GnuPG prompts/local recipient keys; never pass a real passphrase in argv/env.
massh_backup_into() {
    local destination=$1 public_only=$2 recipient=$3 result=0
    local -a args statuses
    massh_validate_tree "$MASSH_STATE" 0 || return
    if [ "$public_only" -eq 1 ]; then
        massh_log BACKUP 'public-only plaintext bundle; no private key records' || return
        massh_backup_stream 1 >"$MASSH_WORK/backup" || return
    else
        massh_require gpg || return
        args=(gpg --no-options --auto-key-locate clear --no-auto-key-retrieve
            --no-symkey-cache --output "$MASSH_WORK/backup")
        if [ -n "$recipient" ]; then
            [[ $recipient =~ ^([A-Fa-f0-9]{40}|[A-Fa-f0-9]{64})$ ]] ||
                {
                    massh_error 'recipient must be a full GnuPG fingerprint'
                    return 2
                }
            args+=(--encrypt --recipient "$recipient")
        else args+=(--symmetric --cipher-algo AES256); fi
        massh_log BACKUP "encrypted bundle recipient=${recipient:-native-symmetric-prompt}" || return
        if massh_backup_stream 0 | massh_native "${args[@]}"; then
            statuses=("${PIPESTATUS[@]}")
        else statuses=("${PIPESTATUS[@]}"); fi
        [ "${statuses[0]}" -eq 0 ] || result=${statuses[0]}
        [ "${statuses[1]}" -eq 0 ] || result=${statuses[1]}
        [ "$result" -eq 0 ] || {
            massh_error 'backup stream/encryption failed; nothing published'
            return "$result"
        }
    fi
    massh_log CHANGE "publish_backup=$destination" || return
    massh_publish "$MASSH_WORK/backup" "$destination" || return
    command rm -- "$MASSH_WORK/backup"
}

# Back up all managed documentation/public keys and, only encrypted, private keys.
massh_backup() {
    [ "$#" -ge 1 ] || {
        massh_error 'backup needs FILE [--public-only] [--recipient GPG_FINGERPRINT]'
        return 2
    }
    local destination=$1 public_only=0 recipient=''
    shift
    while [ "$#" -gt 0 ]; do
        case $1 in
            --public-only)
                public_only=1
                shift
                ;;
            --recipient)
                [ "$#" -ge 2 ] || {
                    massh_error '--recipient needs a fingerprint'
                    return 2
                }
                recipient=$2
                shift 2
                ;;
            *)
                massh_error "unknown backup option: $1"
                return 2
                ;;
        esac
    done
    [[ $public_only = 0 || -z $recipient ]] || {
        massh_error '--public-only and --recipient are mutually exclusive'
        return 2
    }
    [ ! -e "$destination" ] && [ ! -L "$destination" ] || {
        massh_error 'backup output already exists'
        return 2
    }
    massh_approve "Backup to $destination (public-only=$public_only; private records require encryption)" || return
    [ "$MASSH_DRY" -eq 0 ] || return 0
    massh_backup_into "$destination" "$public_only" "$recipient"
}

# Parse only whitelisted paths/records, validate every identity, then publish without overwrites.
massh_restore() {
    [ "$#" -eq 1 ] && [ -f "$1" ] && [ ! -L "$1" ] ||
        {
            massh_error 'restore needs one regular backup FILE'
            return 2
        }
    local source=$1 header size encrypted=0 tag rel encoded extra count=0 path id row ended=0 record catalog=catalog.tsv
    local -A seen=()
    size=$(command stat -c %s -- "$source") || return
    [ "$size" -le 67108864 ] || {
        massh_error 'backup exceeds 64 MiB input limit'
        return 2
    }
    massh_approve "Restore $source; decrypt and validate before publishing; no existing IDs/files will be overwritten" || return
    [ "$MASSH_DRY" -eq 0 ] || return 0
    IFS= read -r header <"$source" || [ -n "$header" ]
    if [ "$header" = MASSH-BACKUP-1 ]; then
        command cp -- "$source" "$MASSH_WORK/restore.data" || return
    else
        encrypted=1
        massh_require gpg || return
        massh_log RESTORE 'native GnuPG decryption; plaintext stays in private scratch' || return
        (
            ulimit -f 65536 || exit 1
            massh_native gpg --no-options --no-auto-key-retrieve --output "$MASSH_WORK/restore.data" --decrypt -- "$source"
        ) || {
            massh_error 'decryption/integrity check failed or output exceeded 64 MiB'
            return 1
        }
    fi
    size=$(command stat -c %s -- "$MASSH_WORK/restore.data") || return
    [ "$size" -le 67108864 ] || {
        massh_error 'decrypted backup exceeds 64 MiB'
        return 1
    }
    command mkdir -m 700 -- "$MASSH_WORK/restore" "$MASSH_WORK/restore/keys" || return
    {
        IFS= read -r header || return 1
        [ "$header" = MASSH-BACKUP-1 ] || {
            massh_error 'unrecognised bundle format'
            return 2
        }
        while IFS= read -r record || [ -n "$record" ]; do
            [ "$ended" -eq 0 ] || {
                massh_error 'data follows bundle terminator'
                return 2
            }
            if [ "$record" = END ]; then
                ended=1
                continue
            fi
            IFS=$'\t' read -r tag rel encoded extra <<<"$record"
            [[ $record = "$tag"$'\t'"$rel"$'\t'"$encoded" ]] ||
                {
                    massh_error 'bundle records require exactly three nonempty tab-separated fields'
                    return 2
                }
            count=$((count + 1))
            [ "$count" -le 4096 ] && [ "$tag" = F ] && [ -n "$encoded" ] && [ -z "$extra" ] ||
                {
                    massh_error 'invalid/oversized bundle record set'
                    return 2
                }
            if [ "$rel" != catalog.tsv ] && [[ ! $rel =~ ^keys/[A-Za-z0-9][A-Za-z0-9_-]{0,47}(\.pub)?$ ]]; then
                massh_error 'bundle contains a non-whitelisted path'
                return 2
            fi
            [ -z "${seen[$rel]-}" ] || {
                massh_error 'duplicate bundle path'
                return 2
            }
            seen[$rel]=1
            if [ "$encrypted" -eq 0 ] && [[ $rel = keys/* && $rel != *.pub ]]; then
                massh_error 'plaintext private-key bundles are refused'
                return 2
            fi
            path=$MASSH_WORK/restore/$rel
            if [ "$encoded" = - ]; then
                : >"$path" || return
            else
                [[ $encoded =~ ^[A-Za-z0-9+/]+={0,2}$ ]] ||
                    {
                        massh_error 'invalid bundle base64'
                        return 2
                    }
                printf '%s' "$encoded" | command base64 --decode >"$path" ||
                    {
                        massh_error 'cannot decode bundle record'
                        return 2
                    }
            fi
        done
    } <"$MASSH_WORK/restore.data"
    [ "$ended" -eq 1 ] || {
        massh_error 'truncated bundle: no terminator'
        return 2
    }
    [ -n "${seen[$catalog]-}" ] || {
        massh_error 'bundle has no catalogue'
        return 2
    }
    massh_validate_tree "$MASSH_WORK/restore" 1 || return
    while IFS=$'\t' read -r id row || [ -n "$id" ]; do
        massh_new_id "$id" || return
    done <"$MASSH_WORK/restore/catalog.tsv"
    command awk '1' "$MASSH_STATE/catalog.tsv" "$MASSH_WORK/restore/catalog.tsv" >"$MASSH_WORK/merged" || return
    massh_validate_catalog "$MASSH_WORK/merged" || return
    massh_log CHANGE 'publish validated restored keys (no overwrites)' || return
    for path in "$MASSH_WORK/restore/keys/"*; do
        [ -f "$path" ] || continue
        command ln -- "$path" "$MASSH_STATE/keys/${path##*/}" || {
            massh_error 'restore stopped after partial publication; do not overwrite or retry blindly'
            return 1
        }
        command rm -- "$path" || return
    done
    massh_replace "$MASSH_WORK/merged" "$MASSH_STATE/catalog.tsv" || {
        massh_error 'restored key files exist but catalogue update failed'
        return 1
    }
    printf 'Restore completed. Review documentation/agent/destinations; no remote access was changed.\n'
}

# Change encryption on a staged copy only after an encrypted recovery backup exists.
massh_passphrase() {
    [ "$#" -ge 1 ] || {
        massh_error 'passphrase needs ID [--allow-unencrypted]'
        return 2
    }
    local id=$1 allow=0 backup expected actual _
    shift
    [ "$#" -eq 0 ] || { [ "$#" -eq 1 ] && [ "$1" = --allow-unencrypted ]; } ||
        {
            massh_error 'unknown passphrase option'
            return 2
        }
    [ "$#" -eq 0 ] || allow=1
    massh_key "$id" || return
    expected=$MASSH_FP
    massh_private_file "$MASSH_KEY" || return
    massh_require gpg || return
    massh_approve "Change passphrase for $id; first create an encrypted recovery backup (unencrypted opt-in=$allow)" || return
    [ "$MASSH_DRY" -eq 0 ] || return 0
    backup=$(command mktemp -d "$MASSH_STATE/backups/passphrase-$id.XXXXXXXX") || return
    backup=$backup/keys.gpg
    massh_backup_into "$backup" 0 '' || return
    command cp -- "$MASSH_KEY" "$MASSH_WORK/passphrase" || return
    massh_run ssh-keygen -p -o -a 64 -f "$MASSH_WORK/passphrase" || return
    massh_run ssh-keygen -l -E sha256 -f "$MASSH_WORK/passphrase" >"$MASSH_WORK/changed-fingerprint" || return
    read -r _ actual _ <"$MASSH_WORK/changed-fingerprint"
    [ "$actual" = "$expected" ] || {
        massh_error 'passphrase change altered the identity; original remains intact'
        return 1
    }
    if [ "$allow" -eq 0 ] && massh_unencrypted "$MASSH_WORK/passphrase"; then
        massh_error 'blank new passphrase refused; original private key remains unchanged'
        return 1
    fi
    massh_log CHANGE "replace_private_ciphertext=$id recovery=$backup" || return
    command chmod 600 -- "$MASSH_WORK/passphrase" || return
    command mv -T -- "$MASSH_WORK/passphrase" "$MASSH_KEY"
}

# Retire metadata, or explicitly create an encrypted archive before deleting local copies.
massh_retire() {
    [ "$#" -ge 1 ] || {
        massh_error 'retire needs ID [--delete-local --archive FILE]'
        return 2
    }
    local id=$1 delete=0 archive='' row destinations
    shift
    while [ "$#" -gt 0 ]; do
        case $1 in
            --delete-local)
                delete=1
                shift
                ;;
            --archive)
                [ "$#" -ge 2 ] || {
                    massh_error '--archive needs FILE'
                    return 2
                }
                archive=$2
                shift 2
                ;;
            *)
                massh_error "unknown retire option: $1"
                return 2
                ;;
        esac
    done
    massh_key "$id" || return
    destinations=$(command awk -F '\t' '{print $8}' <<<"$MASSH_ROW") || return
    printf 'Documented destinations (not a complete revocation list): %s\n' "$destinations"
    if [ "$delete" -eq 1 ] && [ -z "$archive" ]; then
        massh_error 'local deletion requires a new encrypted --archive FILE'
        return 2
    fi
    [ -z "$archive" ] || massh_require gpg || return
    massh_approve "Retire $id (delete-local=$delete). Remote copies/authorisations and loaded agents are NOT revoked." || return
    [ "$MASSH_DRY" -eq 0 ] || return 0
    if [ -n "$archive" ]; then massh_backup_into "$archive" 0 '' || return; fi
    row=${MASSH_ROW%$'\t'*}$'\tretired'
    massh_catalog_row "$id" "$row" || return
    if [ "$delete" -eq 1 ]; then
        massh_log CHANGE "delete_local_id=$id archive=$archive (no secure erase guarantee)" || return
        if [ -e "$MASSH_KEY" ] || [ -L "$MASSH_KEY" ]; then massh_private_file "$MASSH_KEY" || return; fi
        command rm -f -- "$MASSH_KEY" "$MASSH_KEY.pub" || return
    fi
    printf 'Retired locally. Remove remote access and unload this agent identity separately.\n'
}

# Stage/add a replacement while preserving every old authorisation/restriction until separate removal.
massh_rotate() {
    [ "$#" -ge 3 ] || {
        massh_error 'rotate needs OLD_ID NEW_ID USER@HOST'
        return 2
    }
    local old=$1 new=$2 target=$3 algorithm=ed25519 allow=0 reuse=0 old_fp new_fp new_public
    shift 3
    while [ "$#" -gt 0 ]; do
        case $1 in
            --type)
                [ "$#" -ge 2 ] || {
                    massh_error '--type needs algorithm'
                    return 2
                }
                algorithm=$2
                shift 2
                ;;
            --allow-unencrypted)
                allow=1
                shift
                ;;
            --reuse-existing)
                reuse=1
                shift
                ;;
            *)
                massh_error "unknown rotate option: $1"
                return 2
                ;;
        esac
    done
    [[ $algorithm = ed25519 || $algorithm = rsa ]] && [ "$old" != "$new" ] ||
        {
            massh_error 'rotation needs different IDs and ed25519/rsa'
            return 2
        }
    massh_target "$target" || return
    massh_key "$old" || return
    old_fp=$MASSH_FP
    if [ "$reuse" -eq 1 ]; then
        massh_key "$new" || return
        massh_private_file "$MASSH_KEY" || return
    else massh_new_id "$new" || return; fi
    massh_approve "Rotate $old -> $new on $target; preserve old entries and copy their restrictions. No old key is removed." || return
    [ "$MASSH_DRY" -eq 0 ] || return 0
    if [ "$reuse" -eq 0 ]; then massh_generate_into "$new" "$algorithm" "$allow" "Replacement for $old" || return; fi
    massh_key "$new" || return
    [[ $MASSH_ROW != *$'\tretired' ]] || {
        massh_error 'replacement key is retired'
        return 2
    }
    new_fp=$MASSH_FP new_public=$MASSH_PUBLIC
    if [ "$reuse" -eq 1 ]; then
        massh_derive "$MASSH_KEY" || return
        [ "$MASSH_FP" = "$new_fp" ] || {
            massh_error 'replacement private/public pair does not match'
            return 1
        }
    fi
    [ "$old_fp" != "$new_fp" ] || {
        massh_error 'replacement must be a different key'
        return 2
    }
    massh_remote rotate "$target" "$new_fp" "$new_public" "$old_fp" "$new_public" || {
        massh_error 'rotation distribution unconfirmed; BOTH local keys retained. Inspect remote access before retrying.'
        return 1
    }
    massh_test "$new" "$target" || {
        massh_error 'replacement probe failed (possibly restrictions); old authorisation is deliberately retained'
        return 1
    }
    printf 'Replacement verified. Old identity remains active; remove-access and retire require separate approval.\n'
}

# Diagnose local capabilities and state without generating keys or making connections.
massh_doctor() {
    [ "$#" -eq 0 ] || {
        massh_error 'doctor accepts no arguments'
        return 2
    }
    local tool result=0 path id
    printf '=== LOCAL CAPABILITIES ===\n'
    for tool in ssh ssh-keygen ssh-keyscan ssh-add gpg flock; do
        if command -v "$tool" >/dev/null 2>&1; then
            printf '%s: available\n' "$tool"
        else
            printf '%s: MISSING%s\n' "$tool" "$([ "$tool" != gpg ] || printf ' (needed for encrypted backups)')"
            [ "$tool" = gpg ] || result=1
        fi
    done
    printf 'State: %s\nAgent socket configured: %s\n' "$MASSH_STATE" "${SSH_AUTH_SOCK:+yes}"
    for path in "$MASSH_STATE/keys/"*; do
        [ -e "$path" ] || [ -L "$path" ] || continue
        massh_private_file "$path" || result=1
        id=${path##*/}
        id=${id%.pub}
        if ! command awk -F '\t' -v id="$id" '$1==id{found=1} END{exit !found}' "$MASSH_STATE/catalog.tsv"; then
            printf 'ORPHAN managed file: %q (do not overwrite; recover/import deliberately)\n' "$path"
            result=1
        fi
    done
    massh_validate_tree "$MASSH_STATE" 0 || result=1
    printf 'No network access or agent modification performed.\n'
    return "$result"
}

# Parse global safety options and dispatch only the approved user-key commands.
massh_main() {
    if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 2))); then
        printf 'massh: Bash 4.2+ is required\n' >&2
        return 3
    fi
    set -uo pipefail
    export LC_ALL=C
    unset POSIXLY_CORRECT
    PATH=/usr/sbin:/usr/bin:/sbin:/bin
    umask 077
    MASSH_LOG_READY=0 MASSH_LOG_FAILED=0 MASSH_WORK='' MASSH_YES=0 MASSH_DRY=0 MASSH_PORT=22
    MASSH_ACTOR=${SUDO_UID:-$EUID}
    [[ $MASSH_ACTOR =~ ^[0-9]+$ ]] || MASSH_ACTOR=$EUID
    MASSH_STATE=${XDG_STATE_HOME:-"${HOME-}/.local/state"}/massh
    local action
    while [ "$#" -gt 0 ]; do
        case $1 in
            --help | -h | help)
                massh_usage
                return
                ;;
            --version)
                printf 'massh %s\n' "$MASSH_VERSION"
                return 0
                ;;
            --yes)
                MASSH_YES=1
                shift
                ;;
            --dry-run)
                MASSH_DRY=1
                shift
                ;;
            --state-dir)
                [ "$#" -ge 2 ] && [ -n "$2" ] || {
                    massh_error '--state-dir needs DIR'
                    return 2
                }
                MASSH_STATE=$2
                shift 2
                ;;
            --port)
                if ! { [ "$#" -ge 2 ] && massh_count "$2" 65535; }; then
                    massh_error '--port needs 1..65535'
                    return 2
                fi
                MASSH_PORT=$((10#$2))
                shift 2
                ;;
            --)
                shift
                break
                ;;
            -*)
                massh_error "unknown global option: $1"
                return 2
                ;;
            *) break ;;
        esac
    done
    [ "$#" -gt 0 ] || {
        massh_usage
        return 0
    }
    action=$1
    shift
    case $action in
        doctor | inventory | inspect | generate | import | recover-public | document | \
            passphrase | agent | permissions | known-hosts | list-access | distribute | \
            restrict | remove-access | test | rotate | backup | restore | retire) ;;
        *)
            massh_error "unknown command (advanced functions are not included): $action"
            return 2
            ;;
    esac
    [ -n "${HOME-}" ] && [[ $HOME = /* ]] || {
        massh_error 'an absolute HOME is required'
        return 2
    }
    massh_require date stat mkdir mktemp cp ln mv rm chmod cat base64 awk diff flock ssh-keygen || return
    trap massh_finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    massh_init || return
    massh_log START "action=$action dry_run=$MASSH_DRY" || return
    if [ -t 0 ]; then
        GPG_TTY=$(command tty) || return
        export GPG_TTY
    fi
    printf '\n=== MASSH: %s ===\n' "$action"
    case $action in
        doctor) massh_doctor "$@" ;;
        inventory) massh_inventory "$@" ;;
        inspect) massh_inspect "$@" ;;
        generate) massh_generate "$@" ;;
        import) massh_import "$@" ;;
        recover-public) massh_recover_public "$@" ;;
        document) massh_document "$@" ;;
        passphrase) massh_passphrase "$@" ;;
        agent) massh_agent "$@" ;;
        permissions) massh_permissions "$@" ;;
        known-hosts) massh_known_hosts "$@" ;;
        list-access) massh_access list "$@" ;;
        distribute) massh_access add "$@" ;;
        restrict) massh_access restrict "$@" ;;
        remove-access) massh_access remove "$@" ;;
        test) massh_test "$@" ;;
        rotate) massh_rotate "$@" ;;
        backup) massh_backup "$@" ;;
        restore) massh_restore "$@" ;;
        retire) massh_retire "$@" ;;
    esac
}

if [[ ${BASH_SOURCE[0]} = "$0" ]]; then
    massh_main "$@"
    exit "$?"
fi

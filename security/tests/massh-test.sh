#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : massh-test.sh
# Description  : Isolated SSH-key lifecycle, authorisation and recovery tests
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
# Platform     : Linux
# Dependencies : OpenSSH 7.7+ (including ssh-agent), GnuPG 2.2.7+, GNU coreutils,
#                awk, grep, diffutils, util-linux flock
# Permissions  : Unprivileged user; disposable keys/homes only
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# Exercise native key generation, fingerprints, agents and GnuPG round trips.
# Remote authorisation edits run the actual embedded program in an isolated HOME,
# not over a network. Transport, interactive prompts and failure conditions use
# the native-tool adapter. No existing SSH/GnuPG configuration is read/changed.
# Disposable unprotected fixture keys are never printed or retained in logs.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   bash security/tests/massh-test.sh
# Arguments:
#   None
# Examples:
#   bash security/tests/massh-test.sh
# Input        : Repository script and disposable fixtures
# Output       : Test summary and persistent owner-only test log under TMPDIR
# Exit Status  : 0 all cases pass; 1 failures; 2 unsupported invocation
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
# 1.0.0    2026-12-30  Nick Southorn   Initial lifecycle and regression tests
#
# =============================================================================
# Callbacks/adapter overrides and their fixtures execute within test subshells.
# shellcheck disable=SC2329,SC2030,SC2031
# shellcheck source-path=SCRIPTDIR
set -uo pipefail
[ "$#" -eq 0 ] && [ "$EUID" -ne 0 ] || {
    printf 'Run without arguments as an unprivileged user.\n' >&2
    exit 2
}
SCRIPT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/massh.sh
for TOOL in ssh ssh-keygen ssh-agent ssh-add gpg gpg-connect-agent flock; do
    command -v "$TOOL" >/dev/null || {
        printf 'Missing test dependency: %s\n' "$TOOL" >&2
        exit 1
    }
done
umask 077
TEST_LOG=$(mktemp "${TMPDIR:-/tmp}/massh-tests.XXXXXXXX.log") || exit 1
WORK=$(mktemp -d "${TMPDIR:-/tmp}/massh-tests.XXXXXXXX") || exit 1
trap 'rm -rf -- "$WORK"' EXIT
PASSED=0 FAILED=0
ssh-keygen -q -t ed25519 -C massh-test-one -N '' -f "$WORK/key-one" || exit 1
ssh-keygen -q -t ed25519 -C massh-test-two -N '' -f "$WORK/key-two" || exit 1
chmod 600 "$WORK/"*.pub || exit 1

# Fail explicitly even when a test is intentionally checking a rejected command.
assert() { "$@" || {
    printf 'ASSERTION FAILED: %s\n' "$*" >&2
    return 1
}; }

# Reject success-shaped fallbacks.
reject() { if "$@"; then
    printf 'UNEXPECTED SUCCESS: %s\n' "$*" >&2
    return 1
fi; }

# Match safe expected text in reports, logs and public metadata only.
contains() { grep -qF -- "$2" "$1"; }

# Clean up only the exact disposable helper PIDs and this invocation's work.
case_cleanup() {
    local result=$?
    local info
    trap - EXIT
    if [ -n "${AGENT_PID-}" ]; then
        kill "$AGENT_PID" 2>/dev/null || :
        wait "$AGENT_PID" 2>/dev/null || :
    fi
    if [ -z "${GPG_PID-}" ] && [ -S "$GNUPGHOME/S.gpg-agent" ]; then
        if info=$(gpg-connect-agent --no-autostart --homedir "$GNUPGHOME" 'GETINFO pid' /bye); then
            GPG_PID=$(awk '$1=="D"{print $2}' <<<"$info")
        else
            printf 'Cannot find disposable GnuPG agent for cleanup.\n' >&2
            result=1
        fi
    fi
    if [ -n "${GPG_PID-}" ]; then
        if [[ $GPG_PID =~ ^[0-9]+$ ]]; then
            kill "$GPG_PID" || result=1
        else
            printf 'Invalid disposable GnuPG PID.\n' >&2
            result=1
        fi
    fi
    exit "$result"
}

# Keep callback execution outside conditionals so errexit remains active.
test_case() {
    local name=$1 result
    shift
    printf '%s BEGIN %s\n' "$(date -u +%FT%TZ)" "$name" >>"$TEST_LOG" || exit 1
    (
        set -e
        CASE_DIR=$(mktemp -d "$WORK/case.XXXXXXXX")
        export HOME=$CASE_DIR/home GNUPGHOME=$CASE_DIR/gnupg LC_ALL=C
        unset SSH_AUTH_SOCK SSH_AGENT_PID
        mkdir -m 700 "$HOME" "$GNUPGHOME"
        # shellcheck source=../massh.sh
        source "$SCRIPT"
        MASSH_STATE=$CASE_DIR/state MASSH_PORT=22 MASSH_YES=1 MASSH_DRY=0
        MASSH_ACTOR=$EUID MASSH_LOG_READY=0 MASSH_LOG_FAILED=0 MASSH_WORK=''
        AGENT_PID='' GPG_PID=''
        trap case_cleanup EXIT
        massh_init
        "$@"
    ) >"$WORK/output" 2>&1
    result=$?
    cat "$WORK/output" >>"$TEST_LOG" || exit 1
    printf '%s END status=%s %s\n' "$(date -u +%FT%TZ)" "$result" "$name" >>"$TEST_LOG" || exit 1
    if [ "$result" -eq 0 ]; then
        PASSED=$((PASSED + 1))
        printf 'PASS %s\n' "$name"
    else
        FAILED=$((FAILED + 1))
        printf 'FAIL %s\n' "$name"
        cat "$WORK/output"
    fi
}

# Import an actual disposable private/public pair through the production code.
import_fixture() { massh_import one "$WORK/key-one" --private --allow-unencrypted; }

# Invoke the real CLI against a separate state directory to avoid lock inheritance.
other_cli() { bash "$SCRIPT" --state-dir "$CASE_DIR/destination" --yes "$@"; }

# Keep native-adapter overrides when exercising the parser's cleanup in a child.
sourced_cli() (massh_main --state-dir "$CASE_DIR/destination" --yes "$@")

# Run the fixed remote backend directly with public-only inputs and a fake account.
remote() {
    local action=$1 entry=${2-} fp=${3--} old_fp=${4--} new_public=${5-}
    {
        printf 'M_ACTION=%q\nM_FP=%q\nM_ENTRY=%q\nM_OLD_FP=%q\nM_NEW_PUBLIC=%q\n' \
            "$action" "$fp" "$(printf '%s\n' "$entry" | base64 -w 0)" "$old_fp" "$new_public"
        massh_remote_program
    } | HOME="$CASE_DIR/remote" bash >"$CASE_DIR/remote-output" 2>&1
}

# Stage two independent public identities and an owned remote HOME.
remote_fixture() {
    mkdir -m 700 "$CASE_DIR/remote" "$CASE_DIR/remote/.ssh"
    massh_read_public "$WORK/key-one.pub"
    FIRST_PUBLIC=$MASSH_PUBLIC FIRST_FP=$MASSH_FP
    massh_read_public "$WORK/key-two.pub"
    SECOND_PUBLIC=$MASSH_PUBLIC SECOND_FP=$MASSH_FP
    AUTH=$CASE_DIR/remote/.ssh/authorized_keys
}

# Native generation proves the default algorithm, explicit RSA and catalogue fields.
generation() {
    massh_generate generated --purpose 'Test identity' --allow-unencrypted
    assert contains "$MASSH_STATE/keys/generated.pub" ssh-ed25519
    assert massh_private_file "$MASSH_STATE/keys/generated"
    reject massh_generate generated --allow-unencrypted
    reject massh_generate invalid --type dsa --allow-unencrypted
    massh_generate rsa-key --type rsa --allow-unencrypted
    ssh-keygen -l -f "$MASSH_STATE/keys/rsa-key.pub" >"$CASE_DIR/rsa-info"
    assert contains "$CASE_DIR/rsa-info" '4096 SHA256:'
    assert contains "$MASSH_STATE/catalog.tsv" 'Test identity'
}

# Reject an accidentally blank passphrase even if a native prompt returns success.
blank_passphrase() {
    massh_native() {
        if [ "$1" = ssh-keygen ] && [ "${2-}" = -q ]; then
            command "$@" -N ''
        else command "$@"; fi
    }
    reject massh_generate rejected
    assert test ! -e "$MASSH_STATE/keys/rejected"
    assert test ! -s "$MASSH_STATE/catalog.tsv"
}

# Imports preserve originals, record unknown creation dates and enforce encryption opt-in.
imports() {
    reject massh_import refused "$WORK/key-one" --private
    import_fixture
    assert cmp -s "$WORK/key-one" "$MASSH_STATE/keys/one"
    assert contains "$MASSH_STATE/catalog.tsv" $'\tunknown\t'
    massh_import public "$WORK/key-two.pub"
    assert test ! -e "$MASSH_STATE/keys/public"
    reject massh_import bad "$WORK/key-one"
}

# Recovered public halves and verified pair inspection use real OpenSSH derivation.
recovery_inspection() {
    import_fixture
    rm "$MASSH_STATE/keys/one.pub"
    massh_recover_public one
    assert massh_private_file "$MASSH_STATE/keys/one.pub"
    massh_inspect one --verify-pair >"$CASE_DIR/report"
    assert contains "$CASE_DIR/report" 'pair: verified'
    reject massh_recover_public one
    cp "$WORK/key-two.pub" "$MASSH_STATE/keys/one.pub"
    reject massh_key one
}

# Inventory includes hidden keys; document changes remain bounded, inert TSV.
inventory_documentation() {
    import_fixture
    mkdir "$HOME/.ssh"
    cp "$WORK/key-one" "$HOME/.ssh/.hidden-key"
    massh_inventory >"$CASE_DIR/report"
    assert contains "$CASE_DIR/report" .hidden-key
    massh_document one --purpose 'Admin role' --hosts 'admin@example.invalid' --rotate-on 2030-01-01
    assert contains "$MASSH_STATE/catalog.tsv" Admin
    reject massh_document one --purpose $'bad\tcell'
    reject massh_document one --rotate-on 2030-02-31
    massh_doctor >"$CASE_DIR/doctor"
    assert contains "$CASE_DIR/doctor" 'No network access'
}

# Permission checks fail before repair; symlinks/hard links are never chmod targets.
permissions() {
    printf 'fixture\n' >"$CASE_DIR/config"
    chmod 644 "$CASE_DIR/config"
    reject massh_permissions "$CASE_DIR/config"
    massh_permissions --fix "$CASE_DIR/config"
    assert test "$(stat -c %a "$CASE_DIR/config")" = 600
    ln -s "$CASE_DIR/config" "$CASE_DIR/link"
    reject massh_permissions --fix "$CASE_DIR/link"
    ln "$CASE_DIR/config" "$CASE_DIR/hard"
    reject massh_permissions --fix "$CASE_DIR/hard"
    mkdir -m 755 "$CASE_DIR/unsafe"
    reject massh_private_dir "$CASE_DIR/unsafe"
}

# Dry runs/declined noninteractive approval cannot create a key.
dry_and_approval() {
    MASSH_DRY=1
    massh_generate dry --allow-unencrypted
    assert test ! -e "$MASSH_STATE/keys/dry"
    MASSH_DRY=0 MASSH_YES=0
    reject massh_generate declined --allow-unencrypted </dev/null
    assert test ! -e "$MASSH_STATE/keys/declined"
}

# Fail closed both before a tool and after its outcome cannot be audited.
audit_failures() {
    exec {MASSH_LOG_FD}>&-
    reject massh_run touch "$CASE_DIR/never"
    assert test ! -e "$CASE_DIR/never"
    assert test "$MASSH_LOG_FAILED" -eq 1
    MASSH_LOG_FAILED=0
    exec {MASSH_LOG_FD}>>"$MASSH_LOG_FILE"
    massh_native() {
        command "$@"
        exec {MASSH_LOG_FD}>&-
    }
    reject massh_run touch "$CASE_DIR/applied"
    assert test -f "$CASE_DIR/applied"
    assert test "$MASSH_LOG_FAILED" -eq 1
}

# Trust import requires the independently supplied fingerprint; ports are distinct.
host_trust() {
    massh_read_public "$WORK/key-one.pub"
    local fp=$MASSH_FP
    reject massh_known_hosts add example.invalid "$WORK/key-one.pub" --fingerprint SHA256:wrong
    MASSH_PORT=2222
    massh_known_hosts add example.invalid "$WORK/key-one.pub" --fingerprint "$fp"
    assert contains "$HOME/.ssh/known_hosts" '[example.invalid]:2222'
    massh_known_hosts list example.invalid >"$CASE_DIR/trust"
    assert contains "$CASE_DIR/trust" ssh-ed25519
    massh_known_hosts remove example.invalid
    assert test ! -s "$HOME/.ssh/known_hosts"
}

# Native agent operations affect only the test-owned socket and selected key.
agent_lifecycle() {
    import_fixture
    export SSH_AUTH_SOCK=$CASE_DIR/agent.sock
    ssh-agent -D -a "$SSH_AUTH_SOCK" >"$CASE_DIR/agent-output" 2>&1 &
    AGENT_PID=$!
    local _
    for _ in {1..100}; do
        [ ! -S "$SSH_AUTH_SOCK" ] || break
        sleep 0.02
    done
    assert test -S "$SSH_AUTH_SOCK"
    massh_agent list
    reject massh_agent add one --lifetime 0
    massh_agent add one --lifetime 60
    massh_agent list >"$CASE_DIR/identities"
    massh_key one
    assert contains "$CASE_DIR/identities" "$MASSH_FP"
    massh_agent remove one
    massh_agent list >"$CASE_DIR/empty-agent"
    assert contains "$CASE_DIR/empty-agent" 'no loaded identities'
    massh_native() {
        if [ "$1" = ssh-add ]; then
            printf 'Simulated agent failure\n' >&2
            return 1
        else command "$@"; fi
    }
    reject massh_agent list
}

# Duplicated existing keys remain restricted on distribution, with unrelated data intact.
remote_idempotence() {
    remote_fixture
    printf '# keep comment\nno-pty %s first\n%s unrelated\n' "$FIRST_PUBLIC" "$SECOND_PUBLIC" >"$AUTH"
    cp "$AUTH" "$CASE_DIR/before"
    remote add "$FIRST_PUBLIC" "$FIRST_FP"
    assert cmp -s "$AUTH" "$CASE_DIR/before"
    assert contains "$CASE_DIR/remote-output" changed=0
    remote list
    assert contains "$CASE_DIR/remote-output" 'Restrictions: no-pty'
}

# Restrict/remove cover all matching duplicates without touching other keys/comments.
remote_restrictions() {
    remote_fixture
    printf '# keep\n%s first\nno-pty %s duplicate\n%s other\n' \
        "$FIRST_PUBLIC" "$FIRST_PUBLIC" "$SECOND_PUBLIC" >"$AUTH"
    remote restrict "from=\"192.0.2.0/24\",no-pty $FIRST_PUBLIC restricted" "$FIRST_FP"
    assert test "$(grep -cF "$FIRST_PUBLIC" "$AUTH")" -eq 1
    assert contains "$AUTH" "from=\"192.0.2.0/24\",no-pty"
    assert contains "$AUTH" "$SECOND_PUBLIC"
    assert test "$(find "$CASE_DIR/remote/.ssh/massh-backups" -type f | wc -l)" -eq 1
    remote remove '' "$FIRST_FP"
    reject contains "$AUTH" "$FIRST_PUBLIC"
    assert contains "$AUTH" '# keep'
    assert contains "$AUTH" "$SECOND_PUBLIC"
}

# Rotation preserves old lines and copies even quoted forced-command restrictions.
remote_rotation() {
    remote_fixture
    local policy='command="printf \"quoted value\"",no-pty'
    printf '%s %s retained\nfrom="192.0.2.1" %s second\n' "$policy" "$FIRST_PUBLIC" "$FIRST_PUBLIC" >"$AUTH"
    cp "$AUTH" "$CASE_DIR/before"
    remote rotate "$SECOND_PUBLIC" "$SECOND_FP" "$FIRST_FP" "$SECOND_PUBLIC"
    assert test "$(grep -cF "$FIRST_PUBLIC" "$AUTH")" -eq 2
    assert test "$(grep -cF "$SECOND_PUBLIC" "$AUTH")" -eq 2
    assert contains "$AUTH" "$policy $SECOND_PUBLIC retained"
    assert contains "$AUTH" "from=\"192.0.2.1\" $SECOND_PUBLIC second"
    reject remote rotate "$SECOND_PUBLIC" "$SECOND_FP" "$FIRST_FP" "$SECOND_PUBLIC"
}

# Unsafe remote files and unparseable authorisations block mutation, not guessing.
remote_safety() {
    remote_fixture
    printf '%s\nnot an authorisation\n' "$FIRST_PUBLIC" >"$AUTH"
    cp "$AUTH" "$CASE_DIR/before"
    reject remote remove '' "$FIRST_FP"
    assert cmp -s "$AUTH" "$CASE_DIR/before"
    printf '%s\n' "$FIRST_PUBLIC" >"$AUTH"
    chmod 666 "$AUTH"
    reject remote remove '' "$FIRST_FP"
    chmod 600 "$AUTH"
    mv "$AUTH" "$CASE_DIR/actual-auth"
    ln -s "$CASE_DIR/actual-auth" "$AUTH"
    reject remote add "$SECOND_PUBLIC" "$SECOND_FP"
    assert contains "$CASE_DIR/actual-auth" "$FIRST_PUBLIC"
}

# Verify strict transport/identity options and require a remote completion receipt.
transport() {
    import_fixture
    massh_native() {
        if [ "$1" != ssh ]; then
            command "$@"
            return
        fi
        printf '%s\n' "$@" >"$CASE_DIR/ssh-args"
        if [ "${!#}" = 'bash -s' ]; then
            cat >/dev/null
            return 0
        fi
        printf 'MASSH_AUTH_OK\n'
    }
    massh_test one admin@example.invalid
    assert contains "$CASE_DIR/ssh-args" IdentitiesOnly=yes
    assert contains "$CASE_DIR/ssh-args" PasswordAuthentication=no
    assert contains "$CASE_DIR/ssh-args" KbdInteractiveAuthentication=no
    assert contains "$CASE_DIR/ssh-args" StrictHostKeyChecking=yes
    assert contains "$CASE_DIR/ssh-args" /dev/null
    assert contains "$CASE_DIR/ssh-args" "$MASSH_STATE/keys/one"
    reject massh_access add one admin@example.invalid
    assert contains "$MASSH_LOG_FILE" 'no valid completion receipt'
    rm "$CASE_DIR/ssh-args"
    MASSH_DRY=1
    massh_access add one admin@example.invalid
    massh_test one admin@example.invalid
    assert test ! -e "$CASE_DIR/ssh-args"
}

# Plaintext exports round-trip public metadata only and never overwrite existing IDs.
public_backup() {
    import_fixture
    massh_backup "$CASE_DIR/public.bundle" --public-only
    reject contains "$CASE_DIR/public.bundle" $'F\tkeys/one\t'
    other_cli restore "$CASE_DIR/public.bundle"
    assert test -f "$CASE_DIR/destination/keys/one.pub"
    assert test ! -e "$CASE_DIR/destination/keys/one"
    reject other_cli restore "$CASE_DIR/public.bundle"
    reject massh_backup "$CASE_DIR/public.bundle" --public-only
}

# Strict path/record validation refuses traversal, duplicates and plaintext private records.
hostile_bundles() {
    local record
    for record in $'F\t../escaped\tLQ==' $'F\tkeys/one\tLQ==' \
        $'F\tcatalog.tsv\t-\nF\tcatalog.tsv\t-' $'F\tcatalog.tsv\t!\n'; do
        printf 'MASSH-BACKUP-1\n%s\nEND\n' "$record" >"$CASE_DIR/bad.bundle"
        reject other_cli restore "$CASE_DIR/bad.bundle"
        assert test ! -s "$CASE_DIR/destination/catalog.tsv"
        assert test ! -e "$CASE_DIR/escaped"
    done
    printf 'MASSH-BACKUP-1\nF\tcatalog.tsv\t-\n' >"$CASE_DIR/truncated.bundle"
    reject other_cli restore "$CASE_DIR/truncated.bundle"
    assert test ! -s "$CASE_DIR/destination/catalog.tsv"
}

# Create an isolated recipient for real encryption/decryption, with PID-scoped cleanup.
gpg_fixture() {
    gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key \
        'Massh disposable test key' rsa2048 encr 0 >"$CASE_DIR/gpg-generation" 2>&1
    local info
    info=$(gpg-connect-agent --homedir "$GNUPGHOME" 'GETINFO pid' /bye)
    GPG_PID=$(awk '$1=="D"{print $2}' <<<"$info")
    [[ $GPG_PID =~ ^[0-9]+$ ]]
    GPG_RECIPIENT=$(gpg --batch --with-colons --list-keys 2>/dev/null | awk -F: '$1=="fpr"{print $10;exit}')
    [[ $GPG_RECIPIENT =~ ^[A-F0-9]{40}$ ]]
}

# Native GnuPG backup/restore proves private pairs and refuses damaged ciphertext.
encrypted_backup() {
    import_fixture
    gpg_fixture
    massh_backup "$CASE_DIR/keys.gpg" --recipient "$GPG_RECIPIENT"
    other_cli restore "$CASE_DIR/keys.gpg"
    assert cmp -s "$WORK/key-one" "$CASE_DIR/destination/keys/one"
    assert test "$(stat -c %a "$CASE_DIR/keys.gpg")" = 600
    printf 'not valid encrypted data\n' >"$CASE_DIR/corrupt.gpg"
    reject bash "$SCRIPT" --state-dir "$CASE_DIR/corrupt-state" --yes restore "$CASE_DIR/corrupt.gpg"
    assert test ! -s "$CASE_DIR/corrupt-state/catalog.tsv"
}

# Replace only interactive prompts; run real encryption and private-key rewrapping.
maintenance_prompts() {
    massh_native() {
        if [ "$1" = gpg ] && [[ " $* " = *' --symmetric '* ]]; then
            command gpg --batch --no-options --output "$MASSH_WORK/backup" --encrypt --recipient "$GPG_RECIPIENT"
        elif [ "$1" = ssh-keygen ] && [ "${2-}" = -p ]; then
            command "$@" -P '' -N 'disposable-test-only'
        else command "$@"; fi
    }
}

# Passphrase changes have an encrypted recovery copy; retirement is not remote revocation.
maintenance() {
    import_fixture
    gpg_fixture
    maintenance_prompts
    massh_passphrase one
    reject massh_unencrypted "$MASSH_STATE/keys/one"
    assert test "$(find "$MASSH_STATE/backups" -name keys.gpg -type f | wc -l)" -eq 1
    massh_retire one
    assert contains "$MASSH_STATE/catalog.tsv" $'\tretired'
    assert test -f "$MASSH_STATE/keys/one"
    reject massh_access add one example.invalid
    reject massh_retire one --delete-local
    massh_retire one --delete-local --archive "$CASE_DIR/retired.gpg"
    assert test ! -e "$MASSH_STATE/keys/one"
    assert test ! -e "$MASSH_STATE/keys/one.pub"
    assert test -s "$CASE_DIR/retired.gpg"
    assert contains "$MASSH_STATE/catalog.tsv" $'\tretired'
}

# A failed rotation probe retains both local identities and old remote access.
rotation_failure() {
    import_fixture
    remote_fixture
    printf 'no-pty %s old\n' "$FIRST_PUBLIC" >"$AUTH"
    massh_native() {
        if [ "$1" != ssh ]; then
            command "$@"
            return
        fi
        if [ "${!#}" = 'bash -s' ]; then
            HOME="$CASE_DIR/remote" command bash
        else return 255; fi
    }
    reject massh_rotate one next admin@example.invalid --allow-unencrypted
    assert test -f "$MASSH_STATE/keys/one"
    assert test -f "$MASSH_STATE/keys/next"
    assert contains "$AUTH" "$FIRST_PUBLIC"
    massh_key next
    assert contains "$AUTH" "no-pty $MASSH_PUBLIC"
}

# The orchestration success path verifies the selected replacement, never removing old access.
rotation_success() {
    import_fixture
    remote_fixture
    printf 'no-pty %s old\n' "$FIRST_PUBLIC" >"$AUTH"
    massh_native() {
        if [ "$1" != ssh ]; then
            command "$@"
            return
        fi
        if [ "${!#}" = 'bash -s' ]; then
            HOME="$CASE_DIR/remote" command bash
        else printf 'MASSH_AUTH_OK\n'; fi
    }
    massh_rotate one next admin@example.invalid --allow-unencrypted
    assert contains "$AUTH" "$FIRST_PUBLIC"
    massh_key next
    assert contains "$AUTH" "no-pty $MASSH_PUBLIC"
    assert test "${MASSH_ROW##*$'\t'}" = active
}

# Existing staged replacements are revalidated and reused, not silently regenerated.
rotation_reuse() {
    import_fixture
    massh_import next "$WORK/key-two" --private --allow-unencrypted
    remote_fixture
    printf '%s old\n' "$FIRST_PUBLIC" >"$AUTH"
    massh_native() {
        if [ "$1" != ssh ]; then
            command "$@"
            return
        fi
        if [ "${!#}" = 'bash -s' ]; then
            HOME="$CASE_DIR/remote" command bash
        else printf 'MASSH_AUTH_OK\n'; fi
    }
    massh_rotate one next admin@example.invalid --reuse-existing
    assert cmp -s "$WORK/key-two" "$MASSH_STATE/keys/next"
    assert contains "$AUTH" "$SECOND_PUBLIC"
}

# Failed encrypted recovery backups prevent passphrase changes and local deletion.
recovery_failure() {
    import_fixture
    massh_native() {
        if [ "$1" = gpg ]; then
            cat >/dev/null
            return 7
        else command "$@"; fi
    }
    reject massh_passphrase one
    assert cmp -s "$WORK/key-one" "$MASSH_STATE/keys/one"
    reject massh_retire one --delete-local --archive "$CASE_DIR/failed.gpg"
    assert test ! -e "$CASE_DIR/failed.gpg"
    assert contains "$MASSH_STATE/catalog.tsv" $'\tactive'
    assert test -f "$MASSH_STATE/keys/one.pub"
}

# Even syntactically valid decrypted output must not publish after GnuPG reports failure.
decryption_failure() {
    import_fixture
    massh_backup "$CASE_DIR/public.bundle" --public-only
    printf 'invalid encrypted fixture\n' >"$CASE_DIR/bad.gpg"
    massh_native() {
        if [ "$1" = gpg ]; then
            cp "$CASE_DIR/public.bundle" "$MASSH_WORK/restore.data"
            return 2
        else command "$@"; fi
    }
    reject sourced_cli restore "$CASE_DIR/bad.gpg"
    assert test ! -s "$CASE_DIR/destination/catalog.tsv"
    assert test ! -e "$CASE_DIR/destination/keys/one.pub"
}

# Check actual byte thresholds rather than merely rejecting invalid key/backup contents.
input_limits() {
    local public
    public=$(cat "$WORK/key-one.pub")
    printf '%s %*s\n' "$public" "$((65536 - ${#public} - 2))" '' >"$CASE_DIR/boundary.pub"
    assert test "$(stat -c %s "$CASE_DIR/boundary.pub")" -eq 65536
    massh_read_public "$CASE_DIR/boundary.pub"
    printf ' ' >>"$CASE_DIR/boundary.pub"
    reject massh_read_public "$CASE_DIR/boundary.pub"
    assert contains "$MASSH_LOG_FILE" 'public-key input exceeds 64 KiB'
    truncate -s 67108865 "$CASE_DIR/oversized.bundle"
    reject other_cli restore "$CASE_DIR/oversized.bundle" >"$CASE_DIR/limit-report" 2>&1
    assert contains "$CASE_DIR/limit-report" 'backup exceeds 64 MiB input limit'
    assert test ! -s "$CASE_DIR/destination/catalog.tsv"
}

# Preserve literal SSH trust paths rather than letting its option parser split/expand them.
trust_path_quoting() {
    HOME=$CASE_DIR/'home with spaces%literal'
    mkdir -m 700 "$HOME"
    massh_ssh_args
    printf '%s\n' "${MASSH_SSH[@]}" >"$CASE_DIR/args"
    assert contains "$CASE_DIR/args" "UserKnownHostsFile=\"$CASE_DIR/home with spaces%%literal/.ssh/known_hosts\""
    command "${MASSH_SSH[@]}" -G example.invalid >"$CASE_DIR/config" 2>"$CASE_DIR/diagnostics"
    assert contains "$CASE_DIR/config" 'stricthostkeychecking true'
    HOME="$CASE_DIR/\${UNTRUSTED}"
    reject massh_ssh_args
}

# Exercise the public parser/entrypoint and verify persistent output plus scratch cleanup.
cli_surface() {
    local cli=$CASE_DIR/cli-state
    bash "$SCRIPT" --state-dir "$cli" --help >"$CASE_DIR/help"
    assert contains "$CASE_DIR/help" --reuse-existing
    assert test ! -e "$cli"
    reject bash "$SCRIPT" --state-dir "$cli" --port 0 doctor
    assert test ! -e "$cli"
    bash "$SCRIPT" --state-dir "$cli" --yes --port 00022 generate cli --allow-unencrypted
    assert test -f "$cli/keys/cli"
    bash "$SCRIPT" --state-dir "$cli" inspect cli --verify-pair >"$CASE_DIR/inspection"
    assert contains "$CASE_DIR/inspection" 'pair: verified'
    assert contains "$CASE_DIR/inspection" '=== RESULT: 0 ==='
    bash "$SCRIPT" --state-dir "$cli" --dry-run generate not-created --allow-unencrypted
    assert test ! -e "$cli/keys/not-created"
    assert test -z "$(find "$cli" -maxdepth 1 -name '.work.*' -print)"
    assert grep -q 'level=END.*status=0' "$cli/logs/"*.log
}

# Cross-check both public/catalogue mismatches and encrypted private/public mismatches.
restore_mismatches() {
    import_fixture
    massh_backup "$CASE_DIR/public.bundle" --public-only
    local line encoded catalog_encoded
    encoded=$(base64 -w 0 "$WORK/key-two.pub")
    while IFS= read -r line; do
        if [[ $line = F$'\t'keys/one.pub$'\t'* ]]; then
            printf 'F\tkeys/one.pub\t%s\n' "$encoded"
        else printf '%s\n' "$line"; fi
    done <"$CASE_DIR/public.bundle" >"$CASE_DIR/wrong-public.bundle"
    reject other_cli restore "$CASE_DIR/wrong-public.bundle"
    assert test ! -s "$CASE_DIR/destination/catalog.tsv"
    assert test ! -e "$CASE_DIR/destination/keys/one.pub"
    catalog_encoded=$(printf '%s' "$(cat "$MASSH_STATE/catalog.tsv")" | base64 -w 0)
    while IFS= read -r line; do
        if [[ $line = F$'\t'catalog.tsv$'\t'* ]]; then
            printf 'F\tcatalog.tsv\t%s\n' "$catalog_encoded"
        else printf '%s\n' "$line"; fi
    done <"$CASE_DIR/wrong-public.bundle" >"$CASE_DIR/no-newline.bundle"
    reject other_cli restore "$CASE_DIR/no-newline.bundle"
    assert test ! -s "$CASE_DIR/destination/catalog.tsv"
    assert test ! -e "$CASE_DIR/destination/keys/one.pub"
    gpg_fixture
    massh_backup_stream 0 >"$CASE_DIR/full.bundle"
    encoded=$(base64 -w 0 "$WORK/key-two")
    while IFS= read -r line; do
        if [[ $line = F$'\t'keys/one$'\t'* ]]; then
            printf 'F\tkeys/one\t%s\n' "$encoded"
        else printf '%s\n' "$line"; fi
    done <"$CASE_DIR/full.bundle" >"$CASE_DIR/wrong-private.bundle"
    gpg --batch --no-options --output "$CASE_DIR/mismatch.gpg" --encrypt \
        --recipient "$GPG_RECIPIENT" "$CASE_DIR/wrong-private.bundle"
    reject other_cli restore "$CASE_DIR/mismatch.gpg"
    assert test ! -s "$CASE_DIR/destination/catalog.tsv"
    assert test ! -e "$CASE_DIR/destination/keys/one"
}

test_case 'native generation/default and explicit RSA; no overwrites' generation
test_case 'accidental blank passphrase refused' blank_passphrase
test_case 'public/private import and explicit protection policy' imports
test_case 'public recovery, pair verification and mismatch detection' recovery_inspection
test_case 'hidden inventory, catalogue documentation and doctor' inventory_documentation
test_case 'permission repair, symlink/hard-link and unsafe-directory refusal' permissions
test_case 'dry run and noninteractive approval refusal' dry_and_approval
test_case 'audit failure before/after a native mutation' audit_failures
test_case 'independently verified host trust with nondefault port' host_trust
test_case 'isolated native agent add/list/remove and lifetime validation' agent_lifecycle
test_case 'remote distribution never broadens existing restrictions' remote_idempotence
test_case 'remote restriction/removal of all matching duplicates' remote_restrictions
test_case 'remote rotation preserves quoted policies and old access' remote_rotation
test_case 'remote unsafe files/unparseable lines block mutation' remote_safety
test_case 'strict selected-identity transport, dry run and completion receipts' transport
test_case 'public-only round trip and collision refusal' public_backup
test_case 'hostile/truncated bundles never publish keys' hostile_bundles
test_case 'native encrypted private-key round trip and corrupt-data rejection' encrypted_backup
test_case 'passphrase recovery backup and archived local retirement' maintenance
test_case 'failed rotation probe retains old access and replacement material' rotation_failure
test_case 'successful rotation keeps both authorisations and verifies replacement' rotation_success
test_case 'explicit retry reuses and validates a staged replacement' rotation_reuse
test_case 'failed recovery encryption prevents passphrase/deletion changes' recovery_failure
test_case 'failed GnuPG status rejects otherwise-valid plaintext output' decryption_failure
test_case 'exact public-key and backup byte-limit enforcement' input_limits
test_case 'restore cross-checks public/catalogue and private/public identity' restore_mismatches
test_case 'SSH trust paths preserve spaces/percent and reject expansion tokens' trust_path_quoting
test_case 'real CLI dispatch, global options, persistence and scratch cleanup' cli_surface

printf '\nPassed: %s; failed: %s\nTest log: %s\n' "$PASSED" "$FAILED" "$TEST_LOG"
[ "$FAILED" -eq 0 ]

#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : mackle-test.sh
# Description  : Isolated ACL, xattr, capability and audit-log regression tests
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
# Dependencies : GNU coreutils, grep; optional acl/attr tools for native tests
# Permissions  : Unprivileged user; no real file capabilities are assigned
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# Run cases in private disposable directories and record a persistent mode-600
# test log. Native tests modify only test-owned files. Capability changes use
# backend mocks; native getcap is read-only. No sudo or host configuration changes.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   bash security/tests/mackle-test.sh
# Arguments:
#   None
# Examples:
#   bash security/tests/mackle-test.sh
# Input        : Repository script and isolated fixtures
# Output       : Test summary and a private log in TMPDIR (default /tmp)
# Exit Status  : 0 all cases pass; 1 failures; 2 unsupported invocation
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
# 1.0.0    2026-12-30  Nick Southorn   Initial release
#
# =============================================================================
# Backend overrides and fixture variables are used inside each test subshell.
# shellcheck disable=SC2329,SC2030,SC2031
# shellcheck source-path=SCRIPTDIR
set -uo pipefail
[ "$#" -eq 0 ] && [ "$EUID" -ne 0 ] || {
    printf 'Run without arguments as an unprivileged user.\n' >&2
    exit 2
}
SCRIPT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/mackle.sh
umask 077
TEST_LOG=$(mktemp "${TMPDIR:-/tmp}/mackle-tests.XXXXXXXX.log") || exit 1
WORK=$(mktemp -d) || exit 1
trap 'rm -rf -- "$WORK"' EXIT
PASSED=0 FAILED=0 SKIPPED=0

# Fail explicitly even when a caller is checking an expected nonzero status.
assert() { "$@" || {
    printf 'ASSERTION FAILED: %s\n' "$*" >&2
    return 1
}; }
reject() { if "$@"; then
    printf 'UNEXPECTED SUCCESS: %s\n' "$*" >&2
    return 1
fi; }
contains() { grep -qF -- "$2" "$1"; }

# Call callbacks outside conditionals so errexit remains active inside each case.
test_case() {
    local name=$1 result
    shift
    printf '%s BEGIN %s\n' "$(date -u +%FT%TZ)" "$name" >>"$TEST_LOG" || exit 1
    (
        set -e
        CASE_DIR=$(mktemp -d "$WORK/case.XXXXXXXX")
        # shellcheck source=../mackle.sh
        source "$SCRIPT"
        export LC_ALL=C
        MACKLE_LOG_DIR=$CASE_DIR/log MACKLE_ACTOR=$EUID
        MACKLE_LOG_READY=0 MACKLE_LOG_FAILED=0 MACKLE_CHANGE=0
        MACKLE_WORK='' MACKLE_ACTION=show
        MOCK_CALLS=$CASE_DIR/calls MOCK_STATUS=0 MOCK_ERROR=''
        MOCK_CAPS=cap_net_bind_service=ep
        MOCK_ATTRS='user.comment=0x4869'
        MOCK_ACL=$'user::rw-\nuser:65534:rwx\t#effective:r--\ngroup::r--\t#effective:r--\nmask::r--\nother::---'
        TEST_FILE=$CASE_DIR/a\ file TEST_DIRECTORY=$CASE_DIR/a\ directory
        touch "$TEST_FILE"
        mkdir "$TEST_DIRECTORY"
        mackle_init_log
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

# Replace only native ACL/capability calls; real logging and validation still run.
mock_native() {
    printf '%q\n' "$@" >>"$MOCK_CALLS"
    if [ -n "$MOCK_ERROR" ]; then printf '%s\n' "$MOCK_ERROR" >&2; fi
    [ "$MOCK_STATUS" -eq 0 ] || return "$MOCK_STATUS"
    case $1 in
        getfacl) printf '# owner: %s\n# group: %s\n%s\n' "$EUID" "$(id -g)" "$MOCK_ACL" ;;
        getfattr) printf '%s\n' "$MOCK_ATTRS" ;;
        getcap) [ -z "$MOCK_CAPS" ] || printf '%s %s\n' "${!#}" "$MOCK_CAPS" ;;
        setfacl) ;;
        setcap) if [ "$2" = -r ]; then MOCK_CAPS=''; else MOCK_CAPS=$2; fi ;;
        *)
            printf 'Unexpected backend: %s\n' "$1" >&2
            return 99
            ;;
    esac
}

# Override only the adapter, leaving the production runner and logger intact.
use_mock() {
    mackle_native() { mock_native "$@"; }
}

# Invoke the real CLI parser in a subshell; avoid requiring installed mock tools.
mock_cli() (
    use_mock
    mackle_require() { return 0; }
    mackle_main --log-dir "$CASE_DIR/cli-log" "$@"
)

acl_explanations() {
    use_mock
    mackle_acl "$TEST_FILE" >"$CASE_DIR/report"
    assert contains "$CASE_DIR/report" 'Named user UID 65534: rwx'
    assert contains "$CASE_DIR/report" 'Effective after mask: r-- (read contents)'
    assert contains "$CASE_DIR/report" 'group-class ceiling'
    MOCK_ACL+=$'\ndefault:user::rwx\ndefault:group::r-x\ndefault:mask::r-x\ndefault:other::---'
    mackle_acl "$TEST_DIRECTORY" >"$CASE_DIR/report"
    assert contains "$CASE_DIR/report" 'list names'
    assert contains "$CASE_DIR/report" 'traverse/search'
    assert contains "$CASE_DIR/report" '[DEFAULT]'
    assert contains "$CASE_DIR/report" 'do not change existing children'
}
attribute_explanations() {
    use_mock
    MOCK_ATTRS=$'security.selinux=0x753a723a7330\nsystem.posix_acl_access=0x0200\nuser.unknown=0x1b000aff\nuser.empty=0x'
    mackle_attrs "$TEST_FILE" >"$CASE_DIR/report"
    assert contains "$CASE_DIR/report" 'SELinux user:role:type:level'
    assert contains "$CASE_DIR/report" 'decoded permissions'
    assert contains "$CASE_DIR/report" 'exact meaning depends on its producer'
    assert contains "$CASE_DIR/report" '\x1b\x00\x0a\xff'
    assert contains "$CASE_DIR/report" 'Size: 0 bytes; preview: <empty>'
    reject contains "$CASE_DIR/report" $'\e'
    reject contains "$MACKLE_LOG_FILE" '1b000aff'
    local hex
    printf -v hex '%0130d' 0
    MOCK_ATTRS=user.large=0x$hex
    mackle_attrs "$TEST_FILE" >"$CASE_DIR/report"
    assert contains "$CASE_DIR/report" 'Size: 65 bytes'
    assert contains "$CASE_DIR/report" '(truncated)'
}
capability_explanations() {
    use_mock
    MOCK_CAPS='cap_net_bind_service=ep cap_sys_admin+i [rootid=1000]'
    mackle_caps "$TEST_FILE" >"$CASE_DIR/report"
    assert contains "$CASE_DIR/report" 'Namespace root ID: 1000'
    assert contains "$CASE_DIR/report" 'Bind Internet ports'
    assert contains "$CASE_DIR/report" 'extremely powerful'
    assert contains "$CASE_DIR/report" 'file-wide flag'
    MOCK_CAPS='='
    mackle_caps "$TEST_FILE" >"$CASE_DIR/report"
    assert contains "$CASE_DIR/report" 'not the same as removing'
    MOCK_CAPS='cap_future_feature=ep'
    mackle_caps "$TEST_FILE" >"$CASE_DIR/report"
    assert contains "$CASE_DIR/report" 'No built-in description'
    : >"$MOCK_CALLS"
    mackle_caps "$TEST_DIRECTORY" >"$CASE_DIR/report"
    assert contains "$CASE_DIR/report" 'Not applicable'
    assert test ! -s "$MOCK_CALLS"
}
malformed_reports() {
    use_mock
    MOCK_ACL=''
    reject mackle_acl "$TEST_FILE"
    MOCK_ATTRS='user.bad=0x123'
    reject mackle_attrs "$TEST_FILE"
    MOCK_CAPS='cap_net_raw=unexpected'
    reject mackle_caps "$TEST_FILE"
    MOCK_CAPS=' '
    reject mackle_caps "$TEST_FILE"
}
backend_failures() {
    use_mock
    MOCK_STATUS=17
    local result=0
    mackle_report show "$TEST_FILE" >"$CASE_DIR/report" || result=$?
    assert test "$result" -eq 17
    assert contains "$MOCK_CALLS" getfattr
    assert contains "$MOCK_CALLS" getcap
    assert contains "$MACKLE_LOG_FILE" 'status=17'
    MOCK_STATUS=0 MOCK_ERROR=$'permission denied\e[31m'
    reject mackle_caps "$TEST_FILE" 2>"$CASE_DIR/error"
    assert contains "$CASE_DIR/error" 'not confirmed'
    reject contains "$CASE_DIR/error" $'\e'
}
private_logging() {
    assert test "$(stat -c %a "$MACKLE_LOG_FILE")" = 600
    assert test "$(stat -c %a "$MACKLE_LOG_DIR")" = 700
    mkdir "$CASE_DIR/public"
    chmod 755 "$CASE_DIR/public"
    reject mackle_private_dir "$CASE_DIR/public"
    ln -s "$MACKLE_LOG_DIR" "$CASE_DIR/link"
    reject mackle_private_dir "$CASE_DIR/link/child"
    reject mackle_private_dir "$CASE_DIR/log/../escape"
    reject mackle_private_dir relative/path
}
log_failure_prevents_change() {
    use_mock
    exec {MACKLE_LOG_FD}>&-
    reject mackle_backend setcap cap_net_bind_service=ep "$TEST_FILE"
    assert test "$MACKLE_LOG_FAILED" -eq 1
    assert test ! -e "$MOCK_CALLS"
}
log_failure_after_change() {
    mock_native() {
        printf '%s\n' "${!#}" >>"$MOCK_CALLS"
        exec {MACKLE_LOG_FD}>&-
        return 0
    }
    touch "$CASE_DIR/second-file"
    local result=0
    mock_cli --yes set-acl u:65534:r-- "$TEST_FILE" "$CASE_DIR/second-file" >"$CASE_DIR/report" || result=$?
    assert test "$result" -eq 1
    assert test "$(wc -l <"$MOCK_CALLS")" -eq 1
    assert contains "$CASE_DIR/report" 'Earlier changes may already be applied'
}
dry_run_and_confirmation() {
    mock_cli --dry-run set-acl u:65534:r-- "$TEST_FILE" >"$CASE_DIR/report"
    assert contains "$CASE_DIR/report" 'DRY RUN: no metadata changed'
    assert test ! -e "$MOCK_CALLS"
    reject mock_cli set-acl u:65534:r-- "$TEST_FILE" </dev/null
    assert test ! -e "$MOCK_CALLS"
}
acl_changes() {
    mock_cli --yes set-acl 'u:65534:r--,m::r--' "$TEST_FILE" >"$CASE_DIR/report"
    assert contains "$MOCK_CALLS" '--no-mask'
    assert contains "$MOCK_CALLS" '--modify=u:65534:r--\,m::r--'
    assert contains "$MOCK_CALLS" getfacl
    assert contains "$CASE_DIR/report" 'Fresh metadata follows'
    mock_cli --yes remove-acl u:65534 "$TEST_FILE" >/dev/null
    assert contains "$MOCK_CALLS" '--remove=u:65534'
    mock_cli --yes clear-default-acl "$TEST_DIRECTORY" >/dev/null
    assert contains "$MOCK_CALLS" '--remove-default'
    local log
    for log in "$CASE_DIR/cli-log/"*.log; do
        assert contains "$log" 'level=END'
        assert contains "$log" 'status=0'
    done
}
capability_changes() {
    mock_cli --yes set-cap cap_net_bind_service=ep "$TEST_FILE" >"$CASE_DIR/report"
    assert contains "$MOCK_CALLS" setcap
    assert contains "$MOCK_CALLS" getcap
    mock_cli --yes clear-cap "$TEST_FILE" >"$CASE_DIR/report"
    assert contains "$CASE_DIR/report" 'No file capabilities reported'
    reject mock_cli --yes set-cap - "$TEST_FILE"
    reject mock_cli --yes set-cap --license "$TEST_FILE"
    reject mock_cli --yes set-cap cap_net_raw=ep "$TEST_DIRECTORY"
}
target_validation() {
    ln -s "$TEST_FILE" "$CASE_DIR/link"
    reject mock_cli --yes set-acl u:65534:r-- "$TEST_FILE" "$CASE_DIR/missing"
    assert test ! -e "$MOCK_CALLS"
    reject mock_cli acl "$CASE_DIR/link"
    ln -s "$TEST_DIRECTORY" "$CASE_DIR/directory-link"
    reject mock_cli acl "$CASE_DIR/directory-link///"
    reject mock_cli --yes clear-cap "$TEST_FILE/"
    reject mock_cli --yes clear-default-acl "$TEST_FILE"
    cd "$CASE_DIR"
    touch -- --help
    mock_cli --yes clear-cap -- --help >"$CASE_DIR/report"
    assert contains "$MOCK_CALLS" "$CASE_DIR/--help"
}
argument_validation() {
    reject mock_cli nonsense
    reject mock_cli --log-dir
    reject mock_cli show
    reject mock_cli --yes show "$TEST_FILE"
    reject mock_cli --dry-run attrs "$TEST_FILE"
    local result=0
    mackle_require missing-mackle-test-command || result=$?
    assert test "$result" -eq 3
    bash "$SCRIPT" --help >"$CASE_DIR/help"
    assert contains "$CASE_DIR/help" 'set-cap SPEC'
}

# Exercise real owner ACL changes and binary xattrs only on disposable files.
native_metadata() {
    mackle_native() {
        local tool=$1
        shift
        case $tool in
            getfacl | setfacl | getfattr) command "$NATIVE_BIN/$tool" "$@" ;;
            *) command "$tool" "$@" ;;
        esac
    }
    mackle_backend setfacl --no-mask --modify=u:65534:rwx,m::r-- -- "$TEST_FILE"
    mackle_acl "$TEST_FILE" >"$CASE_DIR/acl"
    assert contains "$CASE_DIR/acl" 'Effective after mask: r-- (read contents)'
    "$NATIVE_BIN/setfattr" -n user.binary -v 0x1b000a0dff "$TEST_FILE"
    "$NATIVE_BIN/setfattr" -n 'user.with=equals' -v 'native note' "$TEST_FILE"
    mackle_attrs "$TEST_FILE" >"$CASE_DIR/attrs"
    assert contains "$CASE_DIR/attrs" '\x1b\x00\x0a\x0d\xff'
    assert contains "$CASE_DIR/attrs" 'user.with\075equals'
    assert contains "$CASE_DIR/attrs" 'native note'
    reject contains "$CASE_DIR/attrs" $'\e'
    mackle_backend setfacl --no-mask --modify=d:u:65534:r-x,d:m::r-x -- "$TEST_DIRECTORY"
    mackle_acl "$TEST_DIRECTORY" >"$CASE_DIR/default"
    assert contains "$CASE_DIR/default" '[DEFAULT] Named user UID 65534'
    mackle_caps "$TEST_FILE" >"$CASE_DIR/caps"
    assert contains "$CASE_DIR/caps" 'No file capabilities reported'
}

test_case 'ACL mask, effective permissions and directory inheritance explanations' acl_explanations
test_case 'xattr meanings, bounded previews and safe binary rendering' attribute_explanations
test_case 'capability meanings, flags, namespaces and explicit empty sets' capability_explanations
test_case 'incomplete and malformed reports fail explicitly' malformed_reports
test_case 'backend failures retain status and do not conceal other report sections' backend_failures
test_case 'logs are private and unsafe directory paths are refused' private_logging
test_case 'audit failure prevents native changes' log_failure_prevents_change
test_case 'post-change audit failure stops remaining targets and reports partial state' log_failure_after_change
test_case 'dry runs never mutate and noninteractive changes require --yes' dry_run_and_confirmation
test_case 'ACL changes preserve masks, verify results and finish audit records' acl_changes
test_case 'capability changes cannot select stdin or option parsing' capability_changes
test_case 'all targets are preflighted and leading hyphens remain filenames' target_validation
test_case 'invalid commands, options and missing dependencies are explicit errors' argument_validation
NATIVE_BIN=${MACKLE_TEST_NATIVE_BIN-}
if [ -z "$NATIVE_BIN" ] && command -v getfacl >/dev/null; then
    NATIVE_BIN=$(dirname -- "$(command -v getfacl)")
fi
if [ -x "$NATIVE_BIN/getfacl" ] && [ -x "$NATIVE_BIN/setfacl" ] &&
    [ -x "$NATIVE_BIN/getfattr" ] && [ -x "$NATIVE_BIN/setfattr" ] &&
    command -v getcap >/dev/null; then
    test_case 'native ACL/default ACL and binary xattr integration; read-only getcap' native_metadata
else
    SKIPPED=$((SKIPPED + 1))
    printf 'SKIP native integration: install acl, attr and libcap tools\n' | tee -a "$TEST_LOG"
fi
printf 'SUMMARY passed=%s failed=%s skipped=%s\n' "$PASSED" "$FAILED" "$SKIPPED" | tee -a "$TEST_LOG"
printf 'Test log: %s\n' "$TEST_LOG"
[ "$FAILED" -eq 0 ]

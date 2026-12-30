#!/usr/bin/env bash
# Mocked transaction tests: no host firewall or service manager is invoked.
# Overrides and assertion callbacks are invoked indirectly.
# Imported globals are intentionally reset only inside the conflict-test subshell.
# shellcheck disable=SC2329,SC2031
# shellcheck source-path=SCRIPTDIR
set -uo pipefail
SCRIPT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/fireman.sh
# Reload only inside this subshell; the script was analysed above.
# shellcheck source=/dev/null
source "$SCRIPT"
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT
STATE=$WORK/state
LOGDIR=$WORK/log
CUSTOM=$WORK/profiles.tsv
mkdir -p "$STATE/versions" "$LOGDIR"
touch "$LOGDIR/events.log"
exec 9>"$STATE/lock"
failures=0
tests=0
live=''
fail_apply=0
fail_timer=0
fail_persist=0
fail_query=0

logger() { :; }
nft() {
    case "$*" in
        --version) printf 'nftables v1.0.9\n' ;;
        'list tables')
            [ "$fail_query" -eq 0 ] || return 1
            [ -z "$live" ] || printf 'table inet fireman\n'
            printf 'table inet existing\n'
            ;;
        '-nn -s list table inet fireman') printf '%s\n' "$live" ;;
        '-c -f '*)
            ! grep -q '999.999' "$3"
            ;;
        '-f '*)
            if [ "$fail_apply" -eq 1 ]; then
                fail_apply=0
                return 1
            fi
            live=$(sed '/^delete table inet fireman$/d' "$2")
            ;;
        *)
            echo "unexpected nft call: $*" >&2; return 1
            ;;
    esac
}
systemd-run() {
    printf '%s\n' "$*" >>"$WORK/timers"
    [ "$fail_timer" -eq 0 ]
}
systemctl() { printf '%s\n' "$*" >>"$WORK/systemctl"; }
conflicts() { return 0; }
recovery_ready() { return 0; }
persist() {
    [ "$fail_persist" -eq 0 ] || return 1
    cp "$1" "$STATE/committed.nft"
}
date() {
    case "$*" in
        '-u +%Y%m%dT%H%M%S')
            # Called in a subshell: use a file counter for unique mock versions.
            local n=0
            [ ! -f "$WORK/count" ] || n=$(cat "$WORK/count")
            n=$((n + 1))
            echo "$n" >"$WORK/count"
            printf '20261230T%06d\n' "$n"
            ;;
        '+%s') printf '100\n' ;;
        *) command date "$@" ;;
    esac
}

check() {
    local name=$1
    shift
    tests=$((tests + 1))
    if "$@"; then
        printf 'ok - %s\n' "$name"
    else
        printf 'FAIL - %s\n' "$name" >&2
        failures=$((failures + 1))
    fi
}
reject() { ! "$@" >/dev/null 2>&1; }
contains() { grep -qF -- "$2" "$1"; }
conflict_checks() {
    (
        # shellcheck source=../fireman.sh
        source "$SCRIPT"
        ufw() { printf 'Status: active\n'; }
        firewall-cmd() { return 1; }
        reject conflicts || exit 1
        ufw() { return 1; }
        reject conflicts || exit 1
        firewall-cmd() { return 0; }
        reject conflicts
    )
}

if [ "$EUID" -ne 0 ]; then
    check 'mutation requires explicit root privileges' reject root
fi
check 'bad profile names cannot inject nft' reject valid_name 'x"; flush ruleset'
check 'bad sources cannot inject nft' reject valid_source '0.0.0.0/0;'
check 'zero port rejected' reject valid_port 0
check 'large port rejected' reject valid_port 65536
check 'leading zero port accepted without octal interpretation' valid_port 0080
check 'traversal rejected in version IDs' reject valid_id '../etc/passwd'
check 'empty stage rejected' reject dispatch stage
check 'unknown command rejected before state creation' reject main nonsense
check 'extra arguments rejected' reject main off extra

printf '192.0.2.0/24\n2001:db8::/64\n' >"$WORK/input"
check 'multiple profiles stage only' stage ssh-server grafana <"$WORK/input"
check 'staging leaves live rules unchanged' test -z "$live"
check 'IPv4 allowance compiled' contains "$STATE/check.nft" 'ip saddr 192.0.2.0/24 tcp dport 22'
check 'IPv6 allowance compiled' contains "$STATE/check.nft" 'ip6 saddr 2001:db8::/64 tcp dport 3000'
check 'default-deny policy compiled' contains "$STATE/check.nft" 'policy drop;'
check 'established connections retained' contains "$STATE/check.nft" 'ct state established,related accept'
check 'outbound is not restricted' reject contains "$STATE/check.nft" 'hook output'
cp "$STATE/candidate.tsv" "$WORK/candidate"
printf '\n' >"$WORK/input"
check 'empty source fails' reject stage web-server <"$WORK/input"
check 'failed stage retains candidate' cmp "$WORK/candidate" "$STATE/candidate.tsv"
fail_query=1
check 'query error is not treated as absent table' reject check_rules "$STATE/check.nft"
fail_query=0
printf '999.999.0.0/24\n' >"$WORK/input"
check 'invalid address fails nft validation' reject stage ssh-server <"$WORK/input"
check 'invalid address retains candidate' cmp "$WORK/candidate" "$STATE/candidate.tsv"
printf 'public\npublic\n' >"$WORK/input"
check 'duplicate profiles stage' stage ssh-server ssh-server <"$WORK/input"
check 'duplicates collapse to IPv4/IPv6 rules' test "$(wc -l <"$STATE/candidate.tsv")" -eq 2
check 'client profile opens no inbound ports' stage ssh-client
check 'client candidate empty' test ! -s "$STATE/candidate.tsv"
printf 'evil\ttcp\t22;flush ruleset\n' >"$CUSTOM"
chmod 600 "$CUSTOM"
if [ "$EUID" -eq 0 ]; then
    check 'invalid custom profile rejected as data' reject stage evil
    rm -f "$CUSTOM"
    ln -s "$WORK/target" "$CUSTOM"
    check 'symlink custom profile refused' reject profile_data
fi
rm -f "$CUSTOM"

printf 'public\n' >"$WORK/input"
stage ssh-server <"$WORK/input" >/dev/null
compile "$STATE/candidate.tsv" >"$STATE/target.nft"
live='table inet fireman { chain input { policy accept; } }'
old=$live
check 'transaction applies atomically with timer' transaction "$STATE/target.nft" </dev/null
id=$(cat "$STATE/pending")
check 'timer armed for 30 seconds' contains "$WORK/timers" '--on-active=30s'
check 'previous state saved before apply' contains "$STATE/versions/$id/rules.nft" "$old"
check 'boot retains previous state while unconfirmed' contains "$STATE/committed.nft" "$old"
check 'new rules are live' test "$live" != "$old"
check 'automatic rollback restores previous table' restore_pending "$id"
check 'previous table restored' test "$live" = "$old"
check 'rollback clears pending' test ! -f "$STATE/pending"
check 'late confirmation refused' reject confirm_transaction "$id"

check 'second transaction starts' transaction "$STATE/target.nft" </dev/null
id=$(cat "$STATE/pending")
check 'confirmation persists new rules' confirm_transaction "$id"
check 'confirmed pending cleared' test ! -f "$STATE/pending"
check 'stale watchdog cannot overwrite confirmed rules' restore_pending "$id"
check 'confirmed table unchanged' contains "$STATE/committed.nft" 'policy drop;'

old=$live
fail_timer=1
check 'timer failure prevents apply' reject transaction "$STATE/target.nft" </dev/null
check 'failed timer leaves live table unchanged' test "$live" = "$old"
check 'failed timer clears pending' test ! -f "$STATE/pending"
fail_timer=0
fail_apply=1
check 'failed apply returns failure' reject transaction "$STATE/target.nft" </dev/null
check 'failed apply immediately restores old table' test "$live" = "$old"
check 'failed apply clears recovered pending' test ! -f "$STATE/pending"

transaction "$STATE/target.nft" </dev/null >/dev/null
id=$(cat "$STATE/pending")
echo 99 >"$STATE/deadline"
check 'deadline enforced independently of timer scheduling' reject confirm_transaction "$id"
check 'expired confirmation restores old state' test "$live" = "$old"

: >"$STATE/off.nft"
check 'off is a transaction' transaction "$STATE/off.nft" </dev/null
check 'off removes owned table only' test -z "$live"
check 'other tables never deleted' reject contains "$STATE/batch.nft" 'delete table inet existing'
id=$(cat "$STATE/pending")
check 'off can be rolled back' restore_pending "$id"
check 'off rollback restores firewall' test "$live" = "$old"

transaction "$STATE/off.nft" </dev/null >/dev/null
id=$(cat "$STATE/pending")
fail_persist=1
check 'persistence failure returns failure' reject confirm_transaction "$id"
check 'persistence failure restores live rules' test "$live" = "$old"
check 'persistence failure restores boot rules' contains "$STATE/committed.nft" 'policy drop;'
fail_persist=0
check 'audit includes command outcomes' contains "$LOGDIR/events.log" 'RESULT status=1'
check 'audit includes rollback' contains "$LOGDIR/events.log" 'ROLLBACK restored'
if [ "$EUID" -eq 0 ]; then
    mkdir -m 700 "$WORK/private"
    check 'private root directory accepted' safe_dir "$WORK/private"
    chmod 755 "$WORK/private"
    check 'public state directory refused' reject safe_dir "$WORK/private"
    ln -s "$WORK/private" "$WORK/link"
    check 'symlink state directory refused' reject safe_dir "$WORK/link"
    watchdog_without_log() {
        local STATE=$WORK/emergency LOGDIR=$WORK/unavailable-log
        local live='table inet fireman { chain input { policy drop; } }'
        local LOG_READY=0 LOG_AVAILABLE=1
        mkdir -m 700 "$STATE" "$STATE/versions" "$STATE/versions/20261230T000000-1"
        printf '20261230T000000-1\n' >"$STATE/pending"
        printf 'table inet fireman { chain input { policy accept; } }\n' \
            >"$STATE/versions/20261230T000000-1/rules.nft"
        main --watchdog 20261230T000000-1 || return 1
        [[ $live = *'policy accept;'* ]]
    }
    check 'watchdog starts and restores even without log storage' watchdog_without_log
    exec 9>"$STATE/lock"
fi
transaction "$STATE/off.nft" </dev/null >/dev/null
id=$(cat "$STATE/pending")
log() { return 1; }
check 'emergency recovery proceeds without logging' restore_pending "$id"
check 'logging failure cannot strand new rules' test "$live" = "$old"
check 'active or indeterminate competing managers are refused' conflict_checks
printf '%s tests, %s failures\n' "$tests" "$failures"
exit "$((failures != 0))"

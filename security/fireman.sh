#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : fireman.sh
# Description  : Inspect firewall tools and compare rule snapshots
#
# Author       : Nick Southorn
# Created      : 2026-12-30
# Version      : 2.0.0
# Last Updated : 2026-12-31
#
# =============================================================================
# ENVIRONMENT & DEPENDENCIES
# =============================================================================
# Language     : Bash
# Runtime      : Bash 4.2+
# Platform     : Linux
# Dependencies : Standard Linux utilities and any supported firewall tools;
#                diff is required for snapshot comparison.
# Permissions  : Firewall queries may require root. No implicit sudo.
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# Detects nftables, iptables, ip6tables, UFW and firewalld. Reports manager
# status and displays available runtime rules without changing the firewall.
# Stores private snapshots and compares the two most recent successful captures.
# Native firewall tools remain responsible for all configuration and changes.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   bash fireman.sh detect|status|rules|snapshot|diff|help
#
# Examples:
#   bash fireman.sh detect
#   sudo bash fireman.sh rules
#   sudo bash fireman.sh snapshot
#   sudo bash fireman.sh diff
#
# Output       : Reports and private snapshots under the caller's state directory
# Exit Status  : 0 success, 1 query failure or differences, 2 invalid input or
#                comparison error, 3 unsupported system
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
# 2.0.0    2026-12-31  Nick Southorn   Replace firewall management with inspection
#                                       and comparative snapshots
# 1.0.0    2026-12-30  Nick Southorn   Initial release
#
# =============================================================================

if [ -z "${BASH_VERSION-}" ]; then
    echo 'fireman: run this script with Bash, not sh' >&2
    exit 3
fi
if [ "${BASH_VERSINFO[0]}" -lt 4 ] ||
    { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 2 ]; }; then
    echo 'fireman: Bash 4.2 or later is required' >&2
    exit 3
fi

set -uo pipefail
export LC_ALL=C
PATH=/usr/sbin:/usr/bin:/sbin:/bin
VERSION=2.0.0

error() { printf 'fireman: %s\n' "${*//[[:cntrl:]]/?}" >&2; }

usage() {
    cat <<'EOF'
Usage: fireman.sh detect|status|rules|snapshot|diff|help

  detect    Show which supported firewall tools are installed
  status    Report manager status and native backend availability
  rules     Display current runtime rules as labelled tables
  snapshot  Save a private snapshot of the current rule report
  diff      Compare the two most recent successful snapshots

Firewall queries may require root. Fireman never changes firewall settings.
EOF
}

available() {
    case $1 in
        nftables) command -v nft >/dev/null 2>&1 ;;
        iptables) command -v iptables >/dev/null 2>&1 || command -v iptables-save >/dev/null 2>&1 ;;
        ip6tables) command -v ip6tables >/dev/null 2>&1 || command -v ip6tables-save >/dev/null 2>&1 ;;
        UFW) command -v ufw >/dev/null 2>&1 ;;
        firewalld) command -v firewall-cmd >/dev/null 2>&1 ;;
    esac
}

detect() {
    local backend state
    printf '%-12s | %s\n' 'TOOL' 'AVAILABILITY'
    printf '%-12s-+-%s\n' '------------' '------------'
    for backend in nftables iptables ip6tables UFW firewalld; do
        if available "$backend"; then state=installed; else state='not installed'; fi
        printf '%-12s | %s\n' "$backend" "$state"
    done
}

# Report only states that the manager actually exposes; raw netfilter backends
# do not have a meaningful global enabled/disabled switch.
manager_status() {
    local backend=$1 output rc
    case $backend in
        UFW)
            if output=$(ufw status 2>&1); then
                case $output in
                    *'Status: active'*)
                        printf 'enabled\n'; return 0
                        ;;
                    *'Status: inactive'*)
                        printf 'disabled\n'; return 0
                        ;;
                esac
            fi
            ;;
        firewalld)
            rc=0
            output=$(firewall-cmd --state 2>&1) || rc=$?
            if [ "$rc" -eq 0 ] && [ "$output" = running ]; then
                printf 'enabled\n'; return 0
            fi
            if [ "$rc" -ne 0 ] && [ "$output" = 'not running' ]; then
                printf 'disabled\n'; return 0
            fi
            ;;
    esac
    error "$backend status could not be determined: $output"
    return 1
}

status() {
    local backend state rc=0
    printf '%-12s | %s\n' 'TOOL' 'STATUS'
    printf '%-12s-+-%s\n' '------------' '------------------------------'
    for backend in nftables iptables ip6tables UFW firewalld; do
        if ! available "$backend"; then
            state='not installed'
        else
            case $backend in
                UFW | firewalld)
                    if ! state=$(manager_status "$backend"); then
                        state=unknown
                        rc=1
                    fi
                    ;;
                *) state='available (no global on/off state)' ;;
            esac
        fi
        printf '%-12s | %s\n' "$backend" "$state"
    done
    return "$rc"
}

query_rules() {
    local backend=$1 state
    case $backend in
        nftables) nft -nn -s list ruleset ;;
        iptables)
            command -v iptables-save >/dev/null 2>&1 || {
                error 'iptables-save is required to read iptables rules'; return 1
            }
            iptables-save | sed '/^# Generated by /d; /^# Completed on /d'
            ;;
        ip6tables)
            command -v ip6tables-save >/dev/null 2>&1 || {
                error 'ip6tables-save is required to read ip6tables rules'; return 1
            }
            ip6tables-save | sed '/^# Generated by /d; /^# Completed on /d'
            ;;
        UFW)
            state=$(manager_status UFW) || return 1
            if [ "$state" = disabled ]; then
                printf 'UFW is disabled; no active UFW rules to display.\n'
            else
                ufw status verbose
            fi
            ;;
        firewalld)
            state=$(manager_status firewalld) || return 1
            if [ "$state" = disabled ]; then
                printf 'firewalld is disabled; no active firewalld zones to display.\n'
            else
                firewall-cmd --list-all-zones
            fi
            ;;
    esac
}

rules() {
    local backend output line number rc=0 found=0
    for backend in nftables iptables ip6tables UFW firewalld; do
        printf '\n== %s ==\n' "$backend" || return 1
        if ! available "$backend"; then
            printf 'Not installed.\n' || return 1
            continue
        fi
        found=1
        printf '%-6s | %s\n' 'LINE' 'RUNTIME RULE / NATIVE OUTPUT' || return 1
        printf '%-6s-+-%s\n' '------' '----------------------------' || return 1
        if ! output=$(query_rules "$backend"); then
            error "cannot read $backend rules; check permissions and tool availability"
            printf 'Query failed.\n' || return 1
            rc=1
            continue
        fi
        if [ -z "$output" ]; then
            printf '%-6s | %s\n' '-' '(no output)' || return 1
            continue
        fi
        number=0
        while IFS= read -r line || [ -n "$line" ]; do
            number=$((number + 1))
            printf '%-6s | %s\n' "$number" "$line" || return 1
        done <<<"$output"
    done
    if [ "$found" -eq 0 ]; then
        error 'no supported firewall tools are installed'
        return 1
    fi
    return "$rc"
}

snapshot_dir() {
    local base dir owner mode
    if [ -n "${XDG_STATE_HOME:-}" ]; then
        base=$XDG_STATE_HOME
    elif [ -n "${HOME:-}" ]; then
        base=$HOME/.local/state
    else
        error 'HOME or XDG_STATE_HOME is required'
        return 1
    fi
    case $base in
        /*) ;;
        *)
            error 'state directory must be an absolute path'; return 1
            ;;
    esac
    umask 077
    mkdir -p -- "$base" || return 1
    for dir in "$base/fireman" "$base/fireman/snapshots"; do
        if [ -L "$dir" ]; then
            error "refusing symlink: $dir"; return 1
        fi
        [ -d "$dir" ] || mkdir -m 700 -- "$dir" || return 1
        owner=$(stat -c %u -- "$dir") && mode=$(stat -c %a -- "$dir") || return 1
        if [ "$owner" != "$EUID" ] || [[ ! $mode =~ ^[0-7]{3,4}$ ]] ||
            [ "$((8#$mode & 8#077))" -ne 0 ]; then
            error "snapshot directory must be owned by the current user and private: $dir"
            return 1
        fi
    done
    SNAPSHOT_DIR=$base/fireman/snapshots
}

snapshot() {
    local tmp serial=0 id dir name
    snapshot_dir || return 1
    tmp=$(mktemp "$SNAPSHOT_DIR/.capture.XXXXXXXX") || return 1
    if ! rules >"$tmp"; then
        rm -f -- "$tmp"
        error 'snapshot not saved because a firewall query failed'
        return 1
    fi
    for dir in "$SNAPSHOT_DIR"/*; do
        name=${dir##*/}
        if [[ $name =~ ^[0-9]{10}$ ]]; then
            serial=$((10#$name))
        fi
    done
    serial=$((serial + 1))
    while [ "$serial" -le 9999999999 ]; do
        printf -v id '%010d' "$serial"
        dir=$SNAPSHOT_DIR/$id
        if mkdir -m 700 -- "$dir" 2>/dev/null; then
            if mv -- "$tmp" "$dir/rules.txt"; then
                printf 'Snapshot: %s\n' "$id" || return 1
                return 0
            fi
            rmdir -- "$dir" || error "could not remove incomplete snapshot: $dir"
            break
        fi
        if [ ! -e "$dir" ] && [ ! -L "$dir" ]; then break; fi
        serial=$((serial + 1))
    done
    rm -f -- "$tmp"
    error 'could not save snapshot'
    return 1
}

compare_snapshots() {
    local dir name rc=0 count=0
    local -a files=()
    snapshot_dir || return 2
    for dir in "$SNAPSHOT_DIR"/*; do
        name=${dir##*/}
        [[ $name =~ ^[0-9]{10}$ ]] || continue
        [ ! -L "$dir" ] && [ -f "$dir/rules.txt" ] && [ ! -L "$dir/rules.txt" ] || continue
        files[count]=$dir
        count=$((count + 1))
    done
    if [ "$count" -lt 2 ]; then
        error 'at least two successful snapshots are required'
        return 2
    fi
    local old=${files[count - 2]} new=${files[count - 1]}
    printf 'Comparing %s -> %s\n' "${old##*/}" "${new##*/}"
    if ! command -v diff >/dev/null 2>&1; then
        error 'diff is required to compare snapshots'
        return 2
    fi
    diff -u --label "${old##*/}" --label "${new##*/}" "$old/rules.txt" "$new/rules.txt" || rc=$?
    if [ "$rc" -gt 1 ]; then
        error 'snapshot comparison failed'
        return 2
    fi
    return "$rc"
}

main() {
    local action=${1:-help}
    [ "$#" -le 1 ] || {
        error 'only one command is accepted'; return 2
    }
    case $action in
        help | --help | -h)
            usage; return
            ;;
        --version)
            printf '%s\n' "$VERSION"; return
            ;;
        detect | status | rules | snapshot | diff) ;;
        *)
            error "unknown command: $action"; return 2
            ;;
    esac
    [ "$(uname -s)" = Linux ] || {
        error 'only Linux is supported'; return 3
    }
    case $action in
        detect) detect ;;
        status) status ;;
        rules) rules ;;
        snapshot) snapshot ;;
        diff) compare_snapshots ;;
    esac
}

if [[ ${BASH_SOURCE[0]} = "$0" ]]; then
    main "$@"
fi

#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : htMan.sh
# Description  : Show, enable or disable hyperthreading (SMT)
#
# Author       : Nick Southorn
# Created      : 2015-11-10
# Version      : 2.0.0
# Last Updated : 2026-12-29
#
# =============================================================================
# ENVIRONMENT & DEPENDENCIES
# =============================================================================
# Language     : Bash
# Runtime      : Bash 4.0+
# Platform     : Linux only (reads and writes /sys)
# Dependencies : None
# Permissions  : root for on and off; none for status and --dry-run
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# Uses the kernel's SMT control, /sys/devices/system/cpu/smt/control, where it
# is available (Linux 4.19+ and some vendor kernels). Otherwise, "off" takes all
# but the first thread of each core offline, using thread_siblings_list, and
# "on" brings every offline CPU back online.
#
# Changes last only until the next reboot. To keep hyperthreading off, add
# nosmt to the kernel boot options.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   ./htMan.sh [status|on|off] [options]
#
# Arguments:
#   status                   Show the current state (default; also -S, --status)
#   on                       Enable hyperthreading (also -e, --enable)
#   off                      Disable hyperthreading (also -d, --disable)
#   -n, --dry-run            Show what on or off would change
#   -h, --help               Show help
#
# Examples:
#   ./htMan.sh
#   ./htMan.sh off --dry-run
#   sudo ./htMan.sh off
#   sudo ./htMan.sh on
#
# Input        : Linux /sys files
# Output       : State on stdout, errors on stderr
# Exit Status  : 0 success, 1 failed or not supported, 2 invalid usage
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
# 2.0.0    2026-12-29  Nick Southorn   Use SMT control, detect CPU topology,
#                                      replace checkHT.sh
# 1.0      2015-11-10  Nick Southorn   Initial version
#
# =============================================================================

# Prefix for /sys, so that the script can be tested with sample files.
ROOT=${HTMAN_ROOT-}
CPUS=$ROOT/sys/devices/system/cpu

usage() {
    printf '%s\n' \
        'Usage: htMan.sh [status|on|off] [options]' \
        '' \
        '  status          Show the current state (default; also -S, --status)' \
        '  on              Enable hyperthreading (also -e, --enable)' \
        '  off             Disable hyperthreading (also -d, --disable)' \
        '  -n, --dry-run   Show what on or off would change' \
        '  -h, --help      Show this help' \
        '' \
        'Changes last until reboot. To keep hyperthreading off, add nosmt to the' \
        'kernel boot options.'
}

usage_error() {
    printf 'htMan: %s\n' "$1" >&2
    usage >&2
    exit 2
}

die() {
    printf 'htMan: %s\n' "$1" >&2
    exit 1
}

# Print the first line of a file; fail if it is unreadable or empty.
read_value() {
    local value=''
    { read -r value <"$1"; } 2>/dev/null
    [ -n "$value" ] && printf '%s' "$value"
}

# write_value FILE VALUE DESCRIPTION
write_value() {
    if [ "$dry_run" -eq 1 ]; then
        printf 'Would %s\n' "$3"
        return 0
    fi
    [ -w "$1" ] || die "cannot write to $1; run as root"
    { printf '%s\n' "$2" >"$1"; } 2>/dev/null || die "failed to $3"
}

# The kernel's SMT control value, or nothing if it cannot be used.
smt_control() {
    local value
    value=$(read_value "$CPUS/smt/control") && [ "$value" != notimplemented ] &&
        printf '%s' "$value"
}

# Succeed if any core has more than one thread online.
siblings_online() {
    local file list
    for file in "$CPUS"/cpu[0-9]*/topology/thread_siblings_list; do
        list=$(read_value "$file") && [[ $list == *[,-]* ]] && return 0
    done
    return 1
}

has_offline_cpus() {
    local file
    for file in "$CPUS"/cpu[0-9]*/online; do
        [ "$(read_value "$file")" = 0 ] && return 0
    done
    return 1
}

# Print enabled, disabled, unsupported or unknown.
state() {
    local control active
    control=$(smt_control)
    if [ "$control" = notsupported ]; then
        echo unsupported
    elif [ -n "$control" ] && active=$(read_value "$CPUS/smt/active"); then
        if [ "$active" = 1 ]; then echo enabled; else echo disabled; fi
    elif siblings_online; then
        echo enabled
    elif has_offline_cpus; then
        echo disabled
    else
        # One thread per core and nothing offline: there is nothing to tell
        # hardware without hyperthreading from hyperthreading turned off.
        echo unknown
    fi
}

status() {
    local current control value
    current=$(state)
    case $current in
        unsupported) current='not supported' ;;
        unknown) current='not active (disabled in firmware, or not supported)' ;;
    esac
    printf 'Hyperthreading: %s\n' "$current"
    control=$(smt_control) && printf 'Kernel control: %s\n' "$control"
    value=$(read_value "$CPUS/online") && printf 'Online CPUs:    %s\n' "$value"
    value=$(read_value "$CPUS/offline") || value=none
    printf 'Offline CPUs:   %s\n' "$value"
}

# Fallback for "on": bring back every offline CPU.
online_all() {
    local file cpu
    for file in "$CPUS"/cpu[0-9]*/online; do
        [ "$(read_value "$file")" = 0 ] || continue
        cpu=${file%/online}
        write_value "$file" 1 "turn ${cpu##*/} on"
    done
}

# Fallback for "off": keep only the first thread of each core.
offline_siblings() {
    local dir cpu list
    for dir in "$CPUS"/cpu[0-9]*; do
        cpu=${dir##*/}
        list=$(read_value "$dir/topology/thread_siblings_list") || continue
        [ "${list%%[,-]*}" != "${cpu#cpu}" ] || continue
        [ "$(read_value "$dir/online")" = 1 ] || continue
        write_value "$dir/online" 0 "turn $cpu off"
    done
}

# $1 is "on" or "off".
change() {
    local control
    control=$(smt_control)
    case $control in
        notsupported) die 'this system does not support hyperthreading control' ;;
        forceoff)
            [ "$1" = off ] || die 'hyperthreading is locked off until reboot (forceoff)'
            ;;
        '')
            if [ "$1" = on ]; then online_all; else offline_siblings; fi
            ;;
        *)
            write_value "$CPUS/smt/control" "$1" "write $1 to $CPUS/smt/control"
            # CPUs taken offline one at a time are not restored by the control.
            if [ "$1" = on ] && [ "$dry_run" -eq 0 ] &&
                [ "$(read_value "$CPUS/smt/active")" != 1 ]; then
                online_all
            fi
            ;;
    esac
    [ "$dry_run" -eq 0 ] || return 0

    status
    case $1:$(state) in
        on:enabled | off:disabled | off:unknown) return 0 ;;
    esac
    die "hyperthreading could not be turned $1"
}

main() {
    local action='' new dry_run=0

    while [ "$#" -gt 0 ]; do
        new=''
        case $1 in
            status | -S | --status) new=status ;;
            on | -e | --enable) new=on ;;
            off | -d | --disable) new=off ;;
            -n | --dry-run) dry_run=1 ;;
            -h | --help)
                usage
                return 0
                ;;
            *) usage_error "unknown option: $1" ;;
        esac
        if [ -n "$new" ]; then
            [ -z "$action" ] || [ "$action" = "$new" ] ||
                usage_error "choose only one of status, on or off"
            action=$new
        fi
        shift
    done

    [ -d "$CPUS" ] || die "$CPUS not found; Linux is required"

    case ${action:-status} in
        status) status ;;
        *) change "$action" ;;
    esac
}

main "$@"

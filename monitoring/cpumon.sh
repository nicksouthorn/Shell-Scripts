#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : cpumon.sh
# Description  : Report CPU temperatures and CPU load as CSV
#
# Author       : Nick Southorn
# Created      : 2019-07-30
# Version      : 3.0.0
# Last Updated : 2026-12-29
#
# =============================================================================
# ENVIRONMENT & DEPENDENCIES
# =============================================================================
# Language     : Bash
# Runtime      : Bash 4.0+
# Platform     : Linux only (reads /sys and /proc)
# Dependencies : date, sleep
# Permissions  : None; root is not required
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# Reads CPU temperatures from /sys/class/hwmon and load averages from
# /proc/loadavg. lm-sensors is not needed. Battery and power metrics are
# reported by powermon.sh.
#
# Temperatures are supported for Intel (coretemp), AMD (k10temp, zenpower) and
# chips reporting as cpu_thermal. Virtual machines, including WSL, often expose
# no temperature data.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   ./cpumon.sh -c|-l [options]
#
# Arguments:
#   -c, --cputemp            CPU temperatures
#   -l, --load               Load averages over 1, 5 and 15 minutes
#   -i, --interval SECONDS   Repeat every SECONDS until interrupted
#   -n, --count NUMBER       Stop after NUMBER samples (requires --interval)
#   -H, --no-header          Omit the CSV header row
#   -h, --help               Show help (also -u, --usage)
#
# Examples:
#   ./cpumon.sh --cputemp
#   ./cpumon.sh -c -l
#   ./cpumon.sh -c -i 5 -n 12
#   ./cpumon.sh -l -H >>load.csv
#
# Input        : Linux /sys and /proc files
# Output       : CSV on stdout: sensor,timestamp,value
# Exit Status  : 0 success, 1 requested data unavailable, 2 invalid usage
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
# 3.0.0    2026-12-29  Nick Southorn   Move battery monitoring to powermon.sh
# 2.0.0    2026-12-29  Nick Southorn   Read /sys, add load, interval and checks
# 1.2      2019-07-30  Nick Southorn   Earlier version
#
# =============================================================================

# Prefix for /sys and /proc, so that the script can be tested with sample files.
ROOT=${CPUMON_ROOT-}

usage() {
    printf '%s\n' \
        'Usage: cpumon.sh -c|-l [options]' \
        '' \
        '  -c, --cputemp            CPU temperatures' \
        '  -l, --load               Load averages over 1, 5 and 15 minutes' \
        '  -i, --interval SECONDS   Repeat every SECONDS until interrupted' \
        '  -n, --count NUMBER       Stop after NUMBER samples (requires --interval)' \
        '  -H, --no-header          Omit the CSV header row' \
        '  -h, --help               Show this help (also -u, --usage)'
}

usage_error() {
    printf 'cpumon: %s\n' "$1" >&2
    usage >&2
    exit 2
}

# Print the first line of a file; fail if it is unreadable or empty.
read_value() {
    local value=''
    { read -r value <"$1"; } 2>/dev/null
    [ -n "$value" ] && printf '%s' "$value"
}

row() {
    printf '%s,%s,%s\n' "$1" "$timestamp" "$2"
}

# Convert the millidegrees in file $2 and print a row named $1.
temperature_row() {
    local raw
    raw=$(read_value "$2") || return 1
    row "$1" "$((raw / 1000)).$((raw % 1000 / 100))°C"
}

cputemp() {
    local dir chip input label name prefix i cpu=0 found=1
    local -a cores

    for dir in "$ROOT"/sys/class/hwmon/hwmon*; do
        chip=$(read_value "$dir/name") || continue
        case $chip in
            coretemp | k10temp | zenpower | cpu_thermal) ;;
            *) continue ;;
        esac
        # Core numbers repeat on each processor, so label the second onwards.
        prefix=''
        [ "$cpu" -eq 0 ] || prefix=CPU${cpu}_
        cpu=$((cpu + 1))
        cores=()

        for input in "$dir"/temp*_input; do
            [ -e "$input" ] || continue
            if label=$(read_value "${input%_input}_label"); then
                case $label in
                    'Core '*)
                        # Indexed by core number, which may have gaps.
                        cores[${label#Core }]=$input
                        continue
                        ;;
                    Tctl | Tdie) name=$label ;;
                    Tccd*) name=$label ;;
                    *) continue ;;
                esac
            else
                case $chip in
                    k10temp | zenpower) name=Tctl ;;
                    cpu_thermal) name=CPU ;;
                    *) continue ;;
                esac
            fi
            temperature_row "$prefix$name" "$input" && found=0
        done

        # Array indices expand in numerical order.
        for i in ${cores[@]+"${!cores[@]}"}; do
            temperature_row "${prefix}Core$i" "${cores[i]}" && found=0
        done
    done
    return "$found"
}

load() {
    local one five fifteen
    { read -r one five fifteen _ <"$ROOT/proc/loadavg"; } 2>/dev/null || return 1
    row load1 "$one"
    row load5 "$five"
    row load15 "$fifteen"
}

main() {
    local metric timestamp interval='' count='' header=1 sample=0 status=0
    local warned=' '
    local -a metrics=()

    while [ "$#" -gt 0 ]; do
        case $1 in
            -b | --battery) usage_error 'battery monitoring is now in powermon.sh' ;;
            -c | --cputemp) metrics+=(cputemp) ;;
            -l | --load) metrics+=(load) ;;
            -i | --interval | -n | --count)
                [[ ${2-} =~ ^[1-9][0-9]*$ ]] ||
                    usage_error "$1 requires a positive whole number"
                case $1 in
                    -i | --interval) interval=$2 ;;
                    *) count=$2 ;;
                esac
                shift
                ;;
            -H | --no-header) header=0 ;;
            -h | --help | -u | --usage)
                usage
                return 0
                ;;
            *) usage_error "unknown option: $1" ;;
        esac
        shift
    done

    [ "${#metrics[@]}" -gt 0 ] || usage_error 'choose at least one of -c or -l'
    [ -z "$count" ] || [ -n "$interval" ] || usage_error '--count requires --interval'
    [ -n "$interval" ] || count=1

    [ "$header" -eq 0 ] || printf 'sensor,timestamp,value\n'

    while :; do
        timestamp=$(date +%Y-%m-%dT%H:%M:%S)
        for metric in "${metrics[@]}"; do
            if ! "$metric"; then
                status=1
                # Warn once, not on every sample.
                if [[ $warned != *" $metric "* ]]; then
                    printf 'cpumon: no %s data available\n' "$metric" >&2
                    warned+="$metric "
                fi
            fi
        done
        sample=$((sample + 1))
        [ -n "$count" ] && [ "$sample" -ge "$count" ] && break
        sleep "$interval"
    done
    return "$status"
}

main "$@"

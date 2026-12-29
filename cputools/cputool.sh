#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : cputool.sh
# Description  : Monitor, configure and stress test Linux CPUs
#
# Author       : Nick Southorn
# Created      : 2026-12-29
# Version      : 1.0.0
# Last Updated : 2026-12-29
#
# =============================================================================
# ENVIRONMENT & DEPENDENCIES
# =============================================================================
# Language     : Bash
# Runtime      : Bash 4.3+
# Platform     : Linux only (reads and writes /sys and /proc)
# Dependencies : coreutils; stress-ng is optional and recommended for stress
# Permissions  : root to change settings and to read RAPL power counters
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# info      CPU inventory, frequency limits, governors, turbo and SMT state
# monitor   Use, frequency, temperature, load, power and thermal throttling
# set       Governor, frequency limits, turbo and energy preference
# smt       Show, enable or disable hyperthreading
# save      Save governor, limits, turbo and energy preference to a file
# restore   Restore settings from a saved file
# stress    Load the CPU while monitoring it, then summarise the run
# compare   Stress test under several governors, then restore the settings
#
# A stress test always has a time limit, stops at a maximum temperature, and
# stops its load on Ctrl+C or failure. It will not run without a temperature
# sensor unless --force is given. With stress-ng, calculations are verified;
# without it, a basic load runs and nothing is verified.
#
# Settings last only until the next reboot. Features the hardware or kernel does
# not provide are reported as n/a.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   ./cputool.sh COMMAND [options]
#
# Arguments:
#   info
#   monitor  [-i SECONDS] [-n COUNT] [--log FILE] [--csv]
#   set      [--governor NAME] [--min MHZ] [--max MHZ] [--turbo on|off]
#            [--epp NAME] [--dry-run]
#   smt      [status|on|off] [--dry-run]
#   save     FILE
#   restore  FILE [--dry-run]
#   stress   [--duration TIME] [--threads N] [--max-temp C] [-i SECONDS]
#            [--log FILE] [--force]
#   compare  --governors A,B[,...] [--cooldown SECONDS] [stress options]
#   -h, --help
#
#   TIME is in seconds, or ends in s, m or h. Defaults: --duration 60s,
#   --max-temp 90, --cooldown 30, -i 2 (1 to 10 for stress tests).
#
# Examples:
#   ./cputool.sh info
#   sudo ./cputool.sh monitor -i 1 --log cpu.csv
#   sudo ./cputool.sh set --governor performance --turbo on --dry-run
#   sudo ./cputool.sh stress --duration 5m --max-temp 85 --log run.csv
#   sudo ./cputool.sh compare --governors powersave,performance --duration 2m
#
# Input        : Linux /sys and /proc files
# Output       : Tables on stdout; CSV with --csv or --log
# Exit Status  : 0 success or pass, 1 failure or stopped, 2 invalid usage,
#                130 interrupted
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
# 1.0.0    2026-12-29  Nick Southorn   Initial version
#
# =============================================================================

# Prefix for /sys and /proc, so that the script can be tested with sample files.
ROOT=${CPUTOOL_ROOT-}
SYS=$ROOT/sys
PROC=$ROOT/proc
CPUS=$SYS/devices/system/cpu
CSV_HEADER=label,timestamp,elapsed_s,use_percent,freq_avg_mhz,freq_min_mhz,freq_max_mhz,temp_max_c,load1,power_w,throttle_events

dry_run=0
load_pids=()
work_dir=''
restore_file=''

usage() {
    cat <<'EOF'
Usage: cputool.sh COMMAND [options]

  info
  monitor  [-i SECONDS] [-n COUNT] [--log FILE] [--csv]
  set      [--governor NAME] [--min MHZ] [--max MHZ] [--turbo on|off]
           [--epp NAME] [--dry-run]
  smt      [status|on|off] [--dry-run]
  save     FILE
  restore  FILE [--dry-run]
  stress   [--duration TIME] [--threads N] [--max-temp C] [-i SECONDS]
           [--log FILE] [--force]
  compare  --governors A,B[,...] [--cooldown SECONDS] [stress options]

TIME is in seconds, or ends in s, m or h. Changes last until reboot.
EOF
}

usage_error() {
    printf 'cputool: %s\n' "$1" >&2
    usage >&2
    exit 2
}

err() {
    printf 'cputool: %s\n' "$1" >&2
}

die() {
    err "$1"
    exit 1
}

# get VARIABLE FILE: read the first line of FILE; fail if there is none.
get() {
    local _line=''
    { read -r _line <"$2"; } 2>/dev/null
    printf -v "$1" '%s' "$_line"
    [ -n "$_line" ]
}

cpu_dirs() {
    local dir
    for dir in "$CPUS"/cpu[0-9]*; do
        [ -d "$dir" ] && printf '%s\n' "$dir"
    done | sort -V
}

# Distinct values of one file across all CPUs, space separated.
distinct() {
    local dir value
    for dir in $(cpu_dirs); do
        get value "$dir/$1" && printf '%s\n' "$value"
    done | sort -u | paste -sd ' ' -
}

# Tenths to one decimal place, for example 455 -> 45.5.
tenths() {
    printf '%d.%d' $(($1 / 10)) $(($1 % 10))
}

# ---------------------------------------------------------------------------
# SMT (hyperthreading)
# ---------------------------------------------------------------------------

smt_control() {
    local value
    get value "$CPUS/smt/control" && [ "$value" != notimplemented ] &&
        printf '%s' "$value"
}

# Print enabled, disabled, unsupported or unknown.
smt_state() {
    local control value file
    control=$(smt_control)
    if [ "$control" = notsupported ]; then
        echo unsupported
        return
    fi
    if [ -n "$control" ] && get value "$CPUS/smt/active"; then
        if [ "$value" = 1 ]; then echo enabled; else echo disabled; fi
        return
    fi
    for file in "$CPUS"/cpu[0-9]*/topology/thread_siblings_list; do
        if get value "$file" && [[ $value == *[,-]* ]]; then
            echo enabled
            return
        fi
    done
    for file in "$CPUS"/cpu[0-9]*/online; do
        if get value "$file" && [ "$value" = 0 ]; then
            echo disabled
            return
        fi
    done
    echo unknown
}

smt_status() {
    local state control value
    state=$(smt_state)
    case $state in
        unsupported) state='not supported' ;;
        unknown) state='not active (disabled in firmware, or not supported)' ;;
    esac
    printf 'Hyperthreading: %s\n' "$state"
    control=$(smt_control) && printf 'Kernel control: %s\n' "$control"
    get value "$CPUS/online" && printf 'Online CPUs:    %s\n' "$value"
    get value "$CPUS/offline" || value=none
    printf 'Offline CPUs:   %s\n' "$value"
}

online_all() {
    local file value cpu
    for file in "$CPUS"/cpu[0-9]*/online; do
        get value "$file" && [ "$value" = 0 ] || continue
        cpu=${file%/online}
        apply "$file" 1 "${cpu##*/} online" || return 1
    done
}

# Keep only the first thread of each core.
offline_siblings() {
    local dir cpu list value
    for dir in $(cpu_dirs); do
        cpu=${dir##*/}
        get list "$dir/topology/thread_siblings_list" || continue
        [ "${list%%[,-]*}" != "${cpu#cpu}" ] || continue
        get value "$dir/online" && [ "$value" = 1 ] || continue
        apply "$dir/online" 0 "$cpu online" || return 1
    done
}

cmd_smt() {
    local action=status control value
    while [ "$#" -gt 0 ]; do
        case $1 in
            status | on | off) action=$1 ;;
            --dry-run) dry_run=1 ;;
            *) usage_error "unknown smt option: $1" ;;
        esac
        shift
    done
    if [ "$action" = status ]; then
        smt_status
        return
    fi

    control=$(smt_control)
    case $control in
        notsupported) die 'this system does not support hyperthreading control' ;;
        forceoff)
            [ "$action" = off ] || die 'hyperthreading is locked off until reboot (forceoff)'
            ;;
        '')
            if [ "$action" = on ]; then online_all; else offline_siblings; fi || exit 1
            ;;
        *)
            apply "$CPUS/smt/control" "$action" 'SMT control' || exit 1
            # CPUs taken offline one at a time are not restored by the control.
            if [ "$action" = on ] && [ "$dry_run" -eq 0 ] &&
                get value "$CPUS/smt/active" && [ "$value" != 1 ]; then
                online_all || exit 1
            fi
            ;;
    esac
    [ "$dry_run" -eq 0 ] || return 0

    smt_status
    case $action:$(smt_state) in
        on:enabled | off:disabled | off:unknown) return 0 ;;
    esac
    die "hyperthreading could not be turned $action"
}

# ---------------------------------------------------------------------------
# Inventory
# ---------------------------------------------------------------------------

turbo_state() {
    local value
    if get value "$CPUS/intel_pstate/no_turbo"; then
        if [ "$value" = 0 ]; then echo on; else echo off; fi
    elif get value "$CPUS/cpufreq/boost"; then
        if [ "$value" = 1 ]; then echo on; else echo off; fi
    else
        return 1
    fi
}

# Frequencies in a cpufreq file across all CPUs, as a MHz range.
mhz_range() {
    local value low='' high=''
    for value in $(distinct "cpufreq/$1"); do
        [ -n "$low" ] && [ "$low" -le "$value" ] || low=$value
        [ -n "$high" ] && [ "$high" -ge "$value" ] || high=$value
    done
    [ -n "$low" ] || return 1
    if [ "$low" = "$high" ]; then
        printf '%s MHz' $((low / 1000))
    else
        printf '%s-%s MHz' $((low / 1000)) $((high / 1000))
    fi
}

info_line() {
    printf '%-20s %s\n' "$1:" "${2:-n/a}"
}

cmd_info() {
    local model sockets cores threads=0 dir package core online
    local -A seen_package=() seen_core=()
    [ "$#" -eq 0 ] || usage_error 'info takes no options'

    model=$(sed -n 's/^model name[[:space:]]*: //p' "$PROC/cpuinfo" 2>/dev/null | head -n 1)
    for dir in $(cpu_dirs); do
        threads=$((threads + 1))
        { get package "$dir/topology/physical_package_id" &&
            get core "$dir/topology/core_id"; } || continue
        seen_package[$package]=1
        seen_core["$package:$core"]=1
    done
    sockets=${#seen_package[@]}
    cores=${#seen_core[@]}
    get online "$CPUS/online"

    info_line Model "$model"
    info_line Sockets "$sockets"
    info_line 'Cores (online)' "$cores"
    info_line 'Logical CPUs' "$threads (online: ${online:-n/a})"
    info_line Hyperthreading "$(smt_state)"
    info_line 'Scaling driver' "$(distinct cpufreq/scaling_driver)"
    info_line Governor "$(distinct cpufreq/scaling_governor)"
    info_line 'Available' "$(distinct cpufreq/scaling_available_governors | tr ' ' '\n' | sort -u | paste -sd ' ' -)"
    local low_limit high_limit range=''
    low_limit=$(mhz_range cpuinfo_min_freq) && high_limit=$(mhz_range cpuinfo_max_freq) &&
        range="$low_limit to $high_limit"
    info_line 'Hardware range' "$range"
    info_line 'Allowed minimum' "$(mhz_range scaling_min_freq)"
    info_line 'Allowed maximum' "$(mhz_range scaling_max_freq)"
    info_line Turbo "$(turbo_state)"
    info_line 'Energy preference' "$(distinct cpufreq/energy_performance_preference)"
    info_line 'Available' "$(distinct cpufreq/energy_performance_available_preferences | tr ' ' '\n' | sort -u | paste -sd ' ' -)"
}

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------

# apply FILE VALUE LABEL: write a setting and check that it was accepted.
apply() {
    local current
    get current "$1"
    [ "$current" != "$2" ] || return 0
    if [ "$dry_run" -eq 1 ]; then
        printf 'Would set %s to %s (now %s)\n' "$3" "$2" "${current:-unknown}"
        return 0
    fi
    if [ ! -w "$1" ]; then
        err "cannot set $3; run as root"
        return 1
    fi
    if ! { printf '%s\n' "$2" >"$1"; } 2>/dev/null; then
        err "the kernel rejected $2 for $3"
        return 1
    fi
    get current "$1"
    [ "$current" = "$2" ] || err "$3 is ${current:-unknown} after writing $2"
}

set_turbo() {
    if [ -e "$CPUS/intel_pstate/no_turbo" ]; then
        apply "$CPUS/intel_pstate/no_turbo" "$([ "$1" = on ] && echo 0 || echo 1)" 'no_turbo'
    elif [ -e "$CPUS/cpufreq/boost" ]; then
        apply "$CPUS/cpufreq/boost" "$([ "$1" = on ] && echo 1 || echo 0)" 'boost'
    else
        err 'turbo control is not available'
        return 1
    fi
}

# set_limits CPUDIR MIN_KHZ MAX_KHZ; either value may be empty.
set_limits() {
    local dir=$1 min=$2 max=$3 cpu=${1##*/} current
    local freq=$1/cpufreq
    # The kernel rejects a minimum above the present maximum, so order matters.
    if [ -n "$min" ] && [ -n "$max" ] && get current "$freq/scaling_max_freq" &&
        [ "$min" -gt "$current" ]; then
        apply "$freq/scaling_max_freq" "$max" "$cpu maximum" &&
            apply "$freq/scaling_min_freq" "$min" "$cpu minimum"
        return
    fi
    if [ -n "$min" ]; then
        apply "$dir/cpufreq/scaling_min_freq" "$min" "$cpu minimum" || return 1
    fi
    [ -z "$max" ] || apply "$freq/scaling_max_freq" "$max" "$cpu maximum"
}

# Check that NAME is listed in FILE for every CPU with frequency scaling.
check_listed() {
    local dir list
    for dir in $(cpu_dirs); do
        [ -d "$dir/cpufreq" ] || continue
        get list "$dir/cpufreq/$1" || die "$3 is not available on ${dir##*/}"
        [[ " $list " == *" $2 "* ]] || die "$3 '$2' is not supported; choose from: $list"
    done
}

require_cpufreq() {
    compgen -G "$CPUS/cpu[0-9]*/cpufreq" >/dev/null ||
        die 'frequency scaling is not available on this system'
}

cmd_set() {
    local governor='' min='' max='' turbo='' epp='' dir low high other failed=0

    while [ "$#" -gt 0 ]; do
        case $1 in
            --dry-run) dry_run=1 ;;
            --governor | --min | --max | --turbo | --epp)
                [ -n "${2-}" ] || usage_error "$1 requires a value"
                case $1 in
                    --governor) governor=$2 ;;
                    --min | --max)
                        [[ $2 =~ ^[1-9][0-9]{0,6}$ ]] || usage_error "$1 requires a frequency in MHz"
                        if [ "$1" = --min ]; then min=$(($2 * 1000)); else max=$(($2 * 1000)); fi
                        ;;
                    --turbo)
                        [[ $2 == on || $2 == off ]] || usage_error '--turbo takes on or off'
                        turbo=$2
                        ;;
                    --epp) epp=$2 ;;
                esac
                shift
                ;;
            *) usage_error "unknown set option: $1" ;;
        esac
        shift
    done
    [ -n "$governor$min$max$turbo$epp" ] || usage_error 'set needs at least one setting'
    [ -z "$min" ] || [ -z "$max" ] || [ "$min" -le "$max" ] ||
        usage_error '--min cannot be above --max'

    # Check everything before changing anything.
    [ -z "$governor$min$max$epp" ] || require_cpufreq
    [ -z "$governor" ] || check_listed scaling_available_governors "$governor" governor
    [ -z "$epp" ] || check_listed energy_performance_available_preferences "$epp" 'energy preference'
    if [ -n "$min$max" ]; then
        for dir in $(cpu_dirs); do
            [ -d "$dir/cpufreq" ] || continue
            { get low "$dir/cpufreq/cpuinfo_min_freq" && get high "$dir/cpufreq/cpuinfo_max_freq"; } || continue
            for other in $min $max; do
                [ "$other" -ge "$low" ] && [ "$other" -le "$high" ] ||
                    die "${dir##*/} supports $((low / 1000)) to $((high / 1000)) MHz"
            done
            if [ -n "$min" ] && [ -z "$max" ] && get other "$dir/cpufreq/scaling_max_freq"; then
                [ "$min" -le "$other" ] || die "--min is above the present maximum of $((other / 1000)) MHz"
            fi
            if [ -n "$max" ] && [ -z "$min" ] && get other "$dir/cpufreq/scaling_min_freq"; then
                [ "$max" -ge "$other" ] || die "--max is below the present minimum of $((other / 1000)) MHz"
            fi
        done
    fi

    for dir in $(cpu_dirs); do
        [ -d "$dir/cpufreq" ] || continue
        if [ -n "$governor" ]; then
            apply "$dir/cpufreq/scaling_governor" "$governor" "${dir##*/} governor" || failed=1
        fi
        set_limits "$dir" "$min" "$max" || failed=1
        if [ -n "$epp" ]; then
            apply "$dir/cpufreq/energy_performance_preference" "$epp" "${dir##*/} energy preference" || failed=1
        fi
        [ "$failed" -eq 0 ] || break
    done
    if [ -n "$turbo" ] && [ "$failed" -eq 0 ]; then
        set_turbo "$turbo" || failed=1
    fi
    [ "$failed" -eq 0 ] || die 'not all settings were applied'
    [ "$dry_run" -eq 1 ] || echo 'Settings applied.'
}

# Print the present settings as "target key value" lines.
dump_settings() {
    local dir key file value
    for dir in $(cpu_dirs); do
        for key in governor:scaling_governor min:scaling_min_freq max:scaling_max_freq \
            epp:energy_performance_preference; do
            file=$dir/cpufreq/${key#*:}
            get value "$file" && printf '%s %s %s\n' "${dir##*/}" "${key%:*}" "$value"
        done
    done
    value=$(turbo_state) && printf 'global turbo %s\n' "$value"
}

restore_settings() {
    local target key value dir failed=0
    local -A saved=() listed=()
    local -a targets=()

    # The file is applied as root, so accept only known names and plain values.
    while read -r target key value; do
        [[ $target =~ ^(cpu[0-9]+|global)$ && $key =~ ^(governor|min|max|epp|turbo)$ &&
            $value =~ ^[A-Za-z0-9_-]+$ ]] || {
                err "invalid line in settings file: $target $key $value"
                return 1
            }
        [[ $key != min && $key != max || $value =~ ^[0-9]+$ ]] || {
            err "invalid frequency in settings file: $value"
            return 1
        }
        [ -n "${listed[$target]+x}" ] || targets+=("$target")
        listed[$target]=1
        saved["$target:$key"]=$value
    done <"$1"
    if [ "${#targets[@]}" -eq 0 ]; then
        err 'the settings file is empty'
        return 1
    fi

    for target in "${targets[@]}"; do
        if [ "$target" = global ]; then
            [ -z "${saved["global:turbo"]-}" ] || set_turbo "${saved["global:turbo"]}" || failed=1
            continue
        fi
        dir=$CPUS/$target
        if [ ! -d "$dir/cpufreq" ]; then
            err "$target is offline or has no frequency scaling; skipped"
            failed=1
            continue
        fi
        if [ -n "${saved["$target:governor"]-}" ]; then
            apply "$dir/cpufreq/scaling_governor" "${saved["$target:governor"]}" "$target governor" || failed=1
        fi
        set_limits "$dir" "${saved["$target:min"]-}" "${saved["$target:max"]-}" || failed=1
        if [ -n "${saved["$target:epp"]-}" ]; then
            apply "$dir/cpufreq/energy_performance_preference" "${saved["$target:epp"]}" "$target energy preference" || failed=1
        fi
    done
    return "$failed"
}

cmd_save() {
    local settings
    [ "$#" -eq 1 ] && [[ $1 != -* ]] || usage_error 'save requires a file name'
    require_cpufreq
    settings=$(dump_settings)
    [ -n "$settings" ] || die 'there are no settings to save'
    printf '%s\n' "$settings" >"$1" || die "cannot write $1"
    printf 'Settings saved to %s\n' "$1"
}

cmd_restore() {
    local file=''
    while [ "$#" -gt 0 ]; do
        case $1 in
            --dry-run) dry_run=1 ;;
            -*) usage_error "unknown restore option: $1" ;;
            *) file=$1 ;;
        esac
        shift
    done
    [ -n "$file" ] || usage_error 'restore requires a file name'
    [ -r "$file" ] || die "cannot read $file"
    restore_settings "$file" || die 'not all settings were restored'
    [ "$dry_run" -eq 1 ] || echo 'Settings restored.'
}

# ---------------------------------------------------------------------------
# Sampling
# ---------------------------------------------------------------------------

declare -A prev_total prev_idle prev_energy cpu_use cpu_mhz
temp_names=()
temp_values=()

now_us() {
    if [ -n "${EPOCHREALTIME-}" ]; then
        printf '%s' "${EPOCHREALTIME/[.,]/}"
    else
        printf '%s' $(($(date +%s%N) / 1000))
    fi
}

read_use() {
    local name user nice system idle iowait irq softirq steal rest total
    cpu_use=()
    while read -r name user nice system idle iowait irq softirq steal rest; do
        [[ $name == cpu* ]] || continue
        total=$((user + nice + system + idle + iowait + irq + softirq + steal))
        idle=$((idle + iowait))
        if [ -n "${prev_total[$name]+x}" ] && [ "$total" -gt "${prev_total[$name]}" ]; then
            cpu_use[$name]=$((100 * (total - prev_total[$name] - idle + prev_idle[$name]) / (total - prev_total[$name])))
        fi
        prev_total[$name]=$total
        prev_idle[$name]=$idle
    done <"$PROC/stat"
}

read_mhz() {
    local dir value
    cpu_mhz=()
    for dir in "$CPUS"/cpu[0-9]*; do
        get value "$dir/cpufreq/scaling_cur_freq" && cpu_mhz[${dir##*/}]=$((value / 1000))
    done
}

# Temperatures in tenths of a degree.
read_temps() {
    local dir chip input label value
    temp_names=()
    temp_values=()
    for dir in "$SYS"/class/hwmon/hwmon*; do
        get chip "$dir/name" || continue
        case $chip in
            coretemp | k10temp | zenpower | cpu_thermal) ;;
            *) continue ;;
        esac
        for input in "$dir"/temp*_input; do
            get value "$input" && [[ $value =~ ^[0-9]+$ ]] || continue
            get label "${input%_input}_label" || label=${input##*/}
            temp_names+=("$chip $label")
            temp_values+=($((value / 100)))
        done
    done
}

# Core counters repeat for each thread and package counters for each CPU.
throttle_count() {
    local dir package core value total=0 found=1
    local -A seen=()
    for dir in "$CPUS"/cpu[0-9]*; do
        get package "$dir/topology/physical_package_id" || package=0
        get core "$dir/topology/core_id" || core=${dir##*/}
        if [ -z "${seen["c$package:$core"]+x}" ] && get value "$dir/thermal_throttle/core_throttle_count"; then
            seen["c$package:$core"]=1
            total=$((total + value))
            found=0
        fi
        if [ -z "${seen[p$package]+x}" ] && get value "$dir/thermal_throttle/package_throttle_count"; then
            seen[p$package]=1
            total=$((total + value))
            found=0
        fi
    done
    [ "$found" -eq 0 ] && printf '%s' "$total"
}

# Package power from the RAPL energy counters since the last call, in tenths of
# a watt. Sets "power", which is empty if it cannot be measured.
read_power() {
    local zone name energy range delta now total=0 count=0
    now=$(now_us)
    power=''
    for zone in "$SYS"/class/powercap/intel-rapl:[0-9]*; do
        get name "$zone/name" && [[ $name == package* ]] || continue
        get energy "$zone/energy_uj" || continue
        if [ -n "${prev_energy[$zone]+x}" ]; then
            delta=$((energy - prev_energy[$zone]))
            if [ "$delta" -lt 0 ]; then
                get range "$zone/max_energy_range_uj" || range=0
                delta=$((delta + range))
            fi
            total=$((total + delta))
            count=$((count + 1))
        fi
        prev_energy[$zone]=$energy
    done
    if [ "$count" -gt 0 ] && [ "$now" -gt "$power_time" ]; then
        power=$((total * 10 / (now - power_time)))
    fi
    power_time=$now
}

sample_start() {
    prev_total=()
    prev_idle=()
    prev_energy=()
    power_time=0
    start_seconds=$SECONDS
    throttle_start=$(throttle_count)
    read_use
    read_power
}

# Set the sample variables; values that are unavailable are left empty.
take_sample() {
    local name value total=0 count=0

    read_use
    read_mhz
    read_temps
    read_power
    elapsed=$((SECONDS - start_seconds))
    timestamp=$(date +%Y-%m-%dT%H:%M:%S)
    use=${cpu_use[cpu]-}
    get load "$PROC/loadavg" && load=${load%% *}

    mhz_avg='' mhz_low='' mhz_high=''
    for name in "${!cpu_mhz[@]}"; do
        value=${cpu_mhz[$name]}
        total=$((total + value))
        count=$((count + 1))
        [ -n "$mhz_low" ] && [ "$mhz_low" -le "$value" ] || mhz_low=$value
        [ -n "$mhz_high" ] && [ "$mhz_high" -ge "$value" ] || mhz_high=$value
    done
    [ "$count" -eq 0 ] || mhz_avg=$((total / count))

    temp=''
    for value in "${temp_values[@]}"; do
        [ -n "$temp" ] && [ "$temp" -ge "$value" ] || temp=$value
    done

    throttled=''
    if [ -n "$throttle_start" ] && value=$(throttle_count); then
        throttled=$((value - throttle_start))
    fi
}

csv_row() {
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' "$1" "$timestamp" "$elapsed" "$use" \
        "$mhz_avg" "$mhz_low" "$mhz_high" "${temp:+$(tenths "$temp")}" "$load" \
        "${power:+$(tenths "$power")}" "$throttled"
}

show_table() {
    local i name column=0 degrees=n/a watts=n/a
    [ -z "$temp" ] || degrees="$(tenths "$temp") C"
    [ -z "$power" ] || watts="$(tenths "$power") W"
    [ ! -t 1 ] || printf '\033[H\033[2J'
    printf 'cputool  %s  %ss  %s\n\n' "$timestamp" "$elapsed" "$1"
    printf 'CPU use %s%%   load %s   frequency %s MHz (%s-%s)\n' \
        "${use:-n/a}" "${load:-n/a}" "${mhz_avg:-n/a}" "${mhz_low:-n/a}" "${mhz_high:-n/a}"
    printf 'Temperature %s   package power %s   throttle events %s\n\n' \
        "$degrees" "$watts" "${throttled:-n/a}"
    for name in $(printf '%s\n' "${!cpu_use[@]}" | grep '^cpu[0-9]' | sort -V); do
        printf '%-7s%3s%% %5s MHz   ' "$name" "${cpu_use[$name]}" "${cpu_mhz[$name]-n/a}"
        column=$((column + 1))
        [ $((column % 4)) -ne 0 ] || echo
    done
    [ $((column % 4)) -eq 0 ] || echo
    for i in "${!temp_names[@]}"; do
        printf '%-28s %s C\n' "${temp_names[i]}" "$(tenths "${temp_values[i]}")"
    done
}

open_log() {
    [ -n "$1" ] || return 0
    [ -s "$1" ] || printf '%s\n' "$CSV_HEADER" >"$1" || die "cannot write $1"
    [ -w "$1" ] || die "cannot write $1"
}

positive() {
    [[ $2 =~ ^[1-9][0-9]{0,5}$ ]] || usage_error "$1 requires a positive whole number"
}

cmd_monitor() {
    local interval=2 count=0 log='' csv=0 sample=0

    while [ "$#" -gt 0 ]; do
        case $1 in
            -i | --interval)
                positive "$1" "${2-}"
                interval=$2
                shift
                ;;
            -n | --count)
                positive "$1" "${2-}"
                count=$2
                shift
                ;;
            --log)
                [ -n "${2-}" ] || usage_error '--log requires a file name'
                log=$2
                shift
                ;;
            --csv) csv=1 ;;
            *) usage_error "unknown monitor option: $1" ;;
        esac
        shift
    done

    open_log "$log"
    [ "$csv" -eq 0 ] || printf '%s\n' "$CSV_HEADER"
    sample_start
    while :; do
        sleep "$interval"
        take_sample
        if [ "$csv" -eq 1 ]; then
            csv_row ''
        else
            show_table '(Ctrl+C to stop)'
        fi
        [ -z "$log" ] || csv_row '' >>"$log"
        sample=$((sample + 1))
        [ "$count" -eq 0 ] || [ "$sample" -lt "$count" ] || break
    done
}

# ---------------------------------------------------------------------------
# Stress testing
# ---------------------------------------------------------------------------

stop_load() {
    local pid
    for pid in "${load_pids[@]}"; do
        kill "$pid" 2>/dev/null
    done
    for pid in "${load_pids[@]}"; do
        wait "$pid" 2>/dev/null
    done
    load_pids=()
}

cleanup() {
    stop_load
    if [ -n "$restore_file" ]; then
        if restore_settings "$restore_file"; then
            echo 'Original settings restored.'
        else
            cp "$restore_file" "./cputool-settings.$$" &&
                err "restore failed; settings are in ./cputool-settings.$$"
        fi
        restore_file=''
    fi
    [ -z "$work_dir" ] || rm -rf "$work_dir"
    work_dir=''
}

# Track the minimum, maximum and total of a measurement.
tally() {
    [ -n "$2" ] || return 0
    local key=$1 value=$2
    [ -n "${low[$key]+x}" ] && [ "${low[$key]}" -le "$value" ] || low[$key]=$value
    [ -n "${high[$key]+x}" ] && [ "${high[$key]}" -ge "$value" ] || high[$key]=$value
    sum[$key]=$((${sum[$key]-0} + value))
    num[$key]=$((${num[$key]-0} + 1))
}

# min/avg/max of a tallied measurement; "tenths" as $2 adds the decimal place.
spread() {
    local key=$1 value out=''
    [ -n "${num[$key]+x}" ] || {
        printf 'n/a'
        return
    }
    for value in "${low[$key]}" $((sum[$key] / num[$key])) "${high[$key]}"; do
        [ "${2-}" != tenths ] || value=$(tenths "$value")
        out+=${out:+ / }$value
    done
    printf '%s' "$out"
}

start_load() {
    local threads=$1 duration=$2 i
    # timeout ends the load even if this script is killed outright.
    if command -v stress-ng >/dev/null; then
        load_tool=stress-ng
        timeout -k 5 $((duration + 30)) stress-ng --cpu "$threads" --timeout "${duration}s" \
            --verify --metrics-brief >"$work_dir/load.log" 2>&1 &
        load_pids=($!)
    else
        load_tool=built-in
        for ((i = 0; i < threads; i++)); do
            timeout -k 5 "$duration" sha256sum /dev/zero >/dev/null 2>&1 &
            load_pids+=($!)
        done
    fi
}

# Run one test: LABEL. Uses the stress settings; sets result and summary values.
run_stress() {
    local label=$1 pid value running samples=0 status=0 failed_status=0

    low=() high=() sum=() num=()
    result=''
    read_temps
    if [ "${#temp_values[@]}" -eq 0 ]; then
        [ "$force" -eq 1 ] ||
            die 'no CPU temperature sensor, so the test cannot be stopped if the CPU overheats; use --force to run anyway'
        err 'warning: running without temperature protection'
    fi
    for value in "${temp_values[@]}"; do
        [ "$value" -lt $((max_temp * 10)) ] || die "the CPU is already at or above $max_temp C"
    done

    sample_start
    start_load "$threads" "$duration"
    while :; do
        sleep "$interval"
        take_sample
        running=0
        for pid in "${load_pids[@]}"; do
            kill -0 "$pid" 2>/dev/null && running=1
        done
        # Leave idle readings out of the figures once the load has finished.
        [ "$running" -eq 1 ] || [ "$samples" -eq 0 ] || break
        samples=$((samples + 1))
        tally temp "$temp"
        tally mhz "$mhz_avg"
        tally use "$use"
        tally power "$power"
        show_table "$label: $load_tool, $threads threads, ${duration}s, limit $max_temp C"
        [ -z "$log" ] || csv_row "$label" >>"$log"

        if [ -n "$temp" ] && [ "$temp" -ge $((max_temp * 10)) ]; then
            result="STOPPED: reached $(tenths "$temp") C"
            break
        fi
        if [ -z "$temp" ] && [ "$force" -eq 0 ]; then
            result='STOPPED: the temperature sensor stopped responding'
            break
        fi
        [ "$running" -eq 1 ] && [ "$elapsed" -le $((duration + 30)) ] || break
    done

    if [ -n "$result" ]; then
        stop_load
    else
        for pid in "${load_pids[@]}"; do
            wait "$pid"
            status=$?
            # timeout returns 124 when the built-in load reaches its time limit.
            [ "$load_tool" = built-in ] && [ "$status" -eq 124 ] && status=0
            [ "$status" -eq 0 ] || failed_status=$status
        done
        load_pids=()
        if [ "$failed_status" -ne 0 ]; then
            result="FAIL: $load_tool exited with status $failed_status"
        # SECONDS counts whole seconds, so allow one for rounding.
        elif [ $((elapsed + 1)) -lt "$duration" ]; then
            result="FAIL: the load ended early, after about ${elapsed}s"
        elif [ "$load_tool" = built-in ]; then
            result='PASS (calculations not verified; install stress-ng)'
        else
            result=PASS
        fi
    fi

    throughput=''
    if [ "$load_tool" = stress-ng ]; then
        throughput=$(awk '/stress-ng:/ { for (i = 1; i < NF - 4; i++) if ($i == "cpu") { print $(i + 5); exit } }' "$work_dir/load.log")
        [[ $result != FAIL* ]] || tail -n 10 "$work_dir/load.log" >&2
    fi

    printf '\n--- %s summary (min / avg / max) ---\n' "$label"
    printf 'Temperature C:    %s\n' "$(spread temp tenths)"
    printf 'Frequency MHz:    %s\n' "$(spread mhz)"
    printf 'CPU use %%:        %s\n' "$(spread use)"
    printf 'Package power W:  %s\n' "$(spread power tenths)"
    printf 'Throttle events:  %s\n' "${throttled:-n/a}"
    printf 'Bogo ops/s:       %s\n' "${throughput:-n/a}"
    printf 'Result:           %s\n' "$result"
}

# Options shared by stress and compare.
stress_options() {
    local value unit
    duration=60 max_temp=90 interval=2 log='' force=0 cooldown=30 governors=''
    threads=$(nproc)
    while [ "$#" -gt 0 ]; do
        case $1 in
            --force) force=1 ;;
            --duration)
                [[ ${2-} =~ ^([1-9][0-9]{0,5})([smh]?)$ ]] || usage_error '--duration needs a time such as 90, 90s, 5m or 1h'
                value=${BASH_REMATCH[1]} unit=${BASH_REMATCH[2]}
                case $unit in
                    m) duration=$((value * 60)) ;;
                    h) duration=$((value * 3600)) ;;
                    *) duration=$value ;;
                esac
                shift
                ;;
            --threads | --max-temp | -i | --interval | --cooldown)
                positive "$1" "${2-}"
                case $1 in
                    --threads) threads=$2 ;;
                    --max-temp) max_temp=$2 ;;
                    --cooldown) cooldown=$2 ;;
                    *) interval=$2 ;;
                esac
                shift
                ;;
            --log | --governors)
                [ -n "${2-}" ] || usage_error "$1 requires a value"
                if [ "$1" = --log ]; then log=$2; else governors=$2; fi
                shift
                ;;
            *) usage_error "unknown option: $1" ;;
        esac
        shift
    done
    [ "$interval" -le 10 ] || usage_error 'stress tests need an interval of 1 to 10 seconds'
    [ "$max_temp" -ge 40 ] && [ "$max_temp" -le 110 ] || usage_error '--max-temp must be from 40 to 110'
}

prepare_stress() {
    command -v timeout >/dev/null || die 'the timeout command is required'
    open_log "$log"
    work_dir=$(mktemp -d) || die 'cannot create a temporary directory'
    trap cleanup EXIT
    trap 'echo; err interrupted; exit 130' INT TERM HUP
}

cmd_stress() {
    declare -A low high sum num
    stress_options "$@"
    [ -z "$governors" ] || usage_error '--governors is only for compare'
    prepare_stress
    run_stress stress
    [[ $result == PASS* ]]
}

cmd_compare() {
    declare -A low high sum num
    local governor dir status=0 first=1
    local -a list=() rows=()

    stress_options "$@"
    IFS=, read -r -a list <<<"$governors"
    [ "${#list[@]}" -ge 2 ] || usage_error 'compare needs --governors with at least two names'
    require_cpufreq
    for governor in "${list[@]}"; do
        check_listed scaling_available_governors "$governor" governor
    done
    for dir in "$CPUS"/cpu[0-9]*/cpufreq/scaling_governor; do
        [ -w "$dir" ] || die 'compare changes the governor; run as root'
    done

    prepare_stress
    dump_settings >"$work_dir/original"
    restore_file=$work_dir/original

    for governor in "${list[@]}"; do
        if [ "$first" -eq 0 ]; then
            printf '\nCooling down for %ss...\n' "$cooldown"
            sleep "$cooldown"
        fi
        first=0
        for dir in "$CPUS"/cpu[0-9]*/cpufreq; do
            apply "$dir/scaling_governor" "$governor" governor || die "cannot select $governor"
        done
        run_stress "$governor"
        rows+=("$(printf '%-14s %-18s %-20s %-18s %-10s %-12s %s' "$governor" \
            "$(spread temp tenths)" "$(spread mhz)" "$(spread power tenths)" \
            "${throttled:-n/a}" "${throughput:-n/a}" "${result%%[ :]*}")")
        [[ $result == PASS* ]] || status=1
        # Do not carry on testing a system that has just overheated.
        [[ $result != STOPPED* ]] || break
    done

    printf '\n%-14s %-18s %-20s %-18s %-10s %-12s %s\n' governor 'temp C' 'MHz' 'power W' throttled 'bogo ops/s' result
    printf '%s\n' "${rows[@]}"
    return "$status"
}

main() {
    local command=${1-}
    [ "$#" -eq 0 ] || shift
    case $command in
        -h | --help | help)
            usage
            return
            ;;
        '') usage_error 'a command is required' ;;
    esac
    [ -d "$CPUS" ] || die "$CPUS not found; Linux is required"
    case $command in
        info | monitor | set | smt | save | restore | stress | compare) "cmd_$command" "$@" ;;
        *) usage_error "unknown command: $command" ;;
    esac
}

main "$@"

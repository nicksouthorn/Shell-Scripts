#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : powermon.sh
# Description  : Report battery health, state of charge and power metrics as CSV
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
# Runtime      : Bash 4.0+
# Platform     : Linux only (reads /sys)
# Dependencies : date, sleep
# Permissions  : None; root is needed only for Intel/AMD RAPL energy counters
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# Reports whatever the kernel exposes in three sections:
#
#   battery  State of charge, status, health, energy or charge, power, voltage,
#            current, temperature, cycle count, time remaining, charge limits
#            and model details for each battery or UPS
#   adapter  Online state, voltage and current of mains and USB power supplies
#   system   Platform power profile, hardware power sensors and RAPL power
#
# health_percent is the full capacity as a percentage of the design capacity.
# time_to_empty and time_to_full come from the driver, or are estimated from the
# present power draw. RAPL power is measured over about one second.
#
# Values that the hardware or driver does not provide are left out. Batteries in
# peripherals are ignored.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   ./powermon.sh [options]
#
# Arguments:
#   -b, --battery            Battery metrics
#   -a, --adapter            Power adapter metrics
#   -s, --system             System power metrics
#   -i, --interval SECONDS   Repeat every SECONDS until interrupted
#   -n, --count NUMBER       Stop after NUMBER samples (requires --interval)
#   -H, --no-header          Omit the CSV header row
#   -h, --help               Show help
#
#   With none of -b, -a or -s, all sections are reported.
#
# Examples:
#   ./powermon.sh
#   ./powermon.sh --battery
#   ./powermon.sh -b -i 60 -H >>battery.csv
#   sudo ./powermon.sh --system
#
# Input        : Linux /sys files
# Output       : CSV on stdout: source,metric,timestamp,value,unit
# Exit Status  : 0 success, 1 requested data unavailable, 2 invalid usage
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
# 1.0.0    2026-12-29  Nick Southorn   Split from cpumon.sh and extended
#
# =============================================================================

# Prefix for /sys, so that the script can be tested with sample files.
ROOT=${POWERMON_ROOT-}

usage() {
    printf '%s\n' \
        'Usage: powermon.sh [options]' \
        '' \
        '  -b, --battery            Battery metrics' \
        '  -a, --adapter            Power adapter metrics' \
        '  -s, --system             System power metrics' \
        '  -i, --interval SECONDS   Repeat every SECONDS until interrupted' \
        '  -n, --count NUMBER       Stop after NUMBER samples (requires --interval)' \
        '  -H, --no-header          Omit the CSV header row' \
        '  -h, --help               Show this help' \
        '' \
        'With none of -b, -a or -s, all sections are reported.'
}

usage_error() {
    printf 'powermon: %s\n' "$1" >&2
    usage >&2
    exit 2
}

# Print the first line of a file; fail if it is unreadable or empty.
read_value() {
    local value=''
    { read -r value <"$1"; } 2>/dev/null
    [ -n "$value" ] && printf '%s' "$value"
}

# As read_value, but only for whole numbers.
read_number() {
    local value
    value=$(read_value "$1") && [[ $value =~ ^-?[0-9]+$ ]] && printf '%s' "$value"
}

# row SOURCE METRIC VALUE [UNIT]
row() {
    local value=$3
    if [[ $value == *[,\"]* ]]; then
        value=\"${value//\"/\"\"}\"
    fi
    printf '%s,%s,%s,%s,%s\n' "$1" "$2" "$timestamp" "$value" "${4-}"
    rows=$((rows + 1))
}

# scaled SOURCE METRIC RAW DIVISOR UNIT: print RAW / DIVISOR to two places.
scaled() {
    local raw=$3 sign=''
    [ -n "$raw" ] || return 0
    if [ "$raw" -lt 0 ]; then
        sign=-
        raw=$((-raw))
    fi
    row "$1" "$2" "$(printf '%s%d.%02d' "$sign" $((raw / $4)) $((raw % $4 * 100 / $4)))" "$5"
}

# text SOURCE METRIC FILE: report a file's contents unchanged.
text() {
    local value
    value=$(read_value "$3") && [ "$value" != Unknown ] && row "$1" "$2" "$value"
}

battery_report() {
    local dir=$1 name=${1##*/}
    local status value power voltage current kind unit now full design
    local seconds target metric

    value=$(read_number "$dir/present") && row "$name" present "$value"
    [ "$value" = 0 ] && return 0

    status=$(read_value "$dir/status")
    text "$name" status "$dir/status"
    value=$(read_number "$dir/capacity") && row "$name" state_of_charge "$value" %
    text "$name" capacity_level "$dir/capacity_level"
    text "$name" health "$dir/health"

    voltage=$(read_number "$dir/voltage_now")
    current=$(read_number "$dir/current_now")
    power=$(read_number "$dir/power_now")
    # Some drivers report only current; microamps x microvolts / 1e6 = microwatts.
    if [ -z "$power" ] && [ -n "$current" ] && [ -n "$voltage" ]; then
        power=$((current * voltage / 1000000))
    fi

    # Drivers report either energy (uWh) or charge (uAh).
    for kind in energy charge; do
        unit=Wh
        [ "$kind" = energy ] || unit=Ah
        now=$(read_number "$dir/${kind}_now")
        full=$(read_number "$dir/${kind}_full")
        design=$(read_number "$dir/${kind}_full_design")
        [ -n "$now$full$design" ] || continue
        scaled "$name" "${kind}_now" "$now" 1000000 "$unit"
        scaled "$name" "${kind}_full" "$full" 1000000 "$unit"
        scaled "$name" "${kind}_full_design" "$design" 1000000 "$unit"
        if [ -n "$full" ] && [ "${design:-0}" -gt 0 ]; then
            scaled "$name" health_percent "$((full * 100))" "$design" %
        fi
        break
    done

    scaled "$name" power "$power" 1000000 W
    scaled "$name" voltage "$voltage" 1000000 V
    value=$(read_number "$dir/voltage_min_design") &&
        scaled "$name" voltage_min_design "$value" 1000000 V
    scaled "$name" current "$current" 1000000 A
    value=$(read_number "$dir/temp") && scaled "$name" temperature "$value" 10 °C
    # A negative count means that the driver does not track cycles.
    value=$(read_number "$dir/cycle_count") && [ "$value" -ge 0 ] &&
        row "$name" cycle_count "$value"

    case $status in
        Discharging) metric=time_to_empty target=0 ;;
        Charging) metric=time_to_full target=${full-} ;;
        *) metric='' ;;
    esac
    if [ -n "$metric" ]; then
        if seconds=$(read_number "$dir/${metric}_now"); then
            row "$name" "$metric" "$((seconds / 60))" min
        else
            # uWh / uW and uAh / uA both give hours. Signs vary between drivers.
            value=$power
            [ "$kind" = energy ] || value=$current
            value=${value#-}
            if [ -n "$now" ] && [ -n "$target" ] && [ "${value:-0}" -gt 0 ]; then
                seconds=$((target - now))
                row "$name" "$metric" "$((${seconds#-} * 60 / value))" min
            fi
        fi
    fi

    for metric in charge_control_start_threshold charge_control_end_threshold; do
        value=$(read_number "$dir/$metric") && row "$name" "$metric" "$value" %
    done
    for metric in technology manufacturer model_name; do
        text "$name" "$metric" "$dir/$metric"
    done
}

adapter_report() {
    local dir=$1 name=${1##*/} value metric

    value=$(read_number "$dir/online") && row "$name" online "$value"
    text "$name" type "$dir/type"
    text "$name" usb_type "$dir/usb_type"
    for metric in voltage_now voltage_max; do
        value=$(read_number "$dir/$metric") &&
            scaled "$name" "$metric" "$value" 1000000 V
    done
    for metric in current_now current_max; do
        value=$(read_number "$dir/$metric") &&
            scaled "$name" "$metric" "$value" 1000000 A
    done
}

# $1 is "battery" or "adapter".
supplies() {
    local dir type scope start=$rows
    for dir in "$ROOT"/sys/class/power_supply/*; do
        type=$(read_value "$dir/type") || continue
        scope=$(read_value "$dir/scope") && [ "$scope" = Device ] && continue
        case $type in
            Battery | UPS)
                [ "$1" = battery ] && battery_report "$dir"
                ;;
            *)
                [ "$1" = adapter ] && adapter_report "$dir"
                ;;
        esac
    done
    [ "$rows" -gt "$start" ]
}

battery() {
    supplies battery
}

adapter() {
    supplies adapter
}

rapl() {
    local zone name value i denied=0
    local -a zones=() before=()

    for zone in "$ROOT"/sys/class/powercap/*-rapl:*; do
        [ -e "$zone/energy_uj" ] || continue
        if value=$(read_number "$zone/energy_uj"); then
            zones+=("$zone")
            before+=("$value")
        else
            denied=1
        fi
    done
    if [ "$denied" -eq 1 ] && [[ $warned != *' rapl '* ]]; then
        printf 'powermon: RAPL energy counters need root\n' >&2
        warned+='rapl '
    fi
    [ "${#zones[@]}" -gt 0 ] || return 0

    sleep 1
    for i in "${!zones[@]}"; do
        zone=${zones[i]}
        name=$(read_value "$zone/name") || name=${zone##*/}
        local after range delta
        after=$(read_number "$zone/energy_uj") || continue
        delta=$((after - before[i]))
        # The counter wraps to zero at max_energy_range_uj.
        if [ "$delta" -lt 0 ]; then
            range=$(read_number "$zone/max_energy_range_uj") || continue
            delta=$((delta + range))
        fi
        scaled "${zone##*/}_$name" power "$delta" 1000000 W
    done
}

system() {
    local dir chip input label metric value start=$rows

    value=$(read_value "$ROOT/sys/firmware/acpi/platform_profile") &&
        row platform power_profile "$value"

    for dir in "$ROOT"/sys/class/hwmon/hwmon*; do
        chip=$(read_value "$dir/name") || continue
        # Battery sensors are already covered by the battery section.
        [[ $chip == BAT* ]] && continue
        for input in "$dir"/power*_input "$dir"/power*_average; do
            value=$(read_number "$input") || continue
            metric=${input##*/}
            label=$(read_value "${input%_*}_label") && metric=${label// /_}_${metric#*_}
            scaled "${chip}_${dir##*/}" "$metric" "$value" 1000000 W
        done
    done

    rapl
    [ "$rows" -gt "$start" ]
}

main() {
    local section timestamp interval='' count='' header=1 sample=0 status=0
    local rows=0 warned=' ' explicit=1
    local -a sections=()

    while [ "$#" -gt 0 ]; do
        case $1 in
            -b | --battery) sections+=(battery) ;;
            -a | --adapter) sections+=(adapter) ;;
            -s | --system) sections+=(system) ;;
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
            -h | --help)
                usage
                return 0
                ;;
            *) usage_error "unknown option: $1" ;;
        esac
        shift
    done

    [ -z "$count" ] || [ -n "$interval" ] || usage_error '--count requires --interval'
    [ -n "$interval" ] || count=1
    if [ "${#sections[@]}" -eq 0 ]; then
        sections=(battery adapter system)
        explicit=0
    fi

    [ "$header" -eq 0 ] || printf 'source,metric,timestamp,value,unit\n'

    while :; do
        timestamp=$(date +%Y-%m-%dT%H:%M:%S)
        for section in "${sections[@]}"; do
            # A section that was not asked for by name may be absent.
            if ! "$section" && [ "$explicit" -eq 1 ]; then
                status=1
                if [[ $warned != *" $section "* ]]; then
                    printf 'powermon: no %s data available\n' "$section" >&2
                    warned+="$section "
                fi
            fi
        done
        sample=$((sample + 1))
        [ -n "$count" ] && [ "$sample" -ge "$count" ] && break
        sleep "$interval"
    done

    if [ "$rows" -eq 0 ] && [ "$explicit" -eq 0 ]; then
        printf 'powermon: no power data available\n' >&2
        status=1
    fi
    return "$status"
}

main "$@"

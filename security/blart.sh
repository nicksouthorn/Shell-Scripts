#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : blart.sh
# Description  : Audit and harden the security settings of a Linux system
#
# Author       : Nick Southorn
# Created      : 2026-12-29
# Version      : 1.2.0
# Last Updated : 2026-12-29
#
# =============================================================================
# ENVIRONMENT & DEPENDENCIES
# =============================================================================
# Language     : Bash
# Runtime      : Bash 4.2+ (not sh)
# Platform     : Linux distributions of these families, detected from os-release:
#                  RHEL   : RHEL, CentOS, Rocky, AlmaLinux, Oracle, Fedora
#                  SUSE   : SLES, openSUSE Leap and Tumbleweed
#                  Debian : Debian, Ubuntu and their derivatives
#                  Arch   : Arch and its derivatives
# Dependencies : GNU coreutils and find, awk, grep, sed; where present: sshd,
#                systemctl or pgrep, sysctl, ufw or firewalld, iptables or nft,
#                fail2ban, usermod, rpm, dpkg-query or pacman, logger
# Permissions  : root for harden and for a complete audit
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# The audit changes nothing apart from writing its log. It checks the SSH
# server, firewall, accounts, /etc/shadow, fail2ban, unnecessary services,
# kernel network settings, world-writable files, SUID files and orphaned files.
#
# The harden command runs the audit and then offers to fix what it found, one
# change at a time. Edited files are first copied to /var/backups/blart.
# Files found by the file system scan and extra UID 0 accounts are reported
# only and must be reviewed by hand.
#
# The stig profile adds checks taken from the DISA RHEL 10 STIG (V1R1): package
# signatures, insecure packages, SSH, kernel and network settings, and file
# ownership. Harden does not fix them. Some of its values are stricter than the
# standard checks (for example /etc/shadow mode 0000), so both can be reported.
# This is a subset of the STIG and does not prove compliance.
#
# To avoid locking you out, root login and password login are disabled only
# when a non-root administrator (sudo, wheel or admin group) has an SSH key,
# unless --force is given. A new sshd configuration is tested before it is
# installed. Keep your current session open and test a new login afterwards.
#
# Where the SSH configuration is in /usr/etc (some SUSE releases), changes go
# into /etc/ssh/sshd_config.d/00-blart.conf.
#
# Unsupported systems are refused. --allow-unsupported runs the read-only audit
# on another Linux distribution; harden is never run there.
#
# Logging: each run records who ran it, the arguments, the system, every
# finding, each approval and change with its outcome, and the exit status. The
# log is /var/log/blart/blart.log for root, otherwise
# ~/.local/state/blart/blart.log. It is readable by its owner only and is moved
# to blart.log.1 above 5 MB. Start, changes, errors and end also go to the
# system log. Harden will not make changes if the log cannot be written, unless
# --no-log is given. A local log can be altered by root; forward the system log
# to another server if you need tamper resistance.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   ./blart.sh [audit|harden] [options]
#
# Arguments:
#   audit                 Report only (default)
#   harden                Report, then fix with confirmation
#   -p, --profile stig    Add RHEL 10 STIG checks (report only)
#   -r, --report FILE     Also write the report to FILE
#   -m, --max N           Files listed per scan category (default: 20, 0: all)
#   --no-scan             Skip the file system scan
#   -n, --dry-run         harden: show the changes without making them
#   -y, --yes             harden: apply every change without asking
#   --force               harden: ignore the lock-out and container safeguards
#   --log FILE            Write the activity log to FILE
#   --no-log              Do not write a log file
#   --no-syslog           Do not send events to the system log
#   --allow-unsupported   audit: run on an unsupported distribution
#   -h, --help            Show help
#
# Environment:
#   NO_COLOR      Disable coloured output
#   BLART_ROOT    Read and write files under this directory, for testing
#
# Examples:
#   sudo ./blart.sh
#   sudo ./blart.sh audit --report audit.txt --max 0
#   sudo ./blart.sh --profile stig
#   sudo ./blart.sh harden --dry-run
#   sudo ./blart.sh harden
#
# Input        : System configuration and state
# Output       : Console report, activity log and optional report file
# Exit Status  : 0 no failures (harden: all changes succeeded)
#                1 failures found (harden: a change failed)
#                2 invalid usage or error
#                3 unsupported system or shell
#                130 interrupted
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
# 1.0.0    2026-12-29  Nick Southorn   Initial release
# 1.1.0    2026-12-29  Nick Southorn   Add the RHEL 10 STIG audit profile
# 1.2.0    2026-12-29  Nick Southorn   Support RHEL, SUSE, Debian and Arch
#                                      families, refuse unsupported systems and
#                                      add activity logging
#
# =============================================================================

# These checks come first and use only syntax that any shell understands.
if [ -z "${BASH_VERSION-}" ]; then
    echo 'blart: unsupported shell: run this script with bash, not sh' >&2
    exit 3
fi
case :${SHELLOPTS-}: in
    *:posix:*)
        echo 'blart: unsupported shell mode: run this script with bash, not sh' >&2
        exit 3
        ;;
esac
if [ "${BASH_VERSINFO:-0}" -lt 4 ] ||
    { [ "${BASH_VERSINFO:-0}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 2 ]; }; then
    echo "blart: unsupported bash $BASH_VERSION: version 4.2 or later is required" >&2
    exit 3
fi

set -uo pipefail
export LC_ALL=C
# Administration tools are often missing from a normal user's PATH.
PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin

VERSION=1.2.0
LOG_MAX_BYTES=5242880

ROOT=${BLART_ROOT-}
SSHD_CONFIG=$ROOT/etc/ssh/sshd_config
# Some SUSE releases ship the configuration here and leave /etc for overrides.
SSHD_VENDOR=$ROOT/usr/etc/ssh/sshd_config
SSHD_DROPIN=$ROOT/etc/ssh/sshd_config.d/00-blart.conf
SYSCTL_FILE=$ROOT/etc/sysctl.d/99-blart.conf

# key | wanted value | name shown in the report | OpenSSH default
SSH_SETTINGS=(
    'PermitRootLogin|no|Root login|prohibit-password'
    'PasswordAuthentication|no|Password authentication|yes'
    'PermitEmptyPasswords|no|Empty passwords|no'
    'X11Forwarding|no|X11 forwarding|no'
    'MaxAuthTries|3|Maximum authentication tries|6'
    'ClientAliveInterval|300|Client alive interval|0'
    'ClientAliveCountMax|2|Client alive count|3'
    'Protocol|2|SSH protocol|2'
    'AllowAgentForwarding|no|Agent forwarding|yes'
    'AllowTcpForwarding|no|TCP forwarding|yes'
)

SERVICES=(
    avahi-daemon cups cups-browsed rpcbind bluetooth ModemManager
    nfs-server smbd smb nmbd nmb vsftpd proftpd pure-ftpd telnet inetd xinetd
    openbsd-inetd tftp tftpd tftpd-hpa rsync rsyncd snmpd slapd named bind9
    dovecot squid isc-dhcp-server dhcpd dhcpd4 xrdp
)

REDIRECT_KEYS=(
    net.ipv4.conf.all.accept_redirects
    net.ipv4.conf.default.accept_redirects
    net.ipv4.conf.all.secure_redirects
    net.ipv4.conf.default.secure_redirects
    net.ipv4.conf.all.send_redirects
    net.ipv4.conf.default.send_redirects
    net.ipv6.conf.all.accept_redirects
    net.ipv6.conf.default.accept_redirects
)

FORWARD_KEYS=(net.ipv4.ip_forward net.ipv6.conf.all.forwarding)

# key | wanted value | OpenSSH default
STIG_SSH_SETTINGS=(
    'GSSAPIAuthentication|no|no'
    'KerberosAuthentication|no|no'
    'HostbasedAuthentication|no|no'
    'IgnoreRhosts|yes|yes'
    'IgnoreUserKnownHosts|yes|no'
    'PermitUserEnvironment|no|no'
    'PubkeyAuthentication|yes|yes'
    'StrictModes|yes|yes'
    'UsePAM|yes|no'
    'PrintLastLog|yes|yes'
    'X11UseLocalhost|yes|yes'
    'ClientAliveCountMax|1|3'
    'RekeyLimit|1G 1h|0 0'
    'Banner|a banner file|none'
    'LogLevel|VERBOSE|INFO'
)

STIG_KERNEL=(
    'kernel.randomize_va_space|=|2'
    'kernel.dmesg_restrict|=|1'
    'kernel.kptr_restrict|>=|1'
    'kernel.perf_event_paranoid|>=|2'
    'kernel.yama.ptrace_scope|>=|1'
    'kernel.unprivileged_bpf_disabled|=|1'
    'net.core.bpf_jit_harden|=|2'
    'fs.protected_hardlinks|=|1'
    'fs.protected_symlinks|=|1'
    'kernel.core_pattern|=||/bin/false'
    'net.ipv4.tcp_syncookies|=|1'
)

STIG_NETWORK=(
    'net.ipv4.conf.all.accept_source_route|=|0'
    'net.ipv4.conf.default.accept_source_route|=|0'
    'net.ipv6.conf.all.accept_source_route|=|0'
    'net.ipv6.conf.default.accept_source_route|=|0'
    'net.ipv4.conf.all.rp_filter|=|1'
    'net.ipv4.conf.default.rp_filter|=|1'
    'net.ipv4.conf.all.log_martians|=|1'
    'net.ipv4.conf.default.log_martians|=|1'
    'net.ipv4.icmp_echo_ignore_broadcasts|=|1'
    'net.ipv4.icmp_ignore_bogus_error_responses|=|1'
    'net.ipv6.conf.all.accept_ra|=|0'
    'net.ipv6.conf.default.accept_ra|=|0'
)

BANNED_PACKAGES=(
    telnet-server telnetd telnetd-ssl inetutils-telnetd
    tftp tftp-hpa tftp-server tftpd tftpd-hpa atftpd
    vsftpd proftpd proftpd-basic proftpd-core pure-ftpd
)

command_name=audit
profile=''
ssh_settings=''
report=''
max_list=20
scan=1
dry_run=0
assume_yes=0
force=0
allow_unsupported=0

os_id=''
os_name=''
family=''

log_wanted=1
log_path=''
log_file=''
use_syslog=1
run_id=''
completed=0
change_errors=0

passes=0
failures=0
warnings=0
skipped=0

# Findings that harden acts on.
ssh_changes=()
ssh_ports=()
empty_users=()
running_services=()
forward_on=()
redirect_on=()
shadow_loose=0
firewall_on=unknown
fail2ban_on=1
backup_dir=''
temp_files=()

usage() {
    printf '%s\n' \
        "Usage: ${0##*/} [audit|harden] [options]" \
        '' \
        '  audit                 Report only (default)' \
        '  harden                Report, then fix with confirmation' \
        '  -p, --profile stig    Add RHEL 10 STIG checks (report only)' \
        '  -r, --report FILE     Also write the report to FILE' \
        '  -m, --max N           Files listed per category (default: 20, 0: all)' \
        '  --no-scan             Skip the file system scan' \
        '  -n, --dry-run         harden: show changes without making them' \
        '  -y, --yes             harden: apply every change without asking' \
        '  --force               harden: ignore lock-out and container safeguards' \
        '  --log FILE            Write the activity log to FILE' \
        '  --no-log              Do not write a log file' \
        '  --no-syslog           Do not send events to the system log' \
        '  --allow-unsupported   audit: run on an unsupported distribution' \
        '  -h, --help            Show this help'
}

# --- Logging and error handling ----------------------------------------------

# log LEVEL MESSAGE. Changes, errors and the start and end of a run also go to
# the system log.
log() {
    local level=$1 message=${2//[[:cntrl:]]/?}
    [ -z "$log_file" ] ||
        printf '%s run=%s %-6s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$run_id" "$level" \
            "$message" >>"$log_file"
    case $level in
        START | CHANGE | ERROR | END)
            if [ -n "$run_id" ] && [ "$use_syslog" -eq 1 ] && have logger; then
                logger -t blart -p auth.notice -- "run=$run_id $level $message" 2>/dev/null
            fi
            ;;
    esac
}

# die MESSAGE [STATUS]
die() {
    printf 'blart: %s\n' "$1" >&2
    log ERROR "$1"
    # Refusals that happen before the log is open are still recorded.
    if [ "${2:-2}" -eq 3 ] && [ -z "$run_id" ] && [ "$use_syslog" -eq 1 ] &&
        command -v logger >/dev/null 2>&1; then
        logger -t blart -p auth.notice -- "ERROR uid=$EUID $1" 2>/dev/null
    fi
    exit "${2:-2}"
}

init_log() {
    local directory size

    run_id=$(date +%Y%m%dT%H%M%S)-$$
    [ "$log_wanted" -eq 1 ] || return 0
    if [ -z "$log_path" ]; then
        if is_root; then
            log_path=$ROOT/var/log/blart/blart.log
        elif [ -n "${XDG_STATE_HOME-}${HOME-}" ]; then
            log_path=${XDG_STATE_HOME:-${HOME-}/.local/state}/blart/blart.log
        else
            return 1
        fi
    fi
    directory=.
    [[ $log_path != */* ]] || directory=${log_path%/*}

    [ ! -L "$log_path" ] || return 1
    (umask 077 && mkdir -p -- "${directory:-/}" && : >>"$log_path") 2>/dev/null || return 1
    [ -f "$log_path" ] || return 1
    size=$(stat -c %s -- "$log_path" 2>/dev/null) || size=0
    if [ "$size" -gt "$LOG_MAX_BYTES" ]; then
        mv -f -- "$log_path" "$log_path.1" || return 1
        (umask 077 && : >"$log_path") || return 1
    fi
    chmod 600 -- "$log_path" || return 1
    log_file=$log_path
}

cleanup() {
    [ "${#temp_files[@]}" -eq 0 ] || rm -f -- "${temp_files[@]}"
}

on_exit() {
    local status=$?
    cleanup
    # Anything that stops the script early must not look like an audit result.
    if [ "$completed" -eq 0 ] && [[ $status != [23] && $status != 130 ]]; then
        printf 'blart: stopped unexpectedly (status %s)\n' "$status" >&2
        log ERROR "stopped unexpectedly (status $status)"
        status=2
    fi
    log END "status=$status passed=$passes failed=$failures warnings=$warnings skipped=$skipped change_errors=$change_errors"
    exit "$status"
}

# Run a command that changes the system and record the outcome.
run_change() {
    local status=0
    log CHANGE "running: $*"
    "$@" || status=$?
    if [ "$status" -eq 0 ]; then
        log CHANGE "succeeded: $*"
    else
        change_errors=$((change_errors + 1))
        log ERROR "failed with status $status: $*"
    fi
    return "$status"
}

# --- Platform ----------------------------------------------------------------

os_release_value() {
    awk -v key="$1" 'index($0, key "=") == 1 {
        value = substr($0, length(key) + 2)
        gsub(/^["\047]|["\047]$/, "", value)
        print value
        exit
    }' "$2"
}

# Set the distribution family from os-release. Fails if it is not supported.
detect_platform() {
    local file word like

    file=$ROOT/etc/os-release
    [ -r "$file" ] || file=$ROOT/usr/lib/os-release
    [ -r "$file" ] || return 1
    os_id=$(os_release_value ID "$file")
    like=$(os_release_value ID_LIKE "$file")
    os_name=$(os_release_value PRETTY_NAME "$file")
    os_name=${os_name:-$os_id}

    for word in $os_id $like; do
        case $word in
            rhel | centos | fedora | rocky | almalinux | ol) family=rhel ;;
            suse | sles | sled | sle-micro | sl-micro | sle_hpc | opensuse*) family=suse ;;
            debian | ubuntu) family=debian ;;
            arch | archarm) family=arch ;;
            *) continue ;;
        esac
        return 0
    done
    return 1
}

# Stop before doing anything on a system that lacks the tools blart relies on.
check_requirements() {
    local tool missing=''

    [ "$(uname -s 2>/dev/null)" = Linux ] || die 'unsupported system: only Linux is supported' 3
    for tool in awk cat chmod cp date find grep id mkdir mktemp mv rm sed sort stat tr; do
        have "$tool" || missing+=" $tool"
    done
    [ -z "$missing" ] || die "unsupported system: missing commands:$missing" 3
    # Without this, process substitution fails part way through the checks.
    [ -d /dev/fd/ ] || die 'unsupported system: /dev/fd is missing (is /proc mounted?)' 3
    { find / -maxdepth 0 -printf '' && stat -c %a /; } >/dev/null 2>&1 ||
        die 'unsupported system: GNU find and stat are required' 3
    [ -r "$ROOT/etc/passwd" ] || die 'unsupported system: cannot read /etc/passwd' 3
}

install_hint() {
    case $family in
        debian) printf 'apt install %s' "$1" ;;
        rhel) printf 'dnf install %s' "$1" ;;
        suse) printf 'zypper install %s' "$1" ;;
        arch) printf 'pacman -S %s' "$1" ;;
        *) printf 'the %s package' "$1" ;;
    esac
}

systemd_running() {
    have systemctl && { [ -n "$ROOT" ] || [ -d /run/systemd/system ]; }
}

have() {
    command -v "$1" >/dev/null 2>&1
}

is_root() {
    [ -n "$ROOT" ] || [ "$(id -u)" -eq 0 ]
}

# Print a line and copy it to the report file.
say() {
    printf '%s\n' "$1"
    [ -z "$report" ] || printf '%s\n' "$1" >>"$report"
    [ -z "$1" ] || log INFO "$1"
}

heading() {
    say ''
    say "== $1 =="
}

result() {
    local status=$1 text=$2 colour='' reset=''
    case $status in
        PASS) passes=$((passes + 1)) colour=32 ;;
        FAIL) failures=$((failures + 1)) colour=31 ;;
        WARN) warnings=$((warnings + 1)) colour=33 ;;
        SKIP) skipped=$((skipped + 1)) colour=36 ;;
    esac
    if [ -t 1 ] && [ -z "${NO_COLOR-}" ]; then
        colour=$'\e['${colour}m reset=$'\e[0m'
    else
        colour=''
    fi
    printf '  [%s%-4s%s] %s\n' "$colour" "$status" "$reset" "$text"
    [ -z "$report" ] || printf '  [%-4s] %s\n' "$status" "$text" >>"$report"
    log "$status" "$text"
}

# --- SSH ---------------------------------------------------------------------

# Print "key value" pairs from the global part of a configuration file,
# following Include lines. Used when sshd -T is not available.
read_ssh_config() {
    local file=$1 depth=${2:-0} key value pattern included
    [ -r "$file" ] && [ "$depth" -lt 5 ] || return 0
    while read -r key value || [ -n "$key" ]; do
        [[ -n $key && $key != '#'* ]] || continue
        if [[ $key == *=* ]]; then
            value="${key#*=} $value"
            key=${key%%=*}
        fi
        key=${key,,}
        value=${value#=}
        value=${value# }
        value=${value% }
        value=${value//\"/}
        case $key in
            match) return 1 ;;
            include)
                for pattern in $value; do
                    [[ $pattern == /* ]] || pattern=/etc/ssh/$pattern
                    for included in $ROOT$pattern; do
                        read_ssh_config "$included" $((depth + 1))
                    done
                done
                ;;
            *) printf '%s %s\n' "$key" "${value%% #*}" ;;
        esac
    done <"$file"
    return 0
}

# Effective settings of a configuration file.
ssh_effective() {
    local output
    if [ -z "$ROOT" ] && have sshd && output=$(sshd -T -f "$1" 2>/dev/null) && [ -n "$output" ]; then
        # Newer OpenSSH prints the keys in mixed case.
        awk '{ key = tolower($1); sub(/^[^ ]+/, ""); print key $0 }' <<<"$output"
    else
        read_ssh_config "$1"
    fi
}

# The first value wins, as in sshd itself.
ssh_value() {
    awk -v key="${1,,}" '$1 == key { sub(/^[^ ]+ /, ""); print; exit }' <<<"$2"
}

ssh_ok() {
    local key=$1 value=$2 wanted=$3
    case $key in
        MaxAuthTries) [ "$value" -ge 1 ] && [ "$value" -le 5 ] ;;
        ClientAliveInterval) [ "$value" -ge 1 ] && [ "$value" -le 300 ] ;;
        ClientAliveCountMax) [ "$value" -le 2 ] ;;
        *) [ "$value" = "$wanted" ] ;;
    esac 2>/dev/null
}

audit_ssh() {
    local settings entry key wanted label default value port

    heading 'SSH server'
    [ -e "$SSHD_CONFIG" ] || [ ! -e "$SSHD_VENDOR" ] || SSHD_CONFIG=$SSHD_VENDOR
    if [ ! -e "$SSHD_CONFIG" ]; then
        result SKIP 'no SSH server configuration found'
        return
    fi
    if [ ! -r "$SSHD_CONFIG" ]; then
        result SKIP "cannot read $SSHD_CONFIG (run as root)"
        return
    fi
    settings=$(ssh_effective "$SSHD_CONFIG")
    ssh_settings=$settings

    for entry in "${SSH_SETTINGS[@]}"; do
        IFS='|' read -r key wanted label default <<<"$entry"
        value=$(ssh_value "$key" "$settings")
        value=${value:-$default}
        if [ "$key" = Protocol ] && [ "$value" = 2 ]; then
            result PASS "$label: 2 (OpenSSH 7.4 and later support only 2)"
        elif ssh_ok "$key" "$value" "$wanted"; then
            result PASS "$label ($key): $value"
        else
            result FAIL "$label ($key): $value (want $wanted)"
            ssh_changes+=("$key $wanted")
        fi
    done

    if [ "$(ssh_value PasswordAuthentication "$settings")" = no ] &&
        [ "$(ssh_value KbdInteractiveAuthentication "$settings")" = yes ]; then
        result WARN 'KbdInteractiveAuthentication is yes, so PAM may still accept passwords'
    fi

    # ListenAddress can name ports of its own, which the firewall must allow too.
    while read -r key value; do
        case $key in
            port) port=$value ;;
            listenaddress)
                [[ $value =~ (^[^:]+|\]):([0-9]+)$ ]] || continue
                port=${BASH_REMATCH[2]}
                ;;
            *) continue ;;
        esac
        [[ " ${ssh_ports[*]-} " == *" $port "* ]] || ssh_ports+=("$port")
    done <<<"$settings"
    [ "${#ssh_ports[@]}" -gt 0 ] || ssh_ports=(22)
    if [[ " ${ssh_ports[*]} " == *' 22 '* ]]; then
        result WARN "SSH port: ${ssh_ports[*]} (default; a different port reduces automated probes)"
    else
        result PASS "SSH port: ${ssh_ports[*]} (not the default)"
    fi

    if grep -qiE '^[[:space:]]*Match[[:space:]]' "$SSHD_CONFIG"; then
        result WARN 'Match blocks can override these settings; review them'
    fi
}

# --- Firewall ----------------------------------------------------------------

audit_firewall() {
    local output rules

    heading 'Firewall'
    if have ufw && output=$(ufw status 2>/dev/null) && [[ $output == *'Status: active'* ]]; then
        result PASS 'UFW is active'
        firewall_on=1
    elif have firewall-cmd && [ "$(firewall-cmd --state 2>/dev/null)" = running ]; then
        result PASS 'firewalld is active'
        firewall_on=1
    elif ! is_root; then
        result SKIP 'UFW/firewalld status needs root'
    else
        result FAIL 'neither UFW nor firewalld is active'
        firewall_on=0
    fi

    if ! is_root; then
        result SKIP 'iptables rules need root'
        return
    fi
    if have iptables && output=$(iptables -S 2>/dev/null); then
        rules=$(grep -cE '^-A |^-P (INPUT|FORWARD) DROP' <<<"$output")
        if [ "$rules" -gt 0 ]; then
            result PASS "iptables rules are active ($rules)"
            return
        fi
    fi
    if have nft && output=$(nft list ruleset 2>/dev/null) &&
        grep -qE 'hook input' <<<"$output" && grep -qE 'drop|reject' <<<"$output"; then
        result PASS 'nftables filtering rules are active'
    elif have iptables || have nft; then
        result FAIL 'no iptables rules are active'
    else
        result WARN 'neither iptables nor nft is installed'
    fi
}

# --- Accounts ----------------------------------------------------------------

audit_accounts() {
    local user hash uid rest others=() mode owner

    heading 'Accounts'
    if [ -r "$ROOT/etc/shadow" ]; then
        while IFS=: read -r user hash rest; do
            [ -z "$user" ] || [ -n "$hash" ] || empty_users+=("$user")
        done <"$ROOT/etc/shadow"
    fi
    while IFS=: read -r user hash uid rest; do
        [ -n "$user" ] || continue
        if [ -z "$hash" ] && [[ " ${empty_users[*]-} " != *" $user "* ]]; then
            empty_users+=("$user")
        fi
        [ "$uid" != 0 ] || [ "$user" = root ] || others+=("$user")
    done <"$ROOT/etc/passwd"

    if [ "${#empty_users[@]}" -gt 0 ]; then
        result FAIL "users with empty passwords: ${empty_users[*]}"
    elif [ -r "$ROOT/etc/shadow" ]; then
        result PASS 'no users have empty passwords'
    else
        result SKIP 'empty password check needs root'
    fi

    if [ "${#others[@]}" -gt 0 ]; then
        result FAIL "accounts other than root with UID 0: ${others[*]}"
    else
        result PASS 'only root has UID 0'
    fi

    if mode=$(stat -c %a "$ROOT/etc/shadow" 2>/dev/null); then
        owner=$(stat -c %U:%G "$ROOT/etc/shadow")
        if [ "$mode" = 640 ]; then
            result PASS "/etc/shadow permissions: 640 ($owner)"
        elif (((8#$mode & ~8#640) == 0)); then
            result PASS "/etc/shadow permissions: $mode ($owner), stricter than 640"
        else
            result FAIL "/etc/shadow permissions: $mode ($owner), want 640"
            shadow_loose=1
        fi
    else
        result SKIP '/etc/shadow not found'
    fi
}

# --- Services ----------------------------------------------------------------

# service_active UNIT [PROCESS]
service_active() {
    if systemd_running &&
        { systemctl is-active --quiet "$1" || systemctl is-active --quiet "$1.socket"; } 2>/dev/null; then
        return 0
    fi
    have pgrep && pgrep -x "${2:-$1}" >/dev/null 2>&1
}

# The real name of a unit, as some names are aliases that cannot be disabled.
unit_name() {
    local id=''
    ! systemd_running || id=$(systemctl show -p Id "$1.service" 2>/dev/null)
    id=${id#Id=}
    id=${id%.service}
    printf '%s\n' "${id:-$1}"
}

audit_services() {
    local service name

    heading 'Services'
    if ! systemd_running && ! have pgrep; then
        result SKIP 'cannot check services: systemd is not running and pgrep is missing'
        return
    fi
    if service_active fail2ban fail2ban-server; then
        result PASS 'fail2ban is running'
    else
        result FAIL 'fail2ban is not running'
        fail2ban_on=0
    fi

    for service in "${SERVICES[@]}"; do
        service_active "$service" || continue
        name=$(unit_name "$service")
        [[ " ${running_services[*]-} " != *" $name "* ]] || continue
        running_services+=("$name")
        result WARN "possibly unnecessary service running: $name"
    done
    [ "${#running_services[@]}" -gt 0 ] || result PASS 'no unnecessary services are running'
}

# --- Kernel ------------------------------------------------------------------

sysctl_value() {
    local path value
    path=$ROOT/proc/sys/${1//.//}
    [ -r "$path" ] && read -r value <"$path" && printf '%s\n' "$value"
}

audit_kernel() {
    local key value

    heading 'Network settings'
    for key in "${FORWARD_KEYS[@]}"; do
        value=$(sysctl_value "$key") || continue
        [ "$value" = 0 ] || forward_on+=("$key")
    done
    if [ "${#forward_on[@]}" -gt 0 ]; then
        result FAIL "IP forwarding is enabled: ${forward_on[*]}"
    else
        result PASS 'IP forwarding is disabled'
    fi

    for key in "${REDIRECT_KEYS[@]}"; do
        value=$(sysctl_value "$key") || continue
        [ "$value" = 0 ] || redirect_on+=("$key")
    done
    if [ "${#redirect_on[@]}" -gt 0 ]; then
        result FAIL "ICMP redirects are enabled in ${#redirect_on[@]} settings:"
        for key in "${redirect_on[@]}"; do
            say "           $key"
        done
    else
        result PASS 'ICMP redirects are disabled'
    fi
}

# --- File system -------------------------------------------------------------

# Kept out of the process substitution below: Bash 4.2 cannot parse a case
# statement inside one.
local_mounts() {
    local mount type
    printf '/\n'
    while read -r _ mount type _; do
        case $type in
            ext[234] | xfs | btrfs | zfs | f2fs | jfs | reiserfs) printf '%b\n' "$mount" ;;
        esac
    done </proc/mounts
}

# Mount points of local disks, one for each device so that bind mounts are not
# scanned twice. find stays on one file system at a time.
scan_roots() {
    local mount device seen=' '
    if [ -n "$ROOT" ]; then
        printf '%s\n' "$ROOT"
        return
    fi
    while read -r mount; do
        device=$(stat -c %d "$mount" 2>/dev/null) || continue
        [[ $seen != *" $device "* ]] || continue
        seen+="$device "
        printf '%s\n' "$mount"
    done < <(local_mounts)
}

# Common SUID programs installed by distributions.
expected_suid() {
    local path=${1#"$ROOT"}
    [[ $path == /usr/* || $path == /bin/* || $path == /sbin/* ]] || return 1
    [[ $path != /usr/local/* ]] || return 1
    case ${path##*/} in
        su | sudo | sudoedit | passwd | chsh | chfn | chage | expiry | gpasswd | newgrp | \
            mount | umount | fusermount | fusermount3 | ping | ping6 | pkexec | \
            ssh-keysign | dbus-daemon-launch-helper | polkit-agent-helper-1 | \
            Xorg.wrap | unix_chkpwd | pam_timestamp_check | crontab | at | \
            mount.cifs | mount.nfs | snap-confine | chrome-sandbox | \
            newuidmap | newgidmap | unix2_chkpwd | userhelper | grub2-set-bootflag | \
            ksu | sg) return 0 ;;
        *) return 1 ;;
    esac
}

list_files() {
    local file shown=0
    for file; do
        if [ "$max_list" -ne 0 ] && [ "$shown" -ge "$max_list" ]; then
            say "           ... $(($# - shown)) more (use --max 0 to list all)"
            return
        fi
        # A file name must not be able to fake lines or control the terminal.
        say "           ${file//[[:cntrl:]]/?}"
        shown=$((shown + 1))
    done
}

audit_files() {
    local kind path found errors devices
    local -a roots writable=() open_dirs=() suid=() unusual=() orphans=() rhosts=() extra=()

    heading 'File system'
    if [ "$scan" -eq 0 ]; then
        result SKIP 'file system scan disabled'
        return
    fi
    is_root || result WARN 'not root: the scan cannot see every file'
    mapfile -t roots < <(scan_roots)
    devices=" $(stat -c %d -- "${roots[@]}" | tr '\n' ' ')"

    found=$(mktemp) || die 'cannot create a temporary file'
    temp_files+=("$found")
    errors=$(mktemp) || die 'cannot create a temporary file'
    temp_files+=("$errors")
    [ "$profile" != stig ] ||
        extra=(',' '(' '(' -name .shosts -o -name shosts.equiv ')' -printf 'H%p\0' ')')
    find "${roots[@]}" -xdev \
        \( -type f -perm -0002 -printf 'W%p\0' \) , \
        \( -type d -perm -0002 ! -perm -1000 -printf 'D%p\0' \) , \
        \( -type f -perm -4000 -printf 'S%p\0' \) , \
        \( \( -nouser -o -nogroup \) -printf 'O%p\0' \) \
        ${extra[@]+"${extra[@]}"} >"$found" 2>"$errors"
    if [ -s "$errors" ] && is_root; then
        result WARN "the scan could not read every path; the first error was: $(awk 'NR == 1' "$errors")"
    fi

    while IFS= read -r -d '' path; do
        kind=${path:0:1}
        path=${path:1}
        case $kind in
            W) writable+=("$path") ;;
            D)
                # Skip mount points of file systems that are not being scanned.
                [[ $devices != *" $(stat -c %d -- "$path" 2>/dev/null) "* ]] || open_dirs+=("$path")
                ;;
            S)
                suid+=("$path")
                expected_suid "$path" || unusual+=("$path")
                ;;
            O) orphans+=("$path") ;;
            H) rhosts+=("$path") ;;
        esac
    done <"$found"

    if [ "${#rhosts[@]}" -gt 0 ]; then
        result FAIL "STIG: .shosts or shosts.equiv files: ${#rhosts[@]}"
        list_files "${rhosts[@]}"
    elif [ "$profile" = stig ]; then
        result PASS 'STIG: no .shosts or shosts.equiv files'
    fi

    if [ "${#writable[@]}" -gt 0 ]; then
        result FAIL "world-writable files: ${#writable[@]}"
        list_files "${writable[@]}"
    else
        result PASS 'no world-writable files'
    fi
    if [ "${#open_dirs[@]}" -gt 0 ]; then
        result FAIL "world-writable directories without the sticky bit: ${#open_dirs[@]}"
        list_files "${open_dirs[@]}"
    fi
    if [ "${#unusual[@]}" -gt 0 ]; then
        result WARN "SUID files that are not common system programs: ${#unusual[@]}"
        list_files "${unusual[@]}"
    fi
    if [ "${#suid[@]}" -gt 0 ]; then
        say "         All SUID files (${#suid[@]}):"
        list_files "${suid[@]}"
    else
        result PASS 'no SUID files'
    fi
    if [ "${#orphans[@]}" -gt 0 ]; then
        result FAIL "orphaned files (no valid user or group): ${#orphans[@]}"
        list_files "${orphans[@]}"
    else
        result PASS 'no orphaned files'
    fi
}

# --- STIG profile ------------------------------------------------------------
# Values from the DISA RHEL 10 STIG, V1R1. Audit only.

# Report files that switch off package signature verification.
stig_signatures() {
    local file section key value found=0 main_check='' local_check=''
    local -a bad=() configs=()

    if [ -d "$ROOT/etc/apt" ]; then
        found=1
        mapfile -t bad < <(
            grep -lisE '^[[:space:]]*deb(-src)?[[:space:]]+\[[^]]*(trusted|allow-insecure|allow-weak)=yes' \
                "$ROOT/etc/apt/sources.list" "$ROOT"/etc/apt/sources.list.d/*.list
            grep -lisE '^(Trusted|Allow-Insecure|Allow-Weak):[[:space:]]*yes' \
                "$ROOT"/etc/apt/sources.list.d/*.sources
            grep -lisE '^[^/#]*(AllowUnauthenticated|Allow(DowngradeTo)?InsecureRepositories)[[:space:]"]+(true|yes|1)' \
                "$ROOT/etc/apt/apt.conf" "$ROOT"/etc/apt/apt.conf.d/*
        )
        if [ "${#bad[@]}" -gt 0 ]; then
            result FAIL 'APT signature verification is bypassed in:'
            list_files "${bad[@]}"
        else
            result PASS 'APT has no options that bypass signature verification'
        fi
    fi

    # Later files win: distribution defaults come first.
    for file in "$ROOT"/usr/share/dnf5/libdnf.conf.d/*.conf "$ROOT"/etc/dnf/libdnf5.conf.d/*.conf \
        "$ROOT/etc/dnf/dnf.conf" "$ROOT/etc/yum.conf" "$ROOT"/etc/yum.repos.d/*.repo; do
        [ ! -r "$file" ] || configs+=("$file")
    done
    if [ "${#configs[@]}" -gt 0 ]; then
        found=1
        bad=()
        while IFS='|' read -r file section key value; do
            if [ "$section" = main ]; then
                case $key in
                    gpgcheck) main_check=$value ;;
                    localpkg_gpgcheck) local_check=$value ;;
                esac
            elif [ "$key" = gpgcheck ] && [[ ! $value =~ ^(1|true|yes)$ ]]; then
                bad+=("$section in ${file#"$ROOT"}")
            fi
        done < <(awk -F= '
            /^[[:space:]]*\[/ { section = $0; gsub(/[][[:space:]]/, "", section); next }
            {
                key = $1; value = tolower($2)
                gsub(/[[:space:]]/, "", key); gsub(/[[:space:]]/, "", value)
                if (key == "pkg_gpgcheck") key = "gpgcheck"
                if (key == "gpgcheck" || key == "localpkg_gpgcheck")
                    print FILENAME "|" section "|" key "|" value
            }' "${configs[@]}")

        if [[ $main_check =~ ^(1|true|yes)$ ]]; then
            result PASS 'package signature checking is on (gpgcheck)'
        else
            result FAIL 'gpgcheck is not enabled in the [main] section'
        fi
        if [[ $local_check =~ ^(1|true|yes)$ ]]; then
            result PASS 'local package signatures are checked (localpkg_gpgcheck)'
        else
            result FAIL 'localpkg_gpgcheck is not enabled in the [main] section'
        fi
        if [ "${#bad[@]}" -gt 0 ]; then
            result FAIL "repositories with gpgcheck disabled: ${#bad[@]}"
            list_files "${bad[@]}"
        else
            result PASS 'no repository disables gpgcheck'
        fi
    fi

    if [ -d "$ROOT/etc/zypp" ]; then
        found=1
        mapfile -t bad < <(
            grep -lisE '^[[:space:]]*(pkg_)?gpgcheck[[:space:]]*=[[:space:]]*(0|off|false|no)[[:space:]]*$' \
                "$ROOT/usr/etc/zypp/zypp.conf" "$ROOT/etc/zypp/zypp.conf" \
                "$ROOT"/etc/zypp/repos.d/*.repo
        )
        if [ "${#bad[@]}" -gt 0 ]; then
            result FAIL 'zypper signature checking is disabled in:'
            list_files "${bad[@]}"
        else
            result PASS 'zypper signature checking is not disabled'
        fi
    fi

    file=$ROOT/etc/pacman.conf
    if [ -r "$file" ]; then
        found=1
        if ! grep -qE '^[[:space:]]*SigLevel[[:space:]]*=(.*[[:space:]])?(Package)?Required([[:space:]]|$)' "$file"; then
            result FAIL 'pacman SigLevel does not require package signatures'
        elif grep -qE '^[[:space:]]*SigLevel[[:space:]]*=.*(Never|TrustAll)' "$file"; then
            result FAIL 'pacman SigLevel allows unsigned or untrusted packages'
        else
            result PASS 'pacman requires package signatures'
        fi
    fi

    [ "$found" -eq 1 ] || result SKIP 'no package manager configuration found'
}

package_installed() {
    { have rpm && rpm -q "$1" >/dev/null 2>&1; } ||
        { have dpkg-query &&
            [ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" = installed ]; } ||
        { have pacman && pacman -Qq "$1" >/dev/null 2>&1; }
}

stig_packages() {
    local package
    local -a found=()

    if ! have rpm && ! have dpkg-query && ! have pacman; then
        result SKIP 'no supported package manager for the insecure package check'
        return
    fi
    for package in "${BANNED_PACKAGES[@]}"; do
        ! package_installed "$package" || found+=("$package")
    done
    # Arch ships the Telnet server inside the inetutils package.
    [ "$family" != arch ] || [ ! -x "$ROOT/usr/bin/telnetd" ] || found+=(telnetd)
    if [ "${#found[@]}" -gt 0 ]; then
        result FAIL "insecure packages installed: ${found[*]}"
    else
        result PASS 'no Telnet server, TFTP or FTP server packages are installed'
    fi
}

# Succeeds if a RekeyLimit renews keys at least every 1 GiB and every hour.
rekey_ok() {
    local size time extra
    read -r size time extra <<<"$1"
    [[ $size =~ ^([0-9]{1,12})([KkMmGg]?)$ ]] || return 1
    size=$((10#${BASH_REMATCH[1]}))
    case ${BASH_REMATCH[2]} in
        [Kk]) size=$((size << 10)) ;;
        [Mm]) size=$((size << 20)) ;;
        [Gg]) size=$((size << 30)) ;;
    esac
    [[ $time =~ ^([0-9]{1,9})([SsMmHh]?)$ ]] || return 1
    time=$((10#${BASH_REMATCH[1]}))
    case ${BASH_REMATCH[2]} in
        [Mm]) time=$((time * 60)) ;;
        [Hh]) time=$((time * 3600)) ;;
    esac
    ((size > 0 && size <= 1 << 30 && time > 0 && time <= 3600))
}

stig_ssh() {
    local entry key wanted default value ok

    if [ -z "$ssh_settings" ]; then
        result SKIP 'no readable SSH server configuration'
        return
    fi
    for entry in "${STIG_SSH_SETTINGS[@]}"; do
        IFS='|' read -r key wanted default <<<"$entry"
        value=$(ssh_value "$key" "$ssh_settings")
        value=${value:-$default}
        ok=0
        case $key in
            RekeyLimit) ! rekey_ok "$value" || ok=1 ;;
            Banner) [ "$value" = none ] || [ ! -s "$ROOT$value" ] || ok=1 ;;
            ClientAliveCountMax) [ "$value" != 1 ] || ok=1 ;;
            LogLevel) [[ ! ${value^^} =~ ^(VERBOSE|DEBUG[123]?)$ ]] || ok=1 ;;
            *) [ "${value,,}" != "$wanted" ] || ok=1 ;;
        esac
        if [ "$ok" -eq 1 ]; then
            result PASS "$key: $value"
        else
            result FAIL "$key: $value (want $wanted)"
        fi
    done
}

# Each entry is key|operator|wanted, where ">=" also accepts stricter values.
stig_sysctls() {
    local label=$1 entry key operator wanted value matched=0 ok
    local -a missing=()
    shift

    for entry; do
        IFS='|' read -r key operator wanted <<<"$entry"
        if ! value=$(sysctl_value "$key" 2>/dev/null); then
            missing+=("$key")
            continue
        fi
        ok=0
        case $operator in
            '>=') ! [ "$value" -ge "$wanted" ] 2>/dev/null || ok=1 ;;
            *) [ "$value" != "$wanted" ] || ok=1 ;;
        esac
        if [ "$ok" -eq 1 ]; then
            matched=$((matched + 1))
        else
            result FAIL "$key = $value (want $wanted)"
        fi
    done
    [ "$matched" -eq 0 ] || result PASS "$matched $label settings match"
    [ "${#missing[@]}" -eq 0 ] || result SKIP "cannot read: ${missing[*]}"
}

# Last value of a key in systemd's coredump configuration.
coredump_value() {
    cat "$ROOT/etc/systemd/coredump.conf" "$ROOT"/etc/systemd/coredump.conf.d/*.conf 2>/dev/null |
        awk -F= -v key="$1" '
            { name = $1; gsub(/[[:space:]]/, "", name) }
            name == key { value = $2; gsub(/[[:space:]]/, "", value) }
            END { print value }'
}

stig_core_dumps() {
    if grep -qsE '^[[:space:]]*\*[[:space:]]+(hard|-)[[:space:]]+core[[:space:]]+0([[:space:]]|$)' \
        "$ROOT/etc/security/limits.conf" "$ROOT"/etc/security/limits.d/*.conf; then
        result PASS 'core dumps are limited to 0 for all users'
    else
        result FAIL 'no "* hard core 0" limit in /etc/security'
    fi
    [ -d "$ROOT/etc/systemd" ] || return 0
    if [ "$(coredump_value Storage)" = none ] && [ "$(coredump_value ProcessSizeMax)" = 0 ]; then
        result PASS 'systemd does not process or store core dumps'
    else
        result FAIL 'coredump.conf needs Storage=none and ProcessSizeMax=0'
    fi
}

stig_promiscuous() {
    local file flags
    local -a found=()

    for file in "$ROOT"/sys/class/net/*/flags; do
        { [ -r "$file" ] && read -r flags <"$file"; } || continue
        ((flags & 0x100)) || continue
        file=${file%/flags}
        found+=("${file##*/}")
    done
    if [ "${#found[@]}" -gt 0 ]; then
        result FAIL "interfaces in promiscuous mode: ${found[*]}"
    else
        result PASS 'no interfaces are in promiscuous mode'
    fi
}

# check_owner_mode FILE MAXIMUM_MODE
check_owner_mode() {
    local file=$1 max=$2 mode uid gid
    read -r mode uid gid < <(stat -L -c '%a %u %g' -- "$file" 2>/dev/null) || return 0
    checked=$((checked + 1))
    if (((8#$mode & ~8#$max) != 0)) || [ "$uid" != 0 ] || [ "$gid" != 0 ]; then
        bad+=("${file#"$ROOT"}: mode $mode, uid $uid, gid $gid (want $max or less, root:root)")
    fi
}

stig_files() {
    local name file checked=0
    local -a bad=() roots=()

    for name in passwd passwd- group group-; do
        check_owner_mode "$ROOT/etc/$name" 0644
    done
    for name in shadow shadow- gshadow gshadow-; do
        check_owner_mode "$ROOT/etc/$name" 0000
    done
    for file in "$ROOT"/etc/ssh/ssh_host_*key; do
        check_owner_mode "$file" 0600
    done
    for file in "$ROOT"/etc/ssh/ssh_host_*key.pub; do
        check_owner_mode "$file" 0644
    done
    for file in "$ROOT/etc/ssh/sshd_config" "$ROOT/etc/ssh/sshd_config.d" \
        "$ROOT"/etc/ssh/sshd_config.d/*; do
        check_owner_mode "$file" 0755
    done
    for file in "$ROOT"/etc/cron* "$ROOT"/etc/cron.*/*; do
        check_owner_mode "$file" 0755
    done

    if [ "${#bad[@]}" -gt 0 ]; then
        result FAIL "system configuration files with wrong owner or mode: ${#bad[@]}"
        list_files "${bad[@]}"
    else
        result PASS "system configuration file owners and modes are correct ($checked checked)"
    fi

    if [ "$scan" -eq 0 ]; then
        result SKIP 'system command and library scan disabled'
        return
    fi
    for name in bin sbin lib lib64 usr/bin usr/sbin usr/lib usr/lib64 usr/libexec \
        usr/local/bin usr/local/sbin; do
        # Where /bin and friends are links, their targets are already listed.
        [ -d "$ROOT/$name" ] && [ ! -L "$ROOT/$name" ] && roots+=("$ROOT/$name")
    done
    [ "${#roots[@]}" -gt 0 ] || return 0
    bad=()
    while IFS= read -r -d '' file; do
        bad+=("$file")
    done < <(find "${roots[@]}" \( -type f -o -type d \) \
        \( -perm /022 -o ! -uid 0 -o -gid +999 \) -print0 2>/dev/null)
    if [ "${#bad[@]}" -gt 0 ]; then
        result FAIL "system commands or libraries that others could change: ${#bad[@]}"
        list_files "${bad[@]}"
    else
        result PASS 'system commands and libraries are protected'
    fi
}

audit_stig() {
    if [ "$family" != rhel ]; then
        say ''
        say 'Note: the STIG is written for RHEL 10; other systems may differ by design.'
    fi
    heading 'STIG: software'
    stig_signatures
    stig_packages
    heading 'STIG: SSH server'
    stig_ssh
    heading 'STIG: kernel'
    stig_sysctls kernel "${STIG_KERNEL[@]}"
    stig_core_dumps
    heading 'STIG: network'
    stig_sysctls network "${STIG_NETWORK[@]}"
    stig_promiscuous
    heading 'STIG: file ownership and permissions'
    stig_files
}

# --- Hardening ---------------------------------------------------------------

# Succeeds only when a change should be made now. The decision is logged.
confirm() {
    local answer
    if [ "$dry_run" -eq 1 ]; then
        say "  would: $1"
        return 1
    fi
    if [ "$assume_yes" -eq 1 ]; then
        say "  applying: $1"
        log CHANGE "approved by --yes: $1"
        return 0
    fi
    if read -r -p "  $1? [y/N] " answer && [[ $answer == [yY] || $answer == [yY][eE][sS] ]]; then
        log CHANGE "approved at the prompt: $1"
        return 0
    fi
    log CHANGE "declined: $1"
    return 1
}

# Copy a file into this run's backup directory before changing it.
backup() {
    [ -e "$1" ] || return 0
    if [ -z "$backup_dir" ]; then
        mkdir -p "$ROOT/var/backups/blart" && chmod 700 "$ROOT/var/backups/blart" &&
            backup_dir=$(mktemp -d "$ROOT/var/backups/blart/$(date +%Y%m%d-%H%M%S)-XXXX") ||
            return 1
    fi
    # Keep the first copy: it is the state from before this run.
    [ -e "$backup_dir/${1##*/}" ] && return 0
    cp -p -- "$1" "$backup_dir/" || return 1
    log CHANGE "backed up $1 to $backup_dir"
}

# A non-root administrator with a key can still get in after hardening.
safe_admin() {
    local group gid members user uid primary home shell admins=' '
    [ -r "$ROOT/etc/group" ] || return 1
    while IFS=: read -r group _ gid members; do
        case $group in
            sudo | wheel | admin)
                admins+="${members//,/ } "
                while IFS=: read -r user _ _ primary _; do
                    [ "$primary" != "$gid" ] || admins+="$user "
                done <"$ROOT/etc/passwd"
                ;;
        esac
    done <"$ROOT/etc/group"

    while IFS=: read -r user _ uid _ _ home shell; do
        [ "$uid" != 0 ] && [[ $admins == *" $user "* ]] || continue
        [[ $shell != */nologin && $shell != */false ]] || continue
        grep -qsE '^[^#]*(ssh-|ecdsa-|sk-)[^ ]+ +AAAA' "$ROOT$home/.ssh/authorized_keys" && return 0
    done <"$ROOT/etc/passwd"
    return 1
}

harden_ssh() {
    local change key safe=1 new list='' settings target existing check created
    local -a changes=()

    [ "${#ssh_changes[@]}" -gt 0 ] || return 0
    [ "$force" -eq 1 ] || safe_admin || safe=0
    for change in "${ssh_changes[@]}"; do
        key=${change%% *}
        if [ "$safe" -eq 0 ] && [[ $key == PermitRootLogin || $key == PasswordAuthentication ]]; then
            result WARN "leaving $key: no non-root administrator has an SSH key (see --force)"
            continue
        fi
        changes+=("$change")
        list+="${list:+, }$change"
    done
    [ "${#changes[@]}" -gt 0 ] || return 0

    say "  SSH changes: $list"
    [[ $list != *AllowTcpForwarding* ]] ||
        say '  Note: disabling forwarding stops SSH tunnels and tools such as VS Code Remote.'

    # Do not replace a vendor configuration; add a drop-in that it includes.
    target=$SSHD_CONFIG
    if [ "$SSHD_CONFIG" = "$SSHD_VENDOR" ]; then
        target=$SSHD_DROPIN
        if ! grep -qE '^[[:space:]]*Include[[:space:]]+"?/etc/ssh/sshd_config\.d/' "$SSHD_VENDOR"; then
            result FAIL "$SSHD_VENDOR does not include /etc/ssh/sshd_config.d; change SSH by hand"
            change_errors=$((change_errors + 1))
            return 0
        fi
    fi
    confirm "update $target" || return 0

    new=$(mktemp) || die 'cannot create a temporary file'
    temp_files+=("$new")
    existing=$target
    [ -e "$existing" ] || existing=/dev/null
    # sshd uses the first value it reads, so our block goes at the top. Settings
    # from an earlier run are kept unless replaced now.
    {
        printf '# BEGIN blart\n'
        printf '%s\n' "${changes[@]}"
        awk -v replaced="$(printf '%s ' "${changes[@]%% *}")" '
            BEGIN { n = split(replaced, names, " "); for (i = 1; i <= n; i++) skip[names[i]] = 1 }
            /^# BEGIN blart$/ { inside = 1; next }
            /^# END blart$/ { inside = 0; next }
            inside && !($1 in skip)' "$existing"
        printf '# END blart\n'
        awk '/^# BEGIN blart$/ { inside = 1 } !inside { print } /^# END blart$/ { inside = 0 }' "$existing"
    } >"$new"

    # A drop-in is tested together with the configuration that includes it.
    check=$new
    if [ "$target" != "$SSHD_CONFIG" ]; then
        check=$(mktemp) || die 'cannot create a temporary file'
        temp_files+=("$check")
        cat "$new" "$SSHD_CONFIG" >"$check"
    fi
    # Debian removes this directory while SSH is waiting on its socket.
    [ -n "$ROOT" ] || [ "$family" != debian ] || [ -d /run/sshd ] || mkdir -m 755 /run/sshd
    if have sshd && ! sshd -t -f "$check"; then
        result FAIL 'sshd rejected the new configuration; nothing was changed'
        change_errors=$((change_errors + 1))
        return 0
    fi
    backup "$target" || die 'cannot back up the SSH configuration'
    created=0
    if [ ! -e "$target" ]; then
        created=1
        mkdir -p "${target%/*}" || die "cannot create ${target%/*}"
    fi
    # Writing into the existing file keeps its owner, mode and security label.
    cat "$new" >"$target" || die "cannot write $target"
    if [ "$created" -eq 1 ]; then
        chmod 600 "$target"
        ! have restorecon || restorecon "$target"
    fi
    log CHANGE "wrote $target: $list"

    settings=$(ssh_effective "$SSHD_CONFIG")
    for change in "${changes[@]}"; do
        key=${change%% *}
        [ "$key" != Protocol ] || continue
        [ "$(ssh_value "$key" "$settings")" = "${change#* }" ] ||
            result WARN "$key is still overridden elsewhere"
    done

    if systemd_running && { systemctl is-active --quiet ssh || systemctl is-active --quiet sshd; }; then
        if run_change systemctl reload ssh 2>/dev/null || run_change systemctl reload sshd 2>/dev/null; then
            say '  SSH reloaded. Test a new login before closing this session.'
        else
            result WARN 'could not reload SSH; reload it by hand'
        fi
    else
        say '  Reload or restart SSH to apply, then test a new login.'
    fi
}

# Ports opened by systemd for socket-activated SSH.
socket_ports() {
    local unit
    systemd_running || return 0
    for unit in ssh.socket sshd.socket; do
        systemctl is-active --quiet "$unit" || continue
        systemctl show -p Listen "$unit" 2>/dev/null |
            sed -nE 's/^(Listen=)?(.*:)?([0-9]+) \(Stream\).*/\3/p'
    done
}

harden_firewall() {
    local port listening='' tool='' candidates candidate

    [ "$firewall_on" = 0 ] || return 0
    [ "${#ssh_ports[@]}" -gt 0 ] || ssh_ports=(22)
    for port in $(socket_ports); do
        [[ " ${ssh_ports[*]} " == *" $port "* ]] || ssh_ports+=("$port")
    done
    if have ss; then
        listening=$(ss -Htln 2>/dev/null |
            awk '$4 !~ /^(127\.|\[::1\])/ { n = split($4, part, ":"); print part[n] }' |
            sort -un | tr '\n' ' ')
    fi
    [ -z "$listening" ] || say "  Listening TCP ports: $listening(only SSH will be allowed)"

    # Prefer the firewall that the distribution normally uses.
    case $family in
        rhel | suse) candidates='firewalld ufw' ;;
        *) candidates='ufw firewalld' ;;
    esac
    for candidate in $candidates; do
        case $candidate in
            ufw) ! have ufw || tool=ufw ;;
            firewalld) ! have firewall-offline-cmd || ! systemd_running || tool=firewalld ;;
        esac
        [ -z "$tool" ] || break
    done

    if [ "$tool" = ufw ]; then
        confirm "allow SSH (${ssh_ports[*]}) and enable UFW" || return 0
        for port in "${ssh_ports[@]}"; do
            if ! run_change ufw allow "$port/tcp" >/dev/null; then
                result FAIL "could not allow port $port; UFW was not enabled"
                return 0
            fi
        done
        run_change ufw --force enable >/dev/null || result FAIL 'could not enable UFW'
        # Without its service, some distributions do not start UFW after a reboot.
        ! systemd_running || run_change systemctl enable ufw ||
            result FAIL 'could not enable UFW at boot'
    elif [ "$tool" = firewalld ]; then
        confirm "allow SSH (${ssh_ports[*]}) and enable firewalld" || return 0
        for port in "${ssh_ports[@]}"; do
            if ! run_change firewall-offline-cmd "--add-port=$port/tcp" >/dev/null; then
                result FAIL "could not allow port $port; firewalld was not enabled"
                return 0
            fi
        done
        run_change systemctl enable --now firewalld || result FAIL 'could not enable firewalld'
    else
        case $family in
            rhel | suse) say "  To add a firewall: $(install_hint firewalld), then run harden again." ;;
            *) say "  To add a firewall: $(install_hint ufw), then run harden again." ;;
        esac
    fi
}

harden_accounts() {
    local user

    for user in ${empty_users[@]+"${empty_users[@]}"}; do
        confirm "lock the password of $user" || continue
        run_change usermod -p '!' "$user" || result FAIL "could not lock $user"
    done

    if [ "$shadow_loose" -eq 1 ] && confirm 'set /etc/shadow to mode 640'; then
        run_change chmod 640 "$ROOT/etc/shadow" || result FAIL 'could not change /etc/shadow'
    fi
}

harden_services() {
    local service unit

    if [ "$fail2ban_on" -eq 0 ]; then
        if have fail2ban-server && systemd_running; then
            if confirm 'enable and start fail2ban'; then
                run_change systemctl enable --now fail2ban || result FAIL 'could not start fail2ban'
            fi
        elif ! have fail2ban-server; then
            say "  To add fail2ban: $(install_hint fail2ban)"
            [ "$family" != rhel ] || say '  On RHEL and its rebuilds, enable the EPEL repository first.'
        fi
    fi

    systemd_running || return 0
    for service in ${running_services[@]+"${running_services[@]}"}; do
        confirm "stop and disable $service" || continue
        # A socket unit would start the service again on the next connection.
        for unit in "$service.socket" "$service.service"; do
            systemctl cat "$unit" >/dev/null 2>&1 || continue
            run_change systemctl disable --now "$unit" || result FAIL "could not disable $unit"
        done
    done
}

# Set the named sysctls to 0 in our file, keeping earlier ones, and apply them.
set_sysctls() {
    local key new

    new=$(mktemp) || die 'cannot create a temporary file'
    temp_files+=("$new")
    {
        [ ! -r "$SYSCTL_FILE" ] ||
            awk -v replaced="$*" '
                BEGIN { n = split(replaced, names, " "); for (i = 1; i <= n; i++) skip[names[i]] = 1 }
                !($1 in skip)' "$SYSCTL_FILE"
        for key; do
            printf '%s = 0\n' "$key"
        done
    } >"$new"

    backup "$SYSCTL_FILE" || die 'cannot back up the sysctl file'
    mkdir -p "${SYSCTL_FILE%/*}" || die "cannot create ${SYSCTL_FILE%/*}"
    cat "$new" >"$SYSCTL_FILE" || die "cannot write $SYSCTL_FILE"
    chmod 644 "$SYSCTL_FILE"
    log CHANGE "wrote $SYSCTL_FILE: set to 0: $*"
    if have sysctl; then
        run_change sysctl -q -p "$SYSCTL_FILE" || result FAIL 'could not apply the sysctl settings'
    else
        result WARN "sysctl is not installed; $SYSCTL_FILE takes effect at the next boot"
    fi
}

harden_kernel() {
    if [ "${#forward_on[@]}" -gt 0 ]; then
        # Container and virtual machine networking depends on forwarding.
        if [ "$force" -eq 0 ] && { have docker || have podman || have virsh || have kubelet; }; then
            result WARN 'leaving IP forwarding: containers or virtual machines need it (see --force)'
        elif confirm 'disable IP forwarding (routers, VPNs and containers need it)'; then
            set_sysctls "${forward_on[@]}"
        fi
    fi
    if [ "${#redirect_on[@]}" -gt 0 ] && confirm 'disable ICMP redirects'; then
        set_sysctls "${redirect_on[@]}"
    fi
}

harden() {
    heading 'Hardening'
    [ "$profile" != stig ] || say '  STIG findings are report only and are not changed here.'
    harden_ssh
    harden_firewall
    harden_accounts
    harden_services
    harden_kernel

    if [ -n "$backup_dir" ]; then
        say ''
        say "  Original files are in $backup_dir"
    fi
    say '  Run the audit again to confirm the results.'
}

# --- Main --------------------------------------------------------------------

main() {
    local arguments="$*"

    while [ "$#" -gt 0 ]; do
        case $1 in
            audit | harden) command_name=$1 ;;
            -r | --report | -m | --max | -p | --profile | --log)
                [ -n "${2-}" ] || die "$1 requires a value"
                case $1 in
                    -r | --report) report=$2 ;;
                    --log) log_path=$2 ;;
                    -p | --profile)
                        [ "$2" = stig ] || die "unknown profile: $2 (available: stig)"
                        profile=$2
                        ;;
                    *) max_list=$2 ;;
                esac
                shift
                ;;
            --no-scan) scan=0 ;;
            -n | --dry-run) dry_run=1 ;;
            -y | --yes) assume_yes=1 ;;
            --force) force=1 ;;
            --no-log) log_wanted=0 ;;
            --no-syslog) use_syslog=0 ;;
            --allow-unsupported) allow_unsupported=1 ;;
            -h | --help)
                usage
                return 0
                ;;
            *) die "unknown argument: $1 (try --help)" ;;
        esac
        shift
    done
    [[ $max_list =~ ^[0-9]{1,6}$ ]] || die '--max requires a number'
    max_list=$((10#$max_list))
    check_requirements

    trap on_exit EXIT
    trap 'log ERROR interrupted; exit 130' INT TERM HUP

    if ! init_log; then
        [ "$log_wanted" -eq 0 ] || printf 'blart: warning: cannot write the log %s\n' "$log_path" >&2
        # Changes must leave a record unless the user has chosen otherwise.
        if [ "$command_name" = harden ] && [ "$dry_run" -eq 0 ]; then
            die 'harden needs a log: choose one with --log, or use --no-log'
        fi
    fi
    log START "blart $VERSION user=$(id -un 2>/dev/null) sudo_user=${SUDO_USER-} arguments: $arguments"

    if ! detect_platform; then
        [ "$allow_unsupported" -eq 1 ] ||
            die "unsupported distribution: ${os_name:-unknown}. Supported: RHEL, SUSE, Debian and Arch families (see --allow-unsupported)" 3
        [ "$command_name" = audit ] || die 'harden is not available on an unsupported distribution' 3
        family=unknown
    fi
    log START "host=$(uname -n) system=${os_name:-unknown} family=$family"

    if [ "$command_name" = harden ] && [ "$dry_run" -eq 0 ]; then
        is_root || die 'harden needs root (or use --dry-run)'
        [ "$assume_yes" -eq 1 ] || [ -t 0 ] || die 'harden needs a terminal, --yes or --dry-run'
    fi

    if [ -n "$report" ]; then
        # The report describes weaknesses, so keep it private.
        [ ! -L "$report" ] || die "$report is a symbolic link"
        (umask 077 && : >"$report" && chmod 600 "$report") || die "cannot write $report"
    fi

    say "blart security audit: $(uname -n), $(date '+%F %T')"
    say "System: ${os_name:-unknown} ($family family)"
    [ "$family" != unknown ] ||
        say 'Warning: unsupported distribution; results may be incomplete or wrong.'
    is_root || say 'Not running as root: some checks will be skipped.'

    audit_ssh
    audit_firewall
    audit_accounts
    audit_services
    audit_kernel
    [ "$profile" != stig ] || audit_stig
    # Hardening does not change anything the file scan reports.
    [ "$command_name" = harden ] || audit_files

    say ''
    say "Summary: $passes passed, $failures failed, $warnings warnings, $skipped skipped"

    if [ "$command_name" = harden ]; then
        harden
    fi
    [ -z "$log_file" ] || say "Log: $log_file"
    completed=1
    if [ "$command_name" = harden ]; then
        [ "$change_errors" -eq 0 ] || return 1
        return 0
    fi
    [ "$failures" -eq 0 ] || return 1
}

main "$@"

#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : blart.sh
# Description  : Audit and harden the security settings of a Linux system
#
# Author       : Nick Southorn
# Created      : 2026-12-29
# Version      : 1.1.0
# Last Updated : 2026-12-29
#
# =============================================================================
# ENVIRONMENT & DEPENDENCIES
# =============================================================================
# Language     : Bash
# Runtime      : Bash 4.3+
# Platform     : Linux (Debian, Ubuntu, RHEL, Fedora and similar)
# Dependencies : GNU coreutils and find, awk, grep; where present: sshd,
#                systemctl, sysctl, ufw or firewall-cmd, iptables or nft,
#                fail2ban, usermod, rpm or dpkg-query
# Permissions  : root for harden and for a complete audit
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# The audit changes nothing. It checks the SSH server, firewall, accounts,
# /etc/shadow, fail2ban, unnecessary services, kernel network settings,
# world-writable files, SUID files and orphaned files.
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
# Output       : Console report and optional report file
# Exit Status  : 0 no failures, 1 failures found, 2 invalid usage or error
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
# 1.0.0    2026-12-29  Nick Southorn   Initial release
# 1.1.0    2026-12-29  Nick Southorn   Add the RHEL 10 STIG audit profile
#
# =============================================================================

set -uo pipefail
export LC_ALL=C
# Administration tools are often missing from a normal user's PATH.
PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin

ROOT=${BLART_ROOT-}
SSHD_CONFIG=$ROOT/etc/ssh/sshd_config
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
    nfs-server smbd nmbd vsftpd proftpd telnet tftpd-hpa rsync snmpd slapd
    named dovecot squid isc-dhcp-server xrdp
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
        '  -h, --help            Show this help'
}

die() {
    printf 'blart: %s\n' "$1" >&2
    exit 2
}

cleanup() {
    [ "${#temp_files[@]}" -eq 0 ] || rm -f -- "${temp_files[@]}"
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
        printf '%s\n' "$output"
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
    if have systemctl &&
        { systemctl is-active --quiet "$1" || systemctl is-active --quiet "$1.socket"; } 2>/dev/null; then
        return 0
    fi
    have pgrep && pgrep -x "${2:-$1}" >/dev/null 2>&1
}

audit_services() {
    local service

    heading 'Services'
    if service_active fail2ban fail2ban-server; then
        result PASS 'fail2ban is running'
    else
        result FAIL 'fail2ban is not running'
        fail2ban_on=0
    fi

    for service in "${SERVICES[@]}"; do
        if service_active "$service"; then
            running_services+=("$service")
            result WARN "possibly unnecessary service running: $service"
        fi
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

# Mount points of local disks, one for each device so that bind mounts are not
# scanned twice. find stays on one file system at a time.
scan_roots() {
    local mount type device seen=' '
    if [ -n "$ROOT" ]; then
        printf '%s\n' "$ROOT"
        return
    fi
    while read -r mount; do
        device=$(stat -c %d "$mount" 2>/dev/null) || continue
        [[ $seen != *" $device "* ]] || continue
        seen+="$device "
        printf '%s\n' "$mount"
    done < <(
        printf '/\n'
        while read -r _ mount type _; do
            case $type in
                ext[234] | xfs | btrfs | zfs | f2fs | jfs | reiserfs) printf '%b\n' "$mount" ;;
            esac
        done </proc/mounts
    )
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
            newuidmap | newgidmap) return 0 ;;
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
    local kind path found devices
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
    [ "$profile" != stig ] ||
        extra=(',' '(' '(' -name .shosts -o -name shosts.equiv ')' -printf 'H%p\0' ')')
    find "${roots[@]}" -xdev \
        \( -type f -perm -0002 -printf 'W%p\0' \) , \
        \( -type d -perm -0002 ! -perm -1000 -printf 'D%p\0' \) , \
        \( -type f -perm -4000 -printf 'S%p\0' \) , \
        \( \( -nouser -o -nogroup \) -printf 'O%p\0' \) \
        ${extra[@]+"${extra[@]}"} >"$found" 2>/dev/null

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

    for file in "$ROOT/etc/dnf/dnf.conf" "$ROOT/etc/yum.conf" "$ROOT"/etc/yum.repos.d/*.repo; do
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

    [ "$found" -eq 1 ] || result SKIP 'no APT or DNF configuration found'
}

package_installed() {
    { have rpm && rpm -q "$1" >/dev/null 2>&1; } ||
        { have dpkg-query &&
            [ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" = installed ]; }
}

stig_packages() {
    local package
    local -a found=()

    if ! have rpm && ! have dpkg-query; then
        result SKIP 'no supported package manager for the insecure package check'
        return
    fi
    for package in "${BANNED_PACKAGES[@]}"; do
        ! package_installed "$package" || found+=("$package")
    done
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
    mapfile -d '' -t bad < <(find "${roots[@]}" \( -type f -o -type d \) \
        \( -perm /022 -o ! -uid 0 -o -gid +999 \) -print0 2>/dev/null)
    if [ "${#bad[@]}" -gt 0 ]; then
        result FAIL "system commands or libraries that others could change: ${#bad[@]}"
        list_files "${bad[@]}"
    else
        result PASS 'system commands and libraries are protected'
    fi
}

audit_stig() {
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

# Succeeds only when a change should be made now.
confirm() {
    local answer
    if [ "$dry_run" -eq 1 ]; then
        say "  would: $1"
        return 1
    fi
    if [ "$assume_yes" -eq 1 ]; then
        say "  applying: $1"
        return 0
    fi
    read -r -p "  $1? [y/N] " answer || return 1
    [[ $answer == [yY] || $answer == [yY][eE][sS] ]]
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
    [ -e "$backup_dir/${1##*/}" ] || cp -p -- "$1" "$backup_dir/"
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
    local change key safe=1 new list='' settings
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
    confirm "update $SSHD_CONFIG" || return 0

    new=$(mktemp) || die 'cannot create a temporary file'
    temp_files+=("$new")
    # sshd uses the first value it reads, so our block goes at the top. Settings
    # from an earlier run are kept unless replaced now.
    {
        printf '# BEGIN blart\n'
        printf '%s\n' "${changes[@]}"
        awk -v replaced="$(printf '%s ' "${changes[@]%% *}")" '
            BEGIN { n = split(replaced, names, " "); for (i = 1; i <= n; i++) skip[names[i]] = 1 }
            /^# BEGIN blart$/ { inside = 1; next }
            /^# END blart$/ { inside = 0; next }
            inside && !($1 in skip)' "$SSHD_CONFIG"
        printf '# END blart\n'
        awk '/^# BEGIN blart$/ { inside = 1 } !inside { print } /^# END blart$/ { inside = 0 }' "$SSHD_CONFIG"
    } >"$new"

    if have sshd && ! sshd -t -f "$new"; then
        result FAIL 'sshd rejected the new configuration; nothing was changed'
        return 0
    fi
    backup "$SSHD_CONFIG" || die 'cannot back up the SSH configuration'
    # Writing into the existing file keeps its owner, mode and security label.
    cat "$new" >"$SSHD_CONFIG" || die "cannot write $SSHD_CONFIG"

    settings=$(ssh_effective "$SSHD_CONFIG")
    for change in "${changes[@]}"; do
        key=${change%% *}
        [ "$key" != Protocol ] || continue
        [ "$(ssh_value "$key" "$settings")" = "${change#* }" ] ||
            result WARN "$key is still overridden elsewhere"
    done

    if have systemctl && { systemctl is-active --quiet ssh || systemctl is-active --quiet sshd; }; then
        if systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null; then
            say '  SSH reloaded. Test a new login before closing this session.'
        else
            result WARN 'could not reload SSH; reload it by hand'
        fi
    else
        say '  Reload or restart SSH to apply, then test a new login.'
    fi
}

harden_firewall() {
    local port listening=''

    [ "$firewall_on" = 0 ] || return 0
    [ "${#ssh_ports[@]}" -gt 0 ] || ssh_ports=(22)
    if have ss; then
        listening=$(ss -Htln 2>/dev/null |
            awk '$4 !~ /^(127\.|\[::1\])/ { n = split($4, part, ":"); print part[n] }' |
            sort -un | tr '\n' ' ')
    fi
    [ -z "$listening" ] || say "  Listening TCP ports: $listening(only SSH will be allowed)"

    if have ufw; then
        confirm "allow SSH (${ssh_ports[*]}) and enable UFW" || return 0
        for port in "${ssh_ports[@]}"; do
            if ! ufw allow "$port/tcp" >/dev/null; then
                result FAIL "could not allow port $port; UFW was not enabled"
                return 0
            fi
        done
        ufw --force enable >/dev/null || result FAIL 'could not enable UFW'
    elif have firewall-offline-cmd && have systemctl; then
        confirm "allow SSH (${ssh_ports[*]}) and enable firewalld" || return 0
        for port in "${ssh_ports[@]}"; do
            if ! firewall-offline-cmd "--add-port=$port/tcp" >/dev/null; then
                result FAIL "could not allow port $port; firewalld was not enabled"
                return 0
            fi
        done
        systemctl enable --now firewalld || result FAIL 'could not enable firewalld'
    else
        say '  Install ufw or firewalld, then run harden again.'
    fi
}

harden_accounts() {
    local user

    for user in ${empty_users[@]+"${empty_users[@]}"}; do
        confirm "lock the password of $user" || continue
        usermod -p '!' "$user" || result FAIL "could not lock $user"
    done

    if [ "$shadow_loose" -eq 1 ] && confirm 'set /etc/shadow to mode 640'; then
        chmod 640 "$ROOT/etc/shadow" || result FAIL 'could not change /etc/shadow'
    fi
}

harden_services() {
    local service unit

    if [ "$fail2ban_on" -eq 0 ]; then
        if have fail2ban-server && have systemctl; then
            if confirm 'enable and start fail2ban'; then
                systemctl enable --now fail2ban || result FAIL 'could not start fail2ban'
            fi
        else
            say '  Install fail2ban (apt install fail2ban, or dnf install fail2ban).'
        fi
    fi

    have systemctl || return 0
    for service in ${running_services[@]+"${running_services[@]}"}; do
        confirm "stop and disable $service" || continue
        # A socket unit would start the service again on the next connection.
        for unit in "$service.socket" "$service.service"; do
            systemctl cat "$unit" >/dev/null 2>&1 || continue
            systemctl disable --now "$unit" || result FAIL "could not disable $unit"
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
    sysctl -q -p "$SYSCTL_FILE" || result FAIL 'could not apply the sysctl settings'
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
    while [ "$#" -gt 0 ]; do
        case $1 in
            audit | harden) command_name=$1 ;;
            -r | --report | -m | --max | -p | --profile)
                [ -n "${2-}" ] || die "$1 requires a value"
                case $1 in
                    -r | --report) report=$2 ;;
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
    [ -r "$ROOT/etc/passwd" ] || die 'this does not look like a Linux system'

    if [ "$command_name" = harden ] && [ "$dry_run" -eq 0 ]; then
        is_root || die 'harden needs root (or use --dry-run)'
        [ "$assume_yes" -eq 1 ] || [ -t 0 ] || die 'harden needs a terminal, --yes or --dry-run'
    fi

    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP

    if [ -n "$report" ]; then
        # The report describes weaknesses, so keep it private.
        [ ! -L "$report" ] || die "$report is a symbolic link"
        (umask 077 && : >"$report" && chmod 600 "$report") || die "cannot write $report"
    fi

    say "blart security audit: $(uname -n), $(date '+%F %T')"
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
        return 0
    fi
    [ "$failures" -eq 0 ] || return 1
}

main "$@"

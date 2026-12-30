#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : fireman.sh
# Description  : Manage a scoped nftables firewall with profiles and rollback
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
# Platform     : Debian/Ubuntu, RHEL/Fedora and derivatives, SUSE/openSUSE, Arch
# Dependencies : nftables 0.9.3+, GNU coreutils, util-linux flock, diff, awk,
#                systemd 219+ for changes;
#                logger is optional. See README.md for installation commands.
# Permissions  : Status/help need no elevation; kernel queries may need root.
#                Staging, history and changes require root. No implicit sudo.
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# A line-oriented TUI and CLI manage only the inet fireman nftables table.
# Enabling it denies unsolicited inbound traffic except loopback, ICMP,
# established/related connections and selected source-restricted profiles.
# Outbound and forwarding traffic are not restricted by Fireman. Other tables
# remain intact and can still block traffic allowed here. UFW and firewalld
# must not be active. "Off" removes ONLY Fireman's table, not other firewalls.
#
# Changes are checked, backed up and applied atomically. A systemd timer restores
# the previous table after 30 seconds unless confirmed. The timer also works if
# this process exits or SSH disconnects. A saved root-owned script is used for
# recovery. Interrupted transactions are recovered before the next change.
# Confirmed configurations are restored at boot by a Fireman systemd service.
# Custom profiles are data, never sourced as shell code.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   bash fireman.sh [command] [arguments]
#
# Arguments:
#   tui                         Interactive menu (default)
#   status | rules | profiles  Show state, live rules or available profiles
#   stage NAME [NAME ...]      Replace candidate using one or more profiles
#   preview                     Show candidate and validate nftables syntax
#   commit | on | off           Apply candidate, enable candidate, or remove table
#   confirm ID                  Keep a pending change after testing new access
#   backup | versions           Save current owned table or list saved versions
#   rollback ID                 Restore a saved version with timed confirmation
#   diff ID ID                  Compare two saved versions
#   help | --help | --version  Help or version
#
# Examples:
#   bash fireman.sh status
#   sudo bash fireman.sh stage ssh-server web-server grafana
#   sudo bash fireman.sh preview
#   sudo bash fireman.sh commit
#   sudo bash fireman.sh rollback 20261230T120000-1234
#
# Input        : Profile names, prompted client CIDRs, root-owned profile data
# Output       : TUI, nft rules, private versions under /var/lib/fireman and log
#                /var/log/fireman/events.log (5 MiB rotation); optional syslog
# Exit Status  : 0 success, 1 operation failed/rolled back, 2 invalid input,
#                3 unsupported system, 130 interrupted
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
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
# Do not use a caller-controlled PATH for privileged firewall operations.
PATH=/usr/sbin:/usr/bin:/sbin:/bin
VERSION=1.0.0
STATE=/var/lib/fireman
LOGDIR=/var/log/fireman
CUSTOM=/etc/fireman/profiles.tsv
UNIT=/etc/systemd/system/fireman.service
TIMEOUT=30
LOG_READY=0
LOG_AVAILABLE=1

# Report a sanitised error to stderr and audit it when logging is ready.
error() {
    printf 'fireman: %s\n' "${*//[[:cntrl:]]/?}" >&2
    [ "$LOG_READY" -eq 0 ] || log "ERROR $*"
}
# Report MESSAGE and exit with STATUS, defaulting to 1.
die() {
    error "$1"; exit "${2:-1}"
}
# Reject privileged operations unless the effective user is root.
root() { [ "$EUID" -eq 0 ] || {
    error 'run this operation as root (sudo bash fireman.sh ...)'; return 1
}; }

# Print CLI syntax, rule ownership, recovery policy and configuration locations.
usage() {
    cat <<'EOF'
Usage: fireman.sh [tui|status|rules|profiles|stage NAME...|preview|commit|on|off]
                  [confirm ID|backup|versions|rollback ID|diff ID ID|help]

Manages ONLY the inet fireman table. On: default-deny inbound, allow outbound.
Other tables remain intact and may block these allowances. Off is not a global
firewall shutdown. Requires nftables; refuses active UFW/firewalld.
Stage prompts for source networks. Use "public" only for deliberately public
services. A change rolls back after 30 seconds unless confirmed.
History: /var/lib/fireman   Log: /var/log/fireman/events.log
Custom profiles: /etc/fireman/profiles.tsv (name<TAB>tcp|udp<TAB>ports).
See security/README.md before managing a remotely accessed machine.
EOF
}

# Create PATH if missing; require a root-owned, mode-700, non-symlink directory.
safe_dir() {
    local path=$1
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
        mkdir -m 700 -- "$path" || return 1
    fi
    [ ! -L "$path" ] && [ -d "$path" ] &&
        [ "$(stat -c %u "$path")" = 0 ] &&
        [ "$(stat -c %a "$path")" = 700 ] ||
        {
            error "unsafe directory: $path (must be root-owned, mode 700, not a symlink)"; return 1
        }
}

# Test that PATH is a root-owned regular file with restrictive permissions.
# Reject symlinks, executable files and group/other write access.
safe_file() {
    [ ! -L "$1" ] && [ -f "$1" ] && [ "$(stat -c %u "$1")" = 0 ] &&
        [[ $(stat -c %a "$1") =~ ^[046][04]0$ ]]
}

# Initialise private state and acquire the operation lock on descriptor 9.
# Arguments: lock wait seconds (default 5), normal|recovery (default normal).
# Recovery mode allows rollback to proceed when audit storage is unavailable.
init_state() {
    root || return 1
    umask 077
    safe_dir "$STATE" || return 1
    safe_dir "$STATE/versions" || return 1
    if [ -e "$STATE/lock" ] || [ -L "$STATE/lock" ]; then
        safe_file "$STATE/lock" || {
            error 'unsafe lock file'; return 1
        }
    fi
    exec 9>"$STATE/lock"
    flock -w "${1:-5}" 9 || {
        error 'another Fireman operation is running'; return 1
    }
    if [ "${2:-normal}" = recovery ]; then
        LOG_AVAILABLE=0
        if [ -d "$LOGDIR" ] && safe_dir "$LOGDIR" && safe_file "$LOGDIR/events.log"; then
            LOG_AVAILABLE=1
            LOG_READY=1
        else
            printf 'fireman: audit storage unavailable; recovery will still run\n' >&2
        fi
        return 0
    fi
    safe_dir "$LOGDIR" || return 1
    if [ -e "$LOGDIR/events.log" ] || [ -L "$LOGDIR/events.log" ]; then
        safe_file "$LOGDIR/events.log" || {
            error 'unsafe log file'; return 1
        }
        if [ "$(stat -c %s "$LOGDIR/events.log")" -gt 5242880 ]; then
            mv -T -- "$LOGDIR/events.log" "$LOGDIR/events.log.1" || return 1
        fi
    fi
    touch "$LOGDIR/events.log" || return 1
    chmod 600 "$LOGDIR/events.log" || return 1
    LOG_READY=1
}

# Append a sanitised UTC audit event with process and actor IDs.
# Also send it to syslog when available; private-log failures return nonzero.
log() {
    local message=${*//[[:cntrl:]]/?} actor=${SUDO_UID:-$EUID}
    [ "$LOG_AVAILABLE" -eq 1 ] || return 1
    [[ $actor =~ ^[0-9]+$ ]] || actor=$EUID
    printf '%s pid=%s uid=%s actor=%s %s\n' "$(date -u +%FT%TZ)" "$$" "$EUID" \
        "$actor" "$message" >>"$LOGDIR/events.log" ||
        {
            printf 'fireman: cannot write audit log; operation stopped\n' >&2; return 1
        }
    if command -v logger >/dev/null; then
        logger -t fireman -p auth.notice -- "$message" ||
            printf 'fireman: syslog unavailable (private audit log was written)\n' >&2
    fi
}

# Execute the supplied command and audit its arguments and exit status.
# Do not execute it if the initial audit event cannot be written.
run() {
    local status=0 command
    printf -v command '%q ' "$@"
    log "COMMAND $command" || return 1
    "$@" || status=$?
    log "RESULT status=$status $command" || return 1
    return "$status"
}

# Verify the Linux distribution, required tools and minimum nftables version.
# Parse os-release as data rather than executing its contents.
platform() {
    local key value id='' like=''
    [ "$(uname -s)" = Linux ] || {
        error 'only Linux is supported'; return 3
    }
    [ -r /etc/os-release ] || {
        error '/etc/os-release is missing'; return 3
    }
    while IFS='=' read -r key value; do
        value=${value//\"/}
        value=${value//\'/}
        case $key in ID) id=$value ;; ID_LIKE) like=$value ;; esac
    done </etc/os-release
    case " $id $like " in
        *' debian '* | *' ubuntu '* | *' rhel '* | *' fedora '* | *' centos '* | \
            *' rocky '* | *' almalinux '* | *' ol '* | *' suse '* | *' sles '* | \
            *' opensuse '* | *' opensuse-leap '* | *' opensuse-tumbleweed '* | *' arch '*)
            ;;
        *)
            error "unsupported distribution: $id"; return 3
            ;;
    esac
    local tool
    for tool in nft flock awk stat diff; do
        command -v "$tool" >/dev/null ||
            {
                error "missing tool: $tool (see README.md)"; return 3
            }
    done
    local version major minor patch
    version=$(nft --version) || {
        error 'cannot query nftables version'; return 3
    }
    if [[ $version =~ v([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
        major=${BASH_REMATCH[1]}
        minor=${BASH_REMATCH[2]}
        patch=${BASH_REMATCH[3]}
        if [ "$major" -ge 1 ] ||
            { [ "$minor" -gt 9 ] || { [ "$minor" -eq 9 ] && [ "$patch" -ge 3 ]; }; }; then
            return 0
        fi
    fi
    error 'nftables 0.9.3 or later is required'
    return 3
}

# Refuse changes while firewalld/UFW is active or UFW status is indeterminate.
conflicts() {
    if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
        error 'firewalld is running; choose one manager, do not mix them'
        return 1
    fi
    if command -v ufw >/dev/null; then
        local state
        state=$(ufw status) || {
            error 'cannot determine UFW state'; return 1
        }
        if [[ $state == *'Status: active'* ]]; then
            error 'UFW is active; choose one manager, do not mix them'
            return 1
        fi
    fi
}

# Emit the built-in profile catalogue as name, protocol and port-list TSV rows.
builtins() {
    # Clients need no inbound exceptions with unrestricted outbound traffic.
    cat <<'EOF'
ssh-server	tcp	22
ssh-client	none	-
web-server	tcp	80,443
web-client	none	-
dns-server	udp	53
dns-server	tcp	53
file-smb	tcp	445
file-nfs	tcp	2049
file-sftp	tcp	22
grafana	tcp	3000
prometheus	tcp	9090
node-exporter	tcp	9100
alertmanager	tcp	9093
postgresql	tcp	5432
mysql	tcp	3306
redis	tcp	6379
mail-server	tcp	25,465,587,993
ldap	tcp	636
ntp-server	udp	123
wireguard	udp	51820
openvpn	udp	1194
syslog-tls	tcp	6514
mqtt-tls	tcp	8883
rdp	tcp	3389
dhcp-server	udp	67,547
dhcp-client	udp	68,546
EOF
}

# Combine built-in profiles with trusted custom TSV data, if present.
# Check custom-file and directory ownership before reading; never source them.
profile_data() {
    builtins
    if [ -e "$CUSTOM" ] || [ -L "$CUSTOM" ]; then
        local directory=${CUSTOM%/*}
        if [ -L "$directory" ] || [ "$(stat -c %u "$directory")" != 0 ] ||
            [ "$((8#$(stat -c %a "$directory") & 8#022))" -ne 0 ]; then
            error 'unsafe custom profile directory'
            return 1
        fi
        safe_file "$CUSTOM" || {
            error "unsafe profile file: $CUSTOM"; return 1
        }
        cat "$CUSTOM"
    fi
}

# Accept a bounded lowercase profile identifier, excluding nft syntax.
valid_name() { [[ $1 =~ ^[a-z][a-z0-9-]{0,39}$ ]]; }
# Accept a decimal TCP/UDP port from 1 to 65535, including leading zeroes.
valid_port() {
    [[ $1 =~ ^[0-9]{1,5}$ ]] && [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le 65535 ]
}
# Check CIDR token characters; nftables later validates the address and prefix.
valid_source() {
    # nft -c verifies the address/prefix itself; this guard excludes nft syntax.
    [[ $1 =~ ^[0-9a-fA-F:.]+/[0-9]{1,3}$ ]]
}
# Accept only generated version IDs, preventing path traversal in history lookups.
valid_id() { [[ $1 =~ ^[0-9]{8}T[0-9]{6}-[0-9]+$ ]]; }

# Display the combined profile catalogue with protocol and port headings.
show_profiles() {
    printf 'Profile\tProtocol\tPorts (client profiles open no inbound ports)\n'
    profile_data
}

# Build a candidate from the supplied profile names and prompted client CIDRs.
# Deduplicate and validate it before replacing the previous candidate;
# failures leave the candidate and live firewall unchanged.
stage() {
    local data name proto ports port sources source line tmp found
    data=$(profile_data) || return 1
    tmp=$(mktemp "$STATE/stage.XXXXXX") || return 1
    : >"$tmp"
    for name; do
        valid_name "$name" || {
            error "invalid profile: $name"
            rm -f "$tmp"; return 2
        }
        found=0
        while IFS=$'\t' read -r line proto ports <&3; do
            [ "$line" = "$name" ] || continue
            found=1
            if [ "$proto" = none ] && [ "$ports" = - ]; then
                printf '%s: no inbound exception required\n' "$name"
                continue
            fi
            [[ $proto = tcp || $proto = udp ]] && [[ $ports =~ ^[0-9]+(,[0-9]+)*$ ]] ||
                {
                    error "invalid profile definition: $name"
                    rm -f "$tmp"; return 2
                }
            printf '%s (%s/%s) client CIDRs (space-separated, or public): ' "$name" "$ports" "$proto"
            IFS= read -r sources || {
                rm -f "$tmp"
                error 'input ended; candidate unchanged'; return 1
            }
            [ "$sources" != public ] || sources='0.0.0.0/0 ::/0'
            [ -n "$sources" ] || {
                rm -f "$tmp"
                error 'a source CIDR is required'; return 2
            }
            local -a port_list
            IFS=',' read -r -a port_list <<<"$ports"
            for port in "${port_list[@]}"; do
                valid_port "$port" || {
                    rm -f "$tmp"
                    error "invalid port: $port"; return 2
                }
                for source in $sources; do
                    valid_source "$source" || {
                        rm -f "$tmp"
                        error "invalid source: $source"; return 2
                    }
                    printf '%s\t%s\t%s\t%s\n' "$name" "$proto" "$((10#$port))" "$source" >>"$tmp"
                done
            done
        done 3<<<"$data"
        [ "$found" -eq 1 ] || {
            rm -f "$tmp"
            error "unknown profile: $name"; return 2
        }
    done
    sort -u "$tmp" -o "$tmp" || {
        rm -f "$tmp"; return 1
    }
    compile "$tmp" >"$STATE/check.nft" || {
        rm -f "$tmp"; return 1
    }
    check_rules "$STATE/check.nft" || {
        rm -f "$tmp"; return 1
    }
    log "STAGE profiles=$* (candidate only)" || {
        rm -f "$tmp"; return 1
    }
    mv -T "$tmp" "$STATE/candidate.tsv"
}

# Convert candidate TSV FILE into an inet fireman table on stdout.
# Add the default-deny input policy and source-restricted profile allowances.
compile() {
    local name proto port source family
    cat <<'EOF'
table inet fireman {
    chain input {
        type filter hook input priority 10; policy drop;
        iifname "lo" accept
        ct state invalid drop
        ct state established,related accept
        ip protocol icmp accept
        meta l4proto ipv6-icmp accept
EOF
    while IFS=$'\t' read -r name proto port source; do
        [ -n "$name" ] || continue
        if ! valid_name "$name" || [[ $proto != tcp && $proto != udp ]] ||
            ! valid_port "$port" || ! valid_source "$source"; then
            error 'invalid candidate rule'
            return 2
        fi
        family=ip
        [[ $source != *:* ]] || family=ip6
        printf '        %s saddr %s %s dport %s counter accept comment "%s"\n' \
            "$family" "$source" "$proto" "$port" "fireman:$name"
    done <"$1"
    printf '        counter comment "fireman:blocked"\n    }\n}\n'
}

# Query Fireman's live table: return 0 if present, 1 if absent, 2 on query error.
has_table() {
    # A successful ruleset query distinguishes absence from a permissions error.
    nft list tables >"$STATE/tables" || {
        error 'cannot query nftables'; return 2
    }
    grep -qx 'table inet fireman' "$STATE/tables"
}

# Emit an atomic replacement batch for rules FILE, deleting only the owned
# table if it exists. An empty FILE disables Fireman's table.
batch() {
    local status
    has_table
    status=$?
    [ "$status" -ne 2 ] || return 1
    [ "$status" -ne 0 ] || printf 'delete table inet fireman\n'
    cat "$1"
}

# Build the replacement batch for FILE and validate it without applying changes.
check_rules() {
    if ! batch "$1" >"$STATE/batch.nft" || ! nft -c -f "$STATE/batch.nft"; then
        error 'nftables validation failed; live rules unchanged'
        return 1
    fi
}

# Validate and apply rules FILE as one audited nftables transaction.
apply() {
    check_rules "$1" && run nft -f "$STATE/batch.nft"
}

# Validate and apply recovery FILE even if logging fails; report lost auditing
# explicitly so a log-storage failure cannot prevent emergency restoration.
apply_recovery() {
    local rc=0
    check_rules "$1" || return 1
    # Losing logging must not strand an administrator behind unconfirmed rules.
    log 'COMMAND recovery: nft -f batch.nft' ||
        printf 'fireman: audit unavailable; attempting emergency rollback\n' >&2
    nft -f "$STATE/batch.nft" || rc=$?
    log "RESULT recovery status=$rc" ||
        printf 'fireman: could not log recovery result (status %s)\n' "$rc" >&2
    return "$rc"
}

# Save the owned live table, candidate and custom profiles in a unique version.
# Disabled state is an empty rules file; publish the version ID in SNAPSHOT.
snapshot() {
    local id status stamp serial=$$
    stamp=$(date -u +%Y%m%dT%H%M%S)
    id=$stamp-$serial
    while [ -e "$STATE/versions/$id" ]; do
        serial=$((serial + 1))
        id=$stamp-$serial
    done
    mkdir -m 700 "$STATE/versions/$id" || return 1
    has_table
    status=$?
    [ "$status" -ne 2 ] || return 1
    if [ "$status" -eq 0 ]; then
        nft -nn -s list table inet fireman >"$STATE/versions/$id/rules.nft" || return 1
    else
        : >"$STATE/versions/$id/rules.nft"
    fi
    if [ -f "$STATE/candidate.tsv" ]; then
        cp "$STATE/candidate.tsv" "$STATE/versions/$id/candidate.tsv" || return 1
    fi
    if [ -e "$CUSTOM" ] || [ -L "$CUSTOM" ]; then
        profile_data >/dev/null || return 1
        cp "$CUSTOM" "$STATE/versions/$id/profiles.tsv" || return 1
    fi
    log "BACKUP id=$id" || return 1
    SNAPSHOT=$id
}

# Validate version ID and its saved rules file, then print the trusted path.
version_file() {
    if ! valid_id "$1" || ! safe_file "$STATE/versions/$1/rules.nft"; then
        error 'invalid or missing version'
        return 2
    fi
    printf '%s/versions/%s/rules.nft\n' "$STATE" "$1"
}

# Require systemd rollback support and verify the boot-unit ownership marker.
# Save a trusted root-owned script copy for independent recovery execution.
recovery_ready() {
    if [ ! -d /run/systemd/system ] || ! command -v systemd-run >/dev/null; then
        error 'changes require running systemd for independent timed rollback'
        return 1
    fi
    [ ! -L "$UNIT" ] || {
        error 'unsafe boot service symlink'; return 1
    }
    if [ -e "$UNIT" ] && ! grep -q '^# Managed by Fireman$' "$UNIT"; then
        error 'fireman.service already exists and is not owned by Fireman'
        return 1
    fi
    local script
    script=$(readlink -f "${BASH_SOURCE[0]}") || return 1
    [ "$(stat -c %u "$script")" = 0 ] && [ ! -L "$script" ] &&
        [ "$((8#$(stat -c %a "$script") & 8#022))" -eq 0 ] ||
        {
            error 'install Fireman as a root-owned script without group/other write access'; return 1
        }
    cp "$script" "$STATE/recovery.sh.tmp" && chmod 700 "$STATE/recovery.sh.tmp" &&
        mv -T "$STATE/recovery.sh.tmp" "$STATE/recovery.sh" || return 1
}

# Restore live and boot rules only when ID still matches the pending change.
# Ignore stale watchdogs; clear pending state only after restoration succeeds.
restore_pending() {
    local id=$1
    [ -f "$STATE/pending" ] || return 0
    [ "$(cat "$STATE/pending")" = "$id" ] || return 0
    log "ROLLBACK begin id=$id" ||
        printf 'fireman: could not log rollback; attempting recovery anyway\n' >&2
    apply_recovery "$STATE/versions/$id/rules.nft" || return 1
    cp "$STATE/versions/$id/rules.nft" "$STATE/committed.nft.tmp" &&
        mv -T "$STATE/committed.nft.tmp" "$STATE/committed.nft" || return 1
    rm -f "$STATE/pending" || return 1
    log "ROLLBACK restored id=$id" ||
        printf 'fireman: rollback restored but audit log is unavailable\n' >&2
}

# Restore any unresolved transaction before another mutation and stop its timer.
recover() {
    local id
    [ ! -f "$STATE/pending" ] || {
        id=$(cat "$STATE/pending")
        valid_id "$id" || {
            error 'invalid pending transaction'; return 1
        }
        restore_pending "$id" || return 1
        run systemctl stop "fireman-rollback-$id.timer" || return 1
    }
}

# Save rules FILE for boot and install/enable the Fireman restoration service.
persist() {
    cp "$1" "$STATE/committed.nft.tmp" &&
        mv -T "$STATE/committed.nft.tmp" "$STATE/committed.nft" || return 1
    cat >"$STATE/service.tmp" <<'EOF'
# Managed by Fireman
[Unit]
Description=Restore Fireman-owned nftables firewall
After=nftables.service
Before=network-pre.target
Wants=network-pre.target
[Service]
Type=oneshot
ExecStart=/bin/bash /var/lib/fireman/recovery.sh --boot
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
    install -m 644 "$STATE/service.tmp" "$UNIT" || return 1
    run systemctl daemon-reload && run systemctl enable fireman.service
}

# Confirm pending ID before its deadline: persist rules, stop recovery and save
# a committed version. Expiry or persistence failure restores the previous rules.
confirm_transaction() {
    local id=$1
    valid_id "$id" || {
        error 'invalid transaction ID'; return 2
    }
    [ -f "$STATE/pending" ] && [ "$(cat "$STATE/pending")" = "$id" ] ||
        {
            error 'transaction expired or is not pending'; return 1
        }
    if [ "$(date +%s)" -ge "$(cat "$STATE/deadline")" ]; then
        restore_pending "$id"
        error 'confirmation window expired'
        return 1
    fi
    # Keep the timer live until persistence succeeds; failure restores old state.
    persist "$STATE/proposed.nft" || {
        restore_pending "$id"
        error 'could not persist the configuration'
        return 1
    }
    log "CONFIRM id=$id" || return 1
    rm -f "$STATE/pending" || return 1
    run systemctl stop "fireman-rollback-$id.timer" || return 1
    snapshot || return 1
    printf 'Committed version: %s\n' "$SNAPSHOT"
}

# Back up the live table, arm timed recovery and apply target rules FILE.
# Release the lock while awaiting KEEP or external confirmation, allowing the
# independent watchdog to restore rules if access is lost or confirmation fails.
transaction() {
    local target=$1 id answer
    conflicts && recover && recovery_ready || return 1
    check_rules "$target" || return 1
    snapshot || return 1
    id=$SNAPSHOT
    # Ensure reboot recovery restores the pre-change rules, including on the
    # first transaction when no boot service has been installed yet.
    persist "$STATE/versions/$id/rules.nft" || return 1
    cp "$target" "$STATE/proposed.nft" || return 1
    printf '%s\n' "$(($(date +%s) + TIMEOUT))" >"$STATE/deadline" || return 1
    printf '%s\n' "$id" >"$STATE/pending" || return 1
    log "TRANSACTION id=$id timeout=$TIMEOUT" || return 1
    if ! run systemd-run --quiet --unit="fireman-rollback-$id" --on-active="${TIMEOUT}s" \
        --timer-property=AccuracySec=1s /bin/bash "$STATE/recovery.sh" --watchdog "$id"; then
        rm -f "$STATE/pending"
        error 'could not arm recovery; no firewall change was applied'
        return 1
    fi
    if ! apply "$STATE/proposed.nft"; then
        restore_pending "$id"
        error 'apply failed; recovery remains armed if immediate restore failed'
        return 1
    fi
    printf 'Pending %s: test a NEW connection, then confirm within %ss.\n' "$id" "$TIMEOUT"
    printf 'From another session: sudo bash fireman.sh confirm %s\n' "$id"
    flock -u 9 || return 1
    if [ -t 0 ]; then
        printf 'Type KEEP to commit (anything else rolls back): '
        IFS= read -r -t "$TIMEOUT" answer || answer=''
        flock -w 5 9 || return 1
        if [ "$answer" = KEEP ]; then
            confirm_transaction "$id"
        elif [ -f "$STATE/pending" ]; then
            restore_pending "$id"
            error 'change rolled back'
            return 1
        else
            error 'confirmation window expired (or confirmed in another session)'
            return 1
        fi
    else
        printf 'No terminal: recovery stays armed until confirmed externally.\n'
    fi
}

# Report whether Fireman's table exists and show it alongside other table names.
# This is a read-only kernel query, not a global firewall enablement check.
status() {
    local tables
    printf 'Fireman manages inet fireman only; other tables can impose restrictions.\n'
    tables=$(nft list tables) || {
        error 'cannot read kernel rules; try sudo for status'; return 1
    }
    printf '%s\n' "$tables"
    if grep -qx 'table inet fireman' <<<"$tables"; then
        printf 'Fireman: ON (default-deny inbound)\n'
        nft -nn list table inet fireman
    else
        printf 'Fireman: OFF (other firewalls may still be active)\n'
    fi
}

# Display all native nftables rules, including other managers' tables, read-only.
rules() {
    printf 'All nftables rules (only inet fireman is managed by this script):\n'
    nft -nn -a list ruleset || {
        error 'cannot read kernel rules; try sudo for rules'
        return 1
    }
}

# Compile, display and validate the staged candidate without changing live rules.
preview() {
    [ -f "$STATE/candidate.tsv" ] || {
        error 'stage profiles first'; return 1
    }
    compile "$STATE/candidate.tsv" >"$STATE/preview.nft" || return 1
    cat "$STATE/preview.nft"
    check_rules "$STATE/preview.nft"
}

# Route a privileged CLI/TUI action to staging, history or transaction handlers.
# The caller is responsible for holding the operation lock.
dispatch_command() {
    local command=$1 file left right
    shift
    case $command in
        stage)
            [ "$#" -gt 0 ] || {
                error 'stage needs profile names'; return 2
            }
            [ ! -f "$STATE/pending" ] || {
                error 'confirm or await pending rollback first'; return 1
            }
            stage "$@"
            ;;
        preview) preview ;;
        commit | on)
            preview && transaction "$STATE/preview.nft"
            ;;
        off)
            : >"$STATE/off.nft"
            transaction "$STATE/off.nft"
            ;;
        confirm)
            [ "$#" -eq 1 ] || return 2
            confirm_transaction "$1"
            ;;
        backup) snapshot && printf 'Backup: %s\n' "$SNAPSHOT" ;;
        versions) find "$STATE/versions" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort ;;
        rollback)
            [ "$#" -eq 1 ] || return 2
            file=$(version_file "$1") && transaction "$file"
            ;;
        diff)
            [ "$#" -eq 2 ] || return 2
            left=$(version_file "$1") && right=$(version_file "$2") || return 2
            diff -u "$left" "$right"
            local rc=$?
            [ "$rc" -le 1 ]
            ;;
        *)
            error "unknown command: $command"; return 2
            ;;
    esac
}

# Acquire the operation lock, audit and run one action, then release the lock.
dispatch() {
    local rc=0
    flock -w 5 9 || {
        error 'another Fireman operation is running'; return 1
    }
    log "ACTION $*" || return 1
    dispatch_command "$@" || rc=$?
    flock -u 9 || return 1
    return "$rc"
}

# Run the terminal menu, collect profile/version selections and dispatch actions.
# Read-only displays do not acquire the mutation lock.
tui() {
    local choice args
    [ -t 0 ] && [ -t 1 ] || {
        error 'TUI requires a terminal; use CLI commands'; return 2
    }
    while :; do
        printf '\nFireman %s\n' "$VERSION"
        printf '%s\n' '1 Status   2 Rules   3 Profiles   4 Stage profiles   5 Preview' \
            '6 Commit   7 On      8 Off        9 Backup          10 Versions' \
            '11 Rollback version  12 Diff versions  0 Quit'
        printf '> '
        IFS= read -r choice || return 0
        case $choice in
            0) return 0 ;;
            1) status || error 'status query failed' ;;
            2) rules || error 'rule query failed' ;;
            3) show_profiles || error 'cannot read profiles' ;;
            4)
                printf 'Profile names (space separated): '
                IFS= read -r args || return 0
                local -a selected
                read -r -a selected <<<"$args"
                dispatch stage ${selected[@]+"${selected[@]}"} || error 'staging failed'
                ;;
            5) dispatch preview || error 'preview failed' ;;
            6) dispatch commit || error 'commit failed' ;;
            7) dispatch on || error 'enable failed' ;;
            8) dispatch off || error 'disable failed' ;;
            9) dispatch backup || error 'backup failed' ;;
            10) dispatch versions || error 'history unavailable' ;;
            11)
                printf 'Version ID: '
                IFS= read -r args || return 0
                dispatch rollback "$args" || error 'rollback failed'
                ;;
            12)
                printf 'Two version IDs (space separated): '
                IFS= read -r args || return 0
                local -a ids
                read -r -a ids <<<"$args"
                dispatch diff ${ids[@]+"${ids[@]}"} || error 'diff failed'
                ;;
            *) error 'choose a listed number' ;;
        esac
    done
}

# Validate CLI arguments and platform; serve read-only commands directly.
# Initialise privileged state for mutations, the TUI and internal recovery modes.
main() {
    local command=${1:-tui}
    [ "$#" -eq 0 ] || shift
    case $command in
        tui | help | --help | -h | --version | status | rules | profiles | \
            preview | commit | on | off | backup | versions | --boot)
            [ "$#" -eq 0 ] || {
                error "$command takes no arguments"; return 2
            }
            ;;
        confirm | rollback | --watchdog)
            [ "$#" -eq 1 ] || {
                error "$command requires one version ID"; return 2
            }
            ;;
        diff)
            [ "$#" -eq 2 ] || {
                error 'diff requires two version IDs'; return 2
            }
            ;;
        stage)
            [ "$#" -gt 0 ] || {
                error 'stage needs profile names'; return 2
            }
            ;;
        *)
            error "unknown command: $command"; return 2
            ;;
    esac
    case $command in
        help | --help | -h)
            usage; return
            ;;
        --version)
            printf '%s\n' "$VERSION"; return
            ;;
    esac
    platform || return $?
    case $command in
        status)
            status; return
            ;;
        rules)
            rules; return
            ;;
        profiles)
            show_profiles; return
            ;;
    esac
    local wait=5 mode=normal
    [ "$command" != --watchdog ] || wait=60
    case $command in --watchdog | --boot) mode=recovery ;; esac
    init_state "$wait" "$mode" || return 1
    trap 'error "interrupted; any pending recovery timer remains armed"; exit 130' INT TERM
    if ! log "START command=$command arguments=$*"; then
        [ "$mode" = recovery ] || return 1
        printf 'fireman: recovery proceeding without audit logging\n' >&2
    fi
    case $command in
        --watchdog)
            [ "$#" -eq 1 ] && valid_id "$1" || return 2
            restore_pending "$1"
            ;;
        --boot)
            # Recover a reboot during an unconfirmed transaction first.
            if [ -f "$STATE/pending" ]; then
                restore_pending "$(cat "$STATE/pending")" || return 1
            fi
            conflicts || return 1
            [ ! -f "$STATE/committed.nft" ] || apply_recovery "$STATE/committed.nft"
            ;;
        tui)
            # Release between operations so watchdogs and external confirms run.
            flock -u 9
            # Each menu action obtains its own lock through dispatch below.
            tui
            ;;
        *) dispatch "$command" "$@" ;;
    esac
}

if [[ ${BASH_SOURCE[0]} = "$0" ]]; then
    main "$@"
    rc=$?
    if [ "$LOG_READY" -eq 1 ]; then
        log "END status=$rc" || rc=1
    fi
    exit "$rc"
fi

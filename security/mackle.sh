#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : mackle.sh
# Description  : Explain and manage Linux ACLs, extended attributes and file caps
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
# Platform     : Linux: Debian/Ubuntu, RHEL derivatives, SUSE/openSUSE and Arch
# Dependencies : GNU coreutils 8.22+; acl 2.2.51+ (getfacl/setfacl),
#                attr 2.4.46+ (getfattr), libcap 2.48+ (getcap/setcap).
#                Only tools needed by the selected command are required.
# Permissions  : Read with current permissions; ACL changes require ownership
#                or suitable privilege. Setting file caps requires CAP_SETFCAP.
#                No implicit sudo, recursion or package installation.
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# Display numeric ACL entries, effective rights, inheritance, named extended
# attributes and file capabilities with plain-English explanations. Opaque
# attributes are identified honestly rather than guessed. Values are displayed
# as bounded escaped-text/hex previews, never evaluated or written to the log.
#
# Changes are explicit, confirmed and followed by a fresh native query.
# setfacl changes preserve the existing ACL mask (--no-mask); include an explicit
# mask entry when needed. This avoids silently widening other entries' rights.
# Multi-file changes are sequential, not transactional. Use trusted, stable
# paths: these native pathname-based tools cannot prevent concurrent replacement.
# Final symlinks and special files are refused; parent symlinks follow normal
# pathname resolution. Linux security policy and mount settings still apply.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   bash mackle.sh [--log-dir DIRECTORY] [--dry-run] [--yes] COMMAND [ARGS]
# Arguments:
#   show FILE...                  Explain ACLs, xattrs and file capabilities
#   acl | attrs | caps FILE...     Explain only the selected metadata
#   set-acl SPEC FILE...           setfacl --no-mask --modify=SPEC
#   remove-acl SPEC FILE...        setfacl --no-mask --remove=SPEC
#   clear-default-acl DIR...       Remove default ACLs, not existing child ACLs
#   set-cap SPEC FILE...           Set file capabilities using libcap syntax
#   clear-cap FILE...              Remove the file capability attribute
#   --dry-run                     Print change commands without applying them
#   --yes                         Explicitly approve changes noninteractively
#   --log-dir DIRECTORY            Absolute, private log directory override
#   -h, --help, help | --version   Help or version; no log is created
# Examples:
#   bash mackle.sh show /srv/application
#   bash mackle.sh --dry-run set-acl u:1001:r-x,m::r-x /srv/application
#   bash mackle.sh set-acl d:u:1001:rwx,d:m::rwx /srv/application
#   sudo bash mackle.sh set-cap cap_net_bind_service=ep /usr/local/bin/server
#   sudo bash mackle.sh --yes clear-cap /usr/local/bin/server
# Input        : Explicit paths and native ACL/capability specifications
# Output       : Headed console reports and one private activity log per run
# Logging      : Root: /var/log/mackle; otherwise XDG_STATE_HOME/mackle
#                (default ~/.local/state/mackle). No automatic log deletion.
# Exit Status  : 0 success; 2 usage; 3 missing requirements; native failures retain
#                their status; logging/interpretation failures return 1;
#                130 interrupted, 143 terminated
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
    echo 'mackle: run this script with Bash, not sh' >&2
    exit 3
fi

MACKLE_VERSION=1.0.0

# Show commands, safety boundaries and the difference between previews and exports.
mackle_usage() {
    cat <<'EOF'
Usage: mackle.sh [--log-dir DIR] [--dry-run] [--yes] COMMAND [ARGS]

Reports:
  show FILE...                 ACLs, extended attributes and file capabilities
  acl FILE...                  Access/default ACLs and effective permissions
  attrs FILE...                Named xattrs, explanations and 64-byte previews
  caps FILE...                 File capability sets and their meanings

Changes (confirmation required, or explicitly supply --yes):
  set-acl SPEC FILE...          Modify entries; preserve mask unless specified
  remove-acl SPEC FILE...       Remove entries; preserve remaining mask
  clear-default-acl DIR...      Remove inheritance templates only
  set-cap SPEC FILE...          Replace file capabilities (libcap text syntax)
  clear-cap FILE...             Remove the file capability attribute

Options precede COMMAND. --dry-run shows change commands without executing them.
An optional -- separates FILE arguments. No recursion, sudo or setfattr.
Use numeric UID/GID entries for portable ACL specifications, for example:
  mackle.sh --dry-run set-acl 'u:1001:r-x,m::r-x' /srv/application
  mackle.sh set-acl 'd:u:1001:rwx,d:m::rwx' /srv/application
  mackle.sh remove-acl 'u:1001' /srv/application
  mackle.sh set-cap 'cap_net_bind_service=ep' /usr/local/bin/server

Only existing regular files/directories are accepted; final symlinks are refused.
Changes are sequential, not atomic across files, and may partially succeed.
Do not run privileged changes in paths that untrusted users can replace.
ACL masks may limit new entries. Parent traversal, mount options and security
policy can further restrict access. Default ACLs affect new children, not old ones.
Capability reports describe files, not a running process's actual privileges.

Logs: /var/log/mackle for root; otherwise ${XDG_STATE_HOME:-$HOME/.local/state}/mackle.
--log-dir DIR overrides this. Logs are private and mandatory, including dry runs.
Log paths must be absolute, without symlink or . / .. components.
Reports can contain sensitive metadata. Values are previews, not backup exports.
Use native getfacl/getfattr for complete machine-readable exports.
EOF
}

# Report an error safely and audit it when a log has been opened.
mackle_error() {
    local message=${*//[[:cntrl:]]/?}
    printf 'mackle: %s\n' "$message" >&2
    if [ "${MACKLE_LOG_READY:-0}" -eq 1 ]; then
        mackle_log ERROR "$message" || return 1
    fi
    return 1
}

# Append a UTC audit event; do not hide disk, descriptor or timestamp failures.
mackle_log() {
    local stamp message=${2//[[:cntrl:]]/?}
    if ! stamp=$(command date -u +%FT%TZ) ||
        ! printf '%s level=%s pid=%s uid=%s actor=%s %s\n' "$stamp" "$1" \
            "$$" "$EUID" "$MACKLE_ACTOR" "$message" >&"$MACKLE_LOG_FD"; then
        MACKLE_LOG_FAILED=1
        printf 'mackle: cannot write audit log; no further changes will run\n' >&2
        return 1
    fi
}

# Validate every log-directory ancestor, allowing root-owned sticky /tmp parents.
mackle_private_dir() {
    local path=$1 current='' part uid mode
    local -a parts
    [[ $path = /* && $path != *[[:cntrl:]]* ]] || {
        mackle_error 'log directory must be an absolute path without control characters'
        return 1
    }
    IFS=/ read -r -a parts <<<"$path"
    for part in "${parts[@]}"; do
        [ -n "$part" ] || continue
        if [ "$part" = . ] || [ "$part" = .. ]; then
            mackle_error 'log directory must not contain . or .. components'
            return 1
        fi
        current=$current/$part
        if [ -L "$current" ]; then
            mackle_error "symlink in log directory: $current"
            return 1
        fi
        if [ ! -e "$current" ]; then command mkdir -m 700 -- "$current" || return 1; fi
        [ -d "$current" ] || {
            mackle_error "not a log directory: $current"
            return 1
        }
        uid=$(command stat -c %u -- "$current") || return 1
        mode=$(command stat -c %a -- "$current") || return 1
        if { [ "$uid" != "$EUID" ] && [ "$uid" != 0 ]; } ||
            { (((8#$mode & 0022) != 0)) &&
                { [ "$uid" != 0 ] || (((8#$mode & 01000) == 0)); }; }; then
            mackle_error "unsafe owner or writable ancestor of log directory: $current"
            return 1
        fi
    done
    if [ -z "$current" ] || [ "$uid" != "$EUID" ] || [ "$mode" != 700 ]; then
        mackle_error 'final log directory must be owned by you and mode 700'
        return 1
    fi
}

# Allocate unique private log and scratch files, without changing existing modes.
mackle_init_log() {
    mackle_private_dir "$MACKLE_LOG_DIR" || return 1
    MACKLE_LOG_FILE=$(command mktemp "$MACKLE_LOG_DIR/mackle-XXXXXXXX.log") || return 1
    exec {MACKLE_LOG_FD}>>"$MACKLE_LOG_FILE" || return 1
    MACKLE_LOG_READY=1
    MACKLE_WORK=$(command mktemp -d "$MACKLE_LOG_DIR/.work.XXXXXXXX") || return 1
    printf 'Activity log: %s\n' "$MACKLE_LOG_FILE" >&2
}

# Audit the final status and remove only this run's two scratch files and directory.
mackle_finish() {
    local result=$?
    trap - EXIT INT TERM
    if [ "${MACKLE_LOG_READY:-0}" -eq 1 ]; then
        if ! mackle_log END "status=$result"; then [ "$result" -ne 0 ] || result=1; fi
    fi
    if [ -n "${MACKLE_WORK-}" ]; then
        if ! command rm -f -- "$MACKLE_WORK/output" "$MACKLE_WORK/error" ||
            ! command rmdir -- "$MACKLE_WORK"; then
            printf 'mackle: cannot clean private scratch files: %s\n' "$MACKLE_WORK" >&2
            [ "$result" -ne 0 ] || result=1
        fi
    fi
    printf '\n=== RESULT ===\n'
    if [ "$result" -eq 0 ]; then
        printf 'SUCCESS: requested operation completed.\n' || result=1
    else
        printf 'FAILED: exit status %s; see diagnostics above.\n' "$result"
        if [ "${MACKLE_CHANGE:-0}" -eq 1 ] && [ "${MACKLE_DRY_RUN:-0}" -eq 0 ]; then
            printf 'Earlier changes may already be applied; no automatic rollback was performed.\n'
        fi
    fi
    exit "$result"
}

# Keep native invocation separate so tests can substitute only the backend.
mackle_native() { command "$@"; }

# Capture backend output privately, audit outcomes, and display diagnostics safely.
mackle_backend() {
    local result=0 quoted line diagnostics=0
    printf -v quoted '%q ' "$@"
    mackle_log COMMAND "$quoted" || return 1
    mackle_native "$@" >"$MACKLE_WORK/output" 2>"$MACKLE_WORK/error" || result=$?
    while IFS= read -r line || [ -n "$line" ]; do
        diagnostics=1
        line=${line//[[:cntrl:]]/?}
        printf '  %s diagnostic: %s\n' "$1" "$line" >&2
        mackle_log DIAGNOSTIC "$1: $line" || { [ "$result" -ne 0 ] || result=1; }
    done <"$MACKLE_WORK/error"
    if [ "$result" -eq 0 ] && [ "$diagnostics" -eq 1 ]; then
        printf 'mackle: diagnostics returned despite status 0; result is not confirmed\n' >&2
        result=1
    fi
    if ! mackle_log RESULT "tool=$1 status=$result"; then [ "$result" -ne 0 ] || result=1; fi
    [ "$result" -eq 0 ] || printf 'mackle: %s did not complete cleanly (status %s); inspect the target\n' "$1" "$result" >&2
    return "$result"
}

# Print headings and quote pathnames instead of emitting terminal control bytes.
mackle_heading() { printf '\n=== %s ===\n' "$1"; }
mackle_target_heading() { printf '\n========== TARGET: %q ==========\n' "$1"; }

# Translate permission triplets using file/directory-specific meanings.
mackle_rights() {
    local permissions=$1 kind=$2 result=''
    if [ "${permissions:0:1}" = r ]; then
        if [ "$kind" = directory ]; then result='list names'; else result='read contents'; fi
    fi
    if [ "${permissions:1:1}" = w ]; then
        [ -z "$result" ] || result+='; '
        if [ "$kind" = directory ]; then
            result+='create/delete/rename entries (also needs x; sticky rules may restrict)'
        else result+='modify contents'; fi
    fi
    if [ "${permissions:2:1}" = x ]; then
        [ -z "$result" ] || result+='; '
        if [ "$kind" = directory ]; then result+='traverse/search'; else result+='execute as a program'; fi
    fi
    printf '%s' "${result:-no permissions}"
}

# Decode getfacl's numeric POSIX entries and its native effective-rights comments.
mackle_acl() {
    local path=$1 line owner=unknown group=unknown scope type subject permissions effective label
    local kind=file defaults=0 invalid=0 flags access=''
    local pattern='^(default:)?(user|group|mask|other):([^:]*):([r-][w-][x-])([[:space:]]+#effective:([r-][w-][x-]))?[[:space:]]*$'
    [ ! -d "$path" ] || kind=directory
    mackle_heading 'POSIX ACL: access rules and inheritance'
    mackle_backend getfacl --absolute-names --numeric --all-effective -- "$path" || return
    printf 'IDs are numeric UIDs/GIDs. Mask limits named users and all group entries,\n'
    printf 'not the owner or other users. Matching denied entries do not fall back to other.\n'
    printf 'Default entries are templates for new children, limited by creation mode;\n'
    printf 'they do not change existing children. Directory r/w/x meanings differ from files.\n'
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in
            '# file: '* | '') continue ;;
            '# owner: '*)
                owner=${line#'# owner: '}
                printf 'Owner UID: %s\n' "$owner"
                continue
                ;;
            '# group: '*)
                group=${line#'# group: '}
                printf 'Owning group GID: %s\n' "$group"
                continue
                ;;
            '# flags: '*)
                flags=${line#'# flags: '}
                printf 'Special mode flags: %q (separate from the ACL)\n' "$flags"
                [ "${flags:0:1}" = - ] || printf '  set-user-ID: eligible executables may run with the owner effective UID.\n'
                [ "${flags:1:1}" = - ] || printf '  set-group-ID: execution may use the owning group; directories pass their group to children.\n'
                [ "${flags:2:1}" = - ] || printf '  sticky: directory deletion/rename is restricted to entry owner, directory owner or privilege.\n'
                continue
                ;;
        esac
        if [[ ! $line =~ $pattern ]]; then
            printf '  Unrecognised ACL output: %q\n' "$line"
            invalid=1
            continue
        fi
        scope=${BASH_REMATCH[1]-} type=${BASH_REMATCH[2]} subject=${BASH_REMATCH[3]}
        permissions=${BASH_REMATCH[4]} effective=${BASH_REMATCH[6]-}
        if [ -n "$subject" ] && { [[ ! $subject =~ ^[0-9]+$ ]] || [[ $type != user && $type != group ]]; }; then
            printf '  Unsupported ACL subject: %q\n' "$line"
            invalid=1
            continue
        fi
        if [ -n "$scope" ]; then
            scope=DEFAULT
            defaults=1
        else
            scope=ACCESS
            [ -n "$subject" ] || access+=$type,
        fi
        case $type in
            user) if [ -n "$subject" ]; then label="Named user UID $subject"; else label="Owner UID $owner"; fi ;;
            group) if [ -n "$subject" ]; then label="Named group GID $subject"; else label="Owning group GID $group"; fi ;;
            mask) label='Mask (group-class ceiling)' ;;
            other) label='Other users (no owner/named-user/group match)' ;;
        esac
        # Default ACLs can be inherited by directories as well as regular files.
        if [ "$scope" = DEFAULT ]; then
            printf '  [%s] %s: %s (r=read/list, w=write/manage entries, x=execute/traverse)\n' "$scope" "$label" "$permissions"
        else
            printf '  [%s] %s: %s (%s)\n' "$scope" "$label" "$permissions" "$(mackle_rights "$permissions" "$kind")"
        fi
        if [ -n "$effective" ]; then
            if [ "$scope" = DEFAULT ]; then
                printf '           Effective template permissions after mask: %s\n' "$effective"
            else
                printf '           Effective after mask: %s (%s)\n' "$effective" "$(mackle_rights "$effective" "$kind")"
            fi
        fi
    done <"$MACKLE_WORK/output"
    if [ "$kind" = directory ] && [ "$defaults" -eq 0 ]; then
        printf 'Default ACL: none reported; new children use creation mode and process umask.\n'
    fi
    if [ "$invalid" -ne 0 ] || [[ $access != *user,* || $access != *group,* || $access != *other,* ]]; then
        mackle_error 'ACL output is incomplete or contains unsupported entries'
        return 1
    fi
}

# Explain known metadata; unknown application/binary formats are never guessed.
mackle_attribute_meaning() {
    case $1 in
        system.posix_acl_access) printf 'Binary access ACL; use the acl report for decoded permissions.' ;;
        system.posix_acl_default) printf 'Binary default ACL inherited by new children; see the acl report.' ;;
        security.capability) printf 'Binary file capability record; use the caps report for decoded privileges.' ;;
        security.selinux) printf 'SELinux user:role:type:level security label, interpreted by SELinux policy.' ;;
        security.SMACK64*) printf 'Smack mandatory-access-control label or related Smack policy metadata.' ;;
        security.apparmor*) printf 'AppArmor security metadata; its effect depends on loaded AppArmor policy.' ;;
        security.ima) printf 'Integrity Measurement Architecture metadata; opaque binary format, not decoded here.' ;;
        security.evm) printf 'Extended Verification Module integrity metadata; opaque binary format, not decoded here.' ;;
        user.mime_type) printf 'Application-provided MIME content type; a hint, not proof of actual file contents.' ;;
        user.comment) printf 'Application/user comment; does not itself grant Linux permissions.' ;;
        user.xdg.origin.url) printf 'Application-recorded original download URL; may contain private information.' ;;
        user.xdg.referrer.url) printf 'Application-recorded referring URL; may contain private information.' ;;
        user.DOSATTRIB) printf 'Samba/DOS attribute metadata; version-specific flags, not decoded here.' ;;
        user.*) printf 'User/application-defined metadata; exact meaning depends on its producer, not Linux ACL rules.' ;;
        trusted.*) printf 'Privileged application/kernel metadata; exact format is producer-specific and visibility is restricted.' ;;
        security.*) printf 'Security-module metadata; exact meaning and access depend on the active security module.' ;;
        system.*) printf 'Filesystem/kernel-managed metadata; interpretation is filesystem-specific.' ;;
        *) printf 'Unrecognised namespace or attribute; consult its producer. No permission meaning is assumed.' ;;
    esac
}

# Render at most 64 bytes as escaped ASCII and hex; never emit payload control bytes.
mackle_value_preview() {
    local hex=$1 preview=${1:0:128} byte number text='' i
    for ((i = 0; i < ${#preview}; i += 2)); do
        byte=${preview:i:2}
        number=$((16#$byte))
        if [ "$number" -ge 32 ] && [ "$number" -le 126 ] && [ "$number" -ne 92 ]; then
            printf -v byte '%b' "\\x$byte"
            text+=$byte
        else
            printf -v byte '\\x%02x' "$number"
            text+=$byte
        fi
    done
    printf '    Size: %s bytes; preview: %s\n' "$((${#hex} / 2))" "${text:-<empty>}"
    printf '    Hex preview: 0x%s' "$preview"
    [ "${#hex}" -le 128 ] || printf ' ... (truncated)'
    printf '\n'
}

# List every xattr namespace visible to this account using binary-safe hex output.
mackle_attrs() {
    local path=$1 line name hex found=0 invalid=0
    local pattern='^(.+)=0x([[:xdigit:]]*)$'
    mackle_heading 'EXTENDED ATTRIBUTES: named metadata'
    mackle_backend getfattr --absolute-names --dump --match=- --encoding=hex -- "$path" || return
    printf 'Only attributes visible to your account are listed. Names retain native octal escapes.\n'
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in '# file: '* | '') continue ;; esac
        if [[ ! $line =~ $pattern ]]; then
            printf '  Unrecognised attribute output: %q\n' "$line"
            invalid=1
            continue
        fi
        name=${BASH_REMATCH[1]} hex=${BASH_REMATCH[2]}
        if ((${#hex} % 2 != 0)); then
            printf '  Invalid hex value for: %q\n' "$name"
            invalid=1
            continue
        fi
        found=1
        printf '  Attribute: %s\n' "${name//[[:cntrl:]]/?}"
        printf '    Meaning: %s\n' "$(mackle_attribute_meaning "$name")"
        mackle_value_preview "$hex"
    done <"$MACKLE_WORK/output"
    if [ "$found" -eq 0 ] && [ "$invalid" -eq 0 ]; then
        printf 'No extended attributes returned for this account (not proof none exist).\n'
    fi
    [ "$invalid" -eq 0 ] || {
        mackle_error 'cannot interpret all extended attributes'
        return 1
    }
}

# Describe Linux capability names independently of their permitted/inheritable flags.
mackle_capability_meaning() {
    case $1 in
        cap_chown) printf 'Change file ownership beyond normal owner restrictions.' ;;
        cap_dac_override) printf 'Bypass many discretionary read/write/execute permission checks.' ;;
        cap_dac_read_search) printf 'Bypass discretionary file-read and directory-search checks.' ;;
        cap_fowner) printf 'Bypass many operations normally restricted to the file owner.' ;;
        cap_fsetid) printf 'Retain or set set-ID bits beyond normal restrictions.' ;;
        cap_kill) printf 'Signal processes beyond normal UID restrictions.' ;;
        cap_setgid) printf 'Change group identities and supplementary groups.' ;;
        cap_setuid) printf 'Change user identities.' ;;
        cap_setpcap) printf 'Manage capability sets, subject to capability and bounding-set rules.' ;;
        cap_linux_immutable) printf 'Manage immutable/append-only file flags.' ;;
        cap_net_bind_service) printf 'Bind Internet ports below the configured unprivileged-port threshold (traditionally 1024).' ;;
        cap_net_broadcast) printf 'Legacy network-broadcast capability; unused by current Linux kernels.' ;;
        cap_net_admin) printf 'Perform privileged network configuration and administration.' ;;
        cap_net_raw) printf 'Use raw and packet sockets.' ;;
        cap_ipc_lock) printf 'Lock memory beyond normal limits and use certain huge-page features.' ;;
        cap_ipc_owner) printf 'Bypass System V IPC object permission checks.' ;;
        cap_sys_module) printf 'Load or unload kernel modules.' ;;
        cap_sys_rawio) printf 'Perform privileged raw hardware I/O.' ;;
        cap_sys_chroot) printf 'Change process filesystem root and perform related namespace operations.' ;;
        cap_sys_ptrace) printf 'Inspect/control processes beyond normal tracing restrictions.' ;;
        cap_sys_pacct) printf 'Configure process accounting.' ;;
        cap_sys_admin) printf 'Broad system-administration privileges; extremely powerful, not a narrow permission.' ;;
        cap_sys_boot) printf 'Reboot the system or perform privileged kernel-loading operations.' ;;
        cap_sys_nice) printf 'Change scheduling priorities, policies and affinities beyond normal restrictions.' ;;
        cap_sys_resource) printf 'Override various resource limits and quotas.' ;;
        cap_sys_time) printf 'Change system clocks.' ;;
        cap_sys_tty_config) printf 'Perform privileged terminal configuration.' ;;
        cap_mknod) printf 'Create special device files.' ;;
        cap_lease) printf 'Establish file leases beyond normal ownership restrictions.' ;;
        cap_audit_write) printf 'Write records to the kernel audit subsystem.' ;;
        cap_audit_control) printf 'Configure the kernel audit subsystem.' ;;
        cap_setfcap) printf 'Set file capabilities and perform related user-namespace mapping operations.' ;;
        cap_mac_override) printf 'Override Smack mandatory-access-control rules; not a general SELinux bypass.' ;;
        cap_mac_admin) printf 'Administer Smack mandatory-access-control policy.' ;;
        cap_syslog) printf 'Access privileged kernel-log operations and restricted kernel addresses.' ;;
        cap_wake_alarm) printf 'Set alarms that can wake the system from suspend.' ;;
        cap_block_suspend) printf 'Prevent system suspend using privileged wake-lock mechanisms.' ;;
        cap_audit_read) printf 'Read the kernel audit multicast stream.' ;;
        cap_perfmon) printf 'Perform privileged performance-monitoring operations.' ;;
        cap_bpf) printf 'Perform privileged BPF operations; other capability checks may still apply.' ;;
        cap_checkpoint_restore) printf 'Perform privileged checkpoint/restore-related operations.' ;;
        all | '') printf 'All capability bits represented by this libcap version (baseline for following clauses).' ;;
        *) printf 'No built-in description; consult capabilities(7) for this kernel/libcap version. Not assumed harmless.' ;;
    esac
}

# Explain canonical libcap clauses, including namespace-root restrictions and empty sets.
mackle_caps() {
    local path=$1 text clause names operator flags name rootid invalid=0
    local pattern='^([a-z0-9_,]*)([=+-])([eip]*)$'
    local root_pattern='[[:space:]]+\[rootid=([0-9]+)\]$'
    local -a clauses capabilities
    mackle_heading 'FILE CAPABILITIES: execution-time privileges'
    if [ -d "$path" ]; then
        printf 'Not applicable: directories do not carry executable file capabilities.\n'
        return 0
    fi
    mackle_backend getcap -n "$path" || return
    text=$(<"$MACKLE_WORK/output")
    if [ -z "$text" ]; then
        printf 'No file capabilities reported by getcap.\n'
        return 0
    fi
    if [[ $text != "$path "* ]]; then
        printf 'Unrecognised getcap output: %q\n' "$text"
        mackle_error 'cannot interpret file capabilities'
        return 1
    fi
    text=${text#"$path "}
    if [[ $text =~ $root_pattern ]]; then
        rootid=${BASH_REMATCH[1]} text=${text%"${BASH_REMATCH[0]}"}
        printf 'Namespace root ID: %s; this record is restricted to a matching user namespace.\n' "$rootid"
    fi
    if [[ ! $text =~ [^[:space:]] ]]; then
        mackle_error 'empty capability text is not a valid report'
        return 1
    fi
    printf 'Native capability text: %q\n' "$text"
    printf 'p (permitted): eligible privileges on execution, constrained by bounding/security rules.\n'
    printf 'i (inheritable): participates with the executing process inheritable set in privilege transfer.\n'
    printf 'e (effective): the file-wide flag requesting activation of newly permitted privileges.\n'
    printf 'These are file metadata, not proof a process gains them; namespaces, nosuid,\n'
    printf 'no_new_privs and security policy can prevent or alter privilege gains.\n'
    if [ "$text" = = ]; then
        printf 'Explicit empty capability record: no enabled bits; not the same as removing the record.\n'
        return 0
    fi
    if [[ $text = *[[:cntrl:]]* ]]; then
        mackle_error 'unexpected control characters in capability text'
        return 1
    fi
    IFS=' ' read -r -a clauses <<<"$text"
    for clause in "${clauses[@]}"; do
        if [[ ! $clause =~ $pattern ]]; then
            printf '  Unrecognised capability clause: %q\n' "$clause"
            invalid=1
            continue
        fi
        names=${BASH_REMATCH[1]} operator=${BASH_REMATCH[2]} flags=${BASH_REMATCH[3]}
        case $operator in =) operator=assign ;; +) operator=add ;; -) operator=remove ;; esac
        printf '  Text clause: %s flags %s within the displayed set (not a change command).\n' "$operator" "${flags:-<none>}"
        if [ -z "$names" ]; then names=all; fi
        IFS=, read -r -a capabilities <<<"$names"
        for name in "${capabilities[@]}"; do
            printf '    %s: %s\n' "$name" "$(mackle_capability_meaning "$name")"
        done
    done
    [ "$invalid" -eq 0 ] || {
        mackle_error 'cannot interpret all capability clauses'
        return 1
    }
}

# Check operation-specific file types, including symlinks hidden by trailing slashes.
mackle_check_target() {
    local path=$1 final=$1
    while [[ $final != / && $final = */ ]]; do final=${final%/}; done
    if [ -L "$final" ] || { [ ! -f "$path" ] && [ ! -d "$path" ]; }; then
        mackle_error "target must be an existing non-symlink regular file/directory: $path"
        return 2
    fi
    if [[ $MACKLE_ACTION = *cap ]] && [ "$MACKLE_CHANGE" -eq 1 ] && [ ! -f "$path" ]; then
        mackle_error "file capabilities require a regular file: $path"
        return 2
    fi
    if [ "$MACKLE_ACTION" = clear-default-acl ] && [ ! -d "$path" ]; then
        mackle_error "default ACLs require a directory: $path"
        return 2
    fi
}

# Validate all targets before changing any; use absolute names for libcap's CLI.
mackle_validate_targets() {
    local path
    MACKLE_TARGETS=()
    for path in "$@"; do
        [[ $path = /* ]] || path=$PWD/$path
        mackle_check_target "$path" || return
        MACKLE_TARGETS+=("$path")
    done
}

# Execute one selected report, or continue through all sections after query failures.
mackle_report() {
    local action=$1 path=$2 result=0 status
    if [[ $action = show || $action = acl ]]; then mackle_acl "$path" || result=$?; fi
    if [[ $action = show || $action = attrs ]] && [ "$MACKLE_LOG_FAILED" -eq 0 ]; then
        mackle_attrs "$path" || {
            status=$?
            [ "$result" -ne 0 ] || result=$status
        }
    fi
    if [[ $action = show || $action = caps ]] && [ "$MACKLE_LOG_FAILED" -eq 0 ]; then
        mackle_caps "$path" || {
            status=$?
            [ "$result" -ne 0 ] || result=$status
        }
    fi
    return "$result"
}

# Check just this command's dependencies, without installing anything.
mackle_require() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null 2>&1 || {
            mackle_error "required command not found: $tool (see installation packages in README.md)"
            return 3
        }
    done
}

# Parse explicit commands, initialise auditing, then report or apply confirmed changes.
mackle_main() {
    if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 2))); then
        printf 'mackle: Bash 4.2+ is required\n' >&2
        return 3
    fi
    set -uo pipefail
    export LC_ALL=C
    unset POSIXLY_CORRECT
    PATH=/usr/sbin:/usr/bin:/sbin:/bin
    umask 077
    MACKLE_LOG_READY=0 MACKLE_LOG_FAILED=0 MACKLE_WORK=''
    MACKLE_DRY_RUN=0 MACKLE_YES=0 MACKLE_CHANGE=0 MACKLE_SPEC=''
    MACKLE_ACTOR=${SUDO_UID:-$EUID}
    [[ $MACKLE_ACTOR =~ ^[0-9]+$ ]] || MACKLE_ACTOR=$EUID
    MACKLE_LOG_DIR=''
    if [ "$EUID" -eq 0 ]; then
        MACKLE_LOG_DIR=/var/log/mackle
    elif [ -n "${XDG_STATE_HOME-}" ]; then
        MACKLE_LOG_DIR=$XDG_STATE_HOME/mackle
    elif [ -n "${HOME-}" ]; then MACKLE_LOG_DIR=$HOME/.local/state/mackle; fi
    while [ "$#" -gt 0 ]; do
        case $1 in
            --help | -h | help)
                mackle_usage
                return 0
                ;;
            --version)
                printf 'mackle %s\n' "$MACKLE_VERSION"
                return 0
                ;;
            --dry-run)
                MACKLE_DRY_RUN=1
                shift
                ;;
            --yes)
                MACKLE_YES=1
                shift
                ;;
            --log-dir)
                [ "$#" -ge 2 ] && [ -n "$2" ] || {
                    mackle_error '--log-dir needs an absolute directory'
                    return 2
                }
                MACKLE_LOG_DIR=$2
                shift 2
                ;;
            --)
                shift
                break
                ;;
            -*)
                mackle_error "unknown option: $1"
                return 2
                ;;
            *) break ;;
        esac
    done
    [ "$#" -gt 0 ] || {
        mackle_usage
        return 0
    }
    MACKLE_ACTION=$1
    shift
    case $MACKLE_ACTION in
        show | acl | attrs | caps) ;;
        set-acl | remove-acl | set-cap)
            [ "$#" -ge 2 ] && [[ -n $1 && $1 != -* && $1 != *[[:cntrl:]]* ]] ||
                {
                    mackle_error "$MACKLE_ACTION needs a nonempty native specification and paths (not stdin/options)"
                    return 2
                }
            MACKLE_SPEC=$1 MACKLE_CHANGE=1
            shift
            ;;
        clear-default-acl | clear-cap) MACKLE_CHANGE=1 ;;
        *)
            mackle_error "unknown command: $MACKLE_ACTION"
            return 2
            ;;
    esac
    [ "${1-}" != -- ] || shift
    [ "$#" -gt 0 ] || {
        mackle_error "$MACKLE_ACTION needs at least one path"
        return 2
    }
    if [ "$MACKLE_CHANGE" -eq 0 ] && ((MACKLE_DRY_RUN || MACKLE_YES)); then
        mackle_error '--dry-run and --yes apply only to change commands'
        return 2
    fi
    mackle_require date stat mkdir mktemp rm rmdir || return
    [ -n "$MACKLE_LOG_DIR" ] || {
        mackle_error 'HOME, XDG_STATE_HOME or --log-dir is required'
        return 2
    }
    trap mackle_finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mackle_init_log || return 1
    mackle_log START "action=$MACKLE_ACTION targets=$# dry_run=$MACKLE_DRY_RUN" || return 1
    mackle_validate_targets "$@" || return
    case $MACKLE_ACTION in
        show) mackle_require getfacl getfattr getcap || return ;;
        acl) mackle_require getfacl || return ;;
        attrs) mackle_require getfattr || return ;;
        caps) mackle_require getcap || return ;;
        *acl) mackle_require setfacl getfacl || return ;;
        *cap) mackle_require setcap getcap || return ;;
    esac
    local path report result=0 status approved quoted
    local -a command_args
    if [ "$MACKLE_CHANGE" -eq 1 ]; then
        mackle_heading 'PLANNED CHANGE'
        printf 'Action: %s; specification: %q; targets: %s\n' "$MACKLE_ACTION" "$MACKLE_SPEC" "${#MACKLE_TARGETS[@]}"
        for path in "${MACKLE_TARGETS[@]}"; do printf '  Target: %q\n' "$path"; done
        printf 'Review carefully: capabilities can grant powerful privileges; ACL masks affect effective access.\n'
        printf 'There is no automatic backup/rollback. Multi-file changes can partially succeed.\n'
        if ((! MACKLE_YES && ! MACKLE_DRY_RUN)); then
            [ -t 0 ] || {
                mackle_error 'changes need terminal confirmation or explicit --yes'
                return 2
            }
            printf 'Type APPLY to continue: ' >&2
            IFS= read -r approved || {
                mackle_error 'confirmation could not be read'
                return 1
            }
            [ "$approved" = APPLY ] || {
                mackle_error 'change cancelled'
                return 1
            }
        fi
        mackle_log APPROVAL "yes_option=$MACKLE_YES dry_run=$MACKLE_DRY_RUN" || return 1
    fi
    for path in "${MACKLE_TARGETS[@]}"; do
        [ "$MACKLE_LOG_FAILED" -eq 0 ] || break
        mackle_target_heading "$path"
        if [ "$MACKLE_CHANGE" -eq 0 ]; then
            mackle_report "$MACKLE_ACTION" "$path" || {
                status=$?
                [ "$result" -ne 0 ] || result=$status
            }
            continue
        fi
        # Recheck type immediately before mutation; this is not a race-free handle.
        if ! mackle_check_target "$path"; then
            result=1
            break
        fi
        case $MACKLE_ACTION in
            set-acl)
                command_args=(setfacl --no-mask "--modify=$MACKLE_SPEC" -- "$path")
                report=acl
                ;;
            remove-acl)
                command_args=(setfacl --no-mask "--remove=$MACKLE_SPEC" -- "$path")
                report=acl
                ;;
            clear-default-acl)
                command_args=(setfacl --remove-default -- "$path")
                report=acl
                ;;
            set-cap)
                command_args=(setcap "$MACKLE_SPEC" "$path")
                report=caps
                ;;
            clear-cap)
                command_args=(setcap -r "$path")
                report=caps
                ;;
        esac
        printf -v quoted '%q ' "${command_args[@]}"
        printf 'Native command: %s\n' "$quoted"
        if [ "$MACKLE_DRY_RUN" -eq 1 ]; then
            mackle_log DRY_RUN "$quoted" || {
                result=1
                break
            }
            printf 'DRY RUN: no metadata changed.\n'
        elif mackle_backend "${command_args[@]}"; then
            printf 'Change applied. Fresh metadata follows:\n'
            mackle_report "$report" "$path" || {
                status=$?
                [ "$result" -ne 0 ] || result=$status
            }
        else
            status=$?
            [ "$result" -ne 0 ] || result=$status
        fi
    done
    if [ "$MACKLE_LOG_FAILED" -ne 0 ] && [ "$result" -eq 0 ]; then result=1; fi
    return "$result"
}

if [[ ${BASH_SOURCE[0]} = "$0" ]]; then
    mackle_main "$@"
    exit "$?"
fi

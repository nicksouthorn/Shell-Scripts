#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : mkscript.sh
# Description  : Create a new Bash script with a standard header
#
# Author       : bgw
# Created      : 2011-11-01
# Version      : 0.6.0
# Last Updated : 2026-12-29
#
# =============================================================================
# ENVIRONMENT & DEPENDENCIES
# =============================================================================
# Language     : Bash
# Runtime      : Bash 4.0+
# Platform     : Linux and other Unix-like systems
# Dependencies : cat, chmod, date; an editor unless --no-edit is used
# Permissions  : Write access to the current directory
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# Writes a new script containing the standard header and starter code to the
# current directory, makes it executable and opens it in $VISUAL, $EDITOR or
# vi. You are prompted for any value not given on the command line.
#
# The title is converted to lower case, spaces become underscores and ".sh" is
# added if missing. It may contain only letters, digits, "_", "-" and ".", and
# must not start with "-" or ".". An existing file is never overwritten.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   bash mkscript.sh [options] [title]
#
# Arguments:
#   title                       Name of the new script
#   -d, --description TEXT      Description of the new script
#   -a, --author NAME           Author name (default: Nick Southorn)
#   -s, --script-version VER    Version of the new script (default: 1.0.0)
#   -n, --no-edit               Do not open the new script in an editor
#   -h, --help                  Show help
#
# Examples:
#   bash mkscript.sh
#   bash mkscript.sh -d "Back up logs" backup_logs
#   bash mkscript.sh -d "Back up logs" -a "Nick Southorn" -s 1.0.0 -n backup_logs
#
# Input        : Command-line options and answers to prompts
# Output       : A new executable script in the current directory
# Exit Status  : 0 success, 1 failure, 2 invalid usage; or the editor's status
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
# 0.6.0    2026-12-29  Nick Southorn   Add options, validation and starter code
# 0.5.0    2026-12-29  Nick Southorn   Adopt the standard script header
# 0.4.0    2011-11-01  bgw             Earlier version
#
# =============================================================================

usage() {
    printf '%s\n' \
        'Usage: mkscript.sh [options] [title]' \
        '' \
        '  -d, --description TEXT      Description of the new script' \
        '  -a, --author NAME           Author name' \
        '  -s, --script-version VER    Version of the new script' \
        '  -n, --no-edit               Do not open the new script in an editor' \
        '  -h, --help                  Show this help' \
        '' \
        'You are prompted for any value not given. The editor is taken from' \
        "\$VISUAL, then \$EDITOR, and defaults to vi."
}

die() {
    printf 'mkscript: %s\n' "$1" >&2
    exit "${2:-1}"
}

# ask VARIABLE PROMPT
ask() {
    printf '%s' "$2"
    read -r "$1" || die 'end of input; nothing was created'
}

# Tidy up "title" and report whether it can be used for a new file.
check_title() {
    title=${title// /_}
    title=${title,,}
    [[ $title == *.sh ]] || title+=.sh

    if ! [[ $title =~ ^[a-z0-9_][a-z0-9_.-]*\.sh$ ]]; then
        printf 'mkscript: invalid title "%s": use letters, digits, spaces, "_", "-" and "."\n' "$title" >&2
        return 1
    fi
    if [ -e "$title" ] || [ -L "$title" ]; then
        printf 'mkscript: "%s" already exists\n' "$title" >&2
        return 1
    fi
}

# Uses title, dscrpt, name, vnum and today from the caller.
write_script() {
    local history
    printf -v history '# %-9s%-12s%-16s%s' \
        "$vnum" "$today" "$name" 'Initial release'

    {
        cat <<EOF && cat <<'BODY'
#!/usr/bin/env bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : $title
# Description  : $dscrpt
#
# Author       : $name
# Created      : $today
# Version      : $vnum
# Last Updated : $today
#
# =============================================================================
# ENVIRONMENT & DEPENDENCIES
# =============================================================================
# Language     : Bash
# Runtime      : Bash ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}+
# Platform     : <Linux | Windows | macOS | Cross-platform>
# Dependencies : <Required modules, packages, commands or tools>
# Permissions  : <Required privileges, if applicable>
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# <Detailed explanation of what the script does.>
#
# <Include important assumptions, limitations or expected behaviour.>
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   ./$title [options] [arguments]
#
# Arguments:
#   <argument>    <Description>
#
# Examples:
#   ./$title --help
#   ./$title --option value
#
# Input        : <Expected input files, formats or parameters>
# Output       : <Generated files, formats or console output>
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
$history
#
# =============================================================================

EOF
set -euo pipefail

usage() {
    printf '%s\n' \
        "Usage: ${0##*/} [options] [arguments]" \
        '' \
        '  -h, --help    Show this help'
}

main() {
    case ${1:-} in
        -h | --help)
            usage
            return 0
            ;;
    esac

    # Add the script's work here.
}

main "$@"
BODY
    } >"$title" || die "could not write \"$title\""
    chmod +x "$title" || die "could not make \"$title\" executable"
}

main() {
    local title='' dscrpt name='' vnum='' today edit=1
    local -a titles=() editor=()

    while [ "$#" -gt 0 ]; do
        case $1 in
            -d | --description | -a | --author | -s | --script-version)
                [ "$#" -ge 2 ] || die "$1 requires a value" 2
                case $1 in
                    -d | --description) dscrpt=$2 ;;
                    -a | --author) name=$2 ;;
                    *) vnum=$2 ;;
                esac
                shift
                ;;
            -n | --no-edit) edit=0 ;;
            -h | --help)
                usage
                return 0
                ;;
            --)
                shift
                titles+=("$@")
                break
                ;;
            -*) die "unknown option: $1 (try --help)" 2 ;;
            *) titles+=("$1") ;;
        esac
        shift
    done
    [ "${#titles[@]}" -le 1 ] || die 'only one title is allowed; quote titles with spaces' 2

    if [ "${#titles[@]}" -eq 1 ]; then
        title=${titles[0]}
        check_title || exit 1
    else
        while ask title 'Enter a title: ' && ! check_title; do :; done
    fi

    # An explicitly empty --description is not prompted for.
    [ -n "${dscrpt+set}" ] || ask dscrpt 'Enter a description: '
    [ -n "$name" ] || ask name 'Enter your name [Nick Southorn]: '
    name=${name:-Nick Southorn}
    [ -n "$vnum" ] || ask vnum 'Enter the version number [1.0.0]: '
    vnum=${vnum:-1.0.0}

    # A line break would put the rest of the value outside the comment.
    [[ $dscrpt$name$vnum != *$'\n'* ]] || die 'values must be a single line' 2

    today=$(date +%Y-%m-%d)
    write_script
    printf 'Created ./%s\n' "$title"

    [ "$edit" -eq 1 ] || return 0
    # VISUAL and EDITOR may include arguments, such as "code --wait".
    read -r -a editor <<<"${VISUAL:-${EDITOR:-vi}}"
    "${editor[@]}" "$title"
}

main "$@"

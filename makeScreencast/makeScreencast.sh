#!/bin/bash
# =============================================================================
# SCRIPT INFORMATION
# =============================================================================
# File Name    : makeScreencast.sh
# Description  : Record the screen and microphone to a video file
#
# Author       : Nick Southorn
# Created      : 2019-11-28
# Version      : 2.0.0
# Last Updated : 2026-12-29
#
# =============================================================================
# ENVIRONMENT & DEPENDENCIES
# =============================================================================
# Language     : Bash
# Runtime      : Bash 4.2+
# Platform     : Linux with an X11 display and ALSA audio
# Dependencies : record: arecord (alsa-utils), ffmpeg with libx264, xwininfo
#                (x11-utils, not needed with --size), sox (not needed with
#                --no-denoise). load: ffplay, mpv, vlc or xdg-open
# Permissions  : Access to the display and microphone; no root required
#
# =============================================================================
# DESCRIPTION
# =============================================================================
# Records the screen and microphone, reduces background noise and saves an MP4
# file (H.264 video, mono AAC audio). Saved screencasts can be listed, played
# and copied. Existing files are never overwritten. If a recording cannot be
# finished, the captured files are kept and their folder is shown.
#
# Noise reduction needs a sample of your background noise. Create it once with
# the profile command and stay silent while it records.
#
# Screen capture uses X11, so on Wayland the video may be blank or incomplete.
#
# =============================================================================
# USAGE
# =============================================================================
# Syntax:
#   ./makeScreencast.sh [command] [options]
#   source makeScreencast.sh; mksc [command] [options]
#
# Arguments:
#   record [NAME]        Record (default). Type q or press Ctrl+C to stop.
#                        Without NAME you are asked for one afterwards.
#   list                 List saved screencasts
#   load NAME|FILE       Play a screencast
#   save NAME DEST       Copy a screencast to a new name, folder or file
#   profile              Create the background noise profile
#   -o, --dir DIR        Screencast folder (default: $HOME/Videos/MKSC)
#   -d, --device NAME    ALSA capture device (default: default)
#   -s, --size WxH       Capture size (default: the whole screen)
#   -r, --fps N          Frames per second, 1-240 (default: 60)
#   --no-denoise         Skip noise reduction
#   --seconds N          Length of the noise sample (default: 30)
#   -h, --help           Show help
#
# Environment:
#   MKSC_DIR     Screencast folder
#   MKSC_PLAYER  Player used by load
#   RES          Capture size
#   DISPLAY      X11 display to capture (default: :0.0)
#
# Examples:
#   ./makeScreencast.sh profile
#   ./makeScreencast.sh record demo --fps 30
#   ./makeScreencast.sh list
#   ./makeScreencast.sh load demo
#   ./makeScreencast.sh save demo /media/usb
#
# Input        : Screen, audio device and the noise profile
# Output       : <folder>/<name>.mp4 (name default: screencast-<date>_<time>)
# Exit Status  : 0 success, 1 failure, 2 invalid usage
#
# =============================================================================
# CHANGE HISTORY
# =============================================================================
# Version  Date        Author          Description
# -------  ----------  --------------  ---------------------------------------
# 2.0.0    2026-12-29  Nick Southorn   Fix audio speed and clean-up; add commands
# 1.0.0    2026-12-29  Nick Southorn   Adopt the standard script header
# 0.1.0    2019-11-28  Nick Southorn   Earlier version
#
# =============================================================================

_mksc_usage() {
    printf '%s\n' \
        'Usage: makeScreencast.sh [COMMAND] [options]   (or: mksc, once sourced)' \
        '' \
        'Commands:' \
        '  record [NAME]       Record the screen and microphone (default)' \
        '  list                List saved screencasts' \
        '  load NAME|FILE      Play a screencast' \
        '  save NAME DEST      Copy a screencast to a new name, folder or file' \
        '  profile             Create the background noise profile' \
        '  help                Show this help' \
        '' \
        'Options:' \
        '  -o, --dir DIR       Screencast folder (default: ~/Videos/MKSC)' \
        '  -d, --device NAME   ALSA capture device (record, profile)' \
        '  -s, --size WxH      Capture size (record)' \
        '  -r, --fps N         Frames per second, 1-240 (record, default: 60)' \
        '  --no-denoise        Skip noise reduction (record)' \
        '  --seconds N         Length of the noise sample (profile, default: 30)' \
        '  -h, --help          Show this help'
}

_mksc_die() {
    printf 'mksc: %s\n' "$1" >&2
    exit "${2:-1}"
}

_mksc_need() {
    local tool
    for tool; do
        command -v "$tool" >/dev/null || _mksc_die "$tool is not installed"
    done
}

# A name is a plain file name; a trailing .mp4 is optional.
_mksc_valid_name() {
    local name=${1%.mp4}
    [[ -n $name && $name != [-.]* && $name != *[/[:cntrl:]]* ]]
}

# Print the path of a screencast given as a file or as a name in the folder.
_mksc_find() {
    if [[ $1 == */* && -f $1 ]]; then
        printf '%s\n' "$1"
    elif _mksc_valid_name "$1" && [ -f "$dir/${1%.mp4}.mp4" ]; then
        printf '%s\n' "$dir/${1%.mp4}.mp4"
    else
        return 1
    fi
}

_mksc_screen_size() {
    local key value
    while read -r key value; do
        if [ "$key" = -geometry ]; then
            printf '%s\n' "${value%%[+-]*}"
            return 0
        fi
    done < <(xwininfo -root)
    return 1
}

_mksc_stop_audio() {
    [ -n "${audio_pid-}" ] || return 0
    # It may already have stopped, for example after Ctrl+C.
    kill -INT "$audio_pid" 2>/dev/null
    wait "$audio_pid" 2>/dev/null
    audio_pid=''
}

_mksc_cleanup() {
    _mksc_stop_audio
    if [ -n "${work-}" ] && [ -d "$work" ]; then
        # Keep anything with captured video; audio alone is only the start-up.
        if [ -s "$work/video.mkv" ]; then
            printf 'mksc: unfinished recording kept in %s\n' "$work" >&2
        else
            rm -rf -- "$work"
        fi
    fi
}

_mksc_record() {
    local stamp target audio status interrupted=0 new
    local lead=0.5 # head start given to audio so that a bad device shows up

    if [ -n "$name" ]; then
        _mksc_valid_name "$name" || _mksc_die "invalid name: $name" 2
        name=${name%.mp4}
    fi
    printf -v stamp '%(%F_%H-%M-%S)T' -1
    target=$dir/${name:-screencast-$stamp}.mp4
    [ ! -e "$target" ] || _mksc_die "$target already exists"

    _mksc_need arecord ffmpeg
    if [ "$denoise" -eq 1 ]; then
        _mksc_need sox
        [ -s "$noise_profile" ] ||
            _mksc_die "no noise profile; run 'profile' first or use --no-denoise"
    fi
    if [ -z "$size" ]; then
        _mksc_need xwininfo
        size=$(_mksc_screen_size) || _mksc_die 'cannot read the screen size; use --size WxH'
    fi
    [[ $size =~ ^[0-9]+x[0-9]+$ ]] || _mksc_die "invalid size: $size" 2
    if [ "${XDG_SESSION_TYPE-}" = wayland ]; then
        printf 'mksc: warning: on Wayland, X11 capture may be blank or incomplete\n' >&2
    fi

    mkdir -p -- "$dir" || _mksc_die "cannot create $dir"
    work=$(mktemp -d "$dir/.work-XXXXXX") || _mksc_die "cannot write to $dir"
    trap _mksc_cleanup EXIT
    trap 'exit 143' TERM HUP
    trap 'interrupted=1' INT

    arecord -q -D "$device" -f S16_LE -r 44100 -c 1 -t wav "$work/audio.wav" &
    audio_pid=$!
    sleep "$lead"
    kill -0 "$audio_pid" 2>/dev/null || _mksc_die "cannot record from audio device '$device'"

    printf "Recording %s -- type 'q' or press Ctrl+C to stop...\n" "$size"
    ffmpeg -loglevel error -f x11grab -framerate "$fps" -video_size "$size" \
        -i "${DISPLAY:-:0.0}" -vf 'crop=trunc(iw/2)*2:trunc(ih/2)*2' \
        -c:v libx264 -preset veryfast -crf 22 -pix_fmt yuv420p "$work/video.mkv"
    status=$?
    _mksc_stop_audio
    trap - INT

    [ "$status" -eq 0 ] || [ "$interrupted" -eq 1 ] || _mksc_die 'screen capture failed'
    [ -s "$work/video.mkv" ] || _mksc_die 'no video was captured'
    [ -s "$work/audio.wav" ] || _mksc_die 'no audio was captured'

    audio=$work/audio.wav
    if [ "$denoise" -eq 1 ]; then
        printf 'Reducing noise...\n'
        sox "$audio" "$work/clean.wav" noisered "$noise_profile" 0.23 ||
            _mksc_die 'noise reduction failed'
        audio=$work/clean.wav
    fi

    printf 'Saving...\n'
    # -ss removes the head start so that sound and picture line up.
    ffmpeg -nostdin -loglevel error -i "$work/video.mkv" -ss "$lead" -i "$audio" \
        -map 0:v -map 1:a -c:v copy -c:a aac -b:a 128k -movflags +faststart \
        "$work/final.mp4" || _mksc_die 'could not combine audio and video'
    mv -n -- "$work/final.mp4" "$target"
    [ ! -e "$work/final.mp4" ] || _mksc_die "$target already exists"
    rm -rf -- "$work"

    # The recording is already safe, so Ctrl+C here only skips renaming it.
    if [ -z "$name" ] && [ -t 0 ]; then
        while read -r -p "Save as [screencast-$stamp]: " new && [ -n "$new" ]; do
            if ! _mksc_valid_name "$new"; then
                printf 'Names cannot contain "/" or start with "." or "-".\n'
            elif [ -e "$dir/${new%.mp4}.mp4" ]; then
                printf 'That name is already used.\n'
            else
                mv -n -- "$target" "$dir/${new%.mp4}.mp4" && target=$dir/${new%.mp4}.mp4
                break
            fi
        done
    fi
    printf 'Saved %s\n' "$target"
}

_mksc_list() {
    local file base bytes modified length
    local -a files

    shopt -s nullglob
    files=("$dir"/*.mp4)
    if [ "${#files[@]}" -eq 0 ]; then
        printf 'No screencasts in %s\n' "$dir"
        return 0
    fi

    printf '%-40s %8s  %-16s %s\n' NAME SIZE MODIFIED LENGTH
    for file in "${files[@]}"; do
        base=${file##*/}
        bytes=$(du -h -- "$file" | cut -f1)
        modified=$(date -r "$file" '+%F %H:%M')
        length=''
        if command -v ffprobe >/dev/null; then
            length=$(ffprobe -v error -sexagesimal -show_entries format=duration \
                -of csv=p=0 "$file" 2>/dev/null)
        fi
        printf '%-40s %8s  %-16s %s\n' "${base%.mp4}" "$bytes" "$modified" "${length%.*}"
    done
}

_mksc_load() {
    local file player
    file=$(_mksc_find "$1") || _mksc_die "no such screencast: $1"

    for player in ${MKSC_PLAYER:+"$MKSC_PLAYER"} ffplay mpv vlc xdg-open; do
        command -v "$player" >/dev/null || continue
        case $player in
            ffplay) ffplay -loglevel error -autoexit "$file" ;;
            *) "$player" "$file" ;;
        esac
        return
    done
    _mksc_die 'no video player found; install ffplay, mpv or vlc'
}

_mksc_save() {
    local source target
    source=$(_mksc_find "$1") || _mksc_die "no such screencast: $1"

    if [ -d "$2" ]; then
        target=${2%/}/${source##*/}
    elif [[ $2 == */* ]]; then
        target=$2
    else
        _mksc_valid_name "$2" || _mksc_die "invalid name: $2" 2
        target=$dir/${2%.mp4}.mp4
    fi

    [ ! -e "$target" ] || _mksc_die "$target already exists"
    cp -- "$source" "$target" || _mksc_die "could not save $target"
    printf 'Saved %s\n' "$target"
}

_mksc_profile() {
    local sample
    _mksc_need arecord sox
    sample=$(mktemp) || _mksc_die 'cannot create a temporary file'
    # shellcheck disable=SC2064  # expand the file name now
    trap "rm -f -- '$sample' '$sample.prof'" EXIT

    printf 'Stay silent for %s seconds...\n' "$seconds"
    arecord -q -D "$device" -f S16_LE -r 44100 -c 1 -d "$seconds" -t wav "$sample" ||
        _mksc_die "cannot record from audio device '$device'"
    # Replace the old profile only once the new one is complete.
    sox "$sample" -n noiseprof "$sample.prof" || _mksc_die 'could not create the profile'
    mv -- "$sample.prof" "$noise_profile" || _mksc_die "cannot write $noise_profile"
    printf 'Noise profile saved to %s\n' "$noise_profile"
}

_mksc_main() {
    local command=record name='' size=${RES-} fps=60 device=default denoise=1 seconds=30
    local dir=${MKSC_DIR:-$HOME/Videos/MKSC} noise_profile=$HOME/.screencast-noise.prof
    local work='' audio_pid=''
    local -a args=()

    case ${1-} in
        record | list | load | save | profile | help)
            command=$1
            shift
            ;;
        '' | -*) ;;
        *) _mksc_die "unknown command: $1 (try --help)" 2 ;;
    esac

    while [ "$#" -gt 0 ]; do
        case $1 in
            -o | --dir | -d | --device | -s | --size | -r | --fps | --seconds)
                [ -n "${2-}" ] || _mksc_die "$1 requires a value" 2
                case $1 in
                    -o | --dir) dir=$2 ;;
                    -d | --device) device=$2 ;;
                    -s | --size) size=$2 ;;
                    -r | --fps) fps=$2 ;;
                    *) seconds=$2 ;;
                esac
                shift
                ;;
            --no-denoise) denoise=0 ;;
            -h | --help) command=help ;;
            --)
                shift
                args+=("$@")
                break
                ;;
            -*) _mksc_die "unknown option: $1 (try --help)" 2 ;;
            *) args+=("$1") ;;
        esac
        shift
    done

    [[ $fps =~ ^[1-9][0-9]{0,2}$ ]] && [ "$fps" -le 240 ] || _mksc_die '--fps must be 1 to 240' 2
    [[ $seconds =~ ^[1-9][0-9]{0,2}$ ]] || _mksc_die '--seconds must be 1 to 999' 2
    dir=${dir%/}
    # Keeps a relative folder from being mistaken for an option or a name.
    [[ $dir == /* ]] || dir=$PWD/$dir

    case $command in
        record)
            [ "${#args[@]}" -le 1 ] || _mksc_die 'record takes at most one name' 2
            name=${args[0]-}
            _mksc_record
            ;;
        load)
            [ "${#args[@]}" -eq 1 ] || _mksc_die 'usage: load NAME|FILE' 2
            _mksc_load "${args[0]}"
            ;;
        save)
            [ "${#args[@]}" -eq 2 ] || _mksc_die 'usage: save NAME DEST' 2
            _mksc_save "${args[0]}" "${args[1]}"
            ;;
        list | profile)
            [ "${#args[@]}" -eq 0 ] || _mksc_die "$command takes no arguments" 2
            "_mksc_$command"
            ;;
        help) _mksc_usage ;;
    esac
}

# A subshell keeps exit, traps and variables away from a shell that sourced this.
mksc() (
    _mksc_main "$@"
)

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    mksc "$@"
fi

#!/bin/bash
# Save / restore i3 workspace layouts and start the session apps.
#
#   save          i3-save-tree every workspace into the per-host state dir
#                 (system mode reboot/poweroff keys and $mod+Ctrl+s)
#   restore       i3 startup: append the saved layouts, or the shared default
#                 layouts when this host has none; the apps started next fill
#                 the placeholders
#   start         start every app of ~/.config/i3/apps.tsv whose class regex
#                 matches no window in the tree
#   restore-live  $mod+Ctrl+r in a running session: rebuild the saved layouts
#                 around the windows still open, start the missing apps and
#                 drop the placeholders still empty after
#                 $I3_WS_PLACEHOLDER_TIMEOUT seconds (default 20)
#   cleanup       kill every placeholder no window has filled
#   launch CMD    run CMD through sh -c with its output appended to
#                 $XDG_STATE_HOME/i3_workspaces.log; start and restore-live
#                 start every app this way
#
# Uses i3-save-tree + append_layout (built-in), jq, xdotool and flock.
# i3 only swallows windows when they are mapped, so restore-live unmaps the
# windows a saved placeholder can take and maps them again after the layouts
# are appended.

set -euo pipefail

LAYOUT_DIR="${HOME}/.config/i3/workspaces"
STATE_DIR="${LAYOUT_DIR}/state-$(uname -n)"
APPS_FILE="${HOME}/.config/i3/apps.tsv"
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}"
LOCK_FILE="${RUNTIME_DIR}/i3_workspaces-$(id -u).lock"
# Token of the latest restore-live run: an older run's delayed placeholder
# cleanup must not kill the placeholders a newer run has just appended.
RUN_TOKEN_FILE="${RUNTIME_DIR}/i3_workspaces-$(id -u).run"
PLACEHOLDER_TIMEOUT="${I3_WS_PLACEHOLDER_TIMEOUT:-20}"
# How long to wait (in 0.1 s steps) for i3 to manage remapped windows.
MAP_WAIT_TRIES=30
SELF="$(readlink -f -- "${BASH_SOURCE[0]}")"
# Output of the apps started from APPS_FILE; moved to .old past 1 MiB.
LOG_FILE="${XDG_STATE_HOME:-${HOME}/.local/state}/i3_workspaces.log"
LOG_MAX_BYTES=1048576

# Shared jq definitions over the get_tree reply.
#   placeholders  leaf containers waiting to swallow a window (dock areas
#                 also carry swallows, but no window criteria)
#   workspaces    real workspaces (not __i3_scratch)
#   windows       containers holding an X window
#   swallowed_by($sw)  a window some swallow criteria in $sw would take;
#                 criteria with keys other than these four never match
# shellcheck disable=SC2016  # a jq program: $vars are jq's, not the shell's
JQ_DEFS='
def placeholders: .. | objects | select(.type == "con" and .window == null
    and ((.nodes // []) | length) == 0
    and ((.swallows // []) | any(has("class") or has("instance")
        or has("window_role") or has("title"))));
def workspaces: .. | objects
    | select(.type == "workspace" and (.name | startswith("__") | not));
def windows: .. | objects | select((.window // 0) > 0);
def swallowed_by($sw): (.window_properties // {}) as $p | any($sw[]; . as $s
    | (keys | length) > 0
    and (keys - ["class", "instance", "window_role", "title"] | length) == 0
    and all(keys[]; . as $k | ($p[$k] // null) != null
        and ($p[$k] | try test($s[$k]) catch false)));
'

warn() { printf '%s: %s\n' "${0##*/}" "$*" >&2; }

# i3 command-string quoting: i3 unescapes \" and \\ inside "...".
i3_quote() {
    local s="${1//\\/\\\\}"
    printf '"%s"' "${s//\"/\\\"}"
}

# sh single-quoting, for the command line i3 exec hands to sh -c.
sh_quote() {
    local q="'\\''"
    printf "'%s'" "${1//\'/${q}}"
}

# Titles are only needed to tell apart windows of the same class. A lone
# window's title (unread counters, timers, page names) changes between
# sessions and would block the swallow, so drop it for single-window classes.
drop_single_window_titles() {
    (( $# )) || return 0
    local single f tmp
    single=$(jq -cn '[inputs | .. | objects | .swallows? // empty | .[].class]
        | group_by(.) | map(select(length == 1)[0])' "$@") || return 0
    for f in "$@"; do
        tmp=$(mktemp)
        if jq --argjson single "${single}" 'walk(
                if type == "object" and has("swallows") then
                    .swallows |= map(if (.class as $c | any($single[]; . == $c)) then del(.title) else . end)
                else . end)' "${f}" > "${tmp}"; then
            mv "${tmp}" "${f}"
        else
            rm -f "${tmp}"
        fi
    done
}

save_all() {
    local ws safe file names new_dir
    local -a saved=()
    # Query i3 first: if it is unreachable, abort before touching saved state
    names=$(i3-msg -t get_workspaces | jq -r '.[].name')

    # Build the new state in a sibling dir and swap it in at the end, so
    # workspaces emptied since the last save don't keep stale layout files
    # and a failed save never leaves a half-written state behind
    mkdir -p "${STATE_DIR%/*}"
    new_dir=$(mktemp -d "${STATE_DIR}.new.XXXXXX")
    trap 'rm -rf "${new_dir:-}"' EXIT
    while IFS= read -r ws; do
        [[ -z "${ws}" ]] && continue
        # Hex-encode workspace name for reversible filename key
        safe=$(printf '%s' "${ws}" | xxd -p | tr -d '\n')
        file="${new_dir}/workspace_${safe}.json"
        i3-save-tree --workspace "${ws}" 2>/dev/null \
            | sed -e 's#^\(\s*\)// \?\("swallows"\|"instance"\|"class"\|"window_role"\|"title"\)#\1\2#' \
                  -e '/^\s*\/\//d' \
            > "${file}" || true
        if [[ -s "${file}" ]]; then
            saved+=("${file}")
        else
            rm -f "${file}"
        fi
    done <<< "${names}"
    drop_single_window_titles "${saved[@]}"

    rm -rf "${STATE_DIR}"
    if (( ${#saved[@]} )); then
        mv "${new_dir}" "${STATE_DIR}"
    else
        # Nothing to restore: let i3 fall back to the shared default layout
        rmdir "${new_dir}"
    fi
}

# Print "<workspace><TAB><layout file>" for every layout to restore: this
# host's saved state (hex-encoded names), or else the shared defaults
# (workspace_<name>.json, deployed by chezmoi).
layout_files() {
    local f name found=0
    for f in "${STATE_DIR}"/workspace_*.json; do
        [[ -f "${f}" ]] || continue
        name=$(basename "${f}" .json | sed 's/^workspace_//' | xxd -r -p)
        printf '%s\t%s\n' "${name}" "${f}"
        found=1
    done
    (( found )) && return 0
    for f in "${LAYOUT_DIR}"/workspace_*.json; do
        [[ -f "${f}" ]] || continue
        name=$(basename "${f}" .json)
        printf '%s\t%s\n' "${name#workspace_}" "${f}"
    done
}

restore_all() {
    local ws f
    while IFS=$'\t' read -r ws f; do
        i3-msg "workspace $(i3_quote "${ws}"); append_layout $(i3_quote "${f}")" &>/dev/null || true
    done < <(layout_files)
    i3-msg 'workspace 1' &>/dev/null || true
}

# kill_placeholders <tree json> [workspace]: kill the empty placeholders of
# one workspace, or of the whole tree.
kill_placeholders() {
    local tree="$1" ws="${2-}" ids id cmd=""
    ids=$(jq -r --arg ws "${ws}" --argjson all "$(( $# < 2 ))" "${JQ_DEFS}"'
        if $all == 1 then placeholders
        else workspaces | select(.name == $ws) | placeholders end | .id' <<< "${tree}")
    while IFS= read -r id; do
        [[ -n "${id}" ]] && cmd+="[con_id=${id}] kill; "
    done <<< "${ids}"
    [[ -n "${cmd}" ]] || return 0
    i3-msg "${cmd%; }" > /dev/null || warn "killing placeholders failed: ${cmd%; }"
}

# Start each app of APPS_FILE ("<class regex><TAB><command>" per line, #
# comments) whose regex matches the class of no window in the tree.
start_missing_apps() {
    if [[ ! -r "${APPS_FILE}" ]]; then
        warn "app list ${APPS_FILE} not found (deployed by chezmoi)"
        return 1
    fi
    local classes regex cmd found
    classes=$(i3-msg -t get_tree | jq -c "${JQ_DEFS}"'[windows | .window_properties.class // empty]')
    while IFS=$'\t' read -r regex cmd || [[ -n "${regex}" ]]; do
        [[ -z "${regex}" || "${regex}" == \#* ]] && continue
        if [[ -z "${cmd}" ]]; then
            warn "${APPS_FILE}: no command after the tab for '${regex}'"
            continue
        fi
        if ! found=$(jq -n --argjson c "${classes}" --arg re "${regex}" \
                'any($c[]; test($re))' 2>/dev/null); then
            warn "${APPS_FILE}: invalid class regex '${regex}'"
            continue
        fi
        [[ "${found}" == true ]] && continue
        i3-msg "exec --no-startup-id $(i3_quote "bash $(sh_quote "${SELF}") launch $(sh_quote "${cmd}")")" \
            > /dev/null || warn "starting '${cmd}' failed"
    done < "${APPS_FILE}"
}

# launch <command>: run one app command with its output appended to
# LOG_FILE. i3 exec drops the output of what it starts, so an app that
# fails to start (not installed, wrong path) would leave no trace. sh -c
# runs the command as i3 exec would; exec keeps no extra process per app.
launch() {
    if mkdir -p "${LOG_FILE%/*}" 2> /dev/null && touch "${LOG_FILE}" 2> /dev/null; then
        if (( $(stat -c %s "${LOG_FILE}") > LOG_MAX_BYTES )); then
            mv -f "${LOG_FILE}" "${LOG_FILE}.old" || true
        fi
        exec >> "${LOG_FILE}" 2>&1
        printf '%s start: %s\n' "$(date '+%F %T')" "$1"
    else
        warn "cannot write ${LOG_FILE}; starting '$1' without a log"
    fi
    exec sh -c "$1"
}

# Windows unmapped by restore-live, with the workspace each came from.
UNMAPPED_IDS=()
UNMAPPED_HOMES=()

# wait_managed <window id...>: wait until i3 manages every window again.
wait_managed() {
    (( $# )) || return 0
    local ids tries="${MAP_WAIT_TRIES}"
    ids=$(printf '%s\n' "$@" | jq -sc .)
    while (( tries-- > 0 )); do
        if i3-msg -t get_tree 2>/dev/null | jq -e --argjson ids "${ids}" \
                '[.. | objects | .window? // empty] as $w | all($ids[]; . as $i | any($w[]; . == $i))' \
                > /dev/null 2>&1; then
            return 0
        fi
        sleep 0.1
    done
    warn "i3 did not take back windows $*"
}

# Map every window restore-live unmapped. Runs on the normal path and from
# the EXIT trap, so no window stays unmapped on error. Each window is mapped
# while its old workspace is focused: one no placeholder takes goes back
# there (unless an assign rule sends it elsewhere). Not `windowmap --sync`:
# it waits up to 15 s for windows that land in hidden tabs or workspaces;
# wait for i3 to manage them instead.
remap_windows() {
    local i home current="" first=1
    local -a group=()
    for i in "${!UNMAPPED_IDS[@]}"; do
        home="${UNMAPPED_HOMES[i]}"
        if (( first )) || [[ "${home}" != "${current}" ]]; then
            wait_managed "${group[@]}" || true
            group=()
            i3-msg "workspace --no-auto-back-and-forth $(i3_quote "${home}")" &>/dev/null || true
            current="${home}"
            first=0
        fi
        xdotool windowmap "${UNMAPPED_IDS[i]}" || warn "mapping window ${UNMAPPED_IDS[i]} failed"
        group+=("${UNMAPPED_IDS[i]}")
    done
    wait_managed "${group[@]}" || true
    UNMAPPED_IDS=()
    UNMAPPED_HOMES=()
}

# Kill the placeholders still empty after PLACEHOLDER_TIMEOUT seconds, in
# the background so the key returns at once. Skipped when a newer
# restore-live has run since (its token replaced ours).
schedule_placeholder_cleanup() {
    local token="$1"
    (
        # Do not hold the restore-live lock (fd 9) or i3's pipes while asleep
        exec 9>&- < /dev/null > /dev/null 2>&1
        sleep "${PLACEHOLDER_TIMEOUT}"
        exec 8> "${LOCK_FILE}"
        flock 8
        [[ "$(cat "${RUN_TOKEN_FILE}" 2>/dev/null)" == "${token}" ]] || exit 0
        kill_placeholders "$(i3-msg -t get_tree)"
    ) &
    disown
}

restore_live() {
    if [[ ! "${PLACEHOLDER_TIMEOUT}" =~ ^[0-9]+$ ]]; then
        warn "I3_WS_PLACEHOLDER_TIMEOUT must be whole seconds, got '${PLACEHOLDER_TIMEOUT}'"
        return 1
    fi
    exec 9> "${LOCK_FILE}"
    if ! flock -n 9; then
        warn "restore-live is already running"
        return 0
    fi
    local token="$$.${RANDOM}.${SECONDS}"
    printf '%s\n' "${token}" > "${RUN_TOKEN_FILE}"

    local tree start_ws ws file id swallows targets i
    local -a saved_ws=() files=()
    # Query i3 first: if it is unreachable, stop before touching any window
    tree=$(i3-msg -t get_tree)
    start_ws=$(i3-msg -t get_workspaces | jq -r '.[] | select(.focused) | .name')
    while IFS=$'\t' read -r ws file; do
        saved_ws+=("${ws}")
        files+=("${file}")
    done < <(layout_files)

    if (( ${#files[@]} )); then
        swallows=$(jq -cn '[inputs | .. | objects | .swallows? // empty | .[]]' "${files[@]}")
        # Windows a saved placeholder can take, on any workspace: those on a
        # saved workspace first, so they win a shared placeholder over a
        # look-alike elsewhere
        targets=$(jq -r --argjson sw "${swallows}" \
                --argjson saved "$(printf '%s\n' "${saved_ws[@]}" | jq -Rsc 'split("\n")[:-1]')" \
                "${JQ_DEFS}"'[workspaces | .name as $ws | windows | select(swallowed_by($sw))
                    | {id: .window, ws: $ws, rank: (if any($saved[]; . == $ws) then 0 else 1 end)}]
                | sort_by(.rank) | .[] | "\(.id)\t\(.ws)"' <<< "${tree}")

        for ws in "${saved_ws[@]}"; do
            kill_placeholders "${tree}" "${ws}"
        done

        trap remap_windows EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        trap 'exit 129' HUP
        while IFS=$'\t' read -r id ws; do
            [[ -n "${id}" ]] || continue
            # Recorded first: a timed-out unmap may still have taken effect
            UNMAPPED_IDS+=("${id}")
            UNMAPPED_HOMES+=("${ws}")
            timeout 5 xdotool windowunmap --sync "${id}" || warn "unmapping window ${id} failed"
        done <<< "${targets}"

        for i in "${!files[@]}"; do
            i3-msg "workspace --no-auto-back-and-forth $(i3_quote "${saved_ws[i]}"); append_layout $(i3_quote "${files[i]}")" \
                > /dev/null || warn "restoring workspace ${saved_ws[i]} from ${files[i]} failed"
        done
        remap_windows
        trap - EXIT INT TERM HUP
    else
        warn "no saved or default layout in ${LAYOUT_DIR}"
    fi

    start_missing_apps || true
    schedule_placeholder_cleanup "${token}"
    if [[ -n "${start_ws}" ]]; then
        i3-msg "workspace --no-auto-back-and-forth $(i3_quote "${start_ws}")" > /dev/null || true
    fi
}

case "${1:-}" in
    save)         save_all ;;
    restore)      restore_all ;;
    start)        start_missing_apps ;;
    restore-live) restore_live ;;
    cleanup)      kill_placeholders "$(i3-msg -t get_tree)" ;;
    launch)
        if [[ -z "${2:-}" ]]; then
            warn "launch needs a command"
            exit 1
        fi
        launch "$2"
        ;;
    *) echo "Usage: ${0##*/} save|restore|start|restore-live|cleanup|launch CMD" >&2; exit 1 ;;
esac

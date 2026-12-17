#!/bin/bash
# Save / restore i3 workspace layouts and start the session apps.
#
#   save          i3-save-tree every workspace into the per-host state dir
#                 (system mode reboot/poweroff keys)
#   restore       i3 startup: append the saved layouts, or the shared default
#                 layouts when this host has none; the apps started next fill
#                 the placeholders
#   start         start every app of ~/.config/i3/apps.tsv whose class regex
#                 matches no window in the tree
#
# Uses i3-save-tree + append_layout (built-in) and jq.

set -euo pipefail

LAYOUT_DIR="${HOME}/.config/i3/workspaces"
STATE_DIR="${LAYOUT_DIR}/state-$(uname -n)"
APPS_FILE="${HOME}/.config/i3/apps.tsv"

# Shared jq definitions over the get_tree reply.
#   windows       containers holding an X window
# shellcheck disable=SC2016  # a jq program: $vars are jq's, not the shell's
JQ_DEFS='
def windows: .. | objects | select((.window // 0) > 0);
'

warn() { printf '%s: %s\n' "${0##*/}" "$*" >&2; }

# i3 command-string quoting: i3 unescapes \" and \\ inside "...".
i3_quote() {
    local s="${1//\\/\\\\}"
    printf '"%s"' "${s//\"/\\\"}"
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
        i3-msg "exec --no-startup-id $(i3_quote "${cmd}")" > /dev/null || warn "starting '${cmd}' failed"
    done < "${APPS_FILE}"
}

case "${1:-}" in
    save)         save_all ;;
    restore)      restore_all ;;
    start)        start_missing_apps ;;
    *) echo "Usage: ${0##*/} save|restore|start" >&2; exit 1 ;;
esac

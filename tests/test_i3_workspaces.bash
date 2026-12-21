#!/usr/bin/env bash
# Behaviour of bin/executable_i3_workspaces.bash: restore (i3 startup),
# start (missing-app detection), launch (app output log), restore-live (lock, unmap/append/map,
# cross-workspace windows, delayed placeholder cleanup) and cleanup
# (placeholder selection).
#
# Every run uses `env -i`, a sandbox HOME and fake `i3-msg` / `xdotool` first
# on PATH (as tests/lib/shell_fixture.bash does), with real jq, flock and
# xxd. The fake i3-msg answers `-t get_tree` / `-t get_workspaces` from JSON
# files and logs every command; xdotool only logs. No i3 or X server is
# reached. The app-list cases render dot_config/i3/apps.tsv.tmpl with
# `chezmoi execute-template` (nothing is applied).
#
# Usage: bash tests/test_i3_workspaces.bash

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/common.bash
source "${REPO_ROOT}/tests/lib/common.bash"

SCRIPT="${REPO_ROOT}/bin/executable_i3_workspaces.bash"
# The script names itself by its resolved path in the exec strings.
SCRIPT_REAL="$(readlink -f -- "${SCRIPT}")"
APPS_TEMPLATE="${REPO_ROOT}/dot_config/i3/apps.tsv.tmpl"
HOSTNAME_NOW="$(uname -n)"

tests_init_tmp i3-workspaces

# Tree used by most cases. Workspace 4 holds firefox (4001), an unrelated
# Gimp window (4002) and an empty Telegram placeholder (42); workspace 6
# holds thunderbird (6001); workspace 1 holds alacritty (1001). A dock area
# and a restart-mode container also carry swallows but are no placeholders.
TREE_JSON='{"id":1,"type":"root","window":null,"nodes":[
 {"id":2,"type":"output","name":"eDP","window":null,"nodes":[
  {"id":3,"type":"dockarea","window":null,"nodes":[],"swallows":[{"dock":2,"insert_where":2}]},
  {"id":4,"type":"con","name":"content","window":null,"nodes":[
   {"id":10,"type":"workspace","name":"1","window":null,"floating_nodes":[],"nodes":[
    {"id":11,"type":"con","window":1001,"swallows":[],"nodes":[],
     "window_properties":{"class":"Alacritty","instance":"Alacritty","title":"tmux"}}]},
   {"id":40,"type":"workspace","name":"4","window":null,"nodes":[
    {"id":41,"type":"con","window":4001,"swallows":[],"nodes":[],
     "window_properties":{"class":"firefox","instance":"Navigator","title":"[Media] x","window_role":"browser"}},
    {"id":43,"type":"con","window":null,"swallows":[],"nodes":[
     {"id":42,"type":"con","window":null,"nodes":[],"swallows":[{"class":"^TelegramDesktop$"}]},
     {"id":44,"type":"con","window":4002,"swallows":[],"nodes":[],
      "window_properties":{"class":"Gimp","instance":"gimp"}}]}],
    "floating_nodes":[
     {"id":45,"type":"floating_con","window":null,"swallows":[],"nodes":[
      {"id":46,"type":"con","window":null,"nodes":[],"swallows":[{"instance":"^pinentry$"}]}]}]},
   {"id":60,"type":"workspace","name":"6","window":null,"floating_nodes":[],"nodes":[
    {"id":61,"type":"con","window":6001,"swallows":[],"nodes":[],
     "window_properties":{"class":"org.mozilla.Thunderbird","instance":"Mail","window_role":"3pane"}},
    {"id":62,"type":"con","window":null,"nodes":[],"swallows":[{"id":77,"restart_mode":true}]}]}]}]},
 {"id":5,"type":"output","name":"__i3","window":null,"nodes":[
  {"id":6,"type":"con","name":"content","window":null,"nodes":[
   {"id":7,"type":"workspace","name":"__i3_scratch","window":null,"nodes":[],"floating_nodes":[
    {"id":8,"type":"floating_con","window":null,"nodes":[
     {"id":9,"type":"con","window":9001,"swallows":[],"nodes":[],
      "window_properties":{"class":"firefox","instance":"Navigator"}}]}]}]}]}]}'
WORKSPACES_JSON='[{"name":"1","focused":true},{"name":"4","focused":false},{"name":"6","focused":false}]'

# Saved layout for workspace 4: firefox and thunderbird matched by window
# criteria, Telegram by class only.
LAYOUT_WS4='{"type":"con","layout":"splith","nodes":[
 {"type":"con","swallows":[{"class":"^firefox$","instance":"^Navigator$","title":"^\\[Media\\]"}]},
 {"type":"con","swallows":[{"class":"^org\\.mozilla\\.Thunderbird$","instance":"^Mail$"}]},
 {"type":"con","swallows":[{"class":"^TelegramDesktop$"}]}]}'

APPS_PLAIN="$(printf '%s\t%s\n' \
    '# comment line' '' \
    '(?i)^firefox$' 'firefox' \
    '(?i)telegram' 'Telegram' \
    '(?i)thunderbird' 'thunderbird' \
    '(?i)^qbittorrent$' 'qbittorrent')"

# make_sandbox <prefix>: fresh dir with bin/ (fakes), home/, run/,
# tree.json, workspaces.json and an empty calls.log. Prints the dir.
# Flag files: fail_append (append_layout fails, exit 2), term_on_append
# (append_layout sends SIGTERM to the script, as if it were killed).
make_sandbox() {
    local sb
    sb="$(make_test_dir "$1")" || return 1
    mkdir -p "${sb}/bin" "${sb}/home/.config/i3/workspaces" "${sb}/run" || return 1
    printf '%s\n' "${TREE_JSON}" > "${sb}/tree.json"
    printf '%s\n' "${WORKSPACES_JSON}" > "${sb}/workspaces.json"
    : > "${sb}/calls.log"
    cat > "${sb}/bin/i3-msg" << EOF || return 1
#!${BASH}
# Queries answer from files and are not logged (restore-live polls them).
if [[ "\$1" == -t ]]; then
    case "\$2" in
        get_tree) cat "${sb}/tree.json" ;;
        get_workspaces) cat "${sb}/workspaces.json" ;;
        *) exit 1 ;;
    esac
    exit 0
fi
printf 'i3-msg %s\n' "\$*" >> "${sb}/calls.log"
if [[ "\$*" == *append_layout* ]]; then
    if [[ -e "${sb}/term_on_append" ]]; then kill -TERM "\${PPID}"; sleep 0.2; fi
    if [[ -e "${sb}/fail_append" ]]; then
        echo '[{"success":false,"error":"fake append failure"}]'
        exit 2
    fi
fi
echo '[{"success":true}]'
EOF
    cat > "${sb}/bin/xdotool" << EOF || return 1
#!${BASH}
printf 'xdotool %s\n' "\$*" >> "${sb}/calls.log"
EOF
    chmod +x "${sb}/bin/i3-msg" "${sb}/bin/xdotool" || return 1
    printf '%s\n' "${sb}"
}

# run_script <sandbox> <args...>: sets RUN_STATUS/RUN_STDOUT/RUN_STDERR.
run_script() {
    local sb="$1"
    shift
    run_capture env -i HOME="${sb}/home" PATH="${sb}/bin:/usr/bin:/bin" \
        XDG_RUNTIME_DIR="${sb}/run" I3_WS_PLACEHOLDER_TIMEOUT=0 \
        timeout 30 "${BASH}" "${SCRIPT}" "$@"
}

state_dir() { printf '%s\n' "$1/home/.config/i3/workspaces/state-${HOSTNAME_NOW}"; }

# line_of <file> <exact line>: number of the first matching line, or 0.
line_of() {
    local n
    n="$(grep -nxF -m1 -- "$2" "$1" | cut -d: -f1)"
    printf '%s\n' "${n:-0}"
}

# assert_before <file> <first line> <second line> <label>
assert_before() {
    local a b
    a="$(line_of "$1" "$2")"
    b="$(line_of "$1" "$3")"
    if ((a > 0 && b > a)); then
        pass "$4"
    else
        fail "$4: [$2] (line ${a}) not before [$3] (line ${b}) in: $(tr '\n' '|' < "$1")"
    fi
}

# exec_line <command, i3-escaped>: the i3 command that starts one app
# through `launch` (the command single-quoted for sh -c).
exec_line() {
    printf 'i3-msg exec --no-startup-id "bash '\''%s'\'' launch '\''%s'\''"\n' "${SCRIPT_REAL}" "$1"
}

# i3_exec_string <calls.log line>: the string i3 hands to sh -c for an
# `exec --no-startup-id "..."` line (i3 drops the backslash of \" and \\).
i3_exec_string() {
    local s="${1#i3-msg exec --no-startup-id \"}"
    s="${s%\"}"
    sed 's/\\\(.\)/\1/g' <<< "${s}"
}

# Wait for restore-live's delayed placeholder cleanup (timeout 0), which
# runs after the script exits, to log its kill as the last line.
wait_for_cleanup() {
    wait_until 5 last_line_is "$1" 'i3-msg [con_id=42] kill; [con_id=46] kill'
}
last_line_is() { [[ "$(tail -n 1 "$1/calls.log")" == "$2" ]]; }

# --- cleanup: placeholder selection -------------------------------------------

test_cleanup_kills_only_empty_placeholders() {
    local sb
    sb="$(make_sandbox cleanup)" || { fail "cleanup: sandbox"; return; }
    run_script "${sb}" cleanup
    assert_status 0 "${RUN_STATUS}" "cleanup: exits 0"
    assert_eq "" "${RUN_STDERR}" "cleanup: no stderr"
    # 42 (tiled, nested) and 46 (inside a floating container) are window-less
    # leaves with window criteria; the dock area (3), the restart-mode
    # container (62), split/floating parents and real windows are not.
    assert_eq "i3-msg [con_id=42] kill; [con_id=46] kill" "$(cat "${sb}/calls.log")" \
        "cleanup: kills exactly the empty placeholders, in one command"
}

test_cleanup_without_placeholders_sends_nothing() {
    local sb
    sb="$(make_sandbox cleanup-none)" || { fail "cleanup-none: sandbox"; return; }
    jq 'del(.. | objects | select(.id == 42 or .id == 45))' <<< "${TREE_JSON}" > "${sb}/tree.json"
    run_script "${sb}" cleanup
    assert_status 0 "${RUN_STATUS}" "cleanup-none: exits 0"
    assert_eq "" "$(cat "${sb}/calls.log")" "cleanup-none: no i3 command sent"
}

# --- start: missing-app detection ---------------------------------------------

test_start_launches_only_missing_classes() {
    local sb log
    sb="$(make_sandbox start)" || { fail "start: sandbox"; return; }
    printf '%s\n' "${APPS_PLAIN}" > "${sb}/home/.config/i3/apps.tsv"
    run_script "${sb}" start
    assert_status 0 "${RUN_STATUS}" "start: exits 0"
    assert_eq "" "${RUN_STDERR}" "start: no stderr"
    log="$(cat "${sb}/calls.log")"
    # firefox and thunderbird have windows; the scratchpad firefox counts too.
    assert_eq "$(exec_line Telegram; exec_line qbittorrent)" "${log}" \
        "start: starts exactly the apps whose class has no window"
}

test_start_with_empty_tree_launches_everything() {
    local sb
    sb="$(make_sandbox start-empty)" || { fail "start-empty: sandbox"; return; }
    printf '%s\n' "${APPS_PLAIN}" > "${sb}/home/.config/i3/apps.tsv"
    printf '{"id":1,"type":"root","window":null,"nodes":[]}\n' > "${sb}/tree.json"
    run_script "${sb}" start
    assert_status 0 "${RUN_STATUS}" "start-empty: exits 0"
    assert_eq "$(exec_line firefox; exec_line Telegram; exec_line thunderbird; exec_line qbittorrent)" \
        "$(cat "${sb}/calls.log")" "start-empty: starts every app in list order"
}

test_start_skips_bad_lines_and_keeps_going() {
    local sb
    sb="$(make_sandbox start-bad)" || { fail "start-bad: sandbox"; return; }
    printf '%s\t%s\n' '(unclosed' 'broken-app' '(?i)^nothing$' '' '(?i)^qbittorrent$' 'qbittorrent' \
        > "${sb}/home/.config/i3/apps.tsv"
    run_script "${sb}" start
    assert_status 0 "${RUN_STATUS}" "start-bad: exits 0"
    assert_contains "${RUN_STDERR}" "invalid class regex '(unclosed'" "start-bad: reports the bad regex"
    assert_contains "${RUN_STDERR}" "no command after the tab for '(?i)^nothing\$'" \
        "start-bad: reports the missing command"
    assert_eq "$(exec_line qbittorrent)" "$(cat "${sb}/calls.log")" \
        "start-bad: still starts the valid missing app"
}

test_start_without_app_list_fails() {
    local sb
    sb="$(make_sandbox start-nolist)" || { fail "start-nolist: sandbox"; return; }
    run_script "${sb}" start
    assert_status nonzero "${RUN_STATUS}" "start-nolist: fails"
    assert_contains "${RUN_STDERR}" "apps.tsv not found" "start-nolist: names the missing list"
    assert_eq "" "$(cat "${sb}/calls.log")" "start-nolist: starts nothing"
}

# --- launch: app output log ---------------------------------------------------

test_launch_logs_app_output() {
    local sb log
    sb="$(make_sandbox launch)" || { fail "launch: sandbox"; return; }
    log="${sb}/home/.local/state/i3_workspaces.log"
    run_script "${sb}" launch 'printf "app out\n"; printf "app err\n" >&2; exit 3'
    assert_status 3 "${RUN_STATUS}" "launch: exits with the app's status"
    assert_eq "" "${RUN_STDOUT}" "launch: no stdout"
    assert_eq "" "${RUN_STDERR}" "launch: no stderr"
    assert_file_contains "${log}" 'start: printf "app out\n"; printf' "launch: logs the command"
    assert_file_contains "${log}" "app out" "launch: logs the app's stdout"
    assert_file_contains "${log}" "app err" "launch: logs the app's stderr"
}

test_launch_rotates_a_full_log() {
    local sb log
    sb="$(make_sandbox launch-rotate)" || { fail "launch-rotate: sandbox"; return; }
    log="${sb}/home/.local/state/i3_workspaces.log"
    mkdir -p "${log%/*}"
    head -c 1048577 /dev/zero > "${log}"
    run_script "${sb}" launch 'echo fresh'
    assert_status 0 "${RUN_STATUS}" "launch-rotate: exits 0"
    assert_eq 1048577 "$(stat -c %s "${log}.old" 2> /dev/null)" "launch-rotate: full log kept as .old"
    assert_file_contains "${log}" "fresh" "launch-rotate: new log has the app output"
    assert_file_not_contains "${log}.old" "fresh" "launch-rotate: .old untouched"
}

test_launch_without_command_fails() {
    local sb
    sb="$(make_sandbox launch-none)" || { fail "launch-none: sandbox"; return; }
    run_script "${sb}" launch
    assert_status nonzero "${RUN_STATUS}" "launch-none: fails"
    assert_contains "${RUN_STDERR}" "launch needs a command" "launch-none: says why"
}

# What `start` sends, run as i3 would (sh -c): arguments survive both
# quoting layers, and a command that cannot start leaves its error in the log.
test_start_exec_runs_logged() {
    local sb log line
    sb="$(make_sandbox start-run)" || { fail "start-run: sandbox"; return; }
    log="${sb}/home/.local/state/i3_workspaces.log"
    cat > "${sb}/bin/myapp" << EOF
#!${BASH}
printf '%s\n' "\$@" > "${sb}/myapp.args"
EOF
    chmod +x "${sb}/bin/myapp"
    printf '%s\t%s\n' '(?i)^myapp$' "myapp --flag \"a b\" 'c d' \\\\x" \
        '(?i)^gone$' 'no-such-app-xyz' > "${sb}/home/.config/i3/apps.tsv"
    printf '{"id":1,"type":"root","window":null,"nodes":[]}\n' > "${sb}/tree.json"
    run_script "${sb}" start
    assert_status 0 "${RUN_STATUS}" "start-run: start exits 0"
    while IFS= read -r line; do
        env -i HOME="${sb}/home" PATH="${sb}/bin:/usr/bin:/bin" \
            timeout 10 sh -c "$(i3_exec_string "${line}")" < /dev/null
    done < "${sb}/calls.log"
    assert_eq "$(printf '%s\n' --flag 'a b' 'c d' '\x')" "$(cat "${sb}/myapp.args" 2> /dev/null)" \
        "start-run: the app gets its arguments unchanged"
    assert_file_contains "${log}" "start: no-such-app-xyz" "start-run: the failed command is logged"
    # bash says "command not found", dash (Ubuntu's sh) "not found"
    if grep -qE 'no-such-app-xyz: (command )?not found' "${log}" 2> /dev/null; then
        pass "start-run: its error is in the log"
    else
        fail "start-run: its error is in the log: $(cat "${log}" 2> /dev/null)"
    fi
}

# The rendered app list per host, run through `start` on an empty session:
# the exec'd commands (alacritty/tmux quoting included) and the host guard.
check_rendered_apps() {
    local host="$1" expect_qbit="$2" sb log
    sb="$(make_sandbox "apps-${host}")" || { fail "apps ${host}: sandbox"; return; }
    if ! chezmoi -S "${REPO_ROOT}" execute-template \
            --override-data "{\"chezmoi\":{\"hostname\":\"${host}\"}}" \
            < "${APPS_TEMPLATE}" > "${sb}/home/.config/i3/apps.tsv" 2> "${sb}/render.err"; then
        fail "apps ${host}: template does not render: $(cat "${sb}/render.err")"
        return
    fi
    printf '{"id":1,"type":"root","window":null,"nodes":[]}\n' > "${sb}/tree.json"
    run_script "${sb}" start
    assert_status 0 "${RUN_STATUS}" "apps ${host}: start exits 0"
    assert_eq "" "${RUN_STDERR}" "apps ${host}: every line parses"
    log="$(cat "${sb}/calls.log")"
    # i3 unescapes \" inside the quoted exec string, so sh -c receives the
    # same alacritty command line the old autostart exec had.
    # shellcheck disable=SC2016  # $HOME is for sh -c, not expanded here
    assert_contains "${log}" "$(exec_line 'alacritty -e \"bash $HOME/bin/helper.bash tmux_session\"')" \
        "apps ${host}: tmux terminal command kept verbatim"
    assert_contains "${log}" "$(exec_line firefox)" "apps ${host}: firefox"
    assert_contains "${log}" "$(exec_line Telegram)" "apps ${host}: Telegram"
    assert_contains "${log}" "$(exec_line thunderbird)" "apps ${host}: thunderbird"
    # shellcheck disable=SC2016
    assert_contains "${log}" "$(exec_line '$HOME/bin/helper.bash todoist')" "apps ${host}: todoist"
    if [[ "${expect_qbit}" == yes ]]; then
        assert_contains "${log}" "$(exec_line qbittorrent)" "apps ${host}: qbittorrent started"
    else
        assert_not_contains "${log}" "qbittorrent" "apps ${host}: no qbittorrent"
    fi
}

test_rendered_app_lists() {
    check_rendered_apps dragoncave yes
    check_rendered_apps dragonlady no
}

# --- restore (i3 startup) -----------------------------------------------------

test_restore_uses_state_or_defaults() {
    local sb state
    sb="$(make_sandbox restore-default)" || { fail "restore: sandbox"; return; }
    printf '%s\n' "${LAYOUT_WS4}" > "${sb}/home/.config/i3/workspaces/workspace_4.json"
    run_script "${sb}" restore
    assert_status 0 "${RUN_STATUS}" "restore defaults: exits 0"
    assert_eq "$(printf 'i3-msg workspace "4"; append_layout "%s"\ni3-msg workspace 1' \
            "${sb}/home/.config/i3/workspaces/workspace_4.json")" \
        "$(cat "${sb}/calls.log")" "restore defaults: no state dir loads the shared default layout"

    : > "${sb}/calls.log"
    state="$(state_dir "${sb}")"
    mkdir -p "${state}"
    # workspace_<hex name>: "a b" and "6"
    printf '%s\n' "${LAYOUT_WS4}" > "${state}/workspace_612062.json"
    printf '%s\n' "${LAYOUT_WS4}" > "${state}/workspace_36.json"
    run_script "${sb}" restore
    assert_status 0 "${RUN_STATUS}" "restore state: exits 0"
    assert_eq "$(printf 'i3-msg workspace "6"; append_layout "%s"\ni3-msg workspace "a b"; append_layout "%s"\ni3-msg workspace 1' \
            "${state}/workspace_36.json" "${state}/workspace_612062.json")" \
        "$(cat "${sb}/calls.log")" "restore state: saved layouts only, defaults ignored"
}

# --- restore-live --------------------------------------------------------------

# Sandbox with a saved layout for workspace 4 and the plain app list.
make_live_sandbox() {
    local sb state
    sb="$(make_sandbox "$1")" || return 1
    state="$(state_dir "${sb}")"
    mkdir -p "${state}" || return 1
    printf '%s\n' "${LAYOUT_WS4}" > "${state}/workspace_34.json"
    printf '%s\n' "${APPS_PLAIN}" > "${sb}/home/.config/i3/apps.tsv"
    printf '%s\n' "${sb}"
}

test_restore_live_flow() {
    local sb log append
    sb="$(make_live_sandbox live)" || { fail "live: sandbox"; return; }
    append="i3-msg workspace --no-auto-back-and-forth \"4\"; append_layout \"$(state_dir "${sb}")/workspace_34.json\""
    run_script "${sb}" restore-live
    assert_status 0 "${RUN_STATUS}" "live: exits 0"
    assert_eq "" "${RUN_STDERR}" "live: no stderr"
    # The delayed cleanup (timeout 0) runs after the script exits.
    wait_for_cleanup "${sb}"
    log="$(cat "${sb}/calls.log")"

    assert_eq "i3-msg [con_id=42] kill; [con_id=46] kill" "$(sed -n 1p "${sb}/calls.log")" \
        "live: first kills the old empty placeholders of workspace 4"
    assert_before "${sb}/calls.log" "xdotool windowunmap --sync 4001" "${append}" \
        "live: firefox on workspace 4 unmapped before append_layout"
    assert_before "${sb}/calls.log" "xdotool windowunmap --sync 6001" "${append}" \
        "live: thunderbird saved for 4 but sitting on 6 unmapped too"
    assert_not_contains "${log}" "4002" "live: Gimp (no placeholder) left alone"
    assert_not_contains "${log}" "1001" "live: alacritty on an unsaved workspace left alone"
    assert_not_contains "${log}" "9001" "live: scratchpad window left alone"
    assert_before "${sb}/calls.log" "${append}" "xdotool windowmap 4001" \
        "live: firefox mapped after append_layout"
    assert_before "${sb}/calls.log" 'i3-msg workspace --no-auto-back-and-forth "6"' \
        "xdotool windowmap 6001" "live: thunderbird mapped with its old workspace focused"
    assert_before "${sb}/calls.log" "xdotool windowmap 6001" "$(exec_line Telegram)" \
        "live: apps start after the windows are back"
    assert_contains "${log}" "$(exec_line qbittorrent)" "live: qbittorrent (missing) started"
    assert_not_contains "${log}" "$(exec_line firefox)" "live: firefox (present) not started"
    assert_not_contains "${log}" "$(exec_line thunderbird)" "live: thunderbird (present) not started"
    assert_before "${sb}/calls.log" "$(exec_line qbittorrent)" \
        'i3-msg workspace --no-auto-back-and-forth "1"' "live: ends on the starting workspace 1"
    assert_eq "i3-msg [con_id=42] kill; [con_id=46] kill" "$(tail -n 1 "${sb}/calls.log")" \
        "live: delayed cleanup kills the placeholders still empty, last"
}

test_restore_live_falls_back_to_defaults() {
    local sb
    sb="$(make_sandbox live-default)" || { fail "live-default: sandbox"; return; }
    printf '%s\n' "${APPS_PLAIN}" > "${sb}/home/.config/i3/apps.tsv"
    printf '%s\n' "${LAYOUT_WS4}" > "${sb}/home/.config/i3/workspaces/workspace_4.json"
    run_script "${sb}" restore-live
    assert_status 0 "${RUN_STATUS}" "live-default: exits 0"
    assert_file_contains "${sb}/calls.log" \
        "append_layout \"${sb}/home/.config/i3/workspaces/workspace_4.json\"" \
        "live-default: appends the shared default layout"
    assert_file_contains "${sb}/calls.log" "xdotool windowmap 4001" "live-default: maps windows back"
    wait_for_cleanup "${sb}"
}

test_restore_live_second_press_is_noop() {
    local sb lock fd
    sb="$(make_live_sandbox live-lock)" || { fail "live-lock: sandbox"; return; }
    lock="${sb}/run/i3_workspaces-$(id -u).lock"
    exec {fd}> "${lock}"
    if ! flock -n "${fd}"; then
        fail "live-lock: could not take the lock for the first press"
        exec {fd}>&-
        return
    fi
    run_script "${sb}" restore-live
    exec {fd}>&-
    assert_status 0 "${RUN_STATUS}" "live-lock: second press exits 0"
    assert_contains "${RUN_STDERR}" "already running" "live-lock: says it is already running"
    assert_eq "" "$(cat "${sb}/calls.log")" "live-lock: no window or i3 command touched"
}

# Every window that got unmapped is mapped again later in the log.
assert_all_remapped() {
    local sb="$1" label="$2" id not_unmapped=""
    while read -r id; do
        assert_before "${sb}/calls.log" "xdotool windowunmap --sync ${id}" "xdotool windowmap ${id}" \
            "${label}: window ${id} unmapped then mapped"
    done < <(sed -n 's/^xdotool windowunmap --sync //p' "${sb}/calls.log")
    for id in 4001 6001; do
        grep -qxF "xdotool windowunmap --sync ${id}" "${sb}/calls.log" || not_unmapped+=" ${id}"
    done
    assert_eq "" "${not_unmapped}" "${label}: expected windows were unmapped"
}

test_restore_live_append_failure_still_maps() {
    local sb
    sb="$(make_live_sandbox live-fail)" || { fail "live-fail: sandbox"; return; }
    : > "${sb}/fail_append"
    run_script "${sb}" restore-live
    assert_status 0 "${RUN_STATUS}" "live-fail: exits 0 after a failed workspace"
    assert_contains "${RUN_STDERR}" "restoring workspace 4 from" "live-fail: reports the failed append"
    assert_all_remapped "${sb}" "live-fail"
    assert_file_contains "${sb}/calls.log" "$(exec_line qbittorrent)" "live-fail: still starts missing apps"
    wait_for_cleanup "${sb}"
}

test_restore_live_killed_midway_still_maps() {
    local sb
    sb="$(make_live_sandbox live-term)" || { fail "live-term: sandbox"; return; }
    : > "${sb}/term_on_append"
    run_script "${sb}" restore-live
    assert_status 143 "${RUN_STATUS}" "live-term: exits 143 on SIGTERM"
    assert_all_remapped "${sb}" "live-term"
    assert_file_not_contains "${sb}/calls.log" "exec --no-startup-id" "live-term: starts no apps"
}

if ! require_cmd "i3_workspaces.bash" jq xxd flock; then
    tests_finish
fi
test_cleanup_kills_only_empty_placeholders
test_cleanup_without_placeholders_sends_nothing
test_start_launches_only_missing_classes
test_start_with_empty_tree_launches_everything
test_start_skips_bad_lines_and_keeps_going
test_start_without_app_list_fails
test_launch_logs_app_output
test_launch_rotates_a_full_log
test_launch_without_command_fails
test_start_exec_runs_logged
require_cmd "rendered app lists" chezmoi && test_rendered_app_lists
test_restore_uses_state_or_defaults
test_restore_live_flow
test_restore_live_falls_back_to_defaults
test_restore_live_second_press_is_noop
test_restore_live_append_failure_still_maps
test_restore_live_killed_midway_still_maps
tests_finish

#!/usr/bin/env bash
# Behaviour of bin/executable_i3_workspaces.bash: restore (i3 startup) and
# start (missing-app detection).
#
# Every run uses `env -i`, a sandbox HOME and a fake `i3-msg` first on PATH
# (as tests/lib/shell_fixture.bash does), with real jq and xxd. The fake
# answers `-t get_tree` / `-t get_workspaces` from JSON files and logs every
# command. No i3 or X server is
# reached. The app-list cases render dot_config/i3/apps.tsv.tmpl with
# `chezmoi execute-template` (nothing is applied).
#
# Usage: bash tests/test_i3_workspaces.bash

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/common.bash
source "${REPO_ROOT}/tests/lib/common.bash"

SCRIPT="${REPO_ROOT}/bin/executable_i3_workspaces.bash"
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

# make_sandbox <prefix>: fresh dir with bin/ (fake i3-msg), home/, run/,
# tree.json, workspaces.json and an empty calls.log. Prints the dir.
make_sandbox() {
    local sb
    sb="$(make_test_dir "$1")" || return 1
    mkdir -p "${sb}/bin" "${sb}/home/.config/i3/workspaces" "${sb}/run" || return 1
    printf '%s\n' "${TREE_JSON}" > "${sb}/tree.json"
    printf '%s\n' "${WORKSPACES_JSON}" > "${sb}/workspaces.json"
    : > "${sb}/calls.log"
    cat > "${sb}/bin/i3-msg" << EOF || return 1
#!${BASH}
# Queries answer from files and are not logged.
if [[ "\$1" == -t ]]; then
    case "\$2" in
        get_tree) cat "${sb}/tree.json" ;;
        get_workspaces) cat "${sb}/workspaces.json" ;;
        *) exit 1 ;;
    esac
    exit 0
fi
printf 'i3-msg %s\n' "\$*" >> "${sb}/calls.log"
echo '[{"success":true}]'
EOF
    chmod +x "${sb}/bin/i3-msg" || return 1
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

exec_line() { printf 'i3-msg exec --no-startup-id "%s"\n' "$1"; }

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

if ! require_cmd "i3_workspaces.bash" jq xxd; then
    tests_finish
fi
test_start_launches_only_missing_classes
test_start_with_empty_tree_launches_everything
test_start_skips_bad_lines_and_keeps_going
test_start_without_app_list_fails
require_cmd "rendered app lists" chezmoi && test_rendered_app_lists
test_restore_uses_state_or_defaults
tests_finish

#!/usr/bin/env bash
# `helper.bash todoist` (todoist_start in bin/helper/system.bash), which i3
# runs from the app list: a todoist on PATH wins, else the newest executable
# ~/Applications/Todoist* AppImage, else an error on stderr, a notification
# and a non-zero exit.
#
# Each run uses `env -i`, a sandbox HOME (tests/lib/shell_fixture.bash) and
# stub Todoist executables that log their name and arguments. The host's
# /usr/bin/todoist must not leak in, so PATH ends in a symlink farm of
# /usr/bin and /bin without any todoist.
#
# Usage: bash tests/test_helper_todoist.bash

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/common.bash
source "${REPO_ROOT}/tests/lib/common.bash"
tests_init_tmp helper-todoist
# shellcheck source=tests/lib/shell_fixture.bash
source "${REPO_ROOT}/tests/lib/shell_fixture.bash"
make_fakebin

SYSBIN="${TEST_TMP_ROOT}/sysbin"
mkdir -p "${SYSBIN}"
for _f in /usr/bin/* /bin/*; do
    _name="${_f##*/}"
    [[ "${_name}" == todoist* || -e "${SYSBIN}/${_name}" || -L "${SYSBIN}/${_name}" ]] && continue
    ln -s "${_f}" "${SYSBIN}/${_name}"
done
unset _f _name

# stub <path>: executable that logs "<its name> <args>" to $home/started.log.
stub() {
    local home="$1" path="$2"
    mkdir -p "${path%/*}"
    printf '#!/bin/bash\nprintf "%%s %%s\\n" "${0##*/}" "$*" >> "%s/started.log"\n' \
        "${home}" > "${path}"
    chmod +x "${path}"
}

# run_todoist <home> <extra PATH dir or ""> [args...]
run_todoist() {
    local home="$1" extra="$2" path="${FAKEBIN}:${SYSBIN}"
    shift 2
    [[ -n "${extra}" ]] && path="${extra}:${path}"
    run_capture env -i HOME="${home}" PATH="${path}" FAKE_LOG="${home}/fake.log" \
        FAKE_CONFIG_DIR="${home}/fake.d" timeout 30 "${home}/bin/helper.bash" todoist "$@"
}

test_path_binary_wins() {
    local home
    home="$(new_home todoist-path)" || return
    stub "${home}" "${home}/pathbin/todoist"
    stub "${home}" "${home}/Applications/Todoist-9.37.0.AppImage"
    run_todoist "${home}" "${home}/pathbin" --new-window
    assert_status 0 "${RUN_STATUS}" "path: exits with the app's status"
    assert_eq "" "${RUN_STDERR}" "path: no stderr"
    assert_eq "todoist --new-window" "$(cat "${home}/started.log" 2> /dev/null)" \
        "path: runs the todoist on PATH, with the arguments, and nothing else"
}

test_newest_appimage_picked() {
    local home apps
    home="$(new_home todoist-appimage)" || return
    apps="${home}/Applications"
    stub "${home}" "${apps}/Todoist old 9.1.AppImage"
    stub "${home}" "${apps}/Todoist new 9.37.AppImage"
    stub "${home}" "${apps}/Todoist mid 9.20.AppImage"
    # Newer still, but not something to run.
    printf 'notes\n' > "${apps}/Todoist notes.txt"
    mkdir -p "${apps}/Todoist extracted"
    touch -d '2024-01-01' "${apps}/Todoist old 9.1.AppImage"
    touch -d '2025-01-01' "${apps}/Todoist mid 9.20.AppImage"
    touch -d '2026-01-01' "${apps}/Todoist new 9.37.AppImage"
    touch -d '2026-06-01' "${apps}/Todoist notes.txt" "${apps}/Todoist extracted"
    run_todoist "${home}" ""
    assert_status 0 "${RUN_STATUS}" "appimage: exits with the app's status"
    assert_eq "" "${RUN_STDERR}" "appimage: no stderr"
    assert_eq "Todoist new 9.37.AppImage " "$(cat "${home}/started.log" 2> /dev/null)" \
        "appimage: runs only the newest executable AppImage"
}

# check_not_found <label> <setup>: no todoist on PATH and no usable AppImage.
check_not_found() {
    local label="$1" setup="$2" home
    home="$(new_home "todoist-${label}")" || return
    case "${setup}" in
        no-dir) ;;
        not-executable)
            mkdir -p "${home}/Applications"
            printf 'x\n' > "${home}/Applications/Todoist.AppImage"
            ;;
    esac
    run_todoist "${home}" ""
    assert_status nonzero "${RUN_STATUS}" "${label}: fails"
    assert_contains "${RUN_STDERR}" "Todoist not found: install via yay or put the AppImage in ~/Applications" \
        "${label}: says how to fix it on stderr"
    assert_file_contains "${home}/fake.log" "notify-send" "${label}: sends a notification"
    assert_file_contains "${home}/fake.log" "[Todoist not found]" "${label}: notification names the problem"
    assert_eq "" "$(cat "${home}/started.log" 2> /dev/null)" "${label}: starts nothing"
}

test_not_found() {
    check_not_found none-nodir no-dir
    check_not_found none-noexec not-executable
}

test_path_binary_wins
test_newest_appimage_picked
test_not_found
tests_finish

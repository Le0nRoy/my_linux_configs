#!/usr/bin/env bash
# `helper.bash rclone_bisync [flags...] <path1> <path2>` (rclone_systemd in
# bin/helper/backup.bash), which the rclone-*-bisync systemd units run.
# Before bisync it runs `rclone about` on the remotes named in the two paths
# only: an unreachable remote that the job does not use must not block it,
# and a local-to-local job checks nothing.
#
# Each run uses `env -i`, a sandbox HOME (tests/lib/shell_fixture.bash) and
# the fixture's logging fake rclone; `rclone listremotes` output and per-remote
# `rclone about` failures are configured with fake_set.
#
# Usage: bash tests/test_helper_rclone_bisync.bash

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/common.bash
source "${REPO_ROOT}/tests/lib/common.bash"
tests_init_tmp helper-rclone
# shellcheck source=tests/lib/shell_fixture.bash
source "${REPO_ROOT}/tests/lib/shell_fixture.bash"
make_fakebin

REMOTES=$'GoogleDrive:\nGoogleDriveCrypt:\nYandex:'
BISYNC_FLAGS="[--log-systemd] [--log-level] [INFO] [--auto-confirm] [--human-readable] [--modify-window] [24h] [bisync]"
ECHO_PREFIX="rclone --log-systemd --log-level INFO --auto-confirm --human-readable --modify-window 24h bisync"

# rclone_home <prefix> [down remote...]: sandbox HOME whose fake rclone lists
# REMOTES and fails `rclone about` for each listed remote.
rclone_home() {
    local prefix="$1" home remote
    shift
    home="$(new_home "${prefix}")" || return 1
    fake_set "${home}" rclone@listremotes stdout "${REMOTES}"
    for remote in "$@"; do
        fake_set "${home}" "rclone@about@${remote}" status 1
    done
    printf '%s\n' "${home}"
}

# run_bisync <home> [args...]: run as the systemd units do.
run_bisync() {
    local home="$1"
    shift
    run_capture env -i HOME="${home}" PATH="${FAKEBIN}:/usr/bin:/bin" \
        FAKE_LOG="${home}/fake.log" FAKE_CONFIG_DIR="${home}/fake.d" \
        timeout 30 /usr/bin/bash "${home}/bin/helper.bash" rclone_bisync "$@"
}

# about_calls <home>: the `rclone about` lines of the fake log, sorted.
about_calls() {
    grep '^rclone \[about\]' "$1/fake.log" 2> /dev/null | LC_ALL=C sort
}

# bisync_calls <home>: the bisync lines of the fake log.
bisync_calls() {
    grep -F "rclone ${BISYNC_FLAGS}" "$1/fake.log" 2> /dev/null
}

test_remote_on_one_side() {
    local home
    home="$(rclone_home rclone-one-side)" || return
    run_bisync "${home}" --resync-mode newer --filters-file /f/media.txt \
        /Data/Everything/Media GoogleDrive:Backup/Media
    assert_status 0 "${RUN_STATUS}" "one side: exits with bisync's status"
    assert_eq "rclone [about] [GoogleDrive:]" "$(about_calls "${home}")" \
        "one side: only the job's remote is checked"
    assert_eq "rclone ${BISYNC_FLAGS} [--resync-mode] [newer] [--filters-file] [/f/media.txt] [/Data/Everything/Media] [GoogleDrive:Backup/Media]" \
        "$(bisync_calls "${home}")" "one side: bisync runs once with the arguments unchanged"
    assert_eq "Executing rclone command:"$'\n'"${ECHO_PREFIX} --resync-mode newer --filters-file /f/media.txt /Data/Everything/Media GoogleDrive:Backup/Media" \
        "${RUN_STDERR}" "one side: stderr is the echoed command only"
}

test_local_to_local_checks_nothing() {
    local home
    home="$(rclone_home rclone-local GoogleDrive: GoogleDriveCrypt: Yandex:)" || return
    run_bisync "${home}" --filters-file /f/minecraft.txt \
        .local/share/PrismLauncher/instances/26.2/minecraft/saves/ /Data/Everything/Media/Minecraft
    assert_status 0 "${RUN_STATUS}" "local: exits 0 while every remote is down"
    assert_eq "" "$(about_calls "${home}")" "local: no remote is checked"
    assert_file_not_contains "${home}/fake.log" "rclone [listremotes]" \
        "local: remotes are not even listed"
    assert_eq "rclone ${BISYNC_FLAGS} [--filters-file] [/f/minecraft.txt] [.local/share/PrismLauncher/instances/26.2/minecraft/saves/] [/Data/Everything/Media/Minecraft]" \
        "$(bisync_calls "${home}")" "local: bisync runs"
}

test_local_path_with_colon_is_not_a_remote() {
    local home
    home="$(rclone_home rclone-colon Yandex:)" || return
    run_bisync "${home}" /Data/a:b Unknown:dir
    assert_status 0 "${RUN_STATUS}" "colon: exits 0"
    assert_eq "" "$(about_calls "${home}")" \
        "colon: paths whose prefix is not a configured remote are not checked"
    assert_eq "rclone ${BISYNC_FLAGS} [/Data/a:b] [Unknown:dir]" "$(bisync_calls "${home}")" \
        "colon: bisync runs"
}

test_job_remote_unreachable() {
    local home
    home="$(rclone_home rclone-down GoogleDrive:)" || return
    run_bisync "${home}" --filters-file /f/linux.txt /Data/Everything/Linux GoogleDrive:Backup/Linux
    assert_status 1 "${RUN_STATUS}" "down: exits 1"
    assert_contains "${RUN_STDERR}" "rclone_systemd: remote 'GoogleDrive:' is not accessible" \
        "down: stderr names the remote"
    assert_eq "" "${RUN_STDOUT}" "down: nothing on stdout"
    assert_eq "" "$(bisync_calls "${home}")" "down: bisync is not run"
}

test_unrelated_remote_unreachable() {
    local home
    home="$(rclone_home rclone-unrelated Yandex:)" || return
    run_bisync "${home}" --filters-file /f/linux.txt /Data/Everything/Linux GoogleDrive:Backup/Linux
    assert_status 0 "${RUN_STATUS}" "unrelated: exits 0 while another remote is down"
    assert_eq "rclone [about] [GoogleDrive:]" "$(about_calls "${home}")" \
        "unrelated: the down remote is not checked"
    assert_ne "" "$(bisync_calls "${home}")" "unrelated: bisync runs"
}

test_remote_root_path() {
    local home
    home="$(rclone_home rclone-root Yandex:)" || return
    run_bisync "${home}" --filters-file /f/crypt.txt /Data/Everything/Personal GoogleDriveCrypt:
    assert_status 0 "${RUN_STATUS}" "root: exits 0"
    assert_eq "rclone [about] [GoogleDriveCrypt:]" "$(about_calls "${home}")" \
        "root: a remote root (nothing after the colon) is checked"
    assert_eq "rclone ${BISYNC_FLAGS} [--filters-file] [/f/crypt.txt] [/Data/Everything/Personal] [GoogleDriveCrypt:]" \
        "$(bisync_calls "${home}")" "root: bisync runs"

    home="$(rclone_home rclone-root-down GoogleDriveCrypt:)" || return
    run_bisync "${home}" /Data/Everything/Personal GoogleDriveCrypt:
    assert_status 1 "${RUN_STATUS}" "root down: exits 1"
    assert_contains "${RUN_STDERR}" "remote 'GoogleDriveCrypt:' is not accessible" \
        "root down: stderr names the remote"
    assert_eq "" "$(bisync_calls "${home}")" "root down: bisync is not run"
}

test_same_remote_both_sides_checked_once() {
    local home
    home="$(rclone_home rclone-both)" || return
    run_bisync "${home}" GoogleDrive:a GoogleDrive:b
    assert_status 0 "${RUN_STATUS}" "both: exits 0"
    assert_eq "rclone [about] [GoogleDrive:]" "$(about_calls "${home}")" \
        "both: a remote on both sides is checked once"
}

test_two_remotes_both_checked() {
    local home
    home="$(rclone_home rclone-two Yandex:)" || return
    run_bisync "${home}" GoogleDrive:a Yandex:b
    assert_status 1 "${RUN_STATUS}" "two: exits 1 when the second side's remote is down"
    assert_eq "rclone [about] [GoogleDrive:]"$'\n'"rclone [about] [Yandex:]" "$(about_calls "${home}")" \
        "two: both remotes are checked"
    assert_contains "${RUN_STDERR}" "remote 'Yandex:' is not accessible" "two: stderr names the down remote"
    assert_eq "" "$(bisync_calls "${home}")" "two: bisync is not run"
}

test_listremotes_failure() {
    local home
    home="$(rclone_home rclone-list-fail)" || return
    fake_set "${home}" rclone@listremotes status 1
    run_bisync "${home}" /Data/Everything/Linux GoogleDrive:Backup/Linux
    assert_status 1 "${RUN_STATUS}" "listremotes fails: exits 1"
    assert_contains "${RUN_STDERR}" "rclone_systemd: 'rclone listremotes' failed" \
        "listremotes fails: stderr says why"
    assert_eq "" "$(bisync_calls "${home}")" "listremotes fails: bisync is not run"
}

test_too_few_arguments() {
    local home
    home="$(rclone_home rclone-usage)" || return
    run_bisync "${home}" GoogleDrive:only
    assert_status 1 "${RUN_STATUS}" "usage: one path exits 1"
    assert_contains "${RUN_STDERR}" "rclone_systemd: usage:" "usage: error on stderr"
    assert_eq "" "${RUN_STDOUT}" "usage: nothing on stdout"
    assert_eq "" "$(cat "${home}/fake.log" 2> /dev/null)" "usage: no external command is called"
}

test_remote_on_one_side
test_local_to_local_checks_nothing
test_local_path_with_colon_is_not_a_remote
test_job_remote_unreachable
test_unrelated_remote_unreachable
test_remote_root_path
test_same_remote_both_sides_checked_once
test_two_remotes_both_checked
test_listremotes_failure
test_too_few_arguments
tests_finish

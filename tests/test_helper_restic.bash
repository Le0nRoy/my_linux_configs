#!/usr/bin/env bash
# `helper.bash restic_backup <hdd|remote> <target> [--init]` and
# `helper.bash restic_check <hdd|remote> <target>` (bin/helper/backup.bash),
# which the restic-remote-* systemd units run and the user runs by hand for
# the HDD.
#
# Each run uses `env -i`, a sandbox HOME (tests/lib/shell_fixture.bash),
# stdin /dev/null (no terminal) and the fixture's logging fakes, with
# restic, mountpoint and secret-tool added. Repository state is the status
# of the fake `restic cat config` (0 exists, 10 missing, 12 wrong password).
#
# Usage: bash tests/test_helper_restic.bash

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/common.bash
source "${REPO_ROOT}/tests/lib/common.bash"
tests_init_tmp helper-restic
# shellcheck source=tests/lib/shell_fixture.bash
source "${REPO_ROOT}/tests/lib/shell_fixture.bash"
make_fakebin
for cmd in restic mountpoint secret-tool; do
    ln -sf fake-cmd "${FAKEBIN}/${cmd}"
done

# The helper scopes snapshots to bash's $HOSTNAME; env -i does not change it.
HOST="$(env -i /usr/bin/bash -c 'printf %s "${HOSTNAME}"')"
HDD_KEEP="[--keep-monthly] [24] [--keep-yearly] [10]"
REMOTE_KEEP="[--keep-daily] [7] [--keep-weekly] [5] [--keep-monthly] [12] [--keep-yearly] [3]"

# restic_home <prefix>: sandbox HOME with a source tree, an exclude file, a
# keyring password, an existing repository and a reachable OneDrive remote.
restic_home() {
    local home
    home="$(new_home "$1")" || return 1
    mkdir -p "${home}/src/docs" "${home}/disk" || return 1
    printf 'venv\n' > "${home}/excludes.txt"
    fake_set "${home}" secret-tool stdout "fixture-password"
    fake_set "${home}" rclone@listremotes stdout $'GoogleDrive:\nOneDrive:'
    printf '%s\n' "${home}"
}

# run_helper <home> [VAR=value...] -- <helper args...>: run as the units do.
run_helper() {
    local home="$1"
    shift
    local -a vars=()
    while [[ $# -gt 0 && "$1" != -- ]]; do
        vars+=("$1")
        shift
    done
    shift
    run_capture env -i HOME="${home}" PATH="${FAKEBIN}:/usr/bin:/bin" \
        FAKE_LOG="${home}/fake.log" FAKE_CONFIG_DIR="${home}/fake.d" \
        BACKUP_RESTIC_SOURCE="${home}/src" BACKUP_RESTIC_EXCLUDE_FILE="${home}/excludes.txt" \
        "${vars[@]}" timeout 30 /usr/bin/bash "${home}/bin/helper.bash" "$@" < /dev/null
}

# restic_calls <home>: restic lines of the fake log, in call order (one process).
restic_calls() {
    grep '^restic ' "$1/fake.log" 2> /dev/null
}

# restic_sub <home> <subcommand>: restic lines for one subcommand.
restic_sub() {
    grep "^restic \[$2\]" "$1/fake.log" 2> /dev/null
}

test_hdd_not_mounted() {
    local home
    home="$(restic_home restic-unmounted)" || return
    fake_set "${home}" mountpoint status 1
    run_helper "${home}" -- restic_backup hdd "${home}/disk"
    assert_status 1 "${RUN_STATUS}" "hdd unmounted: exits 1"
    assert_contains "${RUN_STDERR}" "restic_backup: '${home}/disk' is not a mounted filesystem" \
        "hdd unmounted: stderr says why"
    assert_file_contains "${home}/fake.log" "mountpoint [-q] [${home}/disk]" \
        "hdd unmounted: the mountpoint is checked"
    assert_eq "" "$(restic_calls "${home}")" "hdd unmounted: restic is not called"
}

test_hdd_happy_path() {
    local home repo
    home="$(restic_home restic-hdd)" || return
    repo="${home}/disk/restic"
    run_helper "${home}" -- restic_backup hdd "${home}/disk/"
    assert_status 0 "${RUN_STATUS}" "hdd: exits 0"
    assert_eq "restic [cat] [config] [--repo] [${repo}]
restic [backup] [--repo] [${repo}] [--retry-lock] [30m] [--tag] [hdd] [--host] [${HOST}] [--exclude-file] [${home}/excludes.txt] [--one-file-system] [${home}/src]
restic [forget] [--repo] [${repo}] [--retry-lock] [30m] [--tag] [hdd] [--host] [${HOST}] [--prune] ${HDD_KEEP}" \
        "$(restic_calls "${home}")" "hdd: repo check, backup of the source, then forget with the HDD retention"
    assert_file_contains "${home}/fake.log" "secret-tool [lookup] [service] [restic]" \
        "hdd: the default password command is tried"
    assert_contains "${RUN_STDERR}" "restic forget --repo ${repo}" "hdd: the commands are echoed to stderr"
    assert_not_contains "${RUN_STDERR}${RUN_STDOUT}" "fixture-password" "hdd: the password is never printed"
    assert_file_not_contains "${home}/fake.log" "rclone" "hdd: rclone is not used"
}

test_repo_missing_without_init() {
    local home
    home="$(restic_home restic-no-repo)" || return
    fake_set "${home}" restic@cat@config status 10
    run_helper "${home}" -- restic_backup hdd "${home}/disk"
    assert_status 1 "${RUN_STATUS}" "no repo: exits 1"
    assert_contains "${RUN_STDERR}" "no restic repository at '${home}/disk/restic'; create it with: helper.bash restic_backup hdd ${home}/disk --init" \
        "no repo: stderr tells the user to pass --init"
    assert_eq "" "$(restic_sub "${home}" init)" "no repo: the repository is never created implicitly"
    assert_eq "" "$(restic_sub "${home}" backup)" "no repo: no backup"
}

test_repo_missing_with_init() {
    local home repo
    home="$(restic_home restic-init)" || return
    repo="${home}/disk/restic"
    fake_set "${home}" restic@cat@config status 10
    run_helper "${home}" -- restic_backup hdd --init "${home}/disk"
    assert_status 0 "${RUN_STATUS}" "init: exits 0"
    assert_eq "restic [init] [--repo] [${repo}]" "$(restic_sub "${home}" init)" "init: the repository is created"
    assert_eq "init backup forget" \
        "$(restic_calls "${home}" | sed -n 's/^restic \[\([a-z]*\)\].*/\1/p' | grep -v '^cat$' | paste -sd ' ')" \
        "init: init, then backup, then forget"
}

test_repo_exists_with_init() {
    local home
    home="$(restic_home restic-init-exists)" || return
    run_helper "${home}" -- restic_backup hdd "${home}/disk" --init
    assert_status 0 "${RUN_STATUS}" "init on existing repo: exits 0"
    assert_eq "" "$(restic_sub "${home}" init)" "init on existing repo: init is skipped"
    assert_ne "" "$(restic_sub "${home}" backup)" "init on existing repo: backup runs"
}

test_wrong_password() {
    local home
    home="$(restic_home restic-wrong-pw)" || return
    fake_set "${home}" restic@cat@config status 12
    run_helper "${home}" -- restic_backup hdd "${home}/disk" --init
    assert_status 1 "${RUN_STATUS}" "wrong password: exits 1"
    assert_contains "${RUN_STDERR}" "wrong password for the restic repository" "wrong password: stderr says so"
    assert_eq "" "$(restic_sub "${home}" init)" "wrong password: --init does not create a repository"
    assert_eq "" "$(restic_sub "${home}" backup)" "wrong password: no backup"
}

test_backup_failure_skips_forget() {
    local home
    home="$(restic_home restic-backup-fail)" || return
    fake_set "${home}" restic@backup status 3
    run_helper "${home}" -- restic_backup hdd "${home}/disk"
    assert_status 3 "${RUN_STATUS}" "backup fails: restic's status is returned"
    assert_eq "" "$(restic_sub "${home}" forget)" "backup fails: nothing is forgotten"
}

test_remote_unreachable() {
    local home
    home="$(restic_home restic-remote-down)" || return
    fake_set "${home}" rclone@about@OneDrive: status 1
    run_helper "${home}" -- restic_backup remote OneDrive:Backup/restic
    assert_status 1 "${RUN_STATUS}" "remote down: exits 1"
    assert_contains "${RUN_STDERR}" "restic_backup: remote 'OneDrive:' is not accessible" \
        "remote down: stderr names the remote"
    assert_eq "" "$(restic_calls "${home}")" "remote down: restic is not called"
}

test_remote_not_configured() {
    local home
    home="$(restic_home restic-remote-unknown)" || return
    run_helper "${home}" -- restic_backup remote Dropbox:Backup/restic
    assert_status 1 "${RUN_STATUS}" "unknown remote: exits 1"
    assert_contains "${RUN_STDERR}" "'Dropbox:Backup/restic' does not name a configured rclone remote" \
        "unknown remote: stderr says so"
    assert_file_not_contains "${home}/fake.log" "rclone [about]" "unknown remote: nothing to check"
    assert_eq "" "$(restic_calls "${home}")" "unknown remote: restic is not called"
}

test_remote_happy_path() {
    local home
    home="$(restic_home restic-remote)" || return
    fake_set "${home}" rclone@about@GoogleDrive: status 1
    run_helper "${home}" -- restic_backup remote OneDrive:Backup/restic
    assert_status 0 "${RUN_STATUS}" "remote: exits 0 while an unrelated remote is down"
    assert_eq "rclone [about] [OneDrive:]" "$(grep '^rclone \[about\]' "${home}/fake.log")" \
        "remote: only the target's remote is checked"
    assert_eq "restic [backup] [--repo] [rclone:OneDrive:Backup/restic] [--retry-lock] [30m] [--tag] [remote] [--host] [${HOST}] [--exclude-file] [${home}/excludes.txt] [--one-file-system] [${home}/src]" \
        "$(restic_sub "${home}" backup)" "remote: backup goes to the rclone: repository"
    assert_eq "restic [forget] [--repo] [rclone:OneDrive:Backup/restic] [--retry-lock] [30m] [--tag] [remote] [--host] [${HOST}] [--prune] ${REMOTE_KEEP}" \
        "$(restic_sub "${home}" forget)" "remote: forget uses the remote retention"
}

test_settings_from_environment() {
    local home
    home="$(restic_home restic-env)" || return
    run_helper "${home}" BACKUP_RESTIC_HDD_RETENTION="--keep-last 3" \
        BACKUP_RESTIC_ONE_FILE_SYSTEM=no BACKUP_RESTIC_PASSWORD_COMMAND="secret-tool lookup service other" \
        -- restic_backup hdd "${home}/disk"
    assert_status 0 "${RUN_STATUS}" "env settings: exits 0"
    assert_file_contains "${home}/fake.log" "secret-tool [lookup] [service] [other]" \
        "env settings: the configured password command is used"
    assert_not_contains "$(restic_sub "${home}" backup)" "--one-file-system" \
        "env settings: --one-file-system can be turned off"
    assert_contains "$(restic_sub "${home}" forget)" "[--prune] [--keep-last] [3]" \
        "env settings: the configured retention is used"
}

test_settings_from_env_file() {
    local home
    home="$(restic_home restic-env-file)" || return
    mkdir -p "${home}/.config/environment.d" "${home}/other-src"
    printf '%s\n' "BISYNC_CLOUD_MEDIA_SOURCE=/ignored" \
        "BACKUP_RESTIC_SOURCE=${home}/other-src" \
        "BACKUP_RESTIC_PASSWORD_COMMAND=secret-tool lookup service from-file" \
        'BACKUP_RESTIC_HDD_RETENTION="--keep-monthly 1"' \
        > "${home}/.config/environment.d/rclone-bisync.conf"
    # BACKUP_RESTIC_SOURCE is set by run_helper, so the file must not override it.
    run_helper "${home}" -- restic_backup hdd "${home}/disk"
    assert_status 0 "${RUN_STATUS}" "env file: exits 0"
    assert_file_contains "${home}/fake.log" "secret-tool [lookup] [service] [from-file]" \
        "env file: unset settings are read from the environment.d file"
    assert_contains "$(restic_sub "${home}" forget)" "[--prune] [--keep-monthly] [1]" \
        "env file: quoted values are unquoted"
    assert_contains "$(restic_sub "${home}" backup)" "[${home}/src]" \
        "env file: variables already in the environment win"
}

test_password_command_fails_without_tty() {
    local home
    home="$(restic_home restic-no-pw)" || return
    fake_set "${home}" secret-tool status 1
    run_helper "${home}" -- restic_backup hdd "${home}/disk"
    assert_status 1 "${RUN_STATUS}" "no password: exits 1"
    assert_contains "${RUN_STDERR}" "password command 'secret-tool lookup service restic' failed or printed nothing, and there is no terminal" \
        "no password: stderr says why"
    assert_contains "${RUN_STDERR}" "secret-tool store --label='restic' service restic" \
        "no password: stderr says how to store it"
    assert_eq "" "$(restic_calls "${home}")" "no password: restic is not called"

    home="$(restic_home restic-empty-pw)" || return
    fake_set "${home}" secret-tool stdout ""
    run_helper "${home}" -- restic_check remote OneDrive:Backup/restic
    assert_status 1 "${RUN_STATUS}" "empty password: restic_check exits 1"
    assert_eq "" "$(restic_calls "${home}")" "empty password: restic is not called"
}

test_check() {
    local home
    home="$(restic_home restic-check)" || return
    run_helper "${home}" -- restic_check remote OneDrive:Backup/restic
    assert_status 0 "${RUN_STATUS}" "check remote: exits 0"
    assert_eq "restic [cat] [config] [--repo] [rclone:OneDrive:Backup/restic]
restic [check] [--repo] [rclone:OneDrive:Backup/restic] [--retry-lock] [30m] [--read-data-subset=5%]" \
        "$(restic_calls "${home}")" "check remote: reads 5% of the rclone: repository"

    home="$(restic_home restic-check-hdd)" || return
    run_helper "${home}" -- restic_check hdd "${home}/disk"
    assert_status 0 "${RUN_STATUS}" "check hdd: exits 0"
    assert_eq "restic [check] [--repo] [${home}/disk/restic] [--retry-lock] [30m] [--read-data-subset=5%]" \
        "$(restic_sub "${home}" check)" "check hdd: checks the disk's repository"

    home="$(restic_home restic-check-missing)" || return
    fake_set "${home}" restic@cat@config status 10
    run_helper "${home}" -- restic_check hdd "${home}/disk"
    assert_status 1 "${RUN_STATUS}" "check missing repo: exits 1"
    assert_eq "" "$(restic_sub "${home}" check)" "check missing repo: no check"
    assert_eq "" "$(restic_sub "${home}" init)" "check missing repo: never creates it"
}

test_usage_errors() {
    local home args label
    home="$(restic_home restic-usage)" || return
    local -a cases=(
        "restic_backup|no arguments"
        "restic_backup usb /mnt|unknown kind"
        "restic_backup hdd|missing target"
        "restic_backup hdd /a /b|two targets"
        "restic_backup remote OneDrive:x --force|unknown option"
        "restic_check|check: no arguments"
        "restic_check hdd|check: missing target"
        "restic_check remote OneDrive:x --init|check: --init is not accepted"
    )
    local entry
    for entry in "${cases[@]}"; do
        args="${entry%%|*}"
        label="${entry#*|}"
        # shellcheck disable=SC2086 # the case list is word-split on purpose
        run_helper "${home}" -- ${args}
        assert_status 2 "${RUN_STATUS}" "usage (${label}): exits 2"
        assert_contains "${RUN_STDERR}" "usage: helper.bash ${args%% *} hdd <mountpoint>" \
            "usage (${label}): usage on stderr"
        assert_eq "" "${RUN_STDOUT}" "usage (${label}): nothing on stdout"
    done
    assert_eq "" "$(cat "${home}/fake.log" 2> /dev/null)" "usage: no external command is called"
}

test_missing_source_or_excludes() {
    local home
    home="$(restic_home restic-no-source)" || return
    run_helper "${home}" BACKUP_RESTIC_SOURCE="${home}/absent" -- restic_backup hdd "${home}/disk"
    assert_status 1 "${RUN_STATUS}" "no source: exits 1"
    assert_contains "${RUN_STDERR}" "BACKUP_RESTIC_SOURCE='${home}/absent' is not a directory" \
        "no source: stderr names the setting"
    assert_eq "" "$(restic_calls "${home}")" "no source: restic is not called"

    run_helper "${home}" BACKUP_RESTIC_EXCLUDE_FILE="${home}/absent.txt" -- restic_backup hdd "${home}/disk"
    assert_status 1 "${RUN_STATUS}" "no excludes: exits 1"
    assert_contains "${RUN_STDERR}" "BACKUP_RESTIC_EXCLUDE_FILE='${home}/absent.txt' is not a readable file" \
        "no excludes: stderr names the setting"
    assert_eq "" "$(restic_calls "${home}")" "no excludes: restic is not called"
}

test_hdd_not_mounted
test_hdd_happy_path
test_repo_missing_without_init
test_repo_missing_with_init
test_repo_exists_with_init
test_wrong_password
test_backup_failure_skips_forget
test_remote_unreachable
test_remote_not_configured
test_remote_happy_path
test_settings_from_environment
test_settings_from_env_file
test_password_command_fails_without_tty
test_check
test_usage_errors
test_missing_source_or_excludes
tests_finish

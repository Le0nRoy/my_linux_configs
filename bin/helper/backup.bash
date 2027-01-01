#!/bin/bash
# Helper Backup Module - rclone bisync jobs and restic backups
# No dependencies. Script-private: loaded only when helper.bash runs as a
# command, so the commands below may `exit`.

# _rclone_listremotes <caller>: configured remote names ("Name:"), one per
# line. Prints why and returns 1 when rclone cannot list them.
_rclone_listremotes() {
    if ! rclone listremotes; then
        echo "$1: 'rclone listremotes' failed; cannot tell remotes from local paths. Aborting..." >&2
        return 1
    fi
}

# _rclone_path_remote <path> <known>: print the remote ("Name:") that <path>
# names, if <known> (newline-wrapped `rclone listremotes` output) lists it;
# return 1 for a local path.
_rclone_path_remote() {
    local path="$1" known="$2" remote
    [[ "${path}" == *:* ]] || return 1
    remote="${path%%:*}:"
    [[ "${known}" == *$'\n'"${remote}"$'\n'* ]] || return 1
    printf '%s\n' "${remote}"
}

# _rclone_remote_accessible <caller> <remote>: `rclone about` as a cheap
# reachability and credentials check.
_rclone_remote_accessible() {
    if ! rclone about "$2" > /dev/null 2>&1; then
        echo "$1: remote '$2' is not accessible. Aborting..." >&2
        return 1
    fi
}

function rclone_systemd() {
    # Run rclone bisync with systemd logging.
    # Usage: rclone_systemd [bisync flags...] <path1> <path2>
    # Checks only the remotes named in the two bisync paths (always the last
    # two arguments), so one unreachable cloud does not fail unrelated jobs
    # such as the local-only Minecraft sync. A path counts as a remote when
    # its part before the first ":" is listed by `rclone listremotes`;
    # anything else is a local path and is left to bisync.
    if (( $# < 2 )); then
        echo "rclone_systemd: usage: rclone_systemd [bisync flags...] <path1> <path2>" >&2
        exit 1
    fi

    local -a args=("$@")
    local path1="${args[$# - 2]}" path2="${args[$# - 1]}"
    local known="" checked=$'\n' path remote
    for path in "${path1}" "${path2}"; do
        [[ "${path}" == *:* ]] || continue
        # List the remotes once, and only when a path could name one.
        if [[ -z "${known}" ]]; then
            known="$(_rclone_listremotes rclone_systemd)" || exit 1
            known=$'\n'"${known}"$'\n'
        fi
        remote="$(_rclone_path_remote "${path}" "${known}")" || continue
        [[ "${checked}" == *$'\n'"${remote}"$'\n'* ]] && continue
        checked+="${remote}"$'\n'
        _rclone_remote_accessible rclone_systemd "${remote}" || exit 1
    done

    echo "Executing rclone command:" >&2
    printf 'rclone --log-systemd --log-level INFO --auto-confirm --human-readable --modify-window 24h bisync' >&2
    printf ' %q' "$@" >&2
    printf '\n' >&2
    rclone --log-systemd --log-level INFO --auto-confirm --human-readable --modify-window 24h bisync "$@"
}

# ----------------------------------------------------------------------------
# restic backups of BACKUP_RESTIC_SOURCE to an HDD or an rclone remote.
#
#   helper.bash restic_backup hdd <mountpoint> [--init]
#   helper.bash restic_backup remote <remote:path> [--init]
#   helper.bash restic_check hdd <mountpoint>
#   helper.bash restic_check remote <remote:path>
#
# Settings (BACKUP_RESTIC_*) come from the environment; the systemd units get
# them through EnvironmentFile=. A run from a terminal does not have them, so
# any that are unset are read from RESTIC_ENV_FILE (the same environment.d
# file the rclone jobs use).
# ----------------------------------------------------------------------------

RESTIC_ENV_FILE="${XDG_CONFIG_HOME:-${HOME}/.config}/environment.d/rclone-bisync.conf"
RESTIC_DEFAULT_PASSWORD_COMMAND="secret-tool lookup service restic"
RESTIC_DEFAULT_HDD_RETENTION="--keep-monthly 24 --keep-yearly 10"
RESTIC_DEFAULT_REMOTE_RETENTION="--keep-daily 7 --keep-weekly 5 --keep-monthly 12 --keep-yearly 3"
# Wait for a lock held by another run (e.g. the monthly check catching up at
# boot together with the daily backup) instead of failing at once.
RESTIC_RETRY_LOCK="30m"

# _restic_load_env: set each BACKUP_RESTIC_* variable that is still unset
# from RESTIC_ENV_FILE. Only KEY=VALUE lines are read (optionally quoted);
# ${VAR} references are not expanded.
_restic_load_env() {
    local line key value
    [[ -r "${RESTIC_ENV_FILE}" ]] || return 0
    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ "${line}" =~ ^(BACKUP_RESTIC_[A-Z0-9_]+)=(.*)$ ]] || continue
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        [[ -n "${!key+set}" ]] && continue
        if [[ "${value}" =~ ^\"(.*)\"$ || "${value}" =~ ^\'(.*)\'$ ]]; then
            value="${BASH_REMATCH[1]}"
        fi
        printf -v "${key}" '%s' "${value}"
    done < "${RESTIC_ENV_FILE}"
}

# _restic_run <args...>: echo the restic command, then run it, as
# rclone_systemd does (journald keeps stderr under systemd).
_restic_run() {
    echo "Executing restic command:" >&2
    printf 'restic' >&2
    printf ' %q' "$@" >&2
    printf '\n' >&2
    restic "$@"
}

# _restic_repository <caller> <kind> <target>: print the repository for an
# hdd mountpoint or an rclone remote path after checking it can be reached.
_restic_repository() {
    local caller="$1" kind="$2" target="$3" known remote
    case "${kind}" in
        hdd)
            if ! mountpoint -q "${target}"; then
                echo "${caller}: '${target}' is not a mounted filesystem; mount the backup disk first" >&2
                return 1
            fi
            [[ "${target}" == / ]] || target="${target%/}"
            printf '%s/restic\n' "${target}"
            ;;
        remote)
            known="$(_rclone_listremotes "${caller}")" || return 1
            if ! remote="$(_rclone_path_remote "${target}" $'\n'"${known}"$'\n')"; then
                echo "${caller}: '${target}' does not name a configured rclone remote (see 'rclone listremotes')" >&2
                return 1
            fi
            _rclone_remote_accessible "${caller}" "${remote}" || return 1
            printf 'rclone:%s\n' "${target}"
            ;;
    esac
}

# _restic_password <caller>: export RESTIC_PASSWORD_COMMAND once the command
# has produced a password. The password itself is never printed or exported.
# Without one, a terminal run lets restic prompt; anything else fails.
_restic_password() {
    local caller="$1" cmd password
    local -a words
    # An explicit RESTIC_PASSWORD / RESTIC_PASSWORD_FILE is the caller's
    # choice; restic refuses it together with a password command.
    if [[ -n "${RESTIC_PASSWORD:-}" || -n "${RESTIC_PASSWORD_FILE:-}" ]]; then
        unset RESTIC_PASSWORD_COMMAND
        return 0
    fi
    cmd="${BACKUP_RESTIC_PASSWORD_COMMAND:-${RESTIC_DEFAULT_PASSWORD_COMMAND}}"
    # restic splits the command into words itself (no shell), so do the same.
    read -ra words <<< "${cmd}"
    if ((${#words[@]} > 0)) && password="$("${words[@]}")" && [[ -n "${password}" ]]; then
        unset password
        export RESTIC_PASSWORD_COMMAND="${cmd}"
        return 0
    fi
    unset password RESTIC_PASSWORD_COMMAND
    if [[ -t 0 ]]; then
        echo "${caller}: password command '${cmd}' gave no password; restic will prompt for it" >&2
        return 0
    fi
    echo "${caller}: password command '${cmd}' failed or printed nothing, and there is no terminal to prompt on." >&2
    echo "${caller}: store the password with: secret-tool store --label='restic' service restic" >&2
    return 1
}

# _restic_repo_ready <caller> <repo> <init> <retry hint>: succeed when the
# repository exists; create it only when <init> is 1.
_restic_repo_ready() {
    local caller="$1" repo="$2" init="$3" hint="$4" err status=0
    err="$(restic cat config --repo "${repo}" 2>&1 > /dev/null)" || status=$?
    case "${status}" in
        0) return 0 ;;
        10)
            if [[ "${init}" == 1 ]]; then
                _restic_run init --repo "${repo}"
                return
            fi
            echo "${caller}: no restic repository at '${repo}'; create it with: ${hint} --init" >&2
            return 1
            ;;
        12)
            echo "${caller}: wrong password for the restic repository at '${repo}'" >&2
            return 1
            ;;
        *)
            printf '%s\n' "${err}" >&2
            echo "${caller}: cannot open the restic repository at '${repo}' (restic exit ${status})" >&2
            return 1
            ;;
    esac
}

# _restic_prepare <caller> <init> <kind> <target>: check the target and the
# password, make sure the repository exists, and leave the repository in
# _RESTIC_REPO.
_restic_prepare() {
    local caller="$1" init="$2" kind="$3" target="$4"
    _RESTIC_REPO="$(_restic_repository "${caller}" "${kind}" "${target}")" || return 1
    _restic_password "${caller}" || return 1
    _restic_repo_ready "${caller}" "${_RESTIC_REPO}" "${init}" \
        "helper.bash restic_backup ${kind} ${target}"
}

_restic_usage() {
    echo "$1: usage: helper.bash $1 hdd <mountpoint>${2:+ }$2" >&2
    echo "$1: usage: helper.bash $1 remote <rclone-remote:path>${2:+ }$2" >&2
}

function restic_backup() {
    # Back up BACKUP_RESTIC_SOURCE (minus BACKUP_RESTIC_EXCLUDE_FILE), then
    # apply the kind's retention to this host's snapshots of that kind.
    # Usage: restic_backup <hdd|remote> <target> [--init]
    local kind="${1:-}" target="" init=0 arg
    case "${kind}" in
        hdd | remote) shift ;;
        *) _restic_usage restic_backup "[--init]"; return 2 ;;
    esac
    for arg in "$@"; do
        case "${arg}" in
            --init) init=1 ;;
            -*) _restic_usage restic_backup "[--init]"; return 2 ;;
            *)
                [[ -z "${target}" ]] || { _restic_usage restic_backup "[--init]"; return 2; }
                target="${arg}"
                ;;
        esac
    done
    [[ -n "${target}" ]] || { _restic_usage restic_backup "[--init]"; return 2; }

    _restic_load_env
    local source="${BACKUP_RESTIC_SOURCE:-}" exclude="${BACKUP_RESTIC_EXCLUDE_FILE:-}"
    local one_fs="${BACKUP_RESTIC_ONE_FILE_SYSTEM:-yes}" retention
    if [[ "${kind}" == hdd ]]; then
        retention="${BACKUP_RESTIC_HDD_RETENTION:-${RESTIC_DEFAULT_HDD_RETENTION}}"
    else
        retention="${BACKUP_RESTIC_REMOTE_RETENTION:-${RESTIC_DEFAULT_REMOTE_RETENTION}}"
    fi
    if [[ -z "${source}" || ! -d "${source}" ]]; then
        echo "restic_backup: BACKUP_RESTIC_SOURCE='${source}' is not a directory (set it in ${RESTIC_ENV_FILE})" >&2
        return 1
    fi
    if [[ -z "${exclude}" || ! -r "${exclude}" ]]; then
        echo "restic_backup: BACKUP_RESTIC_EXCLUDE_FILE='${exclude}' is not a readable file (set it in ${RESTIC_ENV_FILE})" >&2
        return 1
    fi
    if [[ "${one_fs}" != yes && "${one_fs}" != no ]]; then
        echo "restic_backup: BACKUP_RESTIC_ONE_FILE_SYSTEM must be 'yes' or 'no', not '${one_fs}'" >&2
        return 1
    fi

    _restic_prepare restic_backup "${init}" "${kind}" "${target}" || return 1

    # The kind tag and the host scope `forget` to this job's snapshots.
    local -a backup=(backup --repo "${_RESTIC_REPO}" --retry-lock "${RESTIC_RETRY_LOCK}"
        --tag "${kind}" --host "${HOSTNAME}" --exclude-file "${exclude}")
    # Stay on the source's filesystem so a disk or FUSE mount (sshfs, the
    # backup HDD itself) mounted below it is not backed up too.
    [[ "${one_fs}" == yes ]] && backup+=(--one-file-system)
    backup+=("${source}")
    _restic_run "${backup[@]}" || return

    local -a keep
    read -ra keep <<< "${retention}"
    _restic_run forget --repo "${_RESTIC_REPO}" --retry-lock "${RESTIC_RETRY_LOCK}" \
        --tag "${kind}" --host "${HOSTNAME}" --prune "${keep[@]}"
}

function restic_check() {
    # Verify the repository structure and read back 5% of the data.
    # Usage: restic_check <hdd|remote> <target>
    local kind="${1:-}"
    if [[ $# -ne 2 || ( "${kind}" != hdd && "${kind}" != remote ) || "$2" == -* ]]; then
        _restic_usage restic_check ""
        return 2
    fi
    _restic_load_env
    _restic_prepare restic_check 0 "${kind}" "$2" || return 1
    _restic_run check --repo "${_RESTIC_REPO}" --retry-lock "${RESTIC_RETRY_LOCK}" \
        --read-data-subset=5%
}

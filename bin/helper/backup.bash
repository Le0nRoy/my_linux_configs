#!/bin/bash
# Helper Backup Module - Backup and sync operations using rclone
# No dependencies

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
            if ! known="$(rclone listremotes)"; then
                echo "rclone_systemd: 'rclone listremotes' failed; cannot tell remotes from local paths. Aborting..." >&2
                exit 1
            fi
            known=$'\n'"${known}"$'\n'
        fi
        remote="${path%%:*}:"
        [[ "${known}" == *$'\n'"${remote}"$'\n'* ]] || continue
        [[ "${checked}" == *$'\n'"${remote}"$'\n'* ]] && continue
        checked+="${remote}"$'\n'
        if ! rclone about "${remote}" > /dev/null 2>&1; then
            echo "rclone_systemd: remote '${remote}' is not accessible. Aborting..." >&2
            exit 1
        fi
    done

    echo "Executing rclone command:" >&2
    printf 'rclone --log-systemd --log-level INFO --auto-confirm --human-readable --modify-window 24h bisync' >&2
    printf ' %q' "$@" >&2
    printf '\n' >&2
    rclone --log-systemd --log-level INFO --auto-confirm --human-readable --modify-window 24h bisync "$@"
}

function rclone_to_backup() {
    # Backup source to destination with filters
    # Usage: rclone_to_backup <filters_file> <source_directory> <dest_directory>
    local filters_file="$1"
    local source="$2"
    local destination="$3"

    if [[ ! -f "${filters_file}" ]]; then
        echo "Usage: rclone_to_backup <filters_file> <source_directory> <dest_directory>"
        exit 1
    fi
    if [[ ! -d "${source}" || ! -d "${destination}" ]]; then
        echo "Usage: rclone_to_backup <filters_file> <source_directory> <dest_directory>"
        exit 1
    fi

    # In order to do resync use flag:
    # --resync-mode newer
    rclone --log-level INFO --auto-confirm --human-readable --modify-window 24h bisync --filters-file "${filters_file}" "${source}" "${destination}"
}

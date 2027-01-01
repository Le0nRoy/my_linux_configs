#!/bin/bash
# Main helper script - sources modular helper functions
# All function implementations are in helper/ subdirectory

# Evaluate the path to the script even if it runs through the symlink
HOME_HELPER_UNIQ_SCRIPT_NAME="${BASH_SOURCE[0]##*/}"
HOME_HELPER_UNIQ_SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
HOME_HELPER_UNIQ_SCRIPT_DIR="${HOME_HELPER_UNIQ_SCRIPT_PATH%/*}"

# Source all helper modules
HELPER_MODULE_DIR="${HOME_HELPER_UNIQ_SCRIPT_DIR}/helper"

# Load common variables first (other modules depend on it).
source "${HELPER_MODULE_DIR}/common.bash"

# Sourced (interactive shell) or executed as a script
EXEC_NAME=$0
EXEC_NAME="${EXEC_NAME[0]##*/}"

# Load the other modules (order doesn't matter after common). Missing
# modules are silently skipped so a macOS install (where chezmoi ignores
# Linux-only firefox/i3/storage/system/utils helpers) still sources what
# is present without failing on the first missing file.
if [[ ! "$EXEC_NAME" == "$HOME_HELPER_UNIQ_SCRIPT_NAME"  ]]; then
    # Interactive shell: public helpers plus the tmux prompt callbacks only.
    # Script-private modules (tmux session builders, system, backup,
    # firefox) are loaded in script mode only.
    _helper_modules=(tmux_last_cmd tmux_commands git storage utils transfer shell)
else
    _helper_modules=(tmux tmux_commands git system storage backup utils transfer i3 firefox)
fi
for _mod in "${_helper_modules[@]}"; do
    [[ -f "${HELPER_MODULE_DIR}/${_mod}.bash" ]] && source "${HELPER_MODULE_DIR}/${_mod}.bash"
done
unset _mod _helper_modules

# Public i3 helpers run the unchanged module in a subshell, so its private
# _i3_* helpers never enter the interactive shell. `&&` keeps a failed
# source from recursing into the wrapper itself.
if [[ ! "$EXEC_NAME" == "$HOME_HELPER_UNIQ_SCRIPT_NAME" && -f "${HELPER_MODULE_DIR}/i3.bash" ]]; then
    hh_i3_save_chezmoi_ws() { ( source "${HELPER_MODULE_DIR}/i3.bash" && hh_i3_save_chezmoi_ws "$@" ); }
    hh_i3_save_ws() { ( source "${HELPER_MODULE_DIR}/i3.bash" && hh_i3_save_ws "$@" ); }
    hh_i3_restore_ws() { ( source "${HELPER_MODULE_DIR}/i3.bash" && hh_i3_restore_ws "$@" ); }
fi

# Load environment variables if present
if [[ -f "${HOME_HELPER_UNIQ_SCRIPT_DIR}/.env" ]]; then
    source "${HOME_HELPER_UNIQ_SCRIPT_DIR}/.env"
else
    source "${HOME_HELPER_UNIQ_SCRIPT_DIR}/.env.template"
fi

# Do not execute script if it was called with `source` command, just do mandatory exports
if [[ ! "$EXEC_NAME" == "$HOME_HELPER_UNIQ_SCRIPT_NAME"  ]]; then
    # Prepend each managed dir at most once so re-sourcing .bashrc keeps
    # PATH stable; caller order and unrelated entries are left alone.
    [[ ":${PATH}:" == *":$HOME/ai-wrapper/bin:"* ]] || PATH="$HOME/ai-wrapper/bin:$PATH"
    [[ ":${PATH}:" == *":$HOME/bin:"* ]] || PATH="$HOME/bin:$PATH"
    export PATH

    if [[ -e "$JOB_SETUP_FILE" ]]; then
        # shellcheck source=/dev/null
        source $JOB_SETUP_FILE
    fi

    return
fi

show_error_and_usage() {
    if [[ -z "${1}" ]]; then
        echo "First parameter can't be empty"
        exit 1
    fi

    echo "Unknown command \"${1}\""
    local usage="Usage: ${0} "

    for cmd in $(sed --sandbox -En "s/^\s+\"(.*)\"\)/\1/p" "${HOME_HELPER_UNIQ_SCRIPT_PATH}"); do
        usage="${usage}${cmd}|"
    done

    usage="${usage::-1}"
    echo "${usage}"
    exit 1
}

# All function implementations have been moved to helper/ modules
# Functions are automatically available after sourcing modules above

## Main body of script
case "$1" in
    "toggle_touchpad")
        declare -i ID
        ID=$(xinput list | grep -Eio '(touchpad|glidepoint)\s*id=[0-9]{1,2}' | grep -Eo '[0-9]{1,2}')
        declare -i STATE
        STATE=$(xinput list-props "$ID" | grep 'Device Enabled' | awk '{print $4}')
        if [ "$STATE" -eq 1 ]
        then
            xinput disable "$ID"
            MESSAGE='Touchpad Disabled'
        else
            xinput enable "$ID"
            MESSAGE='Touchpad Enabled'
        fi
        
        notify-send --urgency=low --app-name='Touchpad' "$MESSAGE" --icon=input-touchpad
        ;;
    "brightness_up")
        light -A 5
        send_notification_brightnes
        ;;
    "brightness_down")
        light -U 5
        send_notification_brightnes
        ;;
    "kbd_brightness_up")
        light -s sysfs/leds/asus::kbd_backlight -A 5
        ;;
    "kbd_brightness_down")
        light -s sysfs/leds/asus::kbd_backlight -U 5
        ;;
    "volume")
        shift
        while getopts "h:s:" arg; do
          case $arg in
            h)
            print_usage
              ;;
            s)
            shift
            SINK_NAME=$OPTARG
            shift
              ;;
            *)
              ;;
          esac
        done

        # shellcheck disable=SC2034
        ACTION=$1
        SINK_NAME=${SINK_NAME:-@DEFAULT_SINK@}

        set_volume
        send_notification_volume
        ;;
    "polybar_start")
        polybar_start
        ;;
    "set_us_ru_keymap")
        set_us_ru_layout
        ;;
    "set_us_ge_keymap")
        set_us_ge_layout
        ;;
    "lock_screen")
        # Pause notifications
        dunstctl set-paused true

        setxkbmap us 
        i3lock \
            --ignore-empty-password \
            --show-failed-attempts \
            --image="${LOCK_SCREEN_IMAGE}" \
            --fill \
            --clock \
            --pass-screen-keys \
            --pass-volume-keys \
            --screen=1 \
            --time-pos="ix-450:iy-300" \
            --date-pos="tx:ty+30" \
            --date-str="%A, %d.%m.%Y" \
            --verif-text="Verifying..." \
            --wrong-text="Wrong!" \
            --noinput-text="No input"
        set_us_ru_layout

        # Resume notifications after unlock
        dunstctl set-paused false
        ;;
    "i3_restart")
        i3-nagbar --type=warning --message='Do you really want to exit i3? This will logout your X session.' --button 'Yes, exit i3' 'i3-msg exit'
        #  TODO add start of the i3
        ;;
    "i3-reload")
        i3-msg reload
        ;;
    "set_background")
        set_background
        ;;
    "mitmproxy")
        docker run --rm -it \
            -v ~/.mitmproxy:/home/mitmproxy/.mitmproxy \
            -p 8080:8080 \
            -p 127.0.0.1:8081:8081 \
            mitmproxy/mitmproxy \
            mitmweb --web-host 0.0.0.0
        ;;
    "swagger-ui")
        if [[ -z "$2" ]]; then
            echo "Usage: $HOME_HELPER_UNIQ_SCRIPT_NAME swagger </path/to/openapi.json>"
            exit 1
        fi
        SWAGGER=$2
        SWAGGER_NAME=${SWAGGER##*/}
        PATH_TO_SWAGGER=${SWAGGER%/*}
        docker run --rm --name "swagger-ui" -p $PORT_SWAGGER_UI:8080 -e SWAGGER_JSON="/foo/$SWAGGER_NAME" -v "$PATH_TO_SWAGGER:/foo" swaggerapi/swagger-ui
        ;;
    "swagger-editor")
        docker run --rm --name "swagger-editor" -p $PORT_SWAGGER_EDITOR:8080 swaggerapi/swagger-editor
        ;;
    "firefox")
        shift
        LINK="${1:-}"
        if [[ -n "${LINK}" ]]; then
            _ff_open_link "${LINK}"
        else
            _ff_profile_picker
        fi
        ;;
    "screens_settings")
        # Launch xrandr rofi menu for screen management
        bash "${HOME}/bin/xrandr_manager.bash" dmenu
        polybar_start
        ;;
    "rclone_bisync")
        shift
        rclone_systemd "$@"
        ;;
    "restic_backup")
        shift
        restic_backup "$@" || exit $?
        ;;
    "restic_check")
        shift
        restic_check "$@" || exit $?
        ;;
    "telegram_notify")
        shift
        telegram_notify "$@" || exit $?
        ;;
    "telegram_unit_failed")
        shift
        telegram_unit_failed "$@" || exit $?
        ;;
    "tmux_session")
        tmux_main_session
        ;;
    "tmux_ide_session")
        tmux_ide_session
        ;;
    "todoist")
        shift
        todoist_start "$@" || exit 1
        ;;
    *)
        show_error_and_usage "$@"
        ;;
esac


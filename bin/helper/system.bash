#!/bin/bash
# Helper System Module - System, display, and notification functions
# Depends on: common.bash (for DESKTOP_BG, LOCK_SCREEN_IMAGE, SINK_NAME)

# Source xsessionrc to get apply_xsession_input_settings function (single source of truth)
# XSESSIONRC_SKIP_INIT prevents running init block - we only need the function definition
XSESSIONRC_SKIP_INIT=1 source "${HOME}/.xsessionrc"

function get_display() {
    # Get current DISPLAY environment variable
    echo "${DISPLAY}"
}

function set_us_ru_layout() {
    # Apply input settings from xsessionrc (touchpad, xset)
    apply_xsession_input_settings
    # Set US/RU keyboard layout with Alt+Shift toggle
    setxkbmap -layout us,ru -option grp:alt_shift_toggle
    # Restart kbdd to pick up new keyboards
    pkill -x kbdd 2>/dev/null || true
    kbdd
}

function set_us_ge_layout() {
    # Apply input settings from xsessionrc (touchpad, xset)
    apply_xsession_input_settings
    # Set US/GE keyboard layout with Alt+Shift toggle
    setxkbmap -layout ge,us -option grp:alt_shift_toggle
    # Restart kbdd to pick up new keyboards
    pkill -x kbdd 2>/dev/null || true
    kbdd
}

function set_background() {
    # Set desktop background using feh
    feh --bg-fill "${DESKTOP_BG}"
}

function polybar_start() {
    # Restart polybar by killing supervisor and restarting
    local -a _pids
    mapfile -t _pids < <(ps aux | awk '/polybar-supervisor.bash/{print $2}')
    [[ ${#_pids[@]} -gt 0 ]] && kill "${_pids[@]}"
    /bin/bash "${HOME}/bin/polybar-supervisor.bash"
}

function send_notification_brightnes() {
    # Send desktop notification for current brightness level
    # Arbitrary but unique message tag
    local msg_tag="Brightness"

    # Query light for current brightness level
    local bright
    bright="$(light -G)"

    # Show the light notification
    dunstify -a "changeBrightness" -u low -i audio-volume-high -h string:x-dunst-stack-tag:"${msg_tag}" \
            -h int:value:"${bright}" "Brightness: ${bright}"
}

function send_notification_volume() {
    # Send desktop notification for current volume level
    # Arbitrary but unique message tag
    local msg_tag="Volume"

    # Query pactl for the current volume and whether or not the speaker is muted
    local volume
    local mute
    volume="$(pactl get-sink-volume "${SINK_NAME}" | awk '{print $5}' | head -n 1)"
    mute="$(pactl get-sink-mute "${SINK_NAME}" | awk '{print $2}')"
    if [[ "${volume}" == "0%" || "${mute}" == "yes" ]]; then
        # Show the sound muted notification
        dunstify -a "changeVolume" -u low -i audio-volume-muted -h string:x-dunst-stack-tag:"${msg_tag}" "Volume is muted"
    else
        # Show the volume notification
        dunstify -a "changeVolume" -u low -i audio-volume-high -h string:x-dunst-stack-tag:"${msg_tag}" \
            -h int:value:"${volume}" "Volume: ${volume}"
    fi
}

function set_volume() {
    # Control audio volume (raise/lower/mute)
    # Uses ACTION and SINK_NAME variables set by caller
    print_usage() {
        echo "Usage: ${HOME_HELPER_UNIQ_SCRIPT_NAME} volume [-s pulseaudio_sink_name] action"
        echo '    -s - to get available sinks execute "pactl list sinks | awk '\''/Name:/{print $2}'\''"'
        echo '         if not set, than "@DEFAULT_SINK is chosen@"'
        echo '    action - one of ['\'raise\'', '\''low\'', '\''mute\'']'
    }

    case "${ACTION}" in
        "mute")
            pactl set-sink-mute "${SINK_NAME}" toggle
            ;;
        "raise")
            pactl set-sink-mute "${SINK_NAME}" false
            pactl set-sink-volume "${SINK_NAME}" +5%
            ;;
        "low")
            pactl set-sink-mute "${SINK_NAME}" false
            pactl set-sink-volume "${SINK_NAME}" -5%
            ;;
        *)
            print_usage
            exit 1
            ;;
    esac
}

function todoist_start() {
    # Start the Todoist desktop app in place of this process: the todoist on
    # PATH (AUR todoist-appimage links /usr/bin/todoist), else the newest
    # executable Todoist* (AppImage) downloaded to ~/Applications.
    local exe f newest=""
    if exe="$(command -v todoist)"; then
        exec "${exe}" "$@"
    fi
    for f in "${HOME}/Applications"/Todoist*; do
        [[ -f "${f}" && -x "${f}" ]] || continue
        if [[ -z "${newest}" || "${f}" -nt "${newest}" ]]; then
            newest="${f}"
        fi
    done
    if [[ -n "${newest}" ]]; then
        exec "${newest}" "$@"
    fi
    local msg="install via yay or put the AppImage in ~/Applications"
    printf 'helper.bash todoist: Todoist not found: %s\n' "${msg}" >&2
    if command -v notify-send > /dev/null; then
        notify-send --urgency=critical --app-name=Todoist "Todoist not found" "${msg}" || true
    fi
    return 1
}

# ----------------------------------------------------------------------------
# Telegram notifications (failure-notification@.service). The bot token and
# the chat id live in the login keyring:
#   secret-tool store --label='telegram-bot token' service telegram-bot key token
#   secret-tool store --label='telegram-bot chat_id' service telegram-bot key chat_id
# ----------------------------------------------------------------------------

TELEGRAM_MAX_MESSAGE=4096
TELEGRAM_CUT_MARK="[...]"
TELEGRAM_JOURNAL_LINES=15

function telegram_notify() {
    # Send <text> to the configured Telegram chat. A missing secret-tool,
    # locked keyring or missing secret is a warning, not an error (status
    # 0), so callers never fail because Telegram is not set up. The token
    # reaches curl on stdin (--config -), never in argv or output.
    # Usage: telegram_notify <text>
    if (($# != 1)) || [[ -z "$1" ]]; then
        echo "telegram_notify: usage: helper.bash telegram_notify <text>" >&2
        return 2
    fi
    local text="$1" token chat_id
    token="$(secret-tool lookup service telegram-bot key token 2> /dev/null)" || token=""
    chat_id="$(secret-tool lookup service telegram-bot key chat_id 2> /dev/null)" || chat_id=""
    if [[ -z "${token}" || -z "${chat_id}" ]]; then
        echo "telegram_notify: no bot token or chat id from the keyring (secret-tool missing, keyring locked or secret not stored); skipping Telegram" >&2
        return 0
    fi
    # Also keeps quotes and backslashes out of the curl config line.
    if [[ ! "${token}" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
        echo "telegram_notify: the stored bot token is not in the '<digits>:<letters>' form; skipping Telegram" >&2
        return 0
    fi
    if ((${#text} > TELEGRAM_MAX_MESSAGE)); then
        text="${text:0:TELEGRAM_MAX_MESSAGE - ${#TELEGRAM_CUT_MARK}}${TELEGRAM_CUT_MARK}"
    fi
    # printf is a builtin: the token is never in a process's argv.
    if ! printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "${token}" |
        curl --config - --silent --show-error --fail --max-time 10 --output /dev/null \
            --data-urlencode "chat_id=${chat_id}" --data-urlencode "text=${text}"; then
        echo "telegram_notify: sending the Telegram message failed" >&2
        return 1
    fi
}

function telegram_unit_failed() {
    # Tell Telegram that a systemd user unit failed: host, unit and the end
    # of its journal. Long journals lose their oldest part, not the error.
    # Usage: telegram_unit_failed <unit>
    if (($# != 1)) || [[ -z "$1" ]]; then
        echo "telegram_unit_failed: usage: helper.bash telegram_unit_failed <unit>" >&2
        return 2
    fi
    local unit="$1" header log room
    header="${HOSTNAME}: systemd unit '${unit}' failed"$'\n\n'
    log="$(journalctl --user -u "${unit}" -n "${TELEGRAM_JOURNAL_LINES}" --no-pager 2>&1)" ||
        log="(journalctl --user -u ${unit} failed: ${log})"
    room=$((TELEGRAM_MAX_MESSAGE - ${#header}))
    if ((${#log} > room)); then
        log="${TELEGRAM_CUT_MARK}${log:${#log} - room + ${#TELEGRAM_CUT_MARK}}"
    fi
    telegram_notify "${header}${log}"
}

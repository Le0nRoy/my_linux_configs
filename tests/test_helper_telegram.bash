#!/usr/bin/env bash
# `helper.bash telegram_notify <text>` and `helper.bash telegram_unit_failed
# <unit>` (bin/helper/system.bash), which failure-notification@.service runs
# after the desktop notification.
#
# Each run uses `env -i`, a sandbox HOME (tests/lib/shell_fixture.bash) and
# fakes first on PATH: the fixture's journalctl, plus a secret-tool that
# prints <config>/secret.<key> (or fails when it is absent) and a curl that
# records its arguments and stdin. Nothing reaches the network or a keyring.
#
# Usage: bash tests/test_helper_telegram.bash

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/common.bash
source "${REPO_ROOT}/tests/lib/common.bash"
tests_init_tmp helper-telegram
# shellcheck source=tests/lib/shell_fixture.bash
source "${REPO_ROOT}/tests/lib/shell_fixture.bash"
make_fakebin

cat > "${FAKEBIN}/secret-tool" <<'FAKE'
#!/bin/bash
# secret-tool lookup service telegram-bot key <key>
line="secret-tool"
for arg in "$@"; do line+=" [${arg}]"; done
printf '%s\n' "${line}" >> "${FAKE_LOG}"
f="${FAKE_CONFIG_DIR}/secret.${!#}"
[[ -f "${f}" ]] || exit 1
cat -- "${f}"
FAKE
cat > "${FAKEBIN}/curl" <<'FAKE'
#!/bin/bash
# Logs argv (one %q-quoted line per call), keeps stdin and the text= value.
line="curl"
for arg in "$@"; do line+=" $(printf '%q' "${arg}")"; done
printf '%s\n' "${line}" >> "${FAKE_LOG}"
cat > "${FAKE_CONFIG_DIR}/curl.stdin"
for arg in "$@"; do
    [[ "${arg}" == text=* ]] && printf '%s' "${arg#text=}" > "${FAKE_CONFIG_DIR}/curl.text"
done
[[ -f "${FAKE_CONFIG_DIR}/curl.status" ]] && exit "$(< "${FAKE_CONFIG_DIR}/curl.status")"
exit 0
FAKE
chmod +x "${FAKEBIN}/secret-tool" "${FAKEBIN}/curl"

TOKEN="123456:AAFixture-token_value"
HOST="$(env -i /usr/bin/bash -c 'printf %s "${HOSTNAME}"')"

# tg_home <prefix> [token] [chat_id]: sandbox HOME with those secrets stored.
tg_home() {
    local home
    home="$(new_home "$1")" || return 1
    [[ -n "${2:-}" ]] && printf '%s' "$2" > "${home}/fake.d/secret.token"
    [[ -n "${3:-}" ]] && printf '%s' "$3" > "${home}/fake.d/secret.chat_id"
    printf '%s\n' "${home}"
}

run_helper() {
    local home="$1"
    shift
    run_capture env -i HOME="${home}" PATH="${FAKEBIN}:/usr/bin:/bin" \
        FAKE_LOG="${home}/fake.log" FAKE_CONFIG_DIR="${home}/fake.d" \
        timeout 30 /usr/bin/bash "${home}/bin/helper.bash" "$@" < /dev/null
}

curl_calls() {
    grep '^curl ' "$1/fake.log" 2> /dev/null
}

test_token_absent_skips() {
    local home
    home="$(tg_home tg-no-token "" 4242)" || return
    run_helper "${home}" telegram_notify "backup failed"
    assert_status 0 "${RUN_STATUS}" "no token: exits 0"
    assert_contains "${RUN_STDERR}" "telegram_notify: no bot token or chat id from the keyring" \
        "no token: warning on stderr"
    assert_eq "" "$(curl_calls "${home}")" "no token: curl is not called"

    home="$(tg_home tg-no-chat "${TOKEN}" "")" || return
    run_helper "${home}" telegram_notify "backup failed"
    assert_status 0 "${RUN_STATUS}" "no chat id: exits 0"
    assert_eq "" "$(curl_calls "${home}")" "no chat id: curl is not called"
    assert_not_contains "${RUN_STDERR}" "${TOKEN}" "no chat id: the token is not printed"
}

test_malformed_token_skips() {
    local home
    home="$(tg_home tg-bad-token 'x" -o /tmp/y' 4242)" || return
    run_helper "${home}" telegram_notify "hello"
    assert_status 0 "${RUN_STATUS}" "bad token: exits 0"
    assert_contains "${RUN_STDERR}" "is not in the '<digits>:<letters>' form" "bad token: warning on stderr"
    assert_eq "" "$(curl_calls "${home}")" "bad token: curl is not called"
}

test_token_present_sends() {
    local home call
    home="$(tg_home tg-send "${TOKEN}" 4242)" || return
    run_helper "${home}" telegram_notify $'backup failed\nline two & more'
    assert_status 0 "${RUN_STATUS}" "send: exits 0"
    assert_eq "" "${RUN_STDERR}" "send: no stderr"
    assert_eq "" "${RUN_STDOUT}" "send: no stdout"
    call="$(curl_calls "${home}")"
    assert_ne "" "${call}" "send: curl is called"
    assert_not_contains "${call}" "${TOKEN}" "send: the token is not in curl's argv"
    assert_contains "${call}" "--config -" "send: curl reads its config from stdin"
    assert_contains "${call}" "--max-time 10" "send: curl has a 10 s timeout"
    assert_contains "${call}" "--data-urlencode chat_id=4242" "send: chat id is sent url-encoded"
    assert_eq 'url = "https://api.telegram.org/bot'"${TOKEN}"'/sendMessage"' \
        "$(cat "${home}/fake.d/curl.stdin")" "send: the URL with the token arrives on stdin"
    assert_eq $'backup failed\nline two & more' "$(cat "${home}/fake.d/curl.text")" \
        "send: the text is passed unchanged to --data-urlencode"
    assert_file_contains "${home}/fake.log" "secret-tool [lookup] [service] [telegram-bot] [key] [token]" \
        "send: the token is looked up in the keyring"
}

test_long_message_truncated() {
    local home text sent
    home="$(tg_home tg-long "${TOKEN}" 4242)" || return
    text="$(printf 'A%.0s' {1..5000})"
    run_helper "${home}" telegram_notify "${text}"
    assert_status 0 "${RUN_STATUS}" "long: exits 0"
    sent="$(cat "${home}/fake.d/curl.text")"
    assert_eq 4096 "${#sent}" "long: the text is cut to Telegram's 4096 characters"
    assert_eq "[...]" "${sent: -5}" "long: the cut is marked"

    home="$(tg_home tg-exact "${TOKEN}" 4242)" || return
    text="$(printf 'B%.0s' {1..4096})"
    run_helper "${home}" telegram_notify "${text}"
    assert_eq "${text}" "$(cat "${home}/fake.d/curl.text")" "long: exactly 4096 characters are sent unchanged"
}

test_curl_failure() {
    local home
    home="$(tg_home tg-curl-fail "${TOKEN}" 4242)" || return
    printf '22\n' > "${home}/fake.d/curl.status"
    run_helper "${home}" telegram_notify "hello"
    assert_status 1 "${RUN_STATUS}" "curl fails: exits 1"
    assert_contains "${RUN_STDERR}" "telegram_notify: sending the Telegram message failed" \
        "curl fails: stderr says so"
    assert_not_contains "${RUN_STDERR}" "${TOKEN}" "curl fails: the token is not printed"
}

test_unit_failed_message() {
    local home sent
    home="$(tg_home tg-unit "${TOKEN}" 4242)" || return
    fake_set "${home}" journalctl stdout $'Jan 01 restic[1]: Fatal: unable to open repository\nJan 01 systemd[1]: Failed.'
    run_helper "${home}" telegram_unit_failed restic-remote-backup.service
    assert_status 0 "${RUN_STATUS}" "unit: exits 0"
    assert_file_contains "${home}/fake.log" \
        "journalctl [--user] [-u] [restic-remote-backup.service] [-n] [15] [--no-pager]" \
        "unit: reads the last 15 journal lines of the unit"
    sent="$(cat "${home}/fake.d/curl.text")"
    assert_eq "${HOST}: systemd unit 'restic-remote-backup.service' failed

Jan 01 restic[1]: Fatal: unable to open repository
Jan 01 systemd[1]: Failed." "${sent}" "unit: host, unit and journal lines are sent"
}

test_unit_failed_long_journal_keeps_tail() {
    local home sent journal
    home="$(tg_home tg-unit-long "${TOKEN}" 4242)" || return
    journal="$(printf 'old%.0s' {1..2000})"$'\nFatal: the real error'
    fake_set "${home}" journalctl stdout "${journal}"
    run_helper "${home}" telegram_unit_failed x.service
    assert_status 0 "${RUN_STATUS}" "long unit: exits 0"
    sent="$(cat "${home}/fake.d/curl.text")"
    assert_eq 4096 "${#sent}" "long unit: the message fits Telegram's limit"
    assert_contains "${sent}" "${HOST}: systemd unit 'x.service' failed" "long unit: the header is kept"
    assert_eq "Fatal: the real error" "${sent: -21}" "long unit: the newest journal lines are kept"
}

test_unit_failed_without_token() {
    local home
    home="$(tg_home tg-unit-no-token)" || return
    run_helper "${home}" telegram_unit_failed x.service
    assert_status 0 "${RUN_STATUS}" "unit without token: exits 0"
    assert_contains "${RUN_STDERR}" "skipping Telegram" "unit without token: warning on stderr"
    assert_eq "" "$(curl_calls "${home}")" "unit without token: curl is not called"
}

test_usage_errors() {
    local home
    home="$(tg_home tg-usage "${TOKEN}" 4242)" || return
    run_helper "${home}" telegram_notify
    assert_status 2 "${RUN_STATUS}" "usage: telegram_notify without text exits 2"
    assert_contains "${RUN_STDERR}" "usage: helper.bash telegram_notify <text>" "usage: telegram_notify usage"
    run_helper "${home}" telegram_unit_failed a b
    assert_status 2 "${RUN_STATUS}" "usage: telegram_unit_failed with two units exits 2"
    assert_contains "${RUN_STDERR}" "usage: helper.bash telegram_unit_failed <unit>" \
        "usage: telegram_unit_failed usage"
    assert_eq "" "$(curl_calls "${home}")" "usage: curl is not called"
}

test_token_absent_skips
test_malformed_token_skips
test_token_present_sends
test_long_message_truncated
test_curl_failure
test_unit_failed_message
test_unit_failed_long_journal_keeps_tail
test_unit_failed_without_token
test_usage_errors
tests_finish

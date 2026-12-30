#!/bin/bash
#
# AeroJudge update fetcher for Trixie. Setup installs it as /usr/local/sbin/aerojudge-update.
#
#   aerojudge-update --check      as judge: prints the available updates as JSON
#   aerojudge-update --install    as root, only through aerojudge-update.service
#
# It fetches the current judge_update.sh and package_functions.sh and runs them, so the
# update logic can change without touching the devices.
#
# Exit status: 0 when the check was printed or a result was written, whatever the result.
# 1 for anything else.
#
# On a development card an administrator can create /var/lib/aerojudge-update/test/ with
# these scripts and packages. Everything then comes from there. See RELEASE.md in
# AeroJudge/device-judge-app.

UPDATE_DIR=/var/lib/aerojudge-update
TEST_DIR=$UPDATE_DIR/test
CLOCK_HELPER=/usr/local/sbin/aerojudge-clock
SCRIPTS_URL=https://raw.githubusercontent.com/AeroJudge/device-scripts/main/trixie
UPDATE_URL=$SCRIPTS_URL/judge_update.sh
WORK=""

# Temporary update time. A device stored between events can lose RTC time
# and then boot with a clock too far in the past for HTTPS certificate
# dates. Only when the RTC reports invalid, take the Date header from the
# update host and set the system clock. The RTC is never written; the
# helper's set-system-only keeps the kernel from copying to it. Event Manager
# sets real time later. Any failure warns and continues so the update fails as
# it would have, with a clearer reason.
recover_clock() {
    [ -x "$CLOCK_HELPER" ] || return 0
    [ "$(sudo -n "$CLOCK_HELPER" status 2>/dev/null)" = invalid ] || return 0

    local http_date epoch
    http_date=$(curl -sI -k --max-time 10 "$UPDATE_URL" \
        | grep -i '^date:' | cut -d' ' -f2- | tr -d '\r')
    epoch=$(date -d "$http_date" +%s 2>/dev/null)
    if [ -z "$epoch" ]; then
        echo "WARNING: could not read update host time; RTC time is invalid and the update may fail."
        return 0
    fi
    if sudo -n "$CLOCK_HELPER" set-system-only "$epoch" >/dev/null; then
        echo "Temporary update time set from update host; RTC still invalid until Event Manager sets it."
    else
        echo "WARNING: temporary update time was not set; the update may fail."
    fi
}

# write_result STATE   The application reads the file at any time, so it is replaced in one step.
write_result() {
    printf '{"id":"%s","state":"%s","items":[]}\n' "$INVOCATION_ID" "$1" > "$UPDATE_DIR/result.json.new" \
        && mv -f -- "$UPDATE_DIR/result.json.new" "$UPDATE_DIR/result.json"
}

get_script() {
    if [ -d "$TEST_DIR" ]; then
        cp -- "$TEST_DIR/$1" "$WORK/$1"
    else
        curl -fsSL --connect-timeout 10 --max-time 15 "$SCRIPTS_URL/$1" -o "$WORK/$1"
    fi && bash -n "$WORK/$1"
}

main() {
    if [ $# -ne 1 ] || [[ $1 != --check && $1 != --install ]]; then
        echo "Usage: aerojudge-update --check | --install" >&2
        return 1
    fi
    [ "$1" = --check ] || write_result running || return 1
    # Standard output is only for the JSON that --check prints.
    recover_clock >&2

    WORK=$(mktemp -d) || return 1
    trap 'rm -rf -- "$WORK"' EXIT
    if ! get_script judge_update.sh || ! get_script package_functions.sh; then
        echo "ERROR: the updater could not be fetched." >&2
        [ "$1" = --install ] || return 1
        write_result failure
        return
    fi
    bash "$WORK/judge_update.sh" "$1"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -uo pipefail
    main "$@"
fi

#!/bin/bash
#
# AeroJudge updater for Trixie: app, figures and volume. fetch_update.sh fetches it together
# with package_functions.sh at every update and runs it.
#
#   --check      as judge: prints one JSON entry for each item
#   --install    as root: installs what is needed and writes the result file
#
# Each item is installed only when a newer release suits this device, and goes back to the
# old version if it does not work. When the app and figures are both due they are a pair:
# both are installed or neither, and they go back together.
#
# judge.sh, kiosk.sh, judge.service and kiosk.service are never updated here. If an app
# release ever depends on a changed one, this script must first be extended to install both
# and roll both back together.

UPDATE_DIR=/var/lib/aerojudge-update
UPDATE_HELPER=/usr/local/sbin/aerojudge-update
TEST_DIR=$UPDATE_DIR/test
APP_DIR=/var/opt/judge
VOLUME_DIR=/var/opt/volume_service
AUDIO_HELPER=/usr/local/sbin/aerojudge-audio-hardware
UNIT_DIR=/etc/systemd/system
NVMEM=/sys/bus/nvmem/devices/rv3028_eeprom0/nvmem
SCRIPTS_URL=https://raw.githubusercontent.com/AeroJudge/device-scripts/main/trixie
HEALTH_URL=http://127.0.0.1:8080/actuator/health
VOLUME_MEMBERS=(volume.py volume.service audio_hardware.sh audio-hardware.service
    tone-up.wav tone-down.wav package.json)
ITEMS=(app figures volume)

WORK=""          # private to the user running this: chosen releases and checked packages
DOWNLOADS=""     # judge-owned: downloads and package checks run here without root
declare -A FROM=()       # the version installed before the update
declare -A OUTCOME=()    # only the items the result must list

# ---- Used by package_functions.sh --------------------------------------------

# Standard output is only for the JSON that --check prints.
note() { echo "$*" >&2; }
# Every choice and every preparation runs in its own subshell, so this ends only that part.
fail() { echo "ERROR: $*" >&2; exit 1; }
as_judge() { if [ "$(id -u)" -eq 0 ]; then runuser -u judge -- "$@"; else "$@"; fi; }
sha256_of() { sha256sum < "$1" | cut -d' ' -f1; }
# The screen is locked during an update, so a download that stops must end by itself.
fetch() {
    local limit=(--speed-limit 1 --speed-time 60)
    case "$2" in *.json|*/SHA256SUMS) limit=(--max-time 15) ;; esac
    as_judge curl -fsSL --connect-timeout 10 "${limit[@]}" "$1" -o "$2" -D "$3"
}

# ---- What is installed -------------------------------------------------------

os_codename() { (. /etc/os-release && echo "${VERSION_CODENAME:-}"); }

# Prints nothing when the file is missing or holds no tag. The item is then needed.
installed_tag() {
    local tag=""
    read -r tag 2>/dev/null < "$UPDATE_DIR/installed-$1"
    [[ ! $tag =~ ^v(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$ ]] || echo "$tag"
}

# The record ends at the first zero byte: AJ1;<build mark>;<board revision>;<serial>
board_revision() {
    local record=""
    IFS= read -r -d '' record 2>/dev/null < "$NVMEM"
    [[ $record = AJ1\;* ]] && cut -d';' -f3 <<< "$record"
}

installed_app_formats() {
    unzip -p "$APP_DIR/bin/judge.jar" BOOT-INF/classes/package.json > "$WORK/installed-app.json" \
        && package_value "$WORK/installed-app.json" supportedFigureFormats
}

installed_figures_suit() {
    local format
    format=$(package_value "$APP_DIR/figures/package.json" figureFormat 2>/dev/null) && [[ " $1 " = *" $format "* ]]
}

# ---- Choose ------------------------------------------------------------------

releases_url() { echo "https://api.github.com/repos/AeroJudge/$1/releases?per_page=100"; }
chosen_tag() { [ ! -f "$WORK/$1.chosen" ] || cut -d' ' -f1 "$WORK/$1.chosen"; }

# Both return 0 when something was chosen and 10 when nothing is needed.
choose_volume() {
    local board
    if ! board=$(board_revision); then
        note "The board identity could not be read, so volume is not offered"
        return 10
    fi
    list_packages volume volume_service.zip "$(releases_url device-volume-svc)"
    choose_package volume device-volume-svc volume_service.zip "$(installed_tag volume)" "$(os_codename)" "$board"
}

choose_figures() {
    choose_package figures device-figures-pkg figures.zip "$(installed_tag figures)" "$1" ""
}

# Takes the newest app that has figures it can read, either a newer release or those installed.
choose_app_and_figures() {
    local tag formats
    list_packages app judge.jar "$(releases_url device-judge-app)"
    list_packages figures figures.zip "$(releases_url device-figures-pkg)"
    while choose_package app device-judge-app judge.jar "$(installed_tag app)" "" ""; do
        tag=$(chosen_tag app)
        formats=$(package_value "$DOWNLOADS/app/$tag/package.json" supportedFigureFormats) || fail "app $tag names no figure formats"
        if choose_figures "$formats" || installed_figures_suit "$formats"; then
            return 0
        fi
        note "App $tag has no figures it can read"
        rm -f -- "$WORK/app.chosen"
        grep -v "^${tag//./[.]} " "$WORK/app.list" > "$WORK/app.rest"
        mv -f -- "$WORK/app.rest" "$WORK/app.list"
    done
    formats=$(installed_app_formats) || fail "the installed app's package.json cannot be read"
    choose_figures "$formats"
}

choose_all() {
    local item status
    for item in "${ITEMS[@]}"; do FROM[$item]=$(installed_tag "$item"); done

    status=0
    (choose_volume) || status=$?
    if [ "$status" -ne 0 ] && [ "$status" -ne 10 ]; then
        rm -f -- "$WORK/volume.chosen"
        OUTCOME[volume]=not-checked
    fi

    status=0
    (choose_app_and_figures) || status=$?
    if [ "$status" -ne 0 ] && [ "$status" -ne 10 ]; then
        rm -f -- "$WORK/app.chosen" "$WORK/figures.chosen"
        OUTCOME[app]=not-checked OUTCOME[figures]=not-checked
    fi
}

# ---- Prepare: nothing installed changes here ---------------------------------

prepare() {
    local item=$1 tag source formats
    read -r tag _ _ source < "$WORK/$item.chosen"
    case "$item" in
        volume)
            get_package_file volume "$tag" "$source" volume_service.zip
            protect_package volume device-volume-svc "$tag" volume_service.zip volume_service \
                "$(os_codename)" "$(board_revision)" "${VOLUME_MEMBERS[@]}"
            unzip -q "$WORK/volume/volume_service.zip" -d "$WORK/volume" || fail "could not extract volume $tag"
            ;;
        app)
            get_package_file app "$tag" "$source" judge.jar
            protect_package app device-judge-app "$tag" judge.jar "" "" ""
            ;;
        figures)
            if [ -f "$WORK/app.chosen" ]; then
                formats=$(package_value "$WORK/app/package.json" supportedFigureFormats)
            else
                formats=$(installed_app_formats)
            fi || fail "the app's figure formats cannot be read"
            get_package_file figures "$tag" "$source" figures.zip
            protect_package figures device-figures-pkg "$tag" figures.zip figures "$formats" ""
            unpack_figures || fail "could not extract figures $tag"
            ;;
    esac
}

# ---- Install -----------------------------------------------------------------

# The new files reach the card before the tag does. Otherwise a power cut could leave a damaged
# item that is recorded as current and never offered again.
record_installed() {
    OUTCOME[$1]=installed
    sync
    chosen_tag "$1" > "$UPDATE_DIR/installed-$1" || note "WARNING: the installed $1 version was not recorded"
    note "Installed $1 $(chosen_tag "$1")"
}

save_volume() {
    mkdir "$1" \
        && cp -- "$VOLUME_DIR"/{volume.py,tone-up.wav,tone-down.wav,package.json} "$1/" \
        && cp -- "$AUDIO_HELPER" "$1/audio_hardware.sh" \
        && cp -- "$UNIT_DIR/audio-hardware.service" "$UNIT_DIR/volume.service" "$1/"
}

# The audio helper retries forever when it finds no sound hardware, so the start must not be
# waited for and the check needs its own limit.
replace_volume() {
    local attempt
    systemctl stop volume.service audio-hardware.service \
        && install_volume_files "$1" \
        && systemctl daemon-reload \
        && systemctl start --no-block audio-hardware.service volume.service \
        || return 1
    for ((attempt = 0; attempt < 30; attempt++)); do
        sleep 2
        # One call for both would succeed when only one of them is active.
        if systemctl is-active --quiet audio-hardware.service && systemctl is-active --quiet volume.service; then
            return 0
        fi
    done
    note "The volume services did not start within 60 seconds"
    return 1
}

install_volume() {
    if ! save_volume "$WORK/volume-old"; then
        OUTCOME[volume]=not-installed
    elif replace_volume "$WORK/volume/volume_service"; then
        record_installed volume
    elif note "Going back to the old volume version" && replace_volume "$WORK/volume-old"; then
        OUTCOME[volume]=rolled-back
    else
        OUTCOME[volume]=rollback-failed
    fi
}

start_app() {
    local attempt status
    systemctl start judge.service || return 1
    for ((attempt = 1; attempt <= 30; attempt++)); do
        sleep 5
        status=$(curl -s --max-time 2 -o /dev/null -w '%{http_code}' "$HEALTH_URL")
        [ "$status" != 200 ] || return 0
    done
    note "The app did not become healthy"
    return 1
}

# Sets FIGURES_STATE, which says what going back means: missing, untouched or saved.
replace_figures() {
    FIGURES_STATE=missing
    [ ! -e "$APP_DIR/figures" ] || FIGURES_STATE=untouched
    rm -rf -- "$APP_DIR/figures.bak" || return 1
    if [ "$FIGURES_STATE" = untouched ]; then
        mv -T -- "$APP_DIR/figures" "$APP_DIR/figures.bak" || return 1
        FIGURES_STATE=saved
    fi
    mv -T -- "$WORK/figures/figures" "$APP_DIR/figures"
}

restore_figures() {
    case "$FIGURES_STATE" in
        saved) rm -rf -- "$APP_DIR/figures" && mv -T -- "$APP_DIR/figures.bak" "$APP_DIR/figures" ;;
        untouched) ;;
        *) return 1 ;;
    esac
}

# The folder belongs to judge, so root must not write through a file judge could have replaced
# with a link. Copies are made as judge, and install and mv replace the name itself.
save_app() {
    as_judge cp -- "$APP_DIR/bin/judge.jar" "$APP_DIR/bin/judge.jar.bak" \
        && install -o judge -g judge -m 0644 "$WORK/app/judge.jar" "$APP_DIR/bin/judge.jar.new"
}

restore_app() {
    systemctl stop judge.service
    as_judge cp -- "$APP_DIR/bin/judge.jar.bak" "$APP_DIR/bin/judge.jar.new" \
        && mv -f -- "$APP_DIR/bin/judge.jar.new" "$APP_DIR/bin/judge.jar" \
        && start_app
}

# install_app_and_figures ITEM...   app, figures or both
install_app_and_figures() {
    local item app=false figures=false
    for item in "$@"; do printf -v "$item" true; done

    if [ "$app" = true ]; then
        # Every open page shows "Update in progress" before the app stops answering.
        sleep 10
        if ! save_app || ! systemctl stop judge.service; then
            systemctl start judge.service
            rm -f -- "$APP_DIR/bin/judge.jar.new"
            for item in "$@"; do OUTCOME[$item]=not-installed; done
            return
        fi
    fi

    if { [ "$figures" = false ] || replace_figures; } \
        && { [ "$app" = false ] || { mv -f -- "$APP_DIR/bin/judge.jar.new" "$APP_DIR/bin/judge.jar" && start_app; }; }; then
        for item in "$@"; do record_installed "$item"; done
        return
    fi

    note "Going back to the old version of: $*"
    # Figures first, so the old app starts with the figures it had.
    if [ "$figures" = true ]; then
        restore_figures && OUTCOME[figures]=rolled-back || OUTCOME[figures]=rollback-failed
    fi
    if [ "$app" = true ]; then
        restore_app && OUTCOME[app]=rolled-back || OUTCOME[app]=rollback-failed
    fi
}

# Without this file the device cannot update again, so the new one is complete before it takes
# the old one's place.
refresh_fetcher() {
    local new=$WORK/fetch_update.sh
    if [ -d "$TEST_DIR" ]; then
        cp -- "$TEST_DIR/fetch_update.sh" "$new"
    else
        curl -fsSL --connect-timeout 10 --max-time 15 "$SCRIPTS_URL/fetch_update.sh" -o "$new"
    fi && bash -n "$new" && install -o root -g root -m 0755 "$new" "$UPDATE_HELPER.new" \
        && mv -f -- "$UPDATE_HELPER.new" "$UPDATE_HELPER" \
        || note "WARNING: the installed update fetcher was not refreshed"
}

install_all() {
    local item ready=()
    for item in volume app figures; do
        [ -f "$WORK/$item.chosen" ] || continue
        OUTCOME[$item]=not-installed
        # Figures chosen together with an app that could not be prepared are not installed either.
        [ "$item" = figures ] && [ "${OUTCOME[app]:-}" = not-installed ] && continue
        if (prepare "$item"); then
            OUTCOME[$item]=ready
        elif [ "$item" = figures ] && [ -n "${OUTCOME[app]:-}" ]; then
            OUTCOME[app]=not-installed
        fi
    done

    [ "${OUTCOME[volume]:-}" != ready ] || install_volume
    for item in app figures; do [ "${OUTCOME[$item]:-}" != ready ] || ready+=("$item"); done
    [ "${#ready[@]}" -eq 0 ] || install_app_and_figures "${ready[@]}"
    [[ " ${OUTCOME[*]} " != *" installed "* ]] || refresh_fetcher
}

# ---- Report ------------------------------------------------------------------

json_tag() { if [ -n "$1" ]; then printf '"%s"' "$1"; else printf null; fi; }

print_check() {
    local item error comma=""
    printf '['
    for item in "${ITEMS[@]}"; do
        error=false
        [ "${OUTCOME[$item]:-}" != not-checked ] || error=true
        printf '%s{"item":"%s","installed":%s,"available":%s,"error":%s}' "$comma" "$item" \
            "$(json_tag "${FROM[$item]}")" "$(json_tag "$(chosen_tag "$item")")" "$error"
        comma=,
    done
    printf ']\n'
}

# The application reads the file at any time, so it is replaced in one step.
write_result() {
    local item state=success items=""
    for item in "${ITEMS[@]}"; do
        [ -n "${OUTCOME[$item]:-}" ] || continue
        [ "${OUTCOME[$item]}" = installed ] || state=failure
        items+=${items:+,}$(printf '{"item":"%s","from":%s,"to":%s,"outcome":"%s"}' "$item" \
            "$(json_tag "${FROM[$item]}")" "$(json_tag "$(chosen_tag "$item")")" "${OUTCOME[$item]}")
    done
    note "Result: $state $items"
    printf '{"id":"%s","state":"%s","items":[%s]}\n' "$INVOCATION_ID" "$state" "$items" > "$UPDATE_DIR/result.json.new" \
        && mv -f -- "$UPDATE_DIR/result.json.new" "$UPDATE_DIR/result.json"
}

run_update() {
    [ ! -d "$TEST_DIR" ] || PACKAGES_DIR=$TEST_DIR/packages
    choose_all
    if [ "$1" = --check ]; then
        print_check
    else
        install_all
        write_result
    fi
}

main() {
    source "$(dirname "${BASH_SOURCE[0]}")/package_functions.sh" || return 1
    trap 'rm -rf -- ${WORK:+"$WORK"} ${DOWNLOADS:+"$DOWNLOADS"}' EXIT
    WORK=$(mktemp -d /var/tmp/aerojudge-update.XXXXXXXX) || return 1
    DOWNLOADS=$(as_judge mktemp -d /var/tmp/aerojudge-download.XXXXXXXX) || return 1
    run_update "$1"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -uo pipefail
    main "$@"
fi

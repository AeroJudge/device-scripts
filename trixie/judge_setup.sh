#!/bin/bash
#
# AeroJudge fresh-device setup for the Trixie base image and PCB 3.61.
#
#   bash ~/trixie/judge_setup.sh          asks for CONFIRM first
#   bash ~/trixie/judge_setup.sh -dpg     owner mode: no CONFIRM, and may provision a blank board
#
# Run as judge, without sudo. Setup checks everything it can, asks for the login
# password once, then continues as root from a protected copy of itself.
#
#   Prepare   identity, downloads and every check. Nothing is installed yet.
#             Correct a failure and run setup again.
#   Install   starts with the boot file backup. After a failure here, do not
#             rerun: save the log, correct the cause and reflash the card.
#
# Inputs are ~/judge-install and ~/trixie, each with its own SHA256SUMS.
# See README.md beside this file.

JUDGE_HOME=/home/judge
JUDGE_UID=1000
BASE_ID_FILE=/etc/aerojudge-base-image
LOG_FILE=/var/log/aerojudge-setup.log
APP_DIR=/var/opt/judge
VOLUME_DIR=/var/opt/volume_service
BOOT_DIR=/boot/firmware
BOOT_BACKUP=$BOOT_DIR/aerojudge-before-setup
AUDIO_HELPER=/usr/local/sbin/aerojudge-audio-hardware
CLOCK_HELPER=/usr/local/sbin/aerojudge-clock
NVMEM=/sys/bus/nvmem/devices/rv3028_eeprom0/nvmem
LABWC_SYSTEM_CONFIG=/etc/xdg/labwc/rc.xml
CURSOR_THEME=AeroJudgeBlank
CURSOR_DIR=/usr/share/icons/$CURSOR_THEME

SUPPORTED_OS=trixie
SUPPORTED_BOARD=3.61
# The accepted key map and hardware settings. An approved profile change needs its new digest here.
PROFILE=config/profiles/pcb-3.61/config.txt
PROFILE_SHA256=8be407899955e146f266108166e46562d40622caaf95c05a188f37f100489f19

VOLUME_RELEASES_URL="https://api.github.com/repos/AeroJudge/device-volume-svc/releases?per_page=100"
FIGURES_RELEASE_URL="https://api.github.com/repos/AeroJudge/device-figures-pkg/releases/latest"

APP_INPUTS=(judge.jar judge.service judge.sh kiosk.service kiosk.sh)
TRIXIE_INPUTS=(judge_setup.sh device_identity.sh clock_setup.sh device_clock.py check-packages.sh
    aerojudge-blanking.service "$PROFILE" assets/ajdesktop.png
    assets/AeroJudgeBlank/cursors/left_ptr)
VOLUME_MEMBERS=(volume.py volume.service audio_hardware.sh audio-hardware.service
    tone-up.wav tone-down.wav package.json)
RUNTIME_PACKAGES=(unzip python3-evdev alsa-utils libasound2-plugins raspi-utils-core labwc swayidle wlopm)
LOCKED_PACKAGES=(openjdk-25-jdk openjdk-25-jdk-headless openjdk-25-jre openjdk-25-jre-headless
    chromium chromium-common chromium-l10n)

PHASE=start      # start, prepare or install. Decides the recovery advice after a failure.
STEP="Starting"
OWNER_MODE=false
LOGGING=false
REPORTED=false
WORK=""          # root-only directory: protected installer copy, inputs and checked packages
DOWNLOADS=""     # judge-owned directory: downloads and package checks run here without root

# ---- Messages, log and exit --------------------------------------------------

record() {
    [ "$LOGGING" = true ] || return 0
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG_FILE"
}

note() {
    echo "$*"
    record "$*"
}

step() {
    STEP=$1
    echo
    echo "== $STEP"
    record "$PHASE: $STEP"
}

recovery_advice() {
    case "$PHASE" in
        install)
            echo "Installation had started. Do not reboot into this card and do not run setup again."
            echo "Save $LOG_FILE, correct the cause, then reflash the verified base image."
            ;;
        prepare)
            echo "Nothing was installed. Correct the cause and run setup again."
            ;;
    esac
}

fail() {
    REPORTED=true
    echo "ERROR at \"$STEP\": $*" >&2
    record "FAILED in $PHASE at \"$STEP\": $*"
    recovery_advice >&2
    exit 1
}

cancel() {
    REPORTED=true
    echo "Setup cancelled at \"$STEP\". $*" >&2
    record "CANCELLED at \"$STEP\". $*"
    exit 1
}

on_exit() {
    local status=$?
    if [ "$status" -ne 0 ] && [ "$REPORTED" = false ]; then
        echo "ERROR at \"$STEP\": stopped unexpectedly with status $status." >&2
        record "FAILED in $PHASE at \"$STEP\": unexpected status $status"
        recovery_advice >&2
    fi
    [ -z "$DOWNLOADS" ] || rm -rf -- "$DOWNLOADS"
    [ -z "$WORK" ] || rm -rf -- "$WORK"
}

# ---- Operations on the system. The tests replace these functions. ------------

current_user() { id -un; }
os_codename() { (. /etc/os-release && echo "${VERSION_CODENAME:-}"); }
os_architecture() { dpkg --print-architecture; }
as_judge() { runuser -u judge -- "$@"; }
# Commands that need judge's desktop session or user service manager.
in_session() {
    as_judge env HOME="$JUDGE_HOME" XDG_RUNTIME_DIR="/run/user/$JUDGE_UID" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$JUDGE_UID/bus" "$@"
}
fetch() { as_judge curl -fsSL "$1" -o "$2" -D "$3"; }
identity_tool() { bash "$WORK/trixie/device_identity.sh" "$@"; }
apt_get() { DEBIAN_FRONTEND=noninteractive apt-get "$@"; }
package_installed() { [ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" = "install ok installed" ]; }
sha256_of() { sha256sum < "$1" | cut -d' ' -f1; }

# ---- Start: runs as judge ----------------------------------------------------

parse_arguments() {
    STEP="Checking arguments"
    if [ $# -eq 0 ]; then
        OWNER_MODE=false
    elif [ $# -eq 1 ] && [ "$1" = -dpg ]; then
        OWNER_MODE=true
    else
        fail "the only accepted argument is -dpg"
    fi
}

check_platform() {
    STEP="Checking the device"
    [ "$(current_user)" = judge ] || fail "run setup as judge, without sudo"
    [ "$(os_codename)" = "$SUPPORTED_OS" ] || fail "this setup requires Raspberry Pi OS Trixie"
    [ "$(os_architecture)" = arm64 ] || fail "this setup requires a 64-bit system"
    [ -r "$BASE_ID_FILE" ] && [ -n "$(head -n 1 "$BASE_ID_FILE")" ] \
        || fail "$BASE_ID_FILE is missing or empty. Start from an AeroJudge base image."
}

check_fresh() {
    STEP="Checking for an existing installation"
    local path
    for path in "$APP_DIR" "$VOLUME_DIR" "$JUDGE_HOME/.judge_last_release" "$BOOT_BACKUP"; do
        if [ -e "$path" ] || [ -L "$path" ]; then
            fail "$path already exists. Setup is for freshly flashed cards only. Reflash the base image."
        fi
    done
}

# verify_inputs DIRECTORY MANIFEST-DIGEST REQUIRED-FILE...
# An empty digest skips that comparison. Everything in the directory must be a
# listed regular file, so a forgotten or partly copied file cannot go unnoticed.
verify_inputs() {
    local dir=$1 digest=$2 name line odd
    shift 2
    local missing=() entry='^[0-9a-f]{64} [ *]([A-Za-z0-9][A-Za-z0-9._/-]*)$'
    local package='^packages/(volume/[^/]+/(volume_service[.]zip|package[.]json|SHA256SUMS)|figures/[^/]+/(figures[.]zip|package[.]json|SHA256SUMS))$'
    local -A listed=()

    for name in SHA256SUMS "$@"; do
        [ -f "$dir/$name" ] || missing+=("$dir/$name")
    done
    [ "${#missing[@]}" -eq 0 ] || fail "missing inputs: ${missing[*]}"
    [ -z "$digest" ] || [ "$(sha256_of "$dir/SHA256SUMS")" = "$digest" ] \
        || fail "$dir/SHA256SUMS changed after it was checked"

    while IFS= read -r line || [ -n "$line" ]; do
        [[ $line =~ $entry ]] || fail "$dir/SHA256SUMS has an unreadable line"
        name=${BASH_REMATCH[1]}
        [[ /$name/ != */../* && /$name/ != */./* && $name != *//* ]] || fail "$dir/SHA256SUMS has an unsafe path: $name"
        [ -z "${listed[$name]:-}" ] || fail "$dir/SHA256SUMS lists $name twice"
        if [[ " $* " != *" $name "* ]] && ! [[ ${dir##*/} = trixie && $name =~ $package ]]; then
            fail "$dir/SHA256SUMS lists an unexpected file: $name"
        fi
        listed[$name]=1
    done < "$dir/SHA256SUMS"
    for name in "$@"; do
        [ -n "${listed[$name]:-}" ] || fail "$dir/SHA256SUMS does not list $name"
    done

    odd=$(cd "$dir" && find . -mindepth 1 \( ! -type f ! -type d -o -type d -empty \)) || fail "could not read $dir"
    [ -z "$odd" ] || fail "$dir holds a link, special file or empty folder: $odd"
    while IFS= read -r name; do
        name=${name#./}
        [ "$name" = SHA256SUMS ] || [ -n "${listed[$name]:-}" ] || fail "$dir/$name is not listed in SHA256SUMS"
    done < <(cd "$dir" && find . -type f)

    (cd "$dir" && sha256sum --check --strict --quiet SHA256SUMS) || fail "a file in $dir does not match SHA256SUMS"
}

confirm_start() {
    STEP="Confirming the installation"
    echo "AeroJudge setup for a freshly flashed Trixie card."
    echo "Board: PCB $SUPPORTED_BOARD only. Do not run this on a device already in use."
    [ "$OWNER_MODE" = false ] || return 0
    local answer=""
    echo "Type CONFIRM to continue:"
    IFS= read -r answer || cancel "Nothing was changed."
    [ "$answer" = CONFIRM ] || cancel "Nothing was changed."
}

# Run by sudo as a fixed program. Its inputs arrive only as positional values and are never
# built into the code. judge can still change the original installer, so root runs only a
# private copy that matches the digest taken before the password was asked for.
BOOTSTRAP='
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077
setup=$1 digest=$2 app_digest=$3 trixie_digest=$4
shift 4
work=$(mktemp -d /var/tmp/aerojudge-setup.XXXXXXXX)
trap "rm -rf -- $work" EXIT
install -o root -g root -m 0700 -- "$setup" "$work/judge_setup.sh"
if [ "$(sha256sum < "$work/judge_setup.sh" | cut -d" " -f1)" != "$digest" ]; then
    echo "ERROR: the setup script changed after it was checked. Nothing was installed." >&2
    exit 1
fi
trap - EXIT
export AJ_APP_DIGEST=$app_digest AJ_TRIXIE_DIGEST=$trixie_digest
exec /bin/bash "$work/judge_setup.sh" "$@"
'

# -k ignores a remembered password, so this one request always asks for it.
elevate() { sudo -k /bin/bash -c "$BOOTSTRAP" aerojudge-setup "$@"; }

start_phase() {
    local setup setup_digest app_digest trixie_digest status=0
    check_platform
    check_fresh
    STEP="Checking the transferred files"
    verify_inputs "$JUDGE_HOME/judge-install" "" "${APP_INPUTS[@]}"
    verify_inputs "$JUDGE_HOME/trixie" "" "${TRIXIE_INPUTS[@]}"
    setup=$(realpath "${BASH_SOURCE[0]}")
    setup_digest=$(sha256_of "$setup")
    app_digest=$(sha256_of "$JUDGE_HOME/judge-install/SHA256SUMS")
    trixie_digest=$(sha256_of "$JUDGE_HOME/trixie/SHA256SUMS")
    confirm_start

    STEP="Authorizing administration"
    echo "Setup needs the judge login password once."
    elevate "$setup" "$setup_digest" "$app_digest" "$trixie_digest" "$@" || status=$?
    REPORTED=true
    if [ "$status" -ne 0 ]; then
        echo "Setup did not finish (status $status). The message above names the step. If there is none, the password step failed." >&2
    fi
    return "$status"
}

# ---- Prepare: board identity -------------------------------------------------

load_board_interface() {
    [ ! -e "$NVMEM" ] || return 0
    # Session only. The installed boot profile loads both after the reboot.
    dtparam i2c_arm=on || fail "could not enable I2C"
    dtoverlay i2c-rtc rv3028 || fail "could not load the RTC overlay"
    local wait
    for wait in 1 2 3 4 5; do
        [ ! -e "$NVMEM" ] || return 0
        sleep 1
    done
    fail "the board EEPROM did not appear. Is this a PCB $SUPPORTED_BOARD?"
}

# Sets IDENTITY_STATUS and IDENTITY. The tool's own messages include an EEPROM dump
# and maintenance commands, so they are not shown.
read_identity() {
    IDENTITY_STATUS=0
    IDENTITY=$(identity_tool read 2>/dev/null) || IDENTITY_STATUS=$?
}

ask_field() {
    local variable=$1 pattern=$2 prompt=$3 value=""
    while true; do
        echo "$prompt"
        IFS= read -r value || cancel "The board EEPROM was not changed."
        if [[ $value =~ $pattern ]]; then
            printf -v "$variable" '%s' "$value"
            return 0
        fi
        echo "Not accepted."
    done
}

provision_identity() {
    local mark revision serial expected answer="" status=0
    echo "This board has no identity record."
    ask_field mark '^[A-HJ-M][0-9]{2}$' "Build mark: month letter A to M without I, then two-digit year. Example: K26 is October 2026."
    ask_field revision "^${SUPPORTED_BOARD/./[.]}\$" "Board revision as printed on the PCB. Only $SUPPORTED_BOARD is supported."
    ask_field serial '^[A-Z0-9-]{1,8}$' "Serial: 1 to 8 uppercase letters, digits or hyphens. Example: DPG-110."
    expected="AJ1;$mark;$revision;$serial"

    echo "Record to write: $expected"
    echo "This is permanent. Write it to the board? [y/N]"
    IFS= read -r answer || true
    case "$answer" in
        [Yy]|[Yy][Ee][Ss]) ;;
        *) cancel "The board EEPROM was not changed." ;;
    esac

    read_identity
    [ "$IDENTITY_STATUS" -eq 2 ] || fail "the board no longer reads as blank (status $IDENTITY_STATUS). Nothing was written."
    printf '%s\n' "$mark" "$revision" "$serial" y | identity_tool write >/dev/null 2>&1 || status=$?
    [ "$status" -eq 0 ] || fail "the identity write failed (status $status). Do not retry. Inspect the board."
    # The tool also returns 0 when it finds another record already present.
    read_identity
    [ "$IDENTITY_STATUS" -eq 0 ] && [ "$IDENTITY" = "$expected" ] \
        || fail "the board does not hold the intended record. Do not retry. Inspect the board."
    note "Board identity written and read back."
}

check_identity() {
    step "Reading the board identity"
    load_board_interface
    read_identity
    if [ "$IDENTITY_STATUS" -eq 2 ]; then
        [ "$OWNER_MODE" = true ] || fail "this board has no identity record. The owner must provision it."
        provision_identity
    fi
    case "$IDENTITY_STATUS" in
        0) ;;
        3) fail "the board identity record is malformed or unsupported. It was not changed." ;;
        *) fail "the board EEPROM could not be read (status $IDENTITY_STATUS). It was not changed." ;;
    esac
    BOARD_REVISION=$(cut -d';' -f3 <<< "$IDENTITY")
    [ "$BOARD_REVISION" = "$SUPPORTED_BOARD" ] \
        || fail "board revision $BOARD_REVISION is not supported by this setup. The record was not changed."
    note "Board revision $BOARD_REVISION"
}

# ---- Prepare: boot files, clock and desktop checks ---------------------------

# stage_cmdline SOURCE DESTINATION
# Removes only the serial console, which would hold the Not Observed and Caller button pins.
stage_cmdline() {
    local source=$1 destination=$2 line token serial=0 screen=0 newline=""
    [ "$(wc -l < "$source")" -le 1 ] || fail "$source has more than one line"
    line=$(<"$source")
    [[ $line != *$'\n'* && -n $line ]] || fail "$source has unexpected contents"
    for token in $line; do
        case "$token" in
            console=serial0,115200) serial=$((serial + 1)) ;;
            console=tty1) screen=$((screen + 1)) ;;
            console=*) fail "$source requests an unexpected console: $token" ;;
        esac
    done
    [ "$screen" -eq 1 ] && [ "$serial" -le 1 ] || fail "$source has missing or repeated console settings"
    if [ "$serial" -eq 1 ]; then
        line=" $line "
        line=${line/ console=serial0,115200 / }
        line=${line# }
        line=${line% }
    fi
    [ -n "$(tail -c 1 "$source")" ] || newline=$'\n'
    printf '%s%s' "$line" "$newline" > "$destination"
}

check_boot_inputs() {
    step "Checking the boot files"
    [ "$(sha256_of "$WORK/trixie/$PROFILE")" = "$PROFILE_SHA256" ] \
        || fail "$PROFILE is not the approved profile for this setup"
    [ -f "$BOOT_DIR/config.txt" ] && [ -f "$BOOT_DIR/cmdline.txt" ] || fail "$BOOT_DIR is missing config.txt or cmdline.txt"
    local overlay
    for overlay in i2c-rtc hifiberry-dacplus vc4-kms-v3d disable-bt gpio-key gpio-shutdown gpio-poweroff; do
        [ -f "$BOOT_DIR/overlays/$overlay.dtbo" ] || fail "boot overlay $overlay is missing"
    done
    stage_cmdline "$BOOT_DIR/cmdline.txt" "$WORK/cmdline.txt"
}

check_clock_inputs() {
    step "Checking the clock"
    grep -qs '^rtc-rv3028' /sys/class/rtc/rtc*/name || fail "the RV-3028 clock was not found"
    # clock_setup.sh would purge it, and setup never removes a package.
    ! package_installed fake-hwclock || fail "the base image contains fake-hwclock. Correct the base image."
}

labwc_process() {
    local pids
    pids=$(pgrep -u judge -x labwc) || fail "the judge desktop is not running. Setup needs it to identify the desktop files."
    [[ $pids =~ ^[0-9]+$ ]] || fail "more than one labwc is running: $pids"
    echo "$pids"
}

# Prints the profile the running desktop manager uses.
desktop_profile() {
    local pid
    local -a arguments
    for pid in $(pgrep -u judge pcmanfm); do
        mapfile -d '' -t arguments < "/proc/$pid/cmdline"
        [[ " ${arguments[*]} " = *" --desktop "* ]] || continue
        profile_argument "${arguments[@]}"
        return 0
    done
    fail "no running PCManFM desktop was found"
}

# PCManFM uses the profile "default" when its command names none, as on the stock Trixie desktop.
profile_argument() {
    local argument previous="" profile=default
    for argument in "$@"; do
        case "$argument" in
            --profile=*) profile=${argument#--profile=} ;;
            *) [[ $previous != --profile && $previous != -p ]] || profile=$argument ;;
        esac
        previous=$argument
    done
    [[ $profile =~ ^[A-Za-z0-9_-]+$ ]] || fail "the desktop profile name is unusable: $*"
    echo "$profile"
}

# Prints every cursor name in a theme and the themes it inherits.
cursor_names() {
    python3 -I - "$1" <<'PY'
import re, sys
from pathlib import Path
roots = [Path('/usr/share/icons'), Path('/usr/share/pixmaps')]
names, seen, queue = set(), set(), [sys.argv[1]]
while queue:
    theme = queue.pop()
    if theme in seen or not re.fullmatch(r'[\w .+-]+', theme):
        continue
    seen.add(theme)
    for root in roots:
        names.update(p.name for p in (root / theme / 'cursors').glob('*'))
        index = root / theme / 'index.theme'
        if index.is_file():
            for line in index.read_text(errors='replace').splitlines():
                key, _, value = line.partition('=')
                if key.strip() == 'Inherits':
                    queue += [t.strip() for t in re.split('[,;]', value) if t.strip()]
print('\n'.join(sorted(names)))
PY
}

# edit_labwc_config FILE SYSTEM-FILE TOUCH-SCREEN [write]
# FILE is judge's own file, which a fresh card does not have yet. labwc uses its entries over
# those in SYSTEM-FILE, where Raspberry Pi OS maps the touch screens it knows.
# Without "write" it only checks that this touch screen is mapped as expected.
edit_labwc_config() {
    as_judge python3 -I - "$@" <<'PY'
import os, sys
import xml.etree.ElementTree as ET
path, system_path, screen = sys.argv[1:4]
def load(name):
    return ET.parse(name, ET.XMLParser(target=ET.TreeBuilder(insert_comments=True)))
def entries(root):
    return [t for t in root.iter() if isinstance(t.tag, str) and t.tag.rpartition('}')[2] == 'touch'
            and t.get('deviceName', '').lower() == screen.lower()]
system_root = load(system_path).getroot()
tree = load(path) if os.path.exists(path) else ET.ElementTree(ET.Element(system_root.tag))
root = tree.getroot()
space = root.tag[1:].partition('}')[0] if root.tag.startswith('{') else ''
tag = lambda name: '{%s}%s' % (space, name) if space else name
own = entries(root)
active = own or entries(system_root)
if not active or active[-1].get('mapToOutput') != 'DSI-1':
    sys.exit('touch screen "%s" is not mapped to DSI-1 in %s or %s' % (screen, path, system_path))
if len(sys.argv) == 4:
    sys.exit(0)
# Real touch events, so two-finger gestures reach Chromium and are not turned into mouse clicks.
touch = own[-1] if own else ET.SubElement(root, tag('touch'), deviceName=screen, mapToOutput='DSI-1')
touch.set('mouseEmulation', 'no')
keyboard = root.find(tag('keyboard'))
if keyboard is None:
    keyboard = ET.SubElement(root, tag('keyboard'))
repeat = keyboard.find(tag('repeatRate'))
if repeat is None:
    repeat = ET.SubElement(keyboard, tag('repeatRate'))
repeat.text = '0'
# "None" clears the system binding that opens the desktop's shutdown menu.
for bind in keyboard.findall(tag('keybind')):
    if bind.get('key') == 'XF86PowerOff':
        keyboard.remove(bind)
bind = ET.SubElement(keyboard, tag('keybind'), key='XF86PowerOff')
ET.SubElement(bind, tag('action'), name='None')
if space:
    ET.register_namespace('', space)
tree.write(path, encoding='UTF-8', xml_declaration=True)
PY
}

check_desktop_inputs() {
    step "Checking the desktop files"
    local pid arguments path
    # A failure inside $( ) has already been explained, so only stop here.
    pid=$(labwc_process) || { REPORTED=true; exit 1; }
    arguments=$(tr '\0' ' ' < "/proc/$pid/cmdline")
    # With -m, labwc merges judge's files over the system ones, so they stay in effect.
    [[ " $arguments " = *" -m "* || " $arguments " = *" --merge-config "* ]] \
        || fail "labwc does not merge user and system files: $arguments"

    DESKTOP_PROFILE=$(desktop_profile) || { REPORTED=true; exit 1; }
    # PCManFM prefers a file named after the display, which exists only after icons were moved.
    DESKTOP_FILE=$JUDGE_HOME/.config/pcmanfm/$DESKTOP_PROFILE/desktop-items-DSI-1.conf
    [ -f "$DESKTOP_FILE" ] || DESKTOP_FILE=$JUDGE_HOME/.config/pcmanfm/$DESKTOP_PROFILE/desktop-items-0.conf
    DESKTOP_SEED=/etc/xdg/pcmanfm/$DESKTOP_PROFILE/desktop-items-0.conf
    [ -f "$DESKTOP_FILE" ] || [ -f "$DESKTOP_SEED" ] || fail "neither $DESKTOP_FILE nor $DESKTOP_SEED exists"

    path=$JUDGE_HOME/.config/labwc/rc.xml
    TOUCH_SCREEN=$(sed -n 's/^N: Name="\(.*ft5x06.*\)"$/\1/p' /proc/bus/input/devices)
    [ -n "$TOUCH_SCREEN" ] && [ "$(wc -l <<< "$TOUCH_SCREEN")" -eq 1 ] || fail "expected one ft5x06 touch screen, found: ${TOUCH_SCREEN:-none}"
    edit_labwc_config "$path" "$LABWC_SYSTEM_CONFIG" "$TOUCH_SCREEN" || fail "the touch screen mapping is not the expected one"
    [ -f /etc/xdg/autostart/pwrkey.desktop ] || fail "/etc/xdg/autostart/pwrkey.desktop is missing. Find what now holds the power key."

    STOCK_CURSOR_THEME=$(tr '\0' '\n' < "/proc/$pid/environ" | sed -n 's/^XCURSOR_THEME=//p')
    STOCK_CURSOR_THEME=${STOCK_CURSOR_THEME:-default}
    cursor_names "$STOCK_CURSOR_THEME" > "$WORK/cursor-names"
    [ -s "$WORK/cursor-names" ] && [ -n "$(<"$WORK/cursor-names")" ] || fail "cursor theme $STOCK_CURSOR_THEME has no cursors"

    note "Desktop profile $DESKTOP_PROFILE, file $DESKTOP_FILE"
    note "Desktop start: $(grep -Hn pcmanfm /etc/xdg/labwc/autostart || echo 'not in /etc/xdg/labwc/autostart')"
    note "Touch screen: $TOUCH_SCREEN"
    note "Key bindings: $path merged over $LABWC_SYSTEM_CONFIG"
    note "Previous cursor theme: $STOCK_CURSOR_THEME"
}

# ---- Prepare: release packages -----------------------------------------------

# check_metadata COMPONENT DIRECTORY TAG ZIP OS BOARD
# 0: accepted. 10: valid, but made for another OS or board. Anything else: not trustworthy.
# Figures pass empty OS and BOARD, because they have no hardware limits.
check_metadata() {
    python3 -I - "$@" <<'PY'
import hashlib, json, re, sys
from pathlib import Path
component, folder, tag, archive, os_name, board = sys.argv[1:]
folder = Path(folder)
sums = {}
for line in (folder / 'SHA256SUMS').read_text().splitlines():
    match = re.fullmatch(r'([0-9a-f]{64}) [ *](\S+)', line)
    if not match or match[2] in sums:
        sys.exit('SHA256SUMS is unreadable')
    sums[match[2]] = match[1]
if set(sums) != {archive, 'package.json'}:
    sys.exit('SHA256SUMS does not list exactly %s and package.json' % archive)
data = (folder / 'package.json').read_bytes()
if hashlib.sha256(data).hexdigest() != sums['package.json']:
    sys.exit('package.json does not match SHA256SUMS')
try:
    package = json.loads(data)
except ValueError:
    sys.exit('package.json is not valid JSON')
if not isinstance(package, dict) or package.get('component') != component:
    sys.exit('package.json is for another component')
if 'v%s' % package.get('version') != tag:
    sys.exit('package.json version does not match %s' % tag)
if package.get('schema_version') != (2 if os_name else 1):
    sys.exit('package.json schema is not supported')
if os_name:
    for key in ('supported_os', 'supported_board_revisions'):
        value = package.get(key)
        if not isinstance(value, list) or not value or not all(isinstance(v, str) and v for v in value):
            sys.exit('package.json has no usable %s list' % key)
    if os_name not in package['supported_os'] or board not in package['supported_board_revisions']:
        sys.exit(10)
PY
}

# check_archive DIRECTORY ZIP ROOT [REQUIRED-MEMBER...]
# With members given, the archive must hold exactly those files.
check_archive() {
    python3 -I - "$@" <<'PY'
import hashlib, stat, sys, zipfile
from pathlib import Path
folder, name, root = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
members = set(sys.argv[4:])
digest = hashlib.sha256((folder / name).read_bytes()).hexdigest()
if digest not in [line.split()[0] for line in (folder / 'SHA256SUMS').read_text().splitlines() if line.endswith(name)]:
    sys.exit('%s does not match SHA256SUMS' % name)
try:
    archive = zipfile.ZipFile(folder / name)
except zipfile.BadZipFile:
    sys.exit('%s is not a readable ZIP' % name)
seen, files = set(), set()
for item in archive.infolist():
    # orig_filename still shows a backslash or NUL that Python would tidy away.
    path = item.orig_filename.rstrip('/')
    parts = path.split('/')
    if '\\' in path or '\0' in path or parts[0] != root or any(p in ('', '.', '..') for p in parts):
        sys.exit('unsafe or unexpected path in %s: %r' % (name, path))
    if path in seen:
        sys.exit('duplicate path in %s: %s' % (name, path))
    seen.add(path)
    kind = stat.S_IFMT(item.external_attr >> 16)
    if kind not in (0, stat.S_IFREG, stat.S_IFDIR):
        sys.exit('link or special file in %s: %s' % (name, path))
    if not item.is_dir():
        files.add('/'.join(parts[1:]))
if members and files != members:
    sys.exit('%s has missing or unexpected files: %s' % (name, ' '.join(sorted(files ^ members))))
if 'package.json' not in files or archive.read(root + '/package.json') != (folder / 'package.json').read_bytes():
    sys.exit('package.json inside %s differs from the separate copy' % name)
if archive.testzip():
    sys.exit('%s has a damaged file' % name)
PY
}

# read_releases FILE ASSET...
# Prints "tag url url ..." for each stable release in a GitHub release or release list.
read_releases() {
    as_judge python3 -I - "$@" <<'PY'
import json, re, sys
data = json.load(open(sys.argv[1], encoding='utf-8'))
for release in data if isinstance(data, list) else [data]:
    tag = release['tag_name']
    if release['draft'] or release['prerelease'] or not re.fullmatch(r'v(0|[1-9]\d*)\.(0|[1-9]\d*)', tag):
        continue
    urls = {asset['name']: asset['browser_download_url'] for asset in release['assets']}
    print(tag, *(urls.get(name, '-') for name in sys.argv[2:]))
PY
}

# list_packages KIND ZIP URL
# Writes "tag source source source" lines to $WORK/KIND.list. A source is a local file or
# an address. Transferred packages, when present, are the only candidates.
list_packages() {
    local kind=$1 archive=$2 url=$3 local_dir=$WORK/trixie/packages/$1 list=$WORK/$1.list
    local dir tag page=0 next name
    : > "$list"
    if [ -d "$local_dir" ]; then
        for dir in "$local_dir"/*; do
            tag=${dir##*/}
            [[ $tag =~ ^v(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$ ]] || fail "transferred $kind package folder has an invalid name: $tag"
            for name in package.json SHA256SUMS "$archive"; do
                [ -f "$dir/$name" ] || fail "transferred $kind package $tag is missing $name"
            done
            echo "$tag $dir/package.json $dir/SHA256SUMS $dir/$archive" >> "$list"
        done
        note "Using the transferred $kind packages"
        return 0
    fi
    while [ -n "$url" ]; do
        page=$((page + 1))
        fetch "$url" "$DOWNLOADS/$kind-$page.json" "$DOWNLOADS/$kind-$page.headers" \
            || fail "could not fetch the $kind release list"
        read_releases "$DOWNLOADS/$kind-$page.json" package.json SHA256SUMS "$archive" >> "$list" \
            || fail "the $kind release list is unreadable"
        next=$(sed -nE 's/^[Ll]ink:.*<([^>]*)>; *rel="next".*/\1/p' "$DOWNLOADS/$kind-$page.headers")
        [[ -z $next || $next = https://api.github.com/* ]] || fail "the $kind release list has an unexpected next page"
        url=$next
    done
}

# get_package_file KIND TAG SOURCE NAME
get_package_file() {
    local kind=$1 tag=$2 source=$3 name=$4 target=$DOWNLOADS/$1/$2/$4
    as_judge mkdir -p "$DOWNLOADS/$kind/$tag"
    case "$source" in
        "$WORK"/*) as_judge tee "$target" < "$source" >/dev/null || fail "could not copy $kind $tag $name" ;;
        https://*) fetch "$source" "$target" "$DOWNLOADS/headers" || fail "could not download $kind $tag $name" ;;
        *) fail "$kind release $tag does not publish $name" ;;
    esac
}

# Copies a checked package into root's directory and checks the copy, because judge could
# have changed the original in between.
protect_package() {
    local kind=$1 component=$2 tag=$3 archive=$4 root=$5 os_name=$6 board=$7 name
    shift 7
    local from=$DOWNLOADS/$kind/$tag to=$WORK/$kind
    as_judge_check check_archive "$from" "$archive" "$root" "$@" || fail "$kind $tag was rejected"
    mkdir "$to"
    for name in package.json SHA256SUMS "$archive"; do
        cp -- "$from/$name" "$to/$name" || fail "could not stage $kind $tag"
    done
    check_metadata "$component" "$to" "$tag" "$archive" "$os_name" "$board" || fail "$kind $tag changed while being staged"
    (cd "$to" && sha256sum --check --strict --quiet SHA256SUMS) || fail "$kind $tag changed while being staged"
    note "Selected $kind $tag, $archive SHA-256 $(sha256_of "$to/$archive")"
}

# Runs one of the check functions above as judge.
as_judge_check() {
    as_judge bash -c "$(declare -f "$1"); \"\$@\"" check "$@"
}

select_volume() {
    step "Selecting the volume package"
    local tag metadata sums archive status selected=""
    list_packages volume volume_service.zip "$VOLUME_RELEASES_URL"
    while read -r tag metadata sums archive <&3; do
        # Generations 1 and 2 predate the OS declaration and are for Bullseye.
        case "$tag" in v0.*|v1.*|v2.*) continue ;; esac
        get_package_file volume "$tag" "$metadata" package.json
        get_package_file volume "$tag" "$sums" SHA256SUMS
        status=0
        as_judge_check check_metadata device-volume-svc "$DOWNLOADS/volume/$tag" "$tag" volume_service.zip \
            "$SUPPORTED_OS" "$BOARD_REVISION" || status=$?
        case "$status" in
            0) selected=$tag; break ;;
            10) note "Volume $tag is for another OS or board" ;;
            *) fail "volume $tag has metadata that cannot be trusted. An older release was not used in its place." ;;
        esac
    done 3< <(sort -t. -k1.2,1nr -k2,2nr "$WORK/volume.list")
    [ -n "$selected" ] || fail "no volume release supports $SUPPORTED_OS on board $BOARD_REVISION"
    get_package_file volume "$tag" "$archive" volume_service.zip
    protect_package volume device-volume-svc "$tag" volume_service.zip volume_service \
        "$SUPPORTED_OS" "$BOARD_REVISION" "${VOLUME_MEMBERS[@]}"
}

select_figures() {
    step "Selecting the figures package"
    local tag metadata sums archive
    list_packages figures figures.zip "$FIGURES_RELEASE_URL"
    [ "$(wc -l < "$WORK/figures.list")" -eq 1 ] || fail "exactly one stable figures package is required"
    read -r tag metadata sums archive < "$WORK/figures.list"
    get_package_file figures "$tag" "$metadata" package.json
    get_package_file figures "$tag" "$sums" SHA256SUMS
    get_package_file figures "$tag" "$archive" figures.zip
    as_judge_check check_metadata device-figures-pkg "$DOWNLOADS/figures/$tag" "$tag" figures.zip "" "" \
        || fail "figures $tag was rejected"
    protect_package figures device-figures-pkg "$tag" figures.zip figures "" ""
}

# ---- Prepare: Linux packages -------------------------------------------------

# The same request downloads during preparation and installs, without downloading, later.
request_packages() {
    apt_get -y --no-install-recommends "$@" install "${PACKAGES[@]}"
}

prepare_linux_packages() {
    step "Preparing Linux packages"
    local tool package
    for tool in curl sudo runuser sha256sum python3 pgrep; do
        command -v "$tool" >/dev/null || fail "the base image is missing $tool"
    done
    PACKAGES=()
    for package in "${RUNTIME_PACKAGES[@]}"; do
        package_installed "$package" || PACKAGES+=("$package")
    done
    note "Linux packages to add: ${PACKAGES[*]:-none}"
    [ "${#PACKAGES[@]}" -gt 0 ] || return 0
    apt_get -o APT::Update::Error-Mode=any update || fail "could not refresh the package lists"
    request_packages --download-only || fail "could not download the Linux packages"
}

# ---- Install -----------------------------------------------------------------

backup_boot_files() {
    step "Backing up the boot files"
    mkdir "$BOOT_BACKUP" || fail "could not create $BOOT_BACKUP"
    local file
    for file in config.txt cmdline.txt; do
        cp -- "$BOOT_DIR/$file" "$BOOT_BACKUP/$file" && cmp "$BOOT_DIR/$file" "$BOOT_BACKUP/$file" \
            || fail "the backup of $file does not match"
    done
    sync
}

install_linux_packages() {
    step "Installing Linux packages"
    [ "${#PACKAGES[@]}" -gt 0 ] || return 0
    local hook=$WORK/trixie/check-packages.sh
    chmod 0700 "$hook"
    request_packages --no-download -o "DPkg::Pre-Install-Pkgs::=$hook" -o "DPkg::Tools::Options::$hook::Version=2" 2>&1 \
        | tee "$WORK/apt.log" || {
            record "$(grep '^Package check:' "$WORK/apt.log")"
            fail "the Linux packages were not installed"
        }
    record "$(grep '^Package check:' "$WORK/apt.log")"
    local package
    for package in "${PACKAGES[@]}"; do
        package_installed "$package" || fail "$package is not installed"
        record "Added $(dpkg-query -W "$package")"
    done
}

install_boot_files() {
    step "Installing the boot profile"
    # Both new files are complete on the boot partition before either one is swapped in.
    cp -- "$WORK/trixie/$PROFILE" "$BOOT_DIR/config.txt.new" && cp -- "$WORK/cmdline.txt" "$BOOT_DIR/cmdline.txt.new" \
        || fail "could not write the boot files"
    sync
    cmp "$WORK/trixie/$PROFILE" "$BOOT_DIR/config.txt.new" && cmp "$WORK/cmdline.txt" "$BOOT_DIR/cmdline.txt.new" \
        || fail "the new boot files do not match"
    mv -f -- "$BOOT_DIR/config.txt.new" "$BOOT_DIR/config.txt" && mv -f -- "$BOOT_DIR/cmdline.txt.new" "$BOOT_DIR/cmdline.txt" \
        || fail "only part of the boot profile was installed"
    sync
}

install_application() {
    step "Installing the application"
    local from=$WORK/judge-install
    install -d -o judge -g judge -m 0755 "$APP_DIR" "$APP_DIR/bin" \
        && install -o judge -g judge -m 0644 "$from/judge.jar" "$APP_DIR/bin/judge.jar" \
        && install -o judge -g judge -m 0755 "$from/judge.sh" "$from/kiosk.sh" "$APP_DIR/bin/" \
        && install -o root -g root -m 0644 "$from/judge.service" /etc/systemd/system/judge.service \
        && install -o root -g root -m 0644 "$from/kiosk.service" /etc/systemd/user/kiosk.service \
        || fail "the application files were not installed"
}

install_figures() {
    step "Installing the figures"
    unzip -q "$WORK/figures/figures.zip" -d "$WORK/figures" || fail "could not extract the figures"
    mv -- "$WORK/figures/figures" "$APP_DIR/figures" \
        && find "$APP_DIR/figures" -type d -exec chmod 0755 {} + \
        && find "$APP_DIR/figures" -type f -exec chmod 0644 {} + \
        && chown -R judge:judge "$APP_DIR/figures" \
        || fail "the figures were not installed"
}

install_volume() {
    step "Installing the volume service"
    unzip -q "$WORK/volume/volume_service.zip" -d "$WORK/volume" || fail "could not extract the volume package"
    local from=$WORK/volume/volume_service
    install -d -o root -g root -m 0755 "$VOLUME_DIR" \
        && install -o root -g root -m 0755 "$from/volume.py" "$VOLUME_DIR/" \
        && install -o root -g root -m 0644 "$from/tone-up.wav" "$from/tone-down.wav" "$from/package.json" "$VOLUME_DIR/" \
        && install -o root -g root -m 0755 "$from/audio_hardware.sh" "$AUDIO_HELPER" \
        && install -o root -g root -m 0644 "$from/audio-hardware.service" "$from/volume.service" /etc/systemd/system/ \
        || fail "the volume service was not installed"
}

install_clock() {
    step "Applying the clock policy"
    bash "$WORK/trixie/clock_setup.sh" --staged "$WORK/trixie" || fail "the clock policy was not applied"
}

# set_ini FILE SECTION KEY=VALUE...   Changes only those keys.
set_ini() {
    as_judge python3 -I - "$@" <<'PY'
import sys
from pathlib import Path
path, section, wanted = Path(sys.argv[1]), '[%s]' % sys.argv[2], dict(a.split('=', 1) for a in sys.argv[3:])
lines = path.read_text(encoding='utf-8').splitlines() if path.exists() else []
if section not in [line.strip() for line in lines]:
    lines += [section]
result, inside = [], False
for line in lines:
    if line.strip().startswith('['):
        inside = line.strip() == section
        result.append(line)
        if inside:
            result += ['%s=%s' % item for item in wanted.items()]
    elif not (inside and line.partition('=')[0].strip() in wanted):
        result.append(line)
path.write_text('\n'.join(result) + '\n', encoding='utf-8')
PY
}

# set_lines FILE PREFIX LINE...   Replaces lines that start with PREFIX, then adds LINEs at the end.
set_lines() {
    as_judge python3 -I - "$@" <<'PY'
import sys
from pathlib import Path
path, prefix, wanted = Path(sys.argv[1]), sys.argv[2], sys.argv[3:]
lines = path.read_text(encoding='utf-8').splitlines() if path.exists() else []
lines = [line for line in lines if not line.startswith(prefix) and line not in wanted]
path.write_text('\n'.join(lines + wanted) + '\n', encoding='utf-8')
PY
}

install_desktop() {
    step "Configuring the desktop"
    local config=$JUDGE_HOME/.config from=$WORK/trixie name

    install -d -o root -g root -m 0755 "$CURSOR_DIR" "$CURSOR_DIR/cursors" || fail "could not create the cursor theme"
    { cat "$WORK/cursor-names"; printf '%s\n' left_ptr default pointer hand2; } | sort -u > "$WORK/all-cursor-names"
    while IFS= read -r name; do
        install -o root -g root -m 0644 "$from/assets/AeroJudgeBlank/cursors/left_ptr" "$CURSOR_DIR/cursors/$name" \
            || fail "could not install cursor $name"
    done < "$WORK/all-cursor-names"

    install -o root -g root -m 0644 "$from/aerojudge-blanking.service" /etc/systemd/user/aerojudge-blanking.service \
        && install -o judge -g judge -m 0644 "$from/assets/ajdesktop.png" "$JUDGE_HOME/ajdesktop.png" \
        && as_judge mkdir -p "${DESKTOP_FILE%/*}" "$config/labwc" "$config/autostart" "$config/gtk-3.0" \
        || fail "could not install the desktop files"

    [ -f "$DESKTOP_FILE" ] || as_judge cp -- "$DESKTOP_SEED" "$DESKTOP_FILE" || fail "could not copy $DESKTOP_SEED"
    set_ini "$DESKTOP_FILE" '*' "wallpaper=$JUDGE_HOME/ajdesktop.png" wallpaper_mode=stretch show_trash=0 \
        && set_ini "$config/gtk-3.0/settings.ini" Settings "gtk-cursor-theme-name=$CURSOR_THEME" \
        && set_ini "$config/autostart/pwrkey.desktop" 'Desktop Entry' Type=Application Hidden=true \
        && edit_labwc_config "$config/labwc/rc.xml" "$LABWC_SYSTEM_CONFIG" "$TOUCH_SCREEN" write \
        && set_lines "$config/labwc/environment" XCURSOR_THEME= "XCURSOR_THEME=$CURSOR_THEME" \
        && set_lines "$config/labwc/autostart" '# AeroJudge' \
            '# AeroJudge: give the user services this session, then start the idle timer and the kiosk.' \
            'systemctl --user import-environment LABWC_PID WAYLAND_DISPLAY XCURSOR_THEME' \
            'systemctl --user --no-block restart aerojudge-blanking.service' \
            'systemctl --user --no-block restart kiosk.service' \
        && as_judge chmod 0644 "$DESKTOP_FILE" "$config/gtk-3.0/settings.ini" "$config/autostart/pwrkey.desktop" \
            "$config/labwc/rc.xml" "$config/labwc/environment" \
        && as_judge chmod 0755 "$config/labwc/autostart" \
        || fail "the desktop settings were not applied"
}

enable_services() {
    step "Enabling the services"
    systemctl daemon-reload && systemctl enable judge.service audio-hardware.service volume.service \
        || fail "the services were not enabled"
    in_session systemctl --user daemon-reload || fail "judge's service manager did not reload"
}

# ---- Validate ----------------------------------------------------------------

# check_file SOURCE INSTALLED OWNER MODE
check_file() {
    cmp -s "$1" "$2" || fail "$2 does not match its source"
    [ "$(stat -c '%U:%G %a' "$2")" = "$3:$3 $4" ] || fail "$2 has the wrong owner or mode"
}

validate_install() {
    step "Validating the installation"
    local app=$WORK/judge-install volume=$WORK/volume/volume_service trixie=$WORK/trixie units=/etc/systemd/system
    local name problems outputs display

    check_file "$app/judge.jar" "$APP_DIR/bin/judge.jar" judge 644
    check_file "$app/judge.sh" "$APP_DIR/bin/judge.sh" judge 755
    check_file "$app/kiosk.sh" "$APP_DIR/bin/kiosk.sh" judge 755
    check_file "$app/judge.service" "$units/judge.service" root 644
    check_file "$app/kiosk.service" /etc/systemd/user/kiosk.service root 644
    check_file "$trixie/aerojudge-blanking.service" /etc/systemd/user/aerojudge-blanking.service root 644
    check_file "$volume/volume.py" "$VOLUME_DIR/volume.py" root 755
    for name in tone-up.wav tone-down.wav package.json; do
        check_file "$volume/$name" "$VOLUME_DIR/$name" root 644
    done
    check_file "$volume/audio_hardware.sh" "$AUDIO_HELPER" root 755
    check_file "$volume/audio-hardware.service" "$units/audio-hardware.service" root 644
    check_file "$volume/volume.service" "$units/volume.service" root 644
    check_file "$trixie/device_clock.py" "$CLOCK_HELPER" root 755
    check_file "$trixie/assets/ajdesktop.png" "$JUDGE_HOME/ajdesktop.png" judge 644

    problems=$(find "$APP_DIR" \( ! -user judge -o ! -group judge -o -type d ! -perm 0755 \) -print -quit
        find "$APP_DIR/figures" -type f ! -perm 0644 -print -quit)
    [ -z "$problems" ] || fail "$problems has the wrong owner or mode"
    cmp "$WORK/figures/package.json" "$APP_DIR/figures/package.json" || fail "the installed figures version is wrong"

    systemd-analyze verify "$units/judge.service" "$units/audio-hardware.service" "$units/volume.service" \
        || fail "a system service file is invalid"
    in_session systemd-analyze --user verify /etc/systemd/user/kiosk.service /etc/systemd/user/aerojudge-blanking.service \
        || fail "a user service file is invalid"
    for name in judge.service audio-hardware.service volume.service; do
        [ "$(systemctl is-enabled "$name")" = enabled ] || fail "$name is not enabled"
    done

    bash -n "$AUDIO_HELPER" && python3 -I -c 'import evdev; compile(open("/var/opt/volume_service/volume.py").read(), "volume.py", "exec")' \
        || fail "the volume service cannot run"
    outputs=$(in_session aplay -L) && grep -qx pulse <<< "$outputs" || fail "the pulse sound device is missing, so wheel tones cannot play"
    for name in pinctrl swayidle wlopm; do
        [ -x "/usr/bin/$name" ] || fail "/usr/bin/$name is missing"
    done
    display=$(in_session systemctl --user show-environment | sed -n 's/^WAYLAND_DISPLAY=//p')
    outputs=$(in_session env WAYLAND_DISPLAY="$display" wlopm) || fail "wlopm could not read the display"
    grep -q '^DSI-1 ' <<< "$outputs" || fail "display DSI-1 was not found: $outputs"

    outputs=$(apt-mark showhold)
    for name in "${LOCKED_PACKAGES[@]}"; do
        grep -qx "$name" <<< "$outputs" || fail "$name is no longer locked"
        record "Locked $(dpkg-query -W "$name")"
    done

    visudo -cf /etc/sudoers >/dev/null || fail "the sudo policy is invalid"
    case "$(as_judge sudo -n "$CLOCK_HELPER" status)" in
        valid|invalid) ;;
        *) fail "judge cannot read the clock status" ;;
    esac
    ! as_judge sudo -k -n /usr/bin/id -u >/dev/null 2>&1 || fail "judge can administer the device without a password"

    cmp "$trixie/$PROFILE" "$BOOT_DIR/config.txt" && cmp "$WORK/cmdline.txt" "$BOOT_DIR/cmdline.txt" \
        || fail "the installed boot files do not match"

    note "Application $(unzip -p "$APP_DIR/bin/judge.jar" META-INF/MANIFEST.MF | tr -d '\r' | sed -n 's/^Implementation-Version: //p')"
    record "judge.jar SHA-256 $(sha256_of "$APP_DIR/bin/judge.jar")"
    record "Boot profile SHA-256 $PROFILE_SHA256"
    note "Installation validated. Checks after the reboot are still required."
}

finish() {
    rm -f -- "$JUDGE_HOME/build_aerojudge.sh" "$JUDGE_HOME/judge_setup.sh"
    PHASE=finished
    step "Setup complete"
    echo "Setup log: $LOG_FILE"
    note "Restarting now to start the hardware, services and kiosk. This connection will close."
    # The shutdown also stops this script, which must not be recorded as a failure.
    trap '' INT TERM HUP
    systemctl reboot || fail "the restart did not begin. Setup itself is complete. Run: sudo reboot"
}

# ---- Protected phase: runs as root from the private copy ---------------------

check_protected() {
    STEP="Checking the protected copy"
    local dir digest='^[0-9a-f]{64}$'
    dir=$(dirname "$(realpath "${BASH_SOURCE[0]}")")
    if [[ ${SUDO_USER:-} != judge || $dir != /var/tmp/aerojudge-setup.* || $(stat -c '%u %a' "$dir") != "0 700"
        || ! ${AJ_APP_DIGEST:-} =~ $digest || ! ${AJ_TRIXIE_DIGEST:-} =~ $digest ]]; then
        fail "run setup as judge, without sudo"
    fi
    WORK=$dir
}

open_log() {
    touch "$LOG_FILE" && chown root:root "$LOG_FILE" && chmod 0640 "$LOG_FILE" || fail "could not open $LOG_FILE"
    LOGGING=true
    record "Setup started, base image $(head -n 1 "$BASE_ID_FILE"), owner mode $OWNER_MODE"
}

copy_inputs() {
    step "Copying the checked files"
    cp -dR --no-preserve=ownership,mode -- "$JUDGE_HOME/judge-install" "$JUDGE_HOME/trixie" "$WORK/" \
        || fail "could not copy the transferred files"
    verify_inputs "$WORK/judge-install" "$AJ_APP_DIGEST" "${APP_INPUTS[@]}"
    verify_inputs "$WORK/trixie" "$AJ_TRIXIE_DIGEST" "${TRIXIE_INPUTS[@]}"
    bash -n "$WORK/judge-install/judge.sh" && bash -n "$WORK/judge-install/kiosk.sh" || fail "a launcher has invalid syntax"
    DOWNLOADS=$(as_judge mktemp -d /var/tmp/aerojudge-download.XXXXXXXX) || fail "could not create the download folder"
}

prepare() {
    PHASE=prepare
    copy_inputs
    check_identity
    check_boot_inputs
    check_clock_inputs
    check_desktop_inputs
    select_volume
    select_figures
    prepare_linux_packages
}

install_all() {
    PHASE=install
    backup_boot_files
    install_linux_packages
    install_boot_files
    install_application
    install_figures
    install_volume
    install_clock
    install_desktop
    enable_services
    validate_install
}

run_protected() {
    prepare
    install_all
    finish
}

main() {
    trap on_exit EXIT
    trap 'fail "interrupted"' INT TERM HUP
    parse_arguments "$@"
    if [ "$(id -u)" -ne 0 ]; then
        start_phase "$@"
        return
    fi
    check_protected
    cd /
    umask 022
    open_log
    run_protected
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -Eeuo pipefail
    main "$@"
fi

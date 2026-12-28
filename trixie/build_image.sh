#!/bin/bash
#
# Builds the reusable AeroJudge Trixie base image, offline, on a builder Raspberry Pi.
#
# The image holds the stock OS, locked Java and Chromium, first-boot settings and the
# setup launcher. It holds no AeroJudge application, figures, sound service or board profile.
# Its only board settings keep the amplifier off and make the power control work before setup.
#
# Copy this file and build_aerojudge.sh to a private folder on the builder that is not
# in a Git working tree. Fill in the five values below in that copy only, then:
#   chmod 700 build_image.sh && sudo ./build_image.sh
# Never copy the filled-in file back, transfer it or share it.
# See README.md for the whole procedure.

set +x      # never trace: the values below include passwords
export LC_ALL=C

USB_DIR='FILL-IN'           # mounted USB folder holding the source files, for example /media/builder/AJ
IMAGE_ID='FILL-IN'          # AJ-TRIXIE-YYYY-MM-DD, with -2, -3 and so on for more images that day
JUDGE_PASSWORD='FILL-IN'    # login password for judge
WIFI_NAME='FILL-IN'
WIFI_PASSWORD='FILL-IN'

STOCK_IMAGE=raspios-trixie-arm64-desktop-2026-12-24.img.xz
STOCK_SHA256=c41ddb690dc64454da76f1f2bd0995f193009a237b2e778251926c5c9b1ebe29
PACKAGE_FOLDER=trixie-packages
JAVA_VERSION='25.0.5.1+2-1~deb13u1'
CHROMIUM_VERSION='1:156.0.8078.159-1~deb13u1+rpt1'

# Everything in the package folder. "base" goes into the image. "keep" stays available for setup or diagnosis.
PACKAGES="
base chromium $CHROMIUM_VERSION
base chromium-common $CHROMIUM_VERSION
base chromium-l10n $CHROMIUM_VERSION
base libminizip1t64 1:1.3.dfsg+really1.3.1-1+deb13u1
base notification-daemon 3.20.0-5
base upower 1.90.9-1
base libupower-glib3 1.90.9-1
base openjdk-25-jdk $JAVA_VERSION
base openjdk-25-jdk-headless $JAVA_VERSION
base openjdk-25-jre $JAVA_VERSION
base openjdk-25-jre-headless $JAVA_VERSION
base java-common 0.76
base ca-certificates-java 20240118
base libatk-wrapper-java 0.40.0-3
base libatk-wrapper-java-jni 0.40.0-3+b3
base x11-utils 7.7+7
base libxxf86dga1 2:1.1.5-1+b3
base luit 2.0.20240910-1+b1
keep evtest 1:1.35-1+b1
keep evemu-tools 2.7.0-4+b1
keep libevemu3t64 2.7.0-4+b1
keep libasound2-plugins 1.2.12-2+b1
keep pulseaudio-utils 17.0+dfsg1-2+rpt1
keep libpulsedsp 17.0+dfsg1-2+rpt1
keep python3-evdev 1.9.1-1
keep util-linux-extra 2.41.5-0+deb13u1
"
LOCKED_PACKAGES=(openjdk-25-jdk openjdk-25-jdk-headless openjdk-25-jre openjdk-25-jre-headless
    chromium chromium-common chromium-l10n)

GROWTH=$((2 * 1024 * 1024 * 1024))      # room in the image for the added packages
MARGIN=$((512 * 1024 * 1024))           # free space to leave on each drive
FAT_FILE_LIMIT=$((4 * 1024 * 1024 * 1024 - 1))

STEP="Starting"
REPORTED=false
WORK="" ROOT="" LOOP="" PARTIAL=""

step() { STEP=$1; echo; echo "== $STEP"; }

fail() {
    REPORTED=true
    echo "ERROR at \"$STEP\": $*" >&2
    exit 1
}

unmount_image() {
    [ -z "$ROOT" ] || ! mountpoint -q "$ROOT" || umount -R "$ROOT" || return 1
    [ -z "$LOOP" ] || losetup -d "$LOOP" || return 1
    LOOP=""
}

on_exit() {
    local status=$?
    [ "$status" -eq 0 ] || [ "$REPORTED" = true ] || echo "ERROR at \"$STEP\": stopped unexpectedly with status $status." >&2
    if ! unmount_image; then
        echo "WARNING: the working image is still mounted under $WORK. Restart the builder, then delete that folder." >&2
        exit 1
    fi
    [ -z "$PARTIAL" ] || rm -f -- "$PARTIAL"
    [ -z "$WORK" ] || rm -rf -- "$WORK"
    [ "$status" -eq 0 ] || echo "No image was published. Earlier images were not changed." >&2
}

sha256_of() { sha256sum < "$1" | cut -d' ' -f1; }
free_bytes() { df --output=avail -B1 "$1" | tail -n 1 | tr -d ' '; }
file_system() { findmnt -n -o FSTYPE -T "$1"; }

# ---- Checks before anything is written ---------------------------------------

check_settings() {
    step "Checking the settings"
    local name
    for name in USB_DIR IMAGE_ID JUDGE_PASSWORD WIFI_NAME WIFI_PASSWORD; do
        [ -n "${!name}" ] && [ "${!name}" != FILL-IN ] || fail "$name is not filled in"
    done
    [[ $IMAGE_ID =~ ^AJ-TRIXIE-20[0-9]{2}-[0-9]{2}-[0-9]{2}(-[1-9][0-9]*)?$ ]] || fail "IMAGE_ID must look like AJ-TRIXIE-YYYY-MM-DD"
    [ "${#WIFI_PASSWORD}" -ge 8 ] && [ "${#WIFI_PASSWORD}" -le 63 ] || fail "the Wi-Fi password must have 8 to 63 characters"
}

check_builder() {
    step "Checking the builder"
    [ "$(id -u)" -eq 0 ] || fail "run this with sudo"
    [ "$(uname -m)" = aarch64 ] || fail "the builder must run a 64-bit Raspberry Pi OS"
    local dir tool
    dir=$(dirname "$(realpath "$0")")
    [[ $(stat -c %a "$(realpath "$0")") = [57]00 ]] || fail "this file holds passwords. Run: chmod 700 build_image.sh"
    while [ "$dir" != / ]; do
        [ ! -e "$dir/.git" ] || fail "this copy is inside the Git working tree $dir. Move it out."
        dir=$(dirname "$dir")
    done
    for tool in xz sfdisk losetup blkid e2fsck resize2fs findmnt mountpoint unshare chroot dpkg-deb openssl python3 udevadm; do
        command -v "$tool" >/dev/null || fail "the builder is missing $tool"
    done
    LAUNCHER=$(dirname "$(realpath "$0")")/build_aerojudge.sh
    [ -s "$LAUNCHER" ] && bash -n "$LAUNCHER" || fail "build_aerojudge.sh must be beside this file"
}

check_outputs() {
    step "Checking the output names"
    local name
    for name in "$IMAGE_ID.img.xz" "$IMAGE_ID.img.xz.sha256" "$IMAGE_ID.packages.txt"; do
        [ ! -e "$USB_DIR/$name" ] || fail "$name already exists. Use a new IMAGE_ID."
    done
}

check_inputs() {
    step "Checking the source files"
    local folder=$USB_DIR/$PACKAGE_FOLDER listed found file stage name version extra expected=0
    [ -f "$USB_DIR/$STOCK_IMAGE" ] || fail "$STOCK_IMAGE is missing from $USB_DIR"
    [ -f "$folder/SHA256SUMS" ] || fail "$PACKAGE_FOLDER/SHA256SUMS is missing"
    [ "$(sha256_of "$USB_DIR/$STOCK_IMAGE")" = "$STOCK_SHA256" ] || fail "$STOCK_IMAGE does not match its published checksum"

    found=$(cd "$folder" && ls -- *.deb | sort) || fail "$PACKAGE_FOLDER has no .deb files"
    listed=$(sed -E 's/^[0-9a-f]{64} [ *]//; s/^\.\///' "$folder/SHA256SUMS" | sort)
    [ "$found" = "$listed" ] || fail "$PACKAGE_FOLDER/SHA256SUMS does not list exactly the .deb files present"
    (cd "$folder" && sha256sum --check --strict --quiet SHA256SUMS) || fail "a package does not match SHA256SUMS"

    # Identify each file by its own package data, not its filename.
    ARCHIVES=()
    local -A file_for=()
    while IFS= read -r file; do
        name=$(package_field "$folder/$file" Package)
        case "$(package_field "$folder/$file" Architecture)" in arm64|all) ;; *) fail "$file is for another architecture" ;; esac
        [ -z "${file_for[$name]:-}" ] || fail "$PACKAGE_FOLDER has two files for $name"
        file_for[$name]=$file
    done <<< "$found"
    while read -r stage name version extra; do
        [ -n "$stage" ] || continue
        expected=$((expected + 1))
        [ -n "${file_for[$name]:-}" ] || fail "package $name is missing"
        [ "$(package_field "$folder/${file_for[$name]}" Version)" = "$version" ] || fail "package $name is not version $version"
        [ "$stage" != base ] || ARCHIVES+=("$folder/${file_for[$name]}")
    done <<< "$PACKAGES"
    [ "${#file_for[@]}" -eq "$expected" ] || fail "$PACKAGE_FOLDER has ${#file_for[@]} packages, expected $expected"
    echo "$expected packages verified, ${#ARCHIVES[@]} for the image"
}

package_field() { dpkg-deb -f "$1" "$2"; }
unpacked_bytes() { xz --robot --list "$1" | awk '$1 == "totals" { print $5 }'; }

check_space() {
    step "Checking free space"
    local stock packages work_need usb_need
    stock=$(unpacked_bytes "$USB_DIR/$STOCK_IMAGE")
    [[ $stock =~ ^[0-9]+$ ]] || fail "could not read the unpacked size of $STOCK_IMAGE"
    packages=$(cat -- "${ARCHIVES[@]}" | wc -c)
    work_need=$((stock + GROWTH + packages + MARGIN))
    usb_need=$(($(wc -c < "$USB_DIR/$STOCK_IMAGE") + packages + MARGIN))
    enough_space "the builder SD card" "$(free_bytes /var/tmp)" "$work_need"
    enough_space "the USB drive" "$(free_bytes "$USB_DIR")" "$usb_need"
    if [ "$(file_system "$USB_DIR")" = vfat ] && [ "$usb_need" -gt "$FAT_FILE_LIMIT" ]; then
        fail "the result may exceed the USB drive's 4 GB file limit. Use a drive formatted as exFAT or ext4."
    fi
}

enough_space() {
    echo "$1: $2 bytes free, $3 needed"
    [ "$2" -ge "$3" ] || fail "$1 does not have enough free space"
}

check_usb() {
    step "Checking the USB drive"
    [ -d "$USB_DIR" ] || fail "$USB_DIR does not exist"
    [ "$(findmnt -n -o SOURCE -T "$USB_DIR")" != "$(findmnt -n -o SOURCE /)" ] || fail "no USB drive is mounted at $USB_DIR"
    [ -w "$USB_DIR" ] || fail "the USB drive is read-only"
}

# ---- Working image -----------------------------------------------------------

in_image() {
    # No network, so nothing can be fetched. SYSTEMD_OFFLINE makes systemctl edit files only.
    unshare --net chroot "$ROOT" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LANG=C.UTF-8 \
        DEBIAN_FRONTEND=noninteractive SYSTEMD_OFFLINE=1 "$@"
}

partition_starts() { sfdisk --dump "$1" | sed -nE 's/^label-id: //p; s/.*(start= *[0-9]+).*/\1/p'; }
image_inventory() { in_image dpkg-query -W -f='${Package}\t${Architecture}\t${Version}\n' | sort; }

open_image() {
    step "Preparing the working image"
    IMAGE=$WORK/base.img
    ROOT=$WORK/root
    xz --decompress --stdout "$USB_DIR/$STOCK_IMAGE" > "$IMAGE" || fail "could not unpack $STOCK_IMAGE"

    # Only the end of the last partition moves. The disk identifier must stay, because boot uses it.
    local before after
    before=$(partition_starts "$IMAGE")
    [ "$(wc -l <<< "$before")" -eq 3 ] || fail "expected one disk identifier and two partitions"
    truncate -s "+$GROWTH" "$IMAGE"
    echo ', +' | sfdisk --quiet -N 2 "$IMAGE" || fail "could not grow the last partition"
    after=$(partition_starts "$IMAGE")
    [ "$before" = "$after" ] || fail "growing the image changed a partition start or the disk identifier"

    LOOP=$(losetup --find --show --partscan "$IMAGE") || fail "could not attach the working image"
    udevadm settle
    [ "$(blkid -o value -s TYPE "${LOOP}p1")" = vfat ] && [ "$(blkid -o value -s TYPE "${LOOP}p2")" = ext4 ] \
        || fail "the partitions are not the expected boot and root pair"
    e2fsck -f -p "${LOOP}p2" || [ $? -eq 1 ] || fail "the root file system has errors"
    resize2fs "${LOOP}p2" || fail "could not grow the root file system"

    mkdir "$ROOT"
    mount "${LOOP}p2" "$ROOT" && mount "${LOOP}p1" "$ROOT/boot/firmware" \
        && mount -t proc proc "$ROOT/proc" && mount -t sysfs -o ro sysfs "$ROOT/sys" \
        && mount --bind /dev "$ROOT/dev" || fail "could not mount the working image"
    [ "$(. "$ROOT/etc/os-release" && echo "$VERSION_CODENAME")" = trixie ] || fail "the image is not Trixie"
    CMDLINE_SHA256=$(sha256_of "$ROOT/boot/firmware/cmdline.txt")
}

install_packages() {
    step "Installing Java and Chromium"
    local archive name version extra stage before added expected
    before=$(image_inventory)

    # Stops package scripts from starting services on the builder.
    [ ! -e "$ROOT/usr/sbin/policy-rc.d" ] || fail "the stock image already has a policy-rc.d"
    printf '#!/bin/sh\nexit 101\n' > "$ROOT/usr/sbin/policy-rc.d"
    chmod 755 "$ROOT/usr/sbin/policy-rc.d"

    mkdir "$WORK/packages" "$ROOT/var/tmp/aj-packages"
    for archive in "${ARCHIVES[@]}"; do cp -- "$archive" "$WORK/packages/"; done
    chmod 755 "$WORK/packages"
    chmod 644 "$WORK"/packages/*.deb
    mount --bind "$WORK/packages" "$ROOT/var/tmp/aj-packages" || fail "could not share the packages with the image"
    in_image sh -c 'apt-get -y --no-install-recommends --no-remove install /var/tmp/aj-packages/*.deb' \
        || fail "the offline installation failed. Do not add packages without approval."
    umount "$ROOT/var/tmp/aj-packages"
    rmdir "$ROOT/var/tmp/aj-packages"
    rm -f -- "$ROOT/usr/sbin/policy-rc.d"

    # Every stock line must remain, and only the approved packages may be new.
    INVENTORY=$(image_inventory)
    added=$(comm -13 <(sort <<< "$before") <(sort <<< "$INVENTORY") | cut -f1,3 | sort)
    expected=$(while read -r stage name version extra; do
        [ "$stage" != base ] || printf '%s\t%s\n' "$name" "$version"
    done <<< "$PACKAGES" | sort)
    if [ "$added" != "$expected" ]; then
        diff <(echo "$expected") <(echo "$added") >&2 || true
        fail "the added packages differ from the approved list. < is expected, > is what was added."
    fi
    [ -z "$(comm -23 <(sort <<< "$before") <(sort <<< "$INVENTORY"))" ] || fail "a stock package was changed or removed"
}

lock_updates() {
    step "Locking versions and turning off automatic updates"
    local name held unit
    in_image apt-mark hold "${LOCKED_PACKAGES[@]}" >/dev/null || fail "could not hold the packages"
    held=$(in_image apt-mark showhold | sort)
    [ "$held" = "$(printf '%s\n' "${LOCKED_PACKAGES[@]}" | sort)" ] || fail "the held packages are not the expected seven: $held"

    for unit in packagekit.service packagekit-offline-update.service apt-daily.timer apt-daily-upgrade.timer; do
        ln -sf /dev/null "$ROOT/etc/systemd/system/$unit" || fail "could not mask $unit"
    done
    cat > "$ROOT/etc/apt/apt.conf.d/99-aerojudge-no-automatic-updates" <<'EOF'
// Judge devices change only through AeroJudge setup and releases. Installing a package by hand still works.
APT::Periodic::Enable "0";
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Download-Upgradeable-Packages "0";
APT::Periodic::Unattended-Upgrade "0";
EOF
    for name in Enable Update-Package-Lists Download-Upgradeable-Packages Unattended-Upgrade; do
        [ "$(in_image apt-config dump --format '%v' "APT::Periodic::$name")" = 0 ] || fail "APT::Periodic::$name is still on"
    done
}

configure_swap() {
    step "Keeping swap off the SD card"
    local version manual mechanism name
    version=$(in_image dpkg-query -W -f='${Version}' rpi-swap 2>/dev/null) || fail "rpi-swap is not installed. Find what manages swap in this image."
    echo "rpi-swap $version"
    manual=$(zcat -f "$ROOT"/usr/share/man/man5/swap.conf.5*) || fail "the swap.conf manual is missing, so the setting cannot be confirmed"
    grep -q 'Mechanism' <<< "$manual" || fail "this rpi-swap version does not document Mechanism"
    if grep -qw 'zram' <<< "$manual"; then
        mechanism=zram
    elif grep -qw 'none' <<< "$manual"; then
        mechanism=none
    else
        fail "this rpi-swap version offers neither zram nor none"
    fi
    for name in dphys-swapfile zram-tools swapspace; do
        [ "$(in_image dpkg-query -W -f='${db:Status-Status}' "$name" 2>/dev/null)" != installed ] || fail "$name also manages swap"
    done
    ! grep -Eq '^[^#]*[[:space:]]swap[[:space:]]' "$ROOT/etc/fstab" || fail "fstab has a swap entry"
    [ -z "$(find "$ROOT/etc/systemd/system" "$ROOT/usr/lib/systemd/system" -name '*.swap')" ] || fail "a systemd swap unit is present"
    echo "Existing settings:"
    cat "$ROOT/etc/rpi/swap.conf" "$ROOT"/etc/rpi/swap.conf.d/*.conf 2>/dev/null || true
    mkdir -p "$ROOT/etc/rpi/swap.conf.d"
    printf '[Main]\nMechanism=%s\n' "$mechanism" > "$ROOT/etc/rpi/swap.conf.d/99-aerojudge.conf"
    chmod 644 "$ROOT/etc/rpi/swap.conf.d/99-aerojudge.conf"
    echo "Set Mechanism=$mechanism"
}

# The same three lines as in the board profile that setup installs later. Every supported
# board must keep these pins for these jobs, because all boards share this image.
BOARD_LINES="gpio=8=op,dl
dtoverlay=gpio-shutdown,gpio_pin=25,active_low=1,gpio_pull=up,debounce=3000
dtoverlay=gpio-poweroff,gpiopin=24"

add_board_lines() {
    local config=$1 line
    while IFS= read -r line; do
        ! grep -qxF "$line" "$config" || fail "the stock config.txt already has $line"
    done <<< "$BOARD_LINES"
    # [all] ends any model-specific section above, so the lines apply on every Pi.
    printf '\n[all]\n# AeroJudge board, before setup: amplifier off, power control, power-off signal\n%s\n' "$BOARD_LINES" >> "$config"
}

configure_board() {
    step "Setting the amplifier and power pins"
    local overlay
    for overlay in gpio-shutdown gpio-poweroff; do
        [ -f "$ROOT/boot/firmware/overlays/$overlay.dtbo" ] || fail "boot overlay $overlay is missing"
    done
    add_board_lines "$ROOT/boot/firmware/config.txt"
    tail -n 5 "$ROOT/boot/firmware/config.txt"
}

# Writes user-data and network-config into FOLDER. JSON is valid YAML, and it quotes any password safely.
# The private values travel in the environment, so they do not appear in the process list.
write_first_boot_files() {
    local folder=$1
    PASSWORD_HASH=$(openssl passwd -6 -stdin <<< "$JUDGE_PASSWORD") || fail "could not prepare the login password"
    PASSWORD_HASH=$PASSWORD_HASH WIFI_NAME=$WIFI_NAME WIFI_PASSWORD=$WIFI_PASSWORD \
        python3 -I - "$folder" "$LAUNCHER" <<'PY' || fail "could not write the first-boot settings"
import base64, json, os, sys
from pathlib import Path
folder, launcher = Path(sys.argv[1]), Path(sys.argv[2])
# Removes any stock rule that lets judge administer without a password. Runs after the account exists.
no_free_sudo = (r"sed -i -E '/^(pi|judge|%sudo)[[:space:]].*NOPASSWD:[[:space:]]*ALL[[:space:]]*$/d' "
                r"/etc/sudoers $(find /etc/sudoers.d -type f) && visudo -cf /etc/sudoers")
user_data = {
    'hostname': 'aerojudge',
    'manage_etc_hosts': True,
    'locale': 'en_US.UTF-8',
    'keyboard': {'layout': 'us'},
    'timezone': 'UTC',
    'ssh_pwauth': True,
    'users': [{
        'name': 'judge',
        'homedir': '/home/judge',
        'shell': '/bin/bash',
        # cloud-init renames the stock account, then replaces its groups with this list,
        # so it must name every stock group.
        'groups': 'adm,dialout,cdrom,audio,users,sudo,video,games,plugdev,input,gpio,spi,i2c,netdev,render,lpadmin',
        'lock_passwd': False,
        'hashed_passwd': os.environ['PASSWORD_HASH'],
        'sudo': 'ALL=(ALL:ALL) PASSWD: ALL',
    }],
    'write_files': [{
        'path': '/home/judge/build_aerojudge.sh',
        'encoding': 'b64',
        'content': base64.b64encode(launcher.read_bytes()).decode(),
        'owner': 'judge:judge',
        'permissions': '0755',
        'defer': True,
    }],
    'runcmd': [
        ['sh', '-c', no_free_sudo],
        ['raspi-config', 'nonint', 'do_wifi_country', 'US'],
        ['env', 'SUDO_USER=judge', 'raspi-config', 'nonint', 'do_boot_behaviour', 'B4'],
        ['systemctl', 'enable', '--now', 'ssh.service'],
    ],
    # Desktop autologin takes effect at the next start.
    'power_state': {'mode': 'reboot', 'message': 'AeroJudge first-boot settings applied'},
}
network = {'network': {'version': 2, 'wifis': {'wlan0': {
    'dhcp4': True,
    'optional': True,
    'regulatory-domain': 'US',
    'access-points': {os.environ['WIFI_NAME']: {'password': os.environ['WIFI_PASSWORD']}},
}}}}
(folder / 'user-data').write_text('#cloud-config\n' + json.dumps(user_data, indent=2) + '\n', encoding='utf-8', newline='\n')
(folder / 'network-config').write_text(json.dumps(network, indent=2) + '\n', encoding='utf-8', newline='\n')
PY
}

embedded_launcher_sha256() {
    python3 -I -c '
import base64, hashlib, json, sys
data = json.loads(open(sys.argv[1], encoding="utf-8").read().split("\n", 1)[1])
print(hashlib.sha256(base64.b64decode(data["write_files"][0]["content"])).hexdigest())' "$1"
}

configure_first_boot() {
    step "Writing the first-boot settings"
    local boot=$ROOT/boot/firmware name
    for name in user-data network-config meta-data; do
        [ -f "$boot/$name" ] || fail "the stock image has no $name on its boot partition, so cloud-init may not read it from there"
    done
    [ -x "$ROOT/usr/bin/cloud-init" ] && [ ! -e "$ROOT/var/lib/cloud/instance" ] || fail "cloud-init is missing or has already run"
    for name in do_wifi_country do_boot_behaviour; do
        grep -q "^$name()" "$ROOT/usr/bin/raspi-config" || fail "raspi-config no longer has $name"
    done
    write_first_boot_files "$boot"
    [ "$(embedded_launcher_sha256 "$boot/user-data")" = "$(sha256_of "$LAUNCHER")" ] || fail "the embedded launcher differs from its source"
    # Its messages can quote the settings, so they are not shown.
    in_image cloud-init schema --config-file /boot/firmware/user-data >/dev/null 2>&1 || fail "cloud-init rejects the generated user-data"

    echo "$IMAGE_ID" > "$ROOT/etc/aerojudge-base-image"
    chmod 644 "$ROOT/etc/aerojudge-base-image"
    echo "Launcher SHA-256 $(sha256_of "$LAUNCHER")"
}

check_image() {
    step "Checking the finished image"
    local path
    for path in /var/opt/judge /var/opt/volume_service /home/judge/judge_setup.sh /boot/firmware/aerojudge-before-setup \
        /etc/systemd/system/judge.service /etc/systemd/user/kiosk.service /var/tmp/aj-packages /usr/sbin/policy-rc.d; do
        [ ! -e "$ROOT$path" ] || fail "$path does not belong in the base image"
    done
    [ "$(sha256_of "$ROOT/boot/firmware/cmdline.txt")" = "$CMDLINE_SHA256" ] || fail "cmdline.txt changed, so first-boot expansion is uncertain"
    in_image java -version 2>&1 | head -n 1
    sync
    unmount_image || fail "could not detach the working image"
}

publish() {
    step "Compressing the image"
    local result=$IMAGE_ID.img.xz
    PARTIAL=$USB_DIR/$result.partial
    xz -T0 --memlimit-compress=60% --stdout "$IMAGE" > "$PARTIAL" || fail "could not write the compressed image. The USB drive may be full."
    sync
    step "Checking the compressed image"
    xz --test "$PARTIAL" || fail "the compressed image is damaged"
    [ "$(xz --decompress --stdout "$PARTIAL" | sha256sum)" = "$(sha256sum < "$IMAGE")" ] || fail "the compressed image does not match the working image"
    # The image gets its final name last, so an interrupted build never looks complete.
    printf '%s\n' "$INVENTORY" > "$USB_DIR/$IMAGE_ID.packages.txt" \
        && echo "$(sha256_of "$PARTIAL")  $result" > "$USB_DIR/$result.sha256" \
        && mv -- "$PARTIAL" "$USB_DIR/$result" || fail "could not finish the output files. Delete the $IMAGE_ID files before retrying."
    PARTIAL=""
    sync
    (cd "$USB_DIR" && sha256sum --check --strict "$result.sha256") || fail "the finished image does not match its checksum"
    echo
    echo "Finished $IMAGE_ID. Record these in README.md:"
    cat "$USB_DIR/$result.sha256"
    ls -l "$USB_DIR/$IMAGE_ID".*
}

main() {
    trap on_exit EXIT
    trap 'fail "interrupted"' INT TERM HUP
    umask 022
    check_settings
    check_builder
    check_usb
    check_outputs
    check_inputs
    check_space
    WORK=$(mktemp -d /var/tmp/aerojudge-image.XXXXXXXX)
    open_image
    install_packages
    lock_updates
    configure_swap
    configure_board
    configure_first_boot
    check_image
    publish
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -Eeuo pipefail
    main "$@"
fi

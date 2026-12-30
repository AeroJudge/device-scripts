# AeroJudge Trixie Base Image and Device Setup

For Raspberry Pi 4B, PCB 3.61 and the Waveshare 21973 display. In development: do
not use this on devices in service. Bullseye devices use [SETUP.md](../SETUP.md).

1. **Base image.** Built once, offline, on a spare Raspberry Pi. It holds Raspberry
   Pi OS Trixie, Java and Chromium at locked versions, the first-boot settings and
   one launcher. It holds no AeroJudge application, so it stays usable as the
   application changes. Its only board settings hold the amplifier off (GPIO8) and
   make the power control (GPIO25) and power-off signal (GPIO24) work before setup.
   Every board that uses this image must keep those pins for those jobs.
2. **Setup.** Run once on each flashed card. It installs everything else.

| File | Runs on | Purpose |
|---|---|---|
| `build_image.sh` | Builder Pi | Makes the base image |
| `build_aerojudge.sh` | Device, inside the image | Fetches the current `judge_setup.sh` and runs it |
| `judge_setup.sh` | Device | The installer. All setup decisions are here. |
| `check-packages.sh` | Device, called by APT | Stops the package install if anything would be upgraded, downgraded or removed |
| `package_functions.sh` | Device | Chooses, checks and unpacks packages. Shared by setup and the updater. |
| `fetch_update.sh` | Device, installed as `/usr/local/sbin/aerojudge-update` | Fetches the current `judge_update.sh` and `package_functions.sh` and runs them |
| `judge_update.sh` | Device, fetched at each update | The updater for app, figures and volume |
| `aerojudge-update.service` | Device | Runs the updater as root. The application may start it, and nothing else. |
| `aerojudge-blanking.service` | Device | Turns the display off after 10 idle minutes |
| `config/profiles/pcb-3.61/config.txt` | Device | Boot profile. The only maintained copy for Trixie. |
| `assets/` | Device | Desktop picture and the invisible pointer |

`device_identity.sh`, `clock_setup.sh` and `device_clock.py` in the folder above are
shared with Bullseye.

## Release history

Add a row for every image that is kept. Keep the sources, checksums and package
lists of earlier images.

| Image ID | File and location | Platform | SHA-256 of the `.img.xz` | Reason |
|---|---|---|---|---|
| `AJ-TRIXIE-2026-12-28` | `AJ-TRIXIE-2026-12-28.img.xz`, owner's image collection | Raspberry Pi OS Trixie Desktop 64-bit 2026-12-24, OpenJDK 25.0.5.1+2-1~deb13u1, Chromium 156.0.8078.159-1~deb13u1+rpt1 | `14ffba5917251edbb8cf0cb4605181cc3b2e7801749a6738c49d0d85011d9b14` | First image. Development only, not yet started on a device. |

## When a new image is needed

Only when Raspberry Pi OS, Java or Chromium changes. Changes to the application,
figures, volume service, boot profile or setup need no new image.

`https://raw.githubusercontent.com/AeroJudge/device-scripts/main/trixie/judge_setup.sh`
is built into every image. Never move or rename that file.

## Build the base image

**You need** a Raspberry Pi running 64-bit Raspberry Pi OS from its own 32 GB card,
and a USB drive holding:

```text
raspios-trixie-arm64-desktop-2026-12-24.img.xz
trixie-packages/        26 .deb files and SHA256SUMS
```

1. On the builder, make a private folder outside any Git working tree. Copy
   `build_image.sh` and `build_aerojudge.sh` into it.
2. Edit that copy of `build_image.sh` and fill in the five values at the top.
3. Run `chmod 700 build_image.sh && sudo ./build_image.sh`.
4. Expect three new files on the USB drive: `<ID>.img.xz`, `<ID>.img.xz.sha256` and
   `<ID>.packages.txt`.
5. Delete the filled-in copy when it is no longer needed. Never copy it back,
   commit it or share it.

The build checks every source file, installs exactly 18 of the 26 packages without a
network, locks Java and Chromium, turns off automatic updates and keeps swap off the
SD card. It stops at the first difference and publishes nothing. Do not work around a
stop by adding or updating packages.

**The image contains the Wi-Fi password in readable form and a hash of the login
password**, on its boot partition. Anyone who has the image has the Wi-Fi password.

## Flash and start a card

1. Check the image before flashing. Expect `OK`: `sha256sum -c <ID>.img.xz.sha256`
2. In Raspberry Pi Imager choose **Use custom**, and choose **not** to apply any
   customization settings. The image has its own.
3. Insert the card and power on. It applies its settings and restarts by itself.
4. Connect over SSH as `judge`. The device name is `aerojudge`.

## Set up a device

**Normal use**, once the installer is published:

```sh
./build_aerojudge.sh
```

**During development** the public address does not work yet. Transfer `~/judge-install`
and `~/trixie` as described in `device-judge-app/docs/RELEASE.md`, then run:

```sh
bash ~/trixie/judge_setup.sh
```

Setup asks for `CONFIRM`, then once for the login password. The owner option `-dpg`
skips `CONFIRM` and can write the identity of a blank board. Without it, a blank board
stops setup.

| Stage | What happens | If it fails |
|---|---|---|
| Prepare | Checks the board, boot files, desktop, clock and all packages, and downloads everything | Nothing was installed. Correct the cause and run setup again. |
| Install | Backs up the boot files, then installs and checks everything | Do not reboot or rerun. Save the log, correct the cause and reflash. |
| Finish | Restarts by itself, only after every check has passed | If the restart does not begin, run `sudo reboot`. Do not rerun setup. |

A valid board identity is kept through every failure and reflash.

Volume package: setup takes the newest stable release whose `package.json` lists
`trixie` in `supportedOs` and the exact board in `supportedBoardRevisions`.

Figures package: setup takes the newest stable release whose `figureFormat` the app
supports. `v2027.0` and earlier are not accepted. Until `v2027.1` is published, a test
copy must be transferred with the setup files, as described in
`device-judge-app/docs/RELEASE.md`.

If a newer release cannot be read or trusted, setup stops and does not fall back to an
older one.

## Recovery and records

- Setup log: `sudo cat /var/log/aerojudge-setup.log`
- Base image ID: `cat /etc/aerojudge-base-image`
- Boot files from before setup: `/boot/firmware/aerojudge-before-setup/`
- Installed package versions: `/var/opt/judge/figures/package.json` and
  `/var/opt/volume_service/package.json`
- Versions the updater compares with: `installed-app`, `installed-figures` and
  `installed-volume` in `/var/lib/aerojudge-update/`
- Log of the last update: `cat /var/lib/aerojudge-update/update.log`
- To replace or restore the application, use `device-judge-app/docs/RELEASE.md`.
  Never run setup again on an installed card.

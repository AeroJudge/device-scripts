#!/bin/bash
#
# AeroJudge setup launcher for the Trixie base image. Run it as judge:
#   ./build_aerojudge.sh
#
# This file is locked inside every base image, so it only fetches the current
# installer and runs it. Every decision belongs in trixie/judge_setup.sh.
# The address below must stay valid for as long as any image is in use.

set -Eeuo pipefail

SETUP_URL="https://raw.githubusercontent.com/AeroJudge/device-scripts/main/trixie/judge_setup.sh"

cd "$HOME"
download=$(mktemp "$HOME/.judge_setup.XXXXXXXX")
trap 'rm -f -- "$download"' EXIT

echo "Fetching AeroJudge setup from $SETUP_URL"
if ! curl -fsSL "$SETUP_URL" -o "$download"; then
    echo "ERROR: could not retrieve the setup script. Nothing was run." >&2
    exit 1
fi
if [ ! -s "$download" ] || ! bash -n "$download"; then
    echo "ERROR: the retrieved setup script is empty or has invalid syntax. Nothing was run." >&2
    exit 1
fi

mv -f -- "$download" "$HOME/judge_setup.sh"
trap - EXIT
exec bash "$HOME/judge_setup.sh" "$@"

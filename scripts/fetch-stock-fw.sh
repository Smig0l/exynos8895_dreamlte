#!/bin/sh
# Download the official SM-G950F firmware from Samsung's servers with
# samloader (topjohnwu/samloader-rs), take the AP file out of it, and run
# scripts/extract-stock-fw.sh on it → repack/boot.img, firmware/wifi/wifi/.
#
# Usage: sh scripts/fetch-stock-fw.sh [version]
#   version   PDA/CSC/MODEM/... string from `samloader check-update`;
#             default: the latest for REGION
# Env:
#   REGION=XEU     CSC region code. The AP part (boot.img, Wi-Fi blobs) is
#                  the same build for all European regions; pick yours if
#                  unsure (ITV, DBT, XEF, ...).
#   SAMLOADER=...  samloader binary (default: samloader in PATH, or
#                  ~/.cargo/bin/samloader). Install: cargo install samloader --locked
#
# The package (~4 GB) is kept in repack/stockfw/ (git-ignored); a finished
# download is reused. Firmware is Samsung's: never commit or publish it.
set -e
P=$(cd "$(dirname "$0")/.." && pwd)
MODEL=SM-G950F
REGION=${REGION:-XEU}
D=$P/repack/stockfw
SL=${SAMLOADER:-$(command -v samloader || echo "$HOME/.cargo/bin/samloader")}
[ -x "$SL" ] || { echo "samloader not found: cargo install samloader --locked (or SAMLOADER=...)"; exit 1; }
command -v unzip >/dev/null || { echo "missing tool: unzip"; exit 1; }
mkdir -p "$D"

VER=${1:-$("$SL" check-update -m $MODEL -r "$REGION" | tail -n 1)}
case $VER in G950F*/*) ;; *) echo "no firmware version for $MODEL/$REGION: '$VER'"; exit 1 ;; esac
PDA=${VER%%/*}
echo "firmware: $VER"

# The package is a .zip named after model and region; keep one per version.
ZIP=$D/$MODEL-$REGION-$PDA.zip
if [ ! -s "$ZIP" ] || ! unzip -tq "$ZIP" >/dev/null 2>&1; then
	"$SL" download -m $MODEL -r "$REGION" -v "$VER" -o "$ZIP.part"
	mv "$ZIP.part" "$ZIP"
fi
unzip -tq "$ZIP" >/dev/null || { echo "$ZIP is damaged; delete it and retry"; exit 1; }

AP=$(unzip -Z1 "$ZIP" | grep -E '^AP_.*\.tar\.md5$' | head -1)
[ -n "$AP" ] || { echo "no AP_*.tar.md5 in $ZIP"; unzip -Z1 "$ZIP"; exit 1; }
[ -s "$D/$AP" ] || unzip -o -j "$ZIP" "$AP" -d "$D"
sh "$P/scripts/extract-stock-fw.sh" "$D/$AP"

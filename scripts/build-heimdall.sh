#!/bin/sh
# Build heimdall (command line only) from Grimler's maintained fork at a
# pinned tag → out/tools/heimdall. Debian's heimdall-flash package (2.1.0)
# is the same fork, older; use either.
#
# Usage: sh scripts/build-heimdall.sh
# Needs: git cmake g++ libusb-1.0-0-dev zlib1g-dev
#
# USB access without root: install the udev rule once,
#   sudo cp out/tools/Heimdall/heimdall/60-heimdall.rules /etc/udev/rules.d/
#   sudo udevadm control --reload
# or run heimdall with sudo.
set -e
P=$(cd "$(dirname "$0")/.." && pwd)
URL=https://git.sr.ht/~grimler/Heimdall
TAG=v2.2.2
COMMIT=d9554e7fa30a00abed7f0ac86b10e63c2c3b8e20   # v2.2.2^{}
T=$P/out/tools
S=$T/Heimdall
mkdir -p "$T"
if [ ! -d "$S/.git" ]; then
	git -c advice.detachedHead=false clone -q --depth 1 --branch "$TAG" "$URL" "$S"
fi
[ "$(git -C "$S" rev-parse HEAD)" = "$COMMIT" ] || { echo "$S is not at $TAG ($COMMIT)"; exit 1; }
cmake -S "$S" -B "$S/build" -DCMAKE_BUILD_TYPE=Release -DDISABLE_FRONTEND=ON >/dev/null
cmake --build "$S/build" -j"$(nproc)" >/dev/null
cp "$S/build/bin/heimdall" "$T/heimdall"
"$T/heimdall" version

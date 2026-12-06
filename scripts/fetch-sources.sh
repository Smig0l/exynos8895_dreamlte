#!/bin/sh
# Fetch the upstream sources at the exact commits this project is built and
# tested against. Shallow (depth 1) fetches: linux is ~300 MB instead of ~5 GB.
#
# Usage: sh scripts/fetch-sources.sh [--with-vendor]
#   --with-vendor  also fetch the Samsung 4.4 vendor kernel (reference only,
#                  not needed to build; ~2 GB checked out)
#
# Existing checkouts are left alone if they are already at the pinned commit.
set -e
P=$(cd "$(dirname "$0")/.." && pwd)

# name  url  commit
SOURCES="
linux         https://github.com/torvalds/linux.git                              d14d00a5fea1ee2540be6a2238314b7ba1e41f86
uniLoader     https://github.com/ivoszbg/uniLoader.git                           667b7696e7fbf6921196a16fac4db17c3447f6dc
busybox       https://github.com/mirror/busybox.git                              1a64f6a20aaf6ea4dbba68bbfa8cc1ab7e5c57c4
"
VENDOR="vendor-kernel https://github.com/8890q/android_kernel_samsung_universal8895.git 75a068570871b6f1e03c6972a81013475fdad2f0"
[ "$1" = "--with-vendor" ] && SOURCES="$SOURCES
$VENDOR"

echo "$SOURCES" | while read -r name url commit; do
	[ -n "$name" ] || continue
	d=$P/$name
	if [ -d "$d/.git" ]; then
		have=$(git -C "$d" rev-parse HEAD)
		if [ "$have" = "$commit" ]; then
			echo "$name: already at ${commit%${commit#????????????}}"
			continue
		fi
		echo "$name: at $have, expected $commit; fetching the pinned commit"
	else
		git init -q "$d"
		git -C "$d" remote add origin "$url"
	fi
	git -C "$d" fetch --depth 1 origin "$commit"
	git -C "$d" -c advice.detachedHead=false checkout -q FETCH_HEAD
	echo "$name: checked out $(git -C "$d" log -1 --format='%h %s')"
done

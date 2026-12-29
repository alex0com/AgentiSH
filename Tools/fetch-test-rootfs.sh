#!/bin/bash
# Downloads the newest Alpine Linux arm64 container image from linuxcontainers.org to
# build/test-rootfs/alpine.tar.xz, for tests that set up a container without the network:
#
#     Tools/fetch-test-rootfs.sh
#     LOCALAGENT_LINUX_ARCHIVE="$PWD/build/test-rootfs/alpine.tar.xz" xcodebuild ... test
#
# The image includes OpenRC, so setup needs nothing else from the network.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/test-rootfs/alpine.tar.xz"
[ -s "$OUT" ] && { echo "$OUT"; exit 0; }
SERVER=https://images.linuxcontainers.org
DIR=$(curl -fsSL --retry 3 "$SERVER/meta/1.0/index-system" \
    | awk -F';' '$1 == "alpine" && $3 == "arm64" && $4 == "default" && $2 ~ /^[0-9]+\.[0-9]+$/ { print $2 ";" $6 }' \
    | sort -t';' -k1,1V | tail -n 1 | cut -d';' -f2)
[ -n "$DIR" ] || { echo "error: no Alpine arm64 image in $SERVER/meta/1.0/index-system" >&2; exit 1; }
mkdir -p "$(dirname "$OUT")"
curl -fsSL --retry 3 -o "$OUT.download" "$SERVER${DIR}rootfs.tar.xz"
mv "$OUT.download" "$OUT"
echo "$OUT"

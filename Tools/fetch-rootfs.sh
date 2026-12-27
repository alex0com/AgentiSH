#!/bin/bash
# Downloads the Alpine Linux root filesystem iSH ships (the URL is in Vendor/ish/app/iSH.xcconfig)
# to ISHKit/Resources/rootfs.tar.gz, unless it's already there.
set -euo pipefail
ROOT="${SRCROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
OUT="$ROOT/ISHKit/Resources/rootfs.tar.gz"
[ -s "$OUT" ] && exit 0
URL=$(sed -n 's/^ROOTFS_URL = //p' "$ROOT/Vendor/ish/app/iSH.xcconfig")
[ -n "$URL" ] || { echo "error: ROOTFS_URL not found in Vendor/ish/app/iSH.xcconfig"; exit 1; }
mkdir -p "$(dirname "$OUT")"
curl -fsSL --retry 3 -o "$OUT.download" "https://$URL"
mv "$OUT.download" "$OUT"
echo "Downloaded $(du -h "$OUT" | cut -f1) root filesystem from https://$URL"

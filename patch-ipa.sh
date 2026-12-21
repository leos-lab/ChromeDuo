#!/bin/bash
# patch-ipa.sh <decrypted.ipa> [out.ipa]
#
# Does the two things a tweak can't do at runtime, because iOS reads them
# from the app bundle before launch:
#   1. Marks the main binary as built with the iOS 27.2 SDK (LC_BUILD_VERSION).
#      Apps linked before the 27.1 SDK run in iPhone compatibility mode on
#      Duo: letterboxed on the inner display, horizontal bars only.
#   2. Removes UIRequiresFullScreen if present, so the app resizes to the
#      unfolded display and Split View instead of the compatibility size.
#
#   3. Renames the executable Chrome -> ChromeRunner. Chrome's allocator
#      (PartitionAlloc) reserves a huge address range at launch, which
#      needs the extended-virtual-addressing entitlement; re-signed builds
#      don't have it, so Chrome crashes before main (SIGTRAP). Chromium uses a
#      smaller reservation for its test-runner apps, which it spots by the
#      executable name ending in "Runner" (PartitionAddressSpace's
#      IsIOSTestProcess). Skip with KEEP_EXECUTABLE_NAME=1 if your signing
#      profile grants that entitlement.
#
# Only Chrome's main binary needs this; its extensions (widgets, share, etc.)
# are left as they are.
#
# Sign/inject the result with your sideload tool (add the ChromeDuo .deb
# there). The output is unsigned for that reason.
set -euo pipefail
SDK_VERSION=${SDK_VERSION:-27.2}

IN=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
OUT=${2:-${IN%.ipa}-duo.ipa}
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac

WORK=$(mktemp -d "$(dirname "$OUT")/.patch-ipa.XXXXXX")   # beside the output, not on the system disk
trap 'rm -rf "$WORK"' EXIT
unzip -q "$IN" -d "$WORK"
APP=$(find "$WORK/Payload" -maxdepth 1 -name '*.app' | head -1)
EXE=$(plutil -extract CFBundleExecutable raw "$APP/Info.plist")
BIN="$APP/$EXE"

if otool -l "$BIN" | grep -A4 LC_ENCRYPTION_INFO | grep -q 'cryptid 1'; then
    echo "error: $EXE is still encrypted; use a decrypted IPA" >&2; exit 1
fi

MINOS=$(otool -l "$BIN" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')
OLD_SDK=$(otool -l "$BIN" | awk '/LC_BUILD_VERSION/{f=1} f&&/ sdk /{print $2; exit}')
echo "== $EXE: minos $MINOS, sdk $OLD_SDK -> $SDK_VERSION"
xcrun vtool -set-build-version ios "$MINOS" "$SDK_VERSION" -replace -output "$BIN.new" "$BIN"
mv "$BIN.new" "$BIN"
chmod +x "$BIN"
# Drop the now-invalid signature so signing tools start clean.
codesign --remove-signature "$BIN" 2>/dev/null || true

PL="$APP/Info.plist"
if [ -z "${KEEP_EXECUTABLE_NAME:-}" ] && [ "$EXE" = "Chrome" ]; then
    mv "$BIN" "$APP/ChromeRunner"
    plutil -replace CFBundleExecutable -string ChromeRunner "$PL"
    echo "== renamed executable Chrome -> ChromeRunner (smaller allocator reservation)"
fi
plutil -remove UIRequiresFullScreen "$PL" 2>/dev/null && echo "== removed UIRequiresFullScreen" || true
plutil -replace DTSDKName -string "iphoneos$SDK_VERSION" "$PL"
plutil -replace DTPlatformVersion -string "$SDK_VERSION" "$PL"

(cd "$WORK" && rm -f "$OUT" && zip -qry "$OUT" Payload)
echo "== wrote $OUT"

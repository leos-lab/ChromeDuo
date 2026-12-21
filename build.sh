#!/bin/bash
# Builds ChromeDuo.dylib (device + simulator) and packages the rootless .deb.
set -euo pipefail
cd "$(dirname "$0")"
VERSION=$(awk '/^Version:/{print $2}' layout/DEBIAN/control)
mkdir -p build out

CFLAGS=(-fobjc-arc -O2 -dynamiclib -framework UIKit -framework Foundation -framework CoreGraphics
        -framework QuartzCore -DCD_VERSION="\"${VERSION}\"" -Wall -Wno-unguarded-availability-new -install_name @rpath/ChromeDuo.dylib)

SDK=$(xcrun --sdk iphoneos --show-sdk-path)
xcrun clang "${CFLAGS[@]}" -isysroot "$SDK" -arch arm64 -arch arm64e \
    -miphoneos-version-min=18.0 Tweak.m -o build/ChromeDuo.dylib
codesign -f -s - build/ChromeDuo.dylib

SIMSDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun clang "${CFLAGS[@]}" -isysroot "$SIMSDK" -arch arm64 \
    -mios-simulator-version-min=18.0 Tweak.m -o build/ChromeDuo-sim.dylib
codesign -f -s - build/ChromeDuo-sim.dylib

# Rootless layout
STAGE=build/stage
rm -rf "$STAGE"; mkdir -p "$STAGE/var/jb/Library/MobileSubstrate/DynamicLibraries"
cp -R layout/DEBIAN "$STAGE/DEBIAN"
cp build/ChromeDuo.dylib ChromeDuo.plist "$STAGE/var/jb/Library/MobileSubstrate/DynamicLibraries/"
DEB="out/uk.co.leoleung.chromeduo_${VERSION}_iphoneos-arm64.deb"
python3 -I mkdeb.py "$STAGE" "$DEB"
cp build/ChromeDuo.dylib out/

# The website (site/) patches IPAs in the browser and serves these.
mkdir -p site/downloads
rm -f site/downloads/*.deb
cp build/ChromeDuo.dylib site/ChromeDuo.dylib
cp "$DEB" site/downloads/
printf '{"version":"%s","deb":"downloads/%s"}\n' "$VERSION" "$(basename "$DEB")" > site/version.json
echo "Built $DEB"

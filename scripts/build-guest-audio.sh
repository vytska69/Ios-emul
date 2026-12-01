#!/usr/bin/env bash
# Builds the guest's HAL audio plug-in (guest/IOSEmulAudio) for iOS 14 arm64e, the architecture of
# the iPhone 11's mediaserverd that loads it, and signs it ad hoc. The installer puts the binary in
# place of an audio plug-in the emulated phone never uses and adds its CDHash to the trust cache, so
# it must be byte-for-byte what is committed: run this on macOS with Xcode and commit the output.
#
#   scripts/build-guest-audio.sh [OUT_DIR]   (default Sources/EmulatorKit/Resources)
#
# The iOS SDK has no CoreAudio server plug-in headers, so CoreAudio's come from the macOS SDK of the
# same Xcode (C declarations only; the binary links the iOS SDK's CoreFoundation).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/Sources/EmulatorKit/Resources}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
IOS=$(xcrun --sdk iphoneos --show-sdk-path)
MAC=$(xcrun --sdk macosx --show-sdk-path)
mkdir -p "$WORK/hdr/CoreAudio" "$OUT"
cp -R "$MAC/System/Library/Frameworks/CoreAudio.framework/Headers/." "$WORK/hdr/CoreAudio/"
test -f "$WORK/hdr/CoreAudio/AudioServerPlugIn.h"

# The plug-in replaces CarPlayHalogen.driver, whose Info.plist names CarPlayHALPlugin_Create as the
# factory; export the same entry point under that name.
xcrun --sdk iphoneos clang -target arm64e-apple-ios14.0 -isysroot "$IOS" -I "$WORK/hdr" \
  -O2 -Wall -Wextra -Wno-deprecated-declarations -fvisibility=hidden \
  -DIOSEMUL_FACTORY=CarPlayHALPlugin_Create \
  -bundle -framework CoreFoundation \
  -Wl,-install_name,/Library/Audio/Plug-Ins/HAL/CarPlayHalogen.driver/CarPlayHalogen \
  "$ROOT/guest/IOSEmulAudio/IOSEmulAudio.c" -o "$WORK/IOSEmulAudio"
codesign -f -s - -i com.apple.audio.Halogen.CarPlay "$WORK/IOSEmulAudio"
file "$WORK/IOSEmulAudio"
nm -gU "$WORK/IOSEmulAudio"
CDHASH=$(codesign -dvvv "$WORK/IOSEmulAudio" 2>&1 | sed -n 's/^CDHash=//p')
test ${#CDHASH} -eq 40
cp "$WORK/IOSEmulAudio" "$OUT/IOSEmulAudio.bin"
echo "$CDHASH" > "$OUT/IOSEmulAudio.cdhash"
echo "IOSEmulAudio CDHash $CDHASH"

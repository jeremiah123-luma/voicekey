#!/bin/bash
# Builds VoiceKey.app from source and runs its self-tests.
#   ./build.sh            build dist/VoiceKey.app
#   ./build.sh install    build, then replace ~/Applications/VoiceKey.app and open it
#   ./build.sh release    build a universal (Apple Silicon + Intel) app and zip it for a GitHub release
# Signing: ad-hoc by default. To sign with your own certificate (so macOS keeps the microphone and Terminal
# permissions between builds), put its name in a file called .sign-identity next to this script.
set -euo pipefail
cd "$(dirname "$0")"
MODE="${1:-build}"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Info.plist)
SIGN="-"; [ -f .sign-identity ] && [ "$MODE" != "release" ] && SIGN="$(cat .sign-identity)"   # releases are always ad-hoc
TMP=$(mktemp -d)

echo "Compiling VoiceKey ${VERSION}…"
if [ "$MODE" = "release" ]; then
  swiftc -O -swift-version 5 -target arm64-apple-macos26.0 main.swift -o "$TMP/arm64" 2>&1 | grep -E "error:" -A4 && exit 1 || true
  swiftc -O -swift-version 5 -target x86_64-apple-macos26.0 main.swift -o "$TMP/x86_64" 2>&1 | grep -E "error:" -A4 && exit 1 || true
  lipo -create "$TMP/arm64" "$TMP/x86_64" -output "$TMP/VoiceKey"
else
  swiftc -O -swift-version 5 main.swift -o "$TMP/VoiceKey" 2>&1 | grep -E "error:" -A4 && exit 1 || true
fi
[ -x "$TMP/VoiceKey" ] || { echo "Build failed."; exit 1; }

echo "Running self-tests…"
"$TMP/VoiceKey" --selftest > "$TMP/tests.txt" || { cat "$TMP/tests.txt" | grep -E "FAIL"; echo "Self-tests failed."; exit 1; }
grep -E "ALL PASSED" "$TMP/tests.txt"

echo "Making the icon…"
if [ -f assets/AppIcon.png ]; then cp assets/AppIcon.png "$TMP/icon.png"
else swiftc -O tools/icon.swift -o "$TMP/icon" 2>&1 | grep -E "error:" -A4 && exit 1 || true
  "$TMP/icon" "$TMP/icon.png"; fi
mkdir -p "$TMP/AppIcon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$TMP/AppIcon.iconset" -o "$TMP/AppIcon.icns"

echo "Assembling VoiceKey.app…"
rm -rf dist/VoiceKey.app; mkdir -p dist/VoiceKey.app/Contents/MacOS dist/VoiceKey.app/Contents/Resources
cp Info.plist dist/VoiceKey.app/Contents/Info.plist
cp "$TMP/VoiceKey" dist/VoiceKey.app/Contents/MacOS/VoiceKey
cp "$TMP/AppIcon.icns" dist/VoiceKey.app/Contents/Resources/AppIcon.icns
codesign --force --options runtime --entitlements entitlements.plist -s "$SIGN" dist/VoiceKey.app
echo "Built dist/VoiceKey.app (signed: $([ "$SIGN" = "-" ] && echo ad-hoc || echo "$SIGN"))"

case "$MODE" in
  install)
    pkill -x VoiceKey || true
    rm -rf ~/Applications/VoiceKey.app; mkdir -p ~/Applications
    cp -R dist/VoiceKey.app ~/Applications/VoiceKey.app
    open -g ~/Applications/VoiceKey.app
    echo "installed" ;;
  release)
    ditto -c -k --keepParent dist/VoiceKey.app "dist/VoiceKey-$VERSION-macOS.zip"
    shasum -a 256 "dist/VoiceKey-$VERSION-macOS.zip"
    echo "Release zip: dist/VoiceKey-$VERSION-macOS.zip" ;;
esac

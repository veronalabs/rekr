#!/bin/sh
# Builds build/Rekr.app, signed with SIGN_ID or else your first Apple Development
# certificate. Without one it is signed ad hoc, and macOS then forgets the screen
# recording permission after every build.
set -eu
cd "$(dirname "$0")"
PATH="$HOME/.blood/bin:$PATH"
app=build/Rekr.app
: "${SIGN_ID:=$(security find-identity -v -p codesigning | awk '/Apple Development/ { print $2; exit }')}"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
for arch in arm64 x86_64; do
  blood build --target "$arch-apple-darwin" -o "build/rekr-$arch"
done
lipo -create build/rekr-arm64 build/rekr-x86_64 -output "$app/Contents/MacOS/rekr"
cp assets/Info.plist "$app/Contents/Info.plist"
cp assets/Rekr.icns "$app/Contents/Resources/Rekr.icns"
codesign --force --options runtime --entitlements assets/Rekr.entitlements --sign "${SIGN_ID:--}" "$app"
echo "Built $app"

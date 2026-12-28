#!/bin/sh
# Build a Developer ID release locally. No credentials enter the repository.
set -eu
cd "$(dirname "$0")"
: "${SIGN_ID:?Set SIGN_ID to the full Developer ID Application certificate name}"
case "$SIGN_ID" in
  "Developer ID Application: "*) ;;
  *) echo "Use a Developer ID Application certificate" >&2; exit 1 ;;
esac
export SIGN_ID
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' assets/Info.plist)
app=build/Rekr.app
dmg="build/Rekr-$version-universal.dmg"
./build.sh
codesign --force --timestamp --options runtime --entitlements assets/Rekr.entitlements --sign "$SIGN_ID" "$app"
codesign --verify --strict --verbose "$app"
ditto -c -k --keepParent "$app" build/notary.zip
xcrun notarytool submit build/notary.zip --keychain-profile "${NOTARY_PROFILE:-rekr}" --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose "$app"
./package-dmg.sh
mv build/Rekr.dmg "$dmg"
codesign --timestamp --sign "$SIGN_ID" "$dmg"
xcrun notarytool submit "$dmg" --keychain-profile "${NOTARY_PROFILE:-rekr}" --wait
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
shasum -a 256 "$dmg"

#!/bin/sh
set -eu
cd "$(dirname "$0")"
app=build/Rekr.app
codesign --verify --strict "$app"
stage=$(mktemp -d build/dmg.XXXXXX)
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/root"
ditto "$app" "$stage/root/Rekr.app"
ln -s /Applications "$stage/root/Applications"
xattr -cr "$stage/root/Rekr.app"
codesign --verify --strict "$stage/root/Rekr.app"
hdiutil create -ov -volname Rekr -srcfolder "$stage/root" -fs HFS+ -format UDZO build/Rekr.dmg
hdiutil verify build/Rekr.dmg

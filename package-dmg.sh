#!/bin/sh
set -eu
cd "$(dirname "$0")"
app=build/Rekr.app
codesign --verify --strict "$app"
stage=$(mktemp -d build/dmg.XXXXXX)
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Rekr.app"
ln -s /Applications "$stage/Applications"
hdiutil create -ov -volname Rekr -srcfolder "$stage" -fs HFS+ -format UDZO build/Rekr.dmg
hdiutil verify build/Rekr.dmg

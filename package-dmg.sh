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
hdiutil makehybrid -hfs -hfs-volume-name Rekr -o "$stage/raw.dmg" "$stage/root"
hdiutil convert "$stage/raw.dmg" -ov -format UDZO -o build/Rekr.dmg
hdiutil verify build/Rekr.dmg

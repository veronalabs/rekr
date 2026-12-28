# Rekr

Record. Paste. Done.

A tiny screen recorder and screenshot tool for macOS by [VeronaLabs](https://veronalabs.com).

## Download the preview

[Download Rekr for Mac](https://rekr.veronalabs.com/) · macOS 15 or later · [GitHub releases and checksums](https://github.com/veronalabs/rekr/releases)

This test build is ad hoc signed and has not been notarized by Apple. macOS may block it on first launch. See [Apple’s guidance](https://support.apple.com/en-us/102445) or build from source below.

1. Open Rekr.dmg, drag Rekr into Applications, and open it.
2. Look for Rekr in the menu bar. Choose Screen, Window or Area.
3. When prompted, allow screen recording in System Settings → Privacy & Security → Screen & System Audio Recording. Reopen Rekr if prompted. Microphone access is optional.

## Why

We wanted to press Record, press Stop and paste. So we built that and left out the rest.

## Use it

1. Choose the video camera for video or the still camera for screenshots. Pick Screen, Window or Area, then press **Record** or **Capture** (⌥⌘R).
2. Press **Stop** (or ⌥⌘R again).
3. Press ⌘V in Slack, Mail, Finder or wherever the video goes.

For an image the button says **Capture**. There is nothing to stop: the screenshot is copied right away.

Didn't like it? The bin button deletes the recording or screenshot. Otherwise it stays in `Movies/Rekr`.

Click the menu bar icon to show or hide Rekr. Right-click it for the recordings folder, Plays Everywhere and Quit.

## How fast

There is no export step. The Mac's video chip compresses each frame as it is captured, so the file is finished when you stop.

Measured on an M2 Pro (macOS 27), recording a full 3024×1964 window of scrolling code at up to 60 fps for 10 seconds:

| | HEVC (default) | H.264 |
|---|---|---|
| File ready after Stop | 0.02 s | 0.11 s |
| Rekr's CPU use, of one core | 6% | 8% |
| Dropped frames | 0 | 0 |
| File size | 6.2 MB | 17.3 MB |
| Peak memory | 100 MB | 100 MB |

macOS does some of the capture work in its own processes, which these CPU figures leave out. Run it yourself with `app/build/Rekr.app/Contents/MacOS/rekr --bench` (add `h264` for the other column). It records only its own test window.

HEVC files are smaller but may not play in some older apps and browsers. Switch on Plays Everywhere in the menu when you need H.264, which plays everywhere.

Screenshots follow the same idea. They are saved as HEIC, which is usually much smaller than PNG but may not open in some browsers and Windows apps. With Plays Everywhere on they are saved as PNG.

## Build

You need macOS 15 or later on Apple silicon, the Xcode Command Line Tools and [Blood](https://blood-lang.org) 0.0.25.

```sh
cd app
./build.sh
open build/Rekr.app
```

`main.blood` holds the app's logic and its tests (`blood test`). `native/rekr.m` is a thin Objective-C layer over Apple's screen capture, video and window APIs. `native/test.m` tests that layer.

## GitHub Actions

Pull requests and main builds run the tests and package an ad hoc signed Universal DMG for Apple silicon and Intel. Intel support is experimental. The workflow mounts the image to verify the app, architecture and Applications shortcut. Preview tags such as `v0.1.0-preview.3` also publish Rekr.dmg and its SHA-256 checksum as a prerelease. Stable tags such as `v1.0.0` publish a regular release. Each successful release refreshes the Astro site with the newest published Rekr.dmg. Apple deployment is separate.

Run `SIGN_ID=- ./build.sh` and then `./package-dmg.sh` to create build/Rekr.dmg locally.

## Astro site

From the repository root, run `cd site`, `npm ci`, then `npm run dev` with Node 24. Both dev and build fetch GitHub release metadata, including previews. To refresh after a manual asset change, run the Build and deploy Astro workflow from main.

## Direct distribution

On a Mac with a Developer ID Application certificate and its private key, save a notarization profile once with `xcrun notarytool store-credentials rekr`. Use the certificate name from `security find-identity -v -p codesigning`.

```sh
cd app
SIGN_ID="Developer ID Application: YOUR LEGAL NAME (TEAMID)" ./release.sh
```

The script submits the app to Apple for notarization, staples the ticket and checks Gatekeeper before packaging the release. Publish the final versioned DMG from build. The intermediate notary.zip is only for submission to Apple.

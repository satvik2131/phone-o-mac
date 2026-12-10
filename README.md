# Phone-O-Mac

Pick photos and videos on an Android phone (tested on a Samsung Galaxy S24) and copy them to a Mac over USB.

## Install

Open the DMG and drag Phone-O-Mac onto Applications. See `mac/How to open.txt` for the first launch.

## Build the Mac app and DMG

`sh mac/build.sh` builds `dist/Phone-O-Mac.app` and `dist/Phone-O-Mac-1.0.0.dmg` (needs Xcode).
The app is native Swift and needs no Python. If `adb` is missing, it offers to download it from Google.

To sign and notarize (needs an Apple Developer Program membership), store your credentials once with
`xcrun notarytool store-credentials phoneomac`, then:

    SIGN_ID="Developer ID Application: NAME (TEAMID)" NOTARY_PROFILE=phoneomac sh mac/build.sh

## Two modes

- **Easy mode:** no setup. Choose "Transferring files" in the phone's USB notification and tap Allow.
- **Fast mode:** uses `adb`, so it needs USB debugging. The file list loads sooner; copy speed is about the same.

## Phone setup for fast mode (once)

1. Settings → About phone → Software information → tap "Build number" 7 times.
2. Settings → Developer options → turn on "USB debugging".
3. If greyed out: Settings → Security and privacy → Auto Blocker → off.
4. Plug in, unlock, tap "Allow".

Turn USB debugging (and Auto Blocker) back to how you had them when you don't need the app.

## Behaviour

- Files go to `~/Pictures/Phone-O-Mac`, keeping the phone's folder layout.
- A file already there with the same size is skipped. A different file with the same name gets a number.
- Nothing is ever changed or deleted on the phone.
- Secure Folder and files hidden from the gallery are not listed.

## Speed

Use a USB 3 cable (5 Gbps or higher), plugged straight into the Mac. A USB 2.0 cable tops out near 40 MB/s.

## Browser version

Double-click `Phone-O-Mac.command`, or run `python3 server.py`. The UI opens in your browser.
Requires `adb` (`brew install android-platform-tools`).

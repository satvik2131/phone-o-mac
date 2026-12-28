<p align="center"><img src="docs/logo.png" width="128" height="128" alt="Phone-O-Mac logo"></p>

<h1 align="center">Phone-O-Mac</h1>

Copy photos and videos from an Android phone to a Mac over USB. Pick what you want from a thumbnail
grid, copy it, and skip whatever you already have.

macOS cannot browse Android phones on its own. Phone-O-Mac is a small native app for that job.

**[Download the latest release](https://github.com/satvik2131/phone-o-mac/releases/latest)**

![Thumbnails grouped by month, with several selected (sample pictures)](docs/screenshots/browse.png)

## Features

- A Mac-style sidebar: your phone and its folders, plug-in drives, and your Mac's folders, all in one place
- Thumbnails grouped by month, with filters for photos and videos, sorting, and "Hide copied"
- Select one, a shift-click range, a month, or everything shown
- A floating copy bar: how many you picked and how big, where they go, then progress, speed and time left, and a
  summary when it is done. Cancel at any point
- Running a copy again skips files that are already there
- Never changes or deletes anything on the phone
- **Drives & folders:** browse an external hard drive, or any folder on your Mac, with folders, thumbnails and
  file sizes. Open any photo or video, then step through the folder with Next and Previous or the arrow keys.
  Read-only; it never changes your files
- No external libraries; built for Apple Silicon and Intel (macOS 11 or later)

![Copying with live progress (sample pictures)](docs/screenshots/copying.png)

## Drives & folders

Pick a drive or a folder in the sidebar to browse a plugged-in hard drive, or your Pictures, Movies and other folders.
The list updates by itself when you plug a drive in or out.

![Browsing a hard drive: folders and thumbnails](docs/screenshots/drive-folder.png)

- Folders, photos, videos and other files, with a filter (everything, photos, videos) and sorting (name, newest, largest)
- Click a photo or video to open it. **Next** and **Previous** (or the ← and → keys) move through the folder, a strip of
  thumbnails shows what is next, and videos start playing straight away
- **Play all** opens the first item. "Play next automatically" goes on by itself: after a video ends, or after 4 seconds
  on a photo
- **Videos play full screen** in Apple's own player, so iPhone HDR clips look right and not dark. The buttons fade
  away while you watch and come back when you move the mouse. **F** or the Full screen button leaves and re-enters it.
- **Zoom** with ⌘ + and ⌘ − (⌘ 0 for normal size). It is remembered the next time you open the app, and also
  in the **View** menu
- Formats the app cannot show (for example MKV or RAW photos) say so, with a button to open them in the app your Mac
  uses for them
- macOS may ask for permission the first time you open a drive or a folder such as Pictures. If it did not, allow
  Phone-O-Mac under System Settings → Privacy & Security → Files and Folders

![Opening a photo, with Next and Previous](docs/screenshots/drive-viewer.png)

## Two modes (for the phone)

| | Easy mode | Fast mode |
|---|---|---|
| Protocol | MTP, spoken directly over USB | `adb` |
| Phone setup | Choose "Transferring files" and tap Allow | Turn on USB debugging |
| Listing a large library* | about 22 s | about 2 s |
| Copy speed* | 33–43 MB/s | 37 MB/s |

\* Measured on a Galaxy S24 with several thousand files over a USB 2.0 connection. The cable limits
copy speed, so a USB 3 cable (5 Gbps or higher) should be faster.

## Install

1. Download the DMG from [Releases](https://github.com/satvik2131/phone-o-mac/releases/latest), open it and drag **Phone-O-Mac** onto Applications.
2. The app is not notarized, so macOS blocks it the first time. See [How to open](mac/How%20to%20open.txt).

## Build

Needs Xcode.

```sh
sh mac/build.sh
```

This produces `dist/Phone-O-Mac.app` and `dist/Phone-O-Mac-1.1.0.dmg`.

To sign and notarize (needs an Apple Developer Program membership), store your credentials once with
`xcrun notarytool store-credentials phoneomac`, then:

```sh
SIGN_ID="Developer ID Application: NAME (TEAMID)" NOTARY_PROFILE=phoneomac sh mac/build.sh
```

## Setting up fast mode

The steps are for Samsung phones; other Android phones are similar.

1. Settings → About phone → Software information → tap "Build number" 7 times.
2. Settings → Developer options → turn on "USB debugging".
3. If it is greyed out: Settings → Security and privacy → Auto Blocker → off.
4. Plug in, unlock, tap "Allow".

If `adb` is not installed, the app offers to download it from Google. Turn USB debugging (and Auto
Blocker) back to how you had them when you no longer need it.

## How it behaves

- Files go to `~/Pictures/Phone-O-Mac` by default, keeping the phone's folder layout.
- A file already there with the same size is skipped. A different file with the same name gets a number.
- Easy mode also lists files that the phone's gallery hides.
- `Android/data`, hidden folders and Samsung's Secure Folder are not listed.

## Project layout

| Path | What it is |
|---|---|
| `mac/main.swift` | The app: window, fast mode, copying |
| `mac/mtp.swift` | Easy mode: MTP over USB |
| `mac/drive.swift` | Drives & folders: listing, thumbnails, file serving |
| `index.html` | The user interface |
| `mac/build.sh`, `mac/icon.swift` | Build the app, icon and DMG |
| `server.py`, `Phone-O-Mac.command` | Older browser version (`adb` only) |

## Status

Tested with a Samsung Galaxy S24 on an Apple Silicon Mac. The drive browser was tested with sample photos and
videos on that Mac, not yet with an external hard drive. Other phones, Intel Macs and older macOS versions are
untested.

## License

[MIT](LICENSE)

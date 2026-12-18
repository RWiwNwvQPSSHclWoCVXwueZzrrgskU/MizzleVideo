## Mizzle Video 1.0

A video library and player for files on your Mac. No streaming, no accounts. It used to live inside
[Mizzle](https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/Mizzle) and is now its own app.

### Library

- A **Videos** window with a list or picture-wall view, **Continue watching**, favourites, ratings
  and **watched folders**.
- Remembers where you stopped in every video. **Clear** empties Continue watching, and
  **Clear library…** empties the list (your video files are never deleted).
- A **playlist** for playing videos one after another.

### Player

- Plays MP4 and MOV with macOS itself, and **MKV, AVI, WebM, WMV, FLV and more** with the bundled
  VLC engine (VLCKit).
- Subtitles, **bookmarks** at any moment, and **screenshots** of the current frame saved to a folder.
- **Playlist** button (⌘L) opens the Videos window; **Mizzle Video Player** (⌘1) brings the player back.

| Key | Action |
|---|---|
| Space | Play or pause |
| ← / → | Back or forward 10 seconds |
| ↑ / ↓ | Volume up or down |
| F / M | Full screen / mute |
| N / P | Next or previous video |
| [ / ] | Slower or faster playback |
| S / B | Screenshot / bookmark this moment |

### Menu bar

- **Click** the icon to show or hide the player.
- **Right-click** it for play/pause, next, previous, mute, the library and Quit.
- Video keeps playing after the window is closed.

### Coming from Mizzle

On first launch, Mizzle Video copies your library, favourites, ratings and resume points from Mizzle.
Bookmarks are now kept in `~/Library/Application Support/Mizzle Video/`. Videos stored inside the
Mizzle vault still play in Mizzle itself.

### Install

Download `Mizzle Video.zip`, unzip, and move `Mizzle Video.app` to your Applications folder.
Needs macOS 13 or later.

### Opening it the first time

The app is ad-hoc signed but not notarized by Apple (that needs a paid developer account), so macOS
warns you the first time you open it. Right-click the app and choose **Open**. If macOS still won't
open it, go to **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.

## Building

Requires macOS and the Xcode Command Line Tools (`xcode-select --install`).

```bash
./build.sh
```

The script compiles `Video.swift` and `main.swift`, assembles `Mizzle Video.app`, signs it ad-hoc
and zips it for sharing (add `--no-open` to stop it opening the app afterwards).

**VLCKit (optional, for MKV, AVI, WebM and more):** download VLCKit for macOS from VideoLAN and put
the unpacked folder or `VLCKit.framework` next to `build.sh`, or put the `VLCKit-master` source
folder there and the script downloads the built version once. Without it the app still builds and
plays the formats macOS supports. VLCKit is not stored in this repo.

## VLCKit

The release of Mizzle Video includes **VLCKit** by VideoLAN, which is licensed under the
GNU Lesser General Public License v2.1 or later. Its licence is in
[LICENSE-VLCKit.txt](LICENSE-VLCKit.txt) and its source code is at
https://code.videolan.org/videolan/VLCKit. It sits inside the app as a separate framework
(`Mizzle Video.app/Contents/Frameworks/VLCKit.framework`) and can be replaced with your own build.
Mizzle Video is not affiliated with VideoLAN.

## Licence

Released under the GNU General Public License v3.0. See [LICENSE](LICENSE). This software comes with
no warranty.

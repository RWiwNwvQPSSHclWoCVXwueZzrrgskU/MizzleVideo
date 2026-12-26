## Mizzle Video 1.5.1

A video library and player for files on your Mac. No streaming, no accounts. It used to live inside
[Mizzle](https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/Mizzle) and is now its own app.

### Screenshots

| Player | Player with tools | Videos window |
| --- | --- | --- |
| ![The player with the tools hidden](screenshots/mizzle-player.png) | ![The player with the tools showing](screenshots/mizzle-tools.png) | ![The Videos window](screenshots/mizzle-library.png) |

### Library

- A **Videos** window with a list or picture-wall view, **Continue watching**, favourites, ratings
  and **watched folders**.
- Remembers where you stopped in every video. **Clear** empties Continue watching, and
  **Clear library…** empties the list (your video files are never deleted).
- A **playlist** for playing videos one after another, on the left of the Videos window. **Hide playlist** /
  **Show playlist** at the bottom tucks it away or brings it back.
- Built for big collections: the list and the wall stay quick, list pictures are saved once, and
  **Get all covers** saves every series cover so the whole wall shows straight away.
- Folders are looked through in the background (no freezing), with no limit on folder size.
- The bottom row shows what is loading, then a **green light** that stays on once nothing is loading.
- **Drag and drop** video files or folders onto the Videos window or the player to add them.

### Player

- Plays MP4 and MOV with macOS itself, and **MKV, AVI, WebM, WMV, FLV and more** with the bundled
  VLC engine (VLCKit).
- **Fast engine** for MP4 and MOV on Macs with Apple silicon (macOS 14.2 or later): the picture keeps up as
  you drag the seek bar and lands on the exact frame, and speed changes don't pause the video.
- Audio and subtitle tracks, subtitle files, size, colour and timing; picture controls; chapters;
  A–B loop; speed; a sleep timer; auto-play of the next video.
- **Bookmarks** at any moment, and **screenshots** of the current frame saved to a folder.
- **Skip intro**: mark a show's intro once (Intro menu) and a Skip intro button appears in every
  episode, or have intros skipped automatically.
- **Sound**: volume boost up to 300% (200% for VLC formats), and evening out loud and quiet parts.
- **AirPlay button**: choose where the sound plays, find AirPlay speakers, or send the Mac's picture to a TV.
- **File info** (⌘I, the button beside Repeat, or right-click a video in the list): the type of file, its
  resolution, codecs, sound and subtitles, and which player it uses and why.
- **Preview while scrubbing**: point at the seek bar to see a picture of that moment (MP4 and MOV).
- **Full screen** (F, or double-click the video): the video fills the display, and the controls and pointer fade away
  until you move the mouse.
- **Mini player** (⇧⌘M): a small video window that floats above everything, with controls when
  you point at it.
- Both windows keep their blue button in the bottom right: **Playlist** (⌘L) in the player opens
  the Videos window, and **Mizzle Video Player** (⌘1) brings the player back.
- **About** and **Help** (⌘?) list every feature and shortcut.

| Key | Action |
|---|---|
| Space | Play or pause |
| ← / → | Back or forward 10 seconds |
| ↑ / ↓ | Volume up or down |
| F, or double-click the video | Full screen, in and out (Esc also leaves it) |
| H | In full screen, hide or show the controls |
| M | Mute |
| N / P | Next or previous video |
| [ / ] | Slower or faster playback |
| S / B | Screenshot / bookmark this moment |
| , / . | Back or forward one frame |
| I | Skip the intro |
| T | Show or hide the tools (Speed to Bookmarks) |
| ⌘I | File info |
| ⇧⌘M | Mini player (Esc to leave it) |
| ⌘? | Help and shortcuts |

### Menu bar

- **Click** the icon to show or hide the player.
- **Right-click** it for play/pause, next, previous, mute, the library and Quit.
- Video keeps playing after the window is closed.
- The right-click menu shows how long the app has been running (**Uptime**).

### Coming from Mizzle

On first launch, Mizzle Video copies your library, favourites, ratings and resume points from Mizzle.
Bookmarks are now kept in `~/Library/Application Support/Mizzle Video/`. Videos stored inside the
Mizzle vault still play in Mizzle itself.

### What's new in 1.5.1

- An **Auto-hide** tick box beside Hide in full screen. Untick it and the controls stay until you press Hide (or H). Press H
  again, or move the pointer to the bottom of the screen, to bring them back. Mizzle Video remembers your choice.

### What's new in 1.5

- **True full screen**: the video fills the whole display. The controls sit on top of it and fade away with the pointer
  after three seconds. Moving the mouse or pressing a key brings them back, and they stay while the video is paused.
- A **full screen button** beside the mini player one. You can also double-click the video, press F, or use the Player
  menu (⌃⌘F). Esc leaves full screen.
- A **Hide** button (or H) puts the controls away at once. They stay away while the video is paused, until you move the
  mouse properly or press a key.
- Subtitles move up while the controls are showing, so they aren't covered.

### What's new in 1.4

- An **AirPlay button** on the player. It lists your speakers and headphones, and opens the Mac's Sound settings
  to find AirPlay speakers, or Displays settings to show the picture on a TV. Choosing an output here changes it
  for the whole Mac.
- While the sound goes to AirPlay, the standard player is used, because it keeps the picture in step.
- If the Mac can't give the fast engine a video decoder, it tries a few times and then hands the video to the
  standard player, instead of freezing.
- A jump that stalls is tried again, and then handed to the standard player, instead of counting as done.
- Bookmarks: a failed save now says so. A damaged bookmarks file is kept, and never written over.
- Screenshots taken in the same second no longer replace each other.

### What's new in 1.3

- File info: see what type of file a video is, what is inside it, and which player it uses

### What's new in 1.2

- Fast engine for MP4 and MOV, adapted from [FFWD](https://github.com/Mstormer/FFWD) (turn it off in the Speed menu)
- Smoother dragging on the seek bar, and quick skips with the arrow keys add up
- Sound delay now works for MP4 and MOV with the fast engine
- Hide or show the row of tools under the player (T), and the playlist in the Videos window
- The seek bar preview sits over the video instead of covering the bar
- Builds with only the Command Line Tools for macOS 27

### What's new in 1.1.1

- A green light in the Videos window's bottom row, with loading progress before it

### What's new in 1.1

- Skip intro, volume boost and sound levelling
- Preview while scrubbing, and a mini player
- About and Help windows
- Faster library and cover wall, background folder scanning, no folder size limit
- Drag and drop
- Playlist on the left of the Videos window, buttons along the bottom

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

The script compiles the `.swift` files, assembles `Mizzle Video.app`, signs it ad-hoc
and zips it for sharing (add `--no-open` to stop it opening the app afterwards).

**VLCKit (optional, for MKV, AVI, WebM and more):** download VLCKit for macOS from VideoLAN and put
the unpacked folder or `VLCKit.framework` next to `build.sh`, or put the `VLCKit-master` source
folder there and the script downloads the built version once. If Mizzle Video is already in your
Applications folder, the script takes VLCKit from there. Without it the app still builds and
plays the formats macOS supports. VLCKit is not stored in this repo.

## VLCKit

The release of Mizzle Video includes **VLCKit** by VideoLAN, which is licensed under the
GNU Lesser General Public License v2.1 or later. Its licence is in
[LICENSE-VLCKit.txt](LICENSE-VLCKit.txt) and its source code is at
https://code.videolan.org/videolan/VLCKit. It sits inside the app as a separate framework
(`Mizzle Video.app/Contents/Frameworks/VLCKit.framework`) and can be replaced with your own build.
Mizzle Video is not affiliated with VideoLAN.

## FFWD

The fast engine and parts of the playback code are adapted from [FFWD](https://github.com/Mstormer/FFWD), copyright © 2026
Mstormer, licensed under the GNU General Public License v3 or any later version. They were changed for Mizzle Video in
December 2026; each file says how.

- `FFWDEngine.swift`: the video engine itself.
- `FastPlayer.swift`: how it is connected to Mizzle, with FFWD's hand-over between dragging and playing.
- `Scrub.swift`, and `startNow` and `prepareTracks` in `Video.swift`: dragging, starting and subtitle lists with AVPlayer.

The fast engine plays MP4 and MOV on Macs with Apple silicon and macOS 14.2 or later. Files with built-in subtitles, turned
phone videos, Dolby Vision, files on network drives, and videos with changed colours use the standard macOS player, as do
Intel Macs and older macOS versions. It can be turned off in the **Speed** menu.

Mizzle Video is not affiliated with FFWD.

## Licence

Released under the GNU General Public License v3.0. See [LICENSE](LICENSE). This software comes with
no warranty.

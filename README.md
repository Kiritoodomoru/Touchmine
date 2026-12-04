# Touchmine

A native macOS Swift (AppKit) menu bar utility that displays real-time, time-synced song lyrics, full-height album cover art, and a live Bass → Mid → Treble audio spectrum wave directly inside the MacBook Pro Touch Bar Control Strip — supporting **YouTube Music in Safari [Locked]** (default), **Spotify [Locked]**, and **Auto (Active Player)**.

## Quick Install (Drag & Drop)

1. Download the latest **`.dmg`** installer from [**GitHub Releases**](https://github.com/Kiritoodomoru/Touchmine/releases/latest).
2. Open the `.dmg` and drag **`Touchmine.app`** into **`Applications`**.
3. Click **Touchmine** in Applications or Spotlight to launch (first time: right-click → **Open** if macOS asks about an ad-hoc signed app).

## Features

- **Playback Source Modes (Menu Bar → Playback Source)**:
  - **YouTube Music (Safari) [Locked]** *(Default)*: Strictly locked to your `music.youtube.com` tab in Safari; other audio playing in other apps or tabs never steals focus.
  - **Spotify [Locked]**: Strictly locked to the Spotify desktop app (with cover art & playback control).
  - **Auto (Active Player)**: Automatically follows whichever active player is playing (YouTube Music in Safari, Spotify, Apple Music, or `media-control`).
- **Borderless OLED Touch Bar UI**:
  - **Left**: Full-height `60×60px` (`30×30pt` @2x) square album cover art. Tap the cover in the Control Strip to expand to the full-width Touch Bar.
  - **Center (Invisible Playback Gestures)**: Large, crisp white left-aligned lyrics with smooth fade transitions and no background box:
    - **1 tap**: Play / Pause
    - **2 taps**: Next song (Skip)
    - **3 taps**: Previous song
  - **Right**: Double-width, bottom-up **Bass → Mid → Treble** live audio spectrum wave driven by a private CoreAudio Process Tap + `vDSP` FFT at 60fps, with subtle cover-matched color gradation across Bass, Mid, and Treble.
- **Automatic DJ Mode**:
  - Automatically activates when a track's title includes `"DJ"`, `"remix"`, `"RMX"`, or `"Drop"`, **or** whenever no lyrics are available for the track.
  - Expands the wave **2.5× wider** (`70` bars in Control Strip / `100` bars in full-width) in the same clean bar style, and fires a **juggling multi-light cover-matched stage rig** where **Bass hits**, **Beat/Snare hits**, and **Treble hits** flash separate alternating lights in contrasting cover-derived colors.
- **Invisible Manual Lyric Sync (`±0.1s`)**:
  - Tap the **left half** of the beat wave to delay lyrics by **`−0.1s`**.
  - Tap the **right half** of the beat wave to advance lyrics by **`+0.1s`**.
  - A non-activating floating HUD briefly appears on your main display showing the `+` / `−` adjustment and total offset, and per-track offsets are saved automatically.
- **Smooth Local Interpolation & LRCLIB**: Maintains a 100ms `Timer` for smooth line transitions, cleans YouTube-specific tags (`- Topic`, `(Official Audio)`, `[Lyrics]`), and fetches synced lyrics from `https://lrclib.net` with in-memory caching.
- **Built-in Automatic Updates**: Checks GitHub Releases on launch and every 6 hours (or manually via Menu Bar → **Check for Updates…**). When a new release is available, it notifies you and automatically downloads, replaces, and relaunches Touchmine on approval.

## Requirements

- **Universal Binary** — works natively on **Apple Silicon (M-series)** and **Intel (`x86_64`)** MacBook Pros with Touch Bar
- **macOS 13.0+** (real-time CoreAudio FFT beat wave uses macOS 14.2+, with rhythmic fallback on macOS 13.0–14.1)
- **YouTube Music** (`music.youtube.com`) in Safari, **Spotify** desktop app, or **Apple Music**

## One-Time Setup

1. Open **Safari → Settings → Advanced** and check **Show features for web developers**.
2. In the Safari menu bar, enable **Develop → Allow JavaScript from Apple Events**.
3. On first launch, allow:
   - **Automation** permission for TouchLyrics to communicate with **Safari** / **Spotify** / **Music**.
   - **System Audio Recording Only** permission so the Bass / Mid / Treble wave reacts to live audio.

## Build, Test & Package

```bash
chmod +x build.sh

# Run unit tests (77 assertions)
./build.sh --test

# Build Universal (arm64 + x86_64) build/Touchmine.app (macOS 13+)
./build.sh

# Build + install directly into /Applications/Touchmine.app
./build.sh --install --run

# Build + package Universal drag-and-drop .dmg installer
./build.sh --dmg

# Build and launch immediately
./build.sh --run
```

## Support (Optional)

Touchmine is 100% free and open source under the [MIT License](LICENSE) — no payment or account is ever required to download, build, or use it.

If Touchmine makes your Touch Bar a little more fun and you'd like to support its development, you can optionally tip via **[Saweria](https://saweria.co/kiritoodomoru)** or use the **Sponsor** button at the top of this repository. Thank you!


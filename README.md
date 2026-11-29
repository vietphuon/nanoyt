# nanoyt

The simplest native macOS floating YouTube player that stays visible over **native macOS Full-Screen Spaces**.

One Swift file ([`nanoyt.swift`](nanoyt.swift)). `360 KB` `.app` bundle. Zero Electron, zero Xcode project, zero `ffmpeg`, zero Accessibility permissions.

---

## Why

If you code in native macOS Full-Screen Spaces (VS Code, Cursor, Antigravity, Ghostty) on an 8–16 GB Mac, watching a YouTube lecture hits two walls:

1. **Browser RAM tax:** Chrome burns ~`1.5 GB` RSS across 30+ helper processes just to play one video, pushing an 8 GB Mac into swap thrashing.
2. **Full-Screen Space isolation:** Standard `NSWindow` players (Chrome PiP, Safari, IINA, `mpv --ontop`) disappear when you swipe into a native Full-Screen Space.

`nanoyt` solves both with:
- A borderless, non-activating `NSPanel` (`collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]`, `level = .floating`) so both the video player and the `⌘⇧Y` launcher float above native Full-Screen Spaces without stealing focus.
- Native Apple `AVPlayer` + VideoToolbox hardware H.264 decode, fed by `yt-dlp` HLS streams through a tiny local `127.0.0.1` master `.m3u8` bridge (so 720p/1080p video + original-language AAC audio stay locked in one `AVPlayer` with zero `ffmpeg`).

---

## Benchmarks (M1 MacBook Air, 8 GB RAM)

Measured playing a 2-hour YouTube lecture (`kCc8FmEb1nY`):

| Player / Mode | Physical Footprint (`footprint`) | `ps` RSS (Steady / Peak) | Steady CPU | Floats over Full-Screen Spaces? |
|---|---:|---:|---:|:---:|
| **Google Chrome** (31 processes) | — | `1,493 MB` | — | No |
| **`nanoyt` 1080p (`1.5x`)** | **`45 MB`** | `59.5 MB` / `86.2 MB` | `4.7%` | **Yes** |
| **`nanoyt` 720p (default)** | **`44 MB`** | `97.8 MB` / `97.8 MB` | `3.6%` | **Yes** |
| **`nanoyt` Audio-only pill** | **`37 MB`** | `78.3 MB` / `85.3 MB` | `0.2%` | **Yes** |

> Note: macOS `ps` RSS includes ~45 MB of shared AppKit/AVFoundation dyld pages. `footprint` (`phys_footprint`) matches Activity Monitor's real memory pressure (~**33× lower** than Chrome).

---

## Features (v0.1)

- **Menu-bar app + global `⌘⇧Y` launcher** (Carbon `RegisterEventHotKey`, zero Accessibility permission):
  - Auto-fills a YouTube URL from your clipboard if present.
  - Or type any query to run `yt-dlp ytsearch5:` and pick from top 5 results (`↑` / `↓` / `Enter` or click).
- **Borderless floating player (`16:9` aspect-locked)**:
  - Drag anywhere, resize freely, or snap to any of the 4 screen corners (`↖ ↗ ↙ ↘` hover buttons or `1`–`4` keys).
- **Minimal hover controls**:
  - Play/Pause, scrub bar with **YouTube chapter tick marks**, current chapter label + prev/next buttons (`[` / `]`), `±10s`, speed (`1x`, `1.25x`, `1.5x`, `2x`), quality toggle (`720p` default / `1080p`), on-demand **Subtitles (`CC`)**, mute, **volume slider**, and close.
- **1-click Audio-only pill (`headphones` / `A`)**:
  - Drops the video decoder and collapses into a `280×48` floating pill over Full-Screen Spaces (`0.2%` CPU).
- **macOS Now Playing (`MPRemoteCommandCenter`)**:
  - MacBook hardware Play/Pause key (`F8`), Control Center, and AirPods control `nanoyt` globally with zero permissions.
- **Optional CLI flags**:
  ```zsh
  ./NanoYT.app/Contents/MacOS/NanoYT --play "https://www.youtube.com/watch?v=kCc8FmEb1nY" --1080p --speed 1.5
  ```
  Supported flags: `--play <url>`, `--1080p`, `--audio`, `--cc`, `--mute`, `--speed <1|1.25|1.5|2>`, `--seek <sec>`, `--corner <1..4>`.

---

## Quick Start

### Requirements
- macOS 13+ (Apple Silicon or Intel)
- `yt-dlp` (`brew install yt-dlp`)
- Xcode Command Line Tools (`xcode-select --install`) for building from source

### Build & Run
```zsh
brew install yt-dlp
git clone https://github.com/<your-username>/nanoyt.git
cd nanoyt
./build.sh
open -g NanoYT.app
```

Press **`⌘⇧Y`** (or click the menu-bar icon) anywhere — including inside a Full-Screen IDE — to paste a link or search YouTube. Right-click the menu-bar icon to quit.

### Homebrew Cask (Template)
A template cask is included at [`Casks/nanoyt.rb`](Casks/nanoyt.rb) with `depends_on formula: "yt-dlp"` ready to wire up to a GitHub Release `.zip` and Homebrew tap.

---

## Shortcuts

| Shortcut | Scope | Action |
|---|---|---|
| `⌘⇧Y` | Global | Open / hide floating URL & search bar |
| `F8` / AirPods | Global | Play / Pause (macOS Now Playing) |
| `Space` | Focused player | Play / Pause |
| `←` / `→` | Focused player | Seek `-10s` / `+10s` |
| `[` / `]` | Focused player | Previous / Next YouTube chapter |
| `C` | Focused player | Toggle Subtitles (`CC`) |
| `↑` / `↓` | Focused player | Volume `+10%` / `-10%` |
| `1` `2` `3` `4` | Focused player | Snap to Top-Left / Top-Right / Bottom-Left / Bottom-Right |
| `A` | Focused player | Toggle Video ↔ Audio-only pill |
| `M` | Focused player | Mute / Unmute |

---

## License

MIT — see [`LICENSE`](LICENSE).

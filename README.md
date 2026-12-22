# nanotube

> **Project Status: Feature-Complete Appliance (`v0.2.0` · 2026-12-22)** — `nanotube` (formerly `nanoyt`) is intentionally frozen with no feature roadmap. While our companion browser experiment ([`nanoweb`](https://github.com/vietphuon/nanoweb)) was concluded under the lessons in [The Bitter Lesson of Nano Software](https://github.com/vietphuon/nanoweb/blob/main/BITTER_LESSON.md), `nanotube` solves one narrow gap neither Chrome nor Safari closes (`47 MB` 1080p hardware decode floating over native macOS Full-Screen Spaces during coding/`tmux` sessions). Active development is stopped; future changes are limited to fixing real playback breakages (and running `brew upgrade yt-dlp` when YouTube shifts stream signatures).

![nanotube](assets/hero.png)

The simplest native macOS floating YouTube player that actually stays visible over **native macOS Full-Screen Spaces**.

The entire application lives in one Swift file ([`nanotube.swift`](nanotube.swift), ~4,000 lines) and compiles via `swiftc` into a single native `.app` bundle. Zero Electron, zero Xcode project, zero `ffmpeg`, zero Accessibility permissions.

---

## Why

If you code inside native macOS Full-Screen Spaces (VS Code, Cursor, Antigravity, Ghostty, etc.) on an 8–16 GB MacBook and want a technical talk playing in the corner, you hit two immediate walls:

1. **Browser memory tax.** Even a single clean 1080p YouTube tab in Chrome burns `~708 MB` of physical memory (`1.58 GB` RSS across `14` processes) and `~31%` CPU. On an 8 GB Mac alongside an editor and local tooling, that pushes you straight into swap.
2. **Full-Screen Space isolation.** Standard `NSWindow` players (Chrome PiP, Safari, IINA, `mpv --ontop`) disappear the moment you swipe into a native Full-Screen Space.

`nanotube` fixes both using two small native macOS primitives:
- A borderless, non-activating `NSPanel` (`collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]`, `level = .floating`) paired with a Carbon `RegisterEventHotKey` (`⌘⇧Y`) launcher at `.statusBar` level, so both the player and search bar float cleanly over Full-Screen Spaces without stealing focus.
- Native Apple `AVPlayer` + VideoToolbox hardware H.264 decode, fed by `yt-dlp` HLS streams through a tiny loopback `127.0.0.1` master `.m3u8` bridge (`HLSBridge`). That keeps up to 1080p video and original-language AAC audio locked inside one `AVPlayer` with zero `ffmpeg` remuxing.

---

## Benchmarks

Measured on an **M1 MacBook Air (8 GB RAM)** playing the same 2-hour YouTube lecture (*"Let's build GPT"*, `kCc8FmEb1nY`) at `1.5x` playback speed over a 10-second steady-state window using macOS `footprint` and `ps`:

| Player / Mode | Processes | `phys_footprint` (Median / Peak) | `ps` RSS (Median / Peak) | Mean CPU | Floats over Full-Screen Spaces? |
|---|---:|---:|---:|---:|:---:|
| **Google Chrome** (clean 1-tab, `1080p`) | `14` | **`708.1 MB`** / `741.8 MB` | `1,578.8 MB` / `1,634.4 MB` | `31.4%` | No |
| **`nanotube` 1080p** (`1920×1080`) | `1` | **`47.3 MB`** / `47.7 MB` | `102.5 MB` / `102.9 MB` | `6.4%` | **Yes** |
| **`nanotube` 720p** (`1280×720`, default) | `1` | **`48.0 MB`** / `48.3 MB` | `103.2 MB` / `103.5 MB` | `4.9%` | **Yes** |
| **`nanotube` Audio-only pill** (`280×48`) | `1` | **`40.0 MB`** / `40.3 MB` | `92.5 MB` / `92.7 MB` | `2.0%` | **Yes** |

That is **`15×` lower physical memory** (`47 MB` vs `708 MB`) and **`4.9×` lower CPU** (`6.4%` vs `31.4%`) at 1080p against a brand-new single-tab Chrome profile.

Notes on measurement:
- Chrome was launched in a fresh temporary `--user-data-dir` (`--headless=new`) with 1 tab, verified via DevTools Protocol to be actively decoding `1920×1080` (`hd1080`) at `1.5x`. Typical multi-tab Chrome sessions routinely sit at `1.5–4+ GB`.
- `phys_footprint` matches Activity Monitor's Memory column; `ps` RSS includes ~`50 MB` of shared AppKit/AVFoundation dyld pages. Hardware H.264 decode runs in macOS's system `VTDecoderXPCService`.

### Test machine

| Spec | Value |
|---|---|
| Machine | MacBook Air (M1, 2020 · `MacBookAir10,1`) |
| Chip | Apple M1 (8-core CPU: 4P + 4E, 7-core GPU) |
| Memory | 8 GB unified |
| Display | 2560 × 1600 Retina (built-in) |
| macOS | 27.0.1 (`26A434`) |
| Toolchain | Swift 6.4.2 · `yt-dlp` 2026.11.23 |
| Baseline browser | Google Chrome 158.0.8127.88 |

---

## Quick start

### Requirements
- macOS 13+ (Apple Silicon or Intel)
- `yt-dlp` (`brew install yt-dlp`)
- Xcode Command Line Tools (`xcode-select --install`) if building from source

### Build from source (recommended)

Building locally takes ~5 seconds and avoids macOS Gatekeeper prompts:

```zsh
brew install yt-dlp
git clone https://github.com/vietphuon/nanotube.git
cd nanotube
./build.sh
open -g NanoTube.app
```

Press **`⌘⇧Y`** (or click the menu-bar icon) anywhere — including inside a Full-Screen IDE — to paste a YouTube link or search YouTube directly. Right-click the menu-bar icon to quit.

### Prebuilt release binary

Download `NanoTube-0.2.0.zip` from [GitHub Releases](https://github.com/vietphuon/nanotube/releases), unzip `NanoTube.app` into `/Applications`, and install `yt-dlp` (`brew install yt-dlp`).

Because `v0.2.0` is ad-hoc signed without a paid Apple Developer notarization certificate, macOS Gatekeeper will quarantine the downloaded zip on first launch. Clear quarantine once:

```zsh
xattr -cr /Applications/NanoTube.app
open -g /Applications/NanoTube.app
```

A Homebrew Cask definition is also included at [`Casks/nanotube.rb`](Casks/nanotube.rb) (`depends_on formula: "yt-dlp"`).

### Optional CLI flags

```zsh
./NanoTube.app/Contents/MacOS/NanoTube --play "https://www.youtube.com/watch?v=kCc8FmEb1nY" --speed 2
```

Supported flags: `--play <url>`, `--audio`, `--cc`, `--mute`, `--speed <1|2>`, `--corner <1..4>`, `--cookies <off|chrome|safari|brave|arc|firefox>` (`--1080p` is accepted as a no-op since 1080p is always the target). Set `NANOTUBE_DEBUG=1` for stderr playback diagnostics.

---

## Shortcuts

| Shortcut | Scope | Action |
|---|---|---|
| `⌘⇧Y` | Global | Open / hide floating Navigator HUD (`Channel` · `Pinned` · `Rewatched` · `Continue`) |
| `⌘1`–`⌘4` | Navigator HUD | Switch between `Channel`, `Pinned`, `Rewatched`, and `Continue` tabs |
| `⌘Enter` | Navigator HUD | Jump to the selected video's channel |
| `F8` / AirPods | Global | Play / Pause (via macOS Now Playing) |
| `Space` | Focused player | Play / Pause |
| `←` / `→` | Focused player | Seek `-10s` / `+10s` |
| `[` / `]` | Focused player | Previous / Next YouTube chapter |
| `G` | Focused player | Browse the current video's channel in the Navigator HUD |
| `S` | Focused player | Toggle playback speed (`1x` / `2x`) |
| `C` | Focused player | Toggle Subtitles (`CC`, auto-matched to video's spoken language, remembered across videos) |
| `↑` / `↓` | Focused player | Volume `+10%` / `-10%` |
| `1` `2` `3` `4` | Focused player | Snap to Top-Left / Top-Right / Bottom-Left / Bottom-Right |
| `A` | Focused player | Toggle Video ↔ Audio-only pill (`280×48`) |
| `M` | Focused player | Mute / Unmute |

---

## How it works (code tour)

Everything is in [`nanotube.swift`](nanotube.swift), organized top-to-bottom so you can read it in one sitting:

- **`WatchLedger` & `ThumbLoader`** — Local-first JSON watch ledger (`~/Library/Application Support/NanoTube/ledger.json`, `pinned.json`, and append-only `events.jsonl`) tracking resume positions, speed-invariant replay ratios, micro-rewinds, spaced returns (`>= 7d` apart), and optional one-click Google Takeout (`watch-history.json`) imports. `ThumbLoader` fetches YouTube's built-in 50% midpoint frame (`mq2.jpg`, ~6 KB, HackerTube-style anti-clickbait) into a bounded cache that clears whenever the HUD closes.
- **`HLSBridge`** — Minimal loopback `NWListener` on an ephemeral `127.0.0.1` port serving a 6-line master `.m3u8` that pairs `yt-dlp`'s best H.264 HLS video variant up to `1080p` (with a silent `480p` ABR fallback) with the original-language AAC HLS audio track (`234-*`). Falls back to progressive MP4 if HLS is unavailable.
- **`Extractor` & `CaptionCache`** — Invokes `yt-dlp` with a trimmed `--print` JSON projection, fetches scrollable channel `/videos` lists (`--flat-playlist`) and search results, polls pinned channels in parallel via YouTube RSS (~0.35s, with Shorts detection), and fetches spoken-language `json3` captions directly via YouTube's Innertube `ANDROID` API (avoiding `web`/`tv` 429 rate limits) with a 10 MB local disk cache and single-track `yt-dlp` fallback.
- **`FloatingPanel`, `PlayerView`, `AudioPillView`** — Non-activating `16:9` aspect-locked `NSPanel` with hover controls (browse-channel button, chapter ticks, `±10s`, `CC`, `1x`/`2x` speed, hover-reveal vertical volume slider) and a `280×48` audio-only pill that detaches `AVPlayerLayer` and switches to the audio-only HLS stream.
- **`LauncherController`** — `.statusBar`-level scrollable 4-tab Navigator HUD (`Channel`, `Pinned`, `Rewatched`, `Continue`) with `Longs 20m+` and `No Shorts` filters, `@handle` browsing, auto-resume, and focus restoration on dismiss.
- **`PlayerController` & `AppDelegate`** — Wires `AVPlayer`, `WatchLedger`, `MPRemoteCommandCenter` / `MPNowPlayingInfoCenter` (hardware `F8` and AirPods controls), global Carbon `⌘⇧Y` hotkey, and the menu-bar icon.

---

## Scope & limitations

`nanotube` is intentionally small and opinionated:
- **No browser chrome:** No YouTube home feed, recommendations, comments, playlists, or account login. Paste a URL or search, watch, close.
- **Spoken-language captions:** On-demand `CC` auto-matches the video's spoken language (preferring manual over auto-generated, e.g., English or Vietnamese) and caches cues locally under `~/Library/Caches/NanoTube/captions/`.
- **VPN / shared IPs:** YouTube may ask you to sign in ("confirm you're not a bot") on VPNs or Cloudflare WARP. Right-click the menu-bar icon → **Browser Cookies** (`Chrome`, `Safari`, `Brave`, `Arc`, `Firefox`) to pass `--cookies-from-browser` to `yt-dlp`.
- **Depends on `yt-dlp`:** When YouTube changes stream signatures, run `brew upgrade yt-dlp`.

---

## License

MIT — see [`LICENSE`](LICENSE).

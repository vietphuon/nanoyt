// nanoyt — Minimal native macOS floating YouTube player.
// Floats over native macOS Full-Screen Spaces via borderless NSPanel + AVPlayer (VideoToolbox).
// Build: ./build.sh  |  Requires: yt-dlp (brew install yt-dlp)

import AppKit
import AVFoundation
import Carbon
import MediaPlayer
import Network

// MARK: - Models & Helpers

enum Quality: String {
    case p720 = "720p"
    case p1080 = "1080p"
}

enum PlaybackMode {
    case video
    case audioPill
}

enum Corner: Int {
    case topLeft = 1, topRight = 2, bottomLeft = 3, bottomRight = 4
}

enum CookieBrowser: String, CaseIterable {
    case off = ""
    case chrome = "chrome"
    case safari = "safari"
    case brave = "brave"
    case arc = "arc"
    case firefox = "firefox"

    var label: String {
        switch self {
        case .off: return "Off"
        case .chrome: return "Chrome"
        case .safari: return "Safari"
        case .brave: return "Brave"
        case .arc: return "Arc"
        case .firefox: return "Firefox"
        }
    }

    private static let defaultsKey = "nanoyt.cookieBrowser"
    static var current: CookieBrowser {
        get { CookieBrowser(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .off }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }
}

struct VideoStream {
    let url: String
    let width: Int
    let height: Int
    let vcodec: String
    let tbr: Double
    let isMuxed: Bool
}

struct Chapter {
    let start: Double
    let end: Double
    let title: String
}

struct CaptionCue {
    let start: Double
    let end: Double
    let text: String
}

struct TrackInfo {
    let sourceURL: String
    let title: String
    let channel: String
    let duration: Double
    let hlsLow: VideoStream?
    let hls720: VideoStream?
    let hls1080: VideoStream?
    let hlsAudioURL: String?
    let directAudioURL: String?
    let fallbackMP4URL: String?
    let headers: [String: String]
    let chapters: [Chapter]

    var hasDistinct1080: Bool {
        guard let v1080 = hls1080, v1080.height > 720 else { return false }
        return v1080.url != hls720?.url
    }
}

struct SearchResult {
    let id: String
    let title: String
    let channel: String
    let duration: Double?

    var url: String { "https://www.youtube.com/watch?v=\(id)" }
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    let total = Int(seconds)
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}

func isYouTubeURL(_ raw: String) -> Bool {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let u = URL(string: s), let host = u.host?.lowercased() else { return false }
    let validHosts = ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be"]
    return validHosts.contains(host)
}

func findYTDLP() -> String? {
    if let env = ProcessInfo.processInfo.environment["NANOYT_YTDLP"],
       FileManager.default.isExecutableFile(atPath: env) { return env }
    for path in ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp", "/usr/bin/yt-dlp"] {
        if FileManager.default.isExecutableFile(atPath: path) { return path }
    }
    return nil
}

func activeScreen() -> NSScreen {
    let mouse = NSEvent.mouseLocation
    return NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens[0]
}

// MARK: - Local Loopback HLS Master Playlist Server
// Combines yt-dlp's separate HLS H.264 video + original-language AAC audio playlists
// so a single AVPlayer decodes 720p/1080p on hardware with zero ffmpeg and zero A/V drift.

final class HLSBridge {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "nanoyt.hls")
    private let lock = NSLock()
    private var manifests: [String: Data] = [:]
    private var counter = 0
    private(set) var port: UInt16 = 0

    func start() {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let l = try? NWListener(using: params) else { return }
        l.stateUpdateHandler = { [weak self] state in
            if case .ready = state, let p = l.port?.rawValue {
                self?.port = p
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        l.start(queue: queue)
        listener = l
    }

    func register(variants: [VideoStream], audioURL: String) -> URL? {
        guard port != 0, !variants.isEmpty else { return nil }
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:4",
            "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"Original\",DEFAULT=YES,AUTOSELECT=YES,URI=\"\(audioURL)\""
        ]
        var seenURLs = Set<String>()
        for v in variants where seenURLs.insert(v.url).inserted {
            let bw = max(250_000, Int(v.tbr * 1000))
            lines.append("#EXT-X-STREAM-INF:BANDWIDTH=\(bw),RESOLUTION=\(v.width)x\(v.height),CODECS=\"\(v.vcodec),mp4a.40.2\",AUDIO=\"a\"")
            lines.append(v.url)
        }
        let m3u8 = lines.joined(separator: "\n") + "\n"
        lock.lock()
        counter += 1
        let path = "/stream-\(counter).m3u8"
        manifests = [path: Data(m3u8.utf8)]
        lock.unlock()
        return URL(string: "http://127.0.0.1:\(port)\(path)")
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else {
                conn.cancel(); return
            }
            let firstLine = req.split(separator: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : ""
            self.lock.lock()
            let body = self.manifests[path]
            self.lock.unlock()

            let response: Data
            if let body {
                let head = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                response = Data(head.utf8) + body
            } else {
                response = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
            conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
        }
    }
}

// MARK: - yt-dlp Extractor

final class Extractor {
    private let queue = DispatchQueue(label: "nanoyt.ytdlp", qos: .userInitiated)
    private var activeProcess: Process?
    private let procLock = NSLock()

    func cancelActive() {
        procLock.lock()
        let p = activeProcess
        activeProcess = nil
        procLock.unlock()
        if let p, p.isRunning { p.terminate() }
    }

    func extract(url: String, completion: @escaping (Result<TrackInfo, Error>) -> Void) {
        // Project only the fields we need so yt-dlp skips megabytes of automatic_captions.
        let template = "%(.{title,channel,uploader,duration,url,http_headers,formats,chapters})#j"
        let browser = CookieBrowser.current
        let cookieArgs = browser == .off ? [] : ["--cookies-from-browser", browser.rawValue]
        let defaultArgs = cookieArgs + ["--no-playlist", "--no-warnings", "--print", template, url]

        func parseAndComplete(_ result: Result<Data, Error>, allowFallback: Bool) {
            switch result {
            case .failure(let err):
                if allowFallback {
                    self.runYTDLP(args: defaultArgs) { parseAndComplete($0, allowFallback: false) }
                } else {
                    completion(.failure(err))
                }
            case .success(let data):
                autoreleasepool {
                    do {
                        let info = try Self.parseTrack(data, sourceURL: url)
                        completion(.success(info))
                    } catch {
                        if allowFallback {
                            self.runYTDLP(args: defaultArgs) { parseAndComplete($0, allowFallback: false) }
                        } else {
                            completion(.failure(error))
                        }
                    }
                }
            }
        }

        if browser == .off {
            // Try visionos first when unauthenticated: returns HLS directly without deno JS solver.
            let fastArgs = [
                "--no-playlist", "--no-warnings", "--ignore-no-formats-error",
                "--extractor-args", "youtube:player_client=visionos",
                "--print", template, url
            ]
            runYTDLP(args: fastArgs) { parseAndComplete($0, allowFallback: true) }
        } else {
            // visionos does not support cookies; use cookie-capable default clients directly.
            runYTDLP(args: defaultArgs) { parseAndComplete($0, allowFallback: false) }
        }
    }

    func fetchCaptions(url: String, completion: @escaping (Result<[CaptionCue], Error>) -> Void) {
        guard let bin = findYTDLP() else {
            completion(.failure(NSError(domain: "nanoyt", code: 1, userInfo: [NSLocalizedDescriptionKey: "yt-dlp not found"])))
            return
        }
        let browser = CookieBrowser.current
        DispatchQueue.global(qos: .userInitiated).async {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nanoyt-cc-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let outPrefix = dir.appendingPathComponent("sub").path
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bin)
            let cookieArgs = browser == .off ? [] : ["--cookies-from-browser", browser.rawValue]
            proc.arguments = cookieArgs + [
                "--no-playlist", "--no-warnings", "--skip-download", "--ignore-no-formats-error",
                "--write-subs", "--write-auto-subs", "--sub-lang", "en,en-US,en-orig",
                "--sub-format", "vtt", "-o", outPrefix, url
            ]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
            proc.environment = env
            proc.standardOutput = Pipe()
            let errPipe = Pipe()
            proc.standardError = errPipe

            do { try proc.run() } catch { completion(.failure(error)); return }
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()

            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            guard let vttURL = files.first(where: { $0.pathExtension == "vtt" }),
                  let raw = try? String(contentsOf: vttURL, encoding: .utf8) else {
                let errText = String(data: errData, encoding: .utf8) ?? ""
                let msg = errText.contains("429") ? "Captions rate-limited (429)" : "No English captions available"
                completion(.failure(NSError(domain: "nanoyt", code: 4, userInfo: [NSLocalizedDescriptionKey: msg])))
                return
            }
            let cues = Self.parseVTT(raw)
            completion(.success(cues))
        }
    }

    func search(query: String, completion: @escaping (Result<[SearchResult], Error>) -> Void) {
        // Fetch 10 candidates so we still return 5 playable videos after filtering out channels/playlists.
        runYTDLP(args: ["ytsearch10:\(query)", "--flat-playlist", "-J", "--no-warnings"]) { result in
            switch result {
            case .failure(let err):
                completion(.failure(err))
            case .success(let data):
                do {
                    let items = try Self.parseSearch(data)
                    completion(.success(items))
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    private func runYTDLP(args: [String], completion: @escaping (Result<Data, Error>) -> Void) {
        guard let bin = findYTDLP() else {
            completion(.failure(NSError(domain: "nanoyt", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "yt-dlp not found. Run: brew install yt-dlp"
            ])))
            return
        }
        cancelActive()
        queue.async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bin)
            proc.arguments = args
            var env = ProcessInfo.processInfo.environment
            let extraPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            env["PATH"] = extraPath + ":" + (env["PATH"] ?? "")
            proc.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            self?.procLock.lock()
            self?.activeProcess = proc
            self?.procLock.unlock()

            do {
                try proc.run()
            } catch {
                completion(.failure(error))
                return
            }

            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()

            if proc.terminationReason == .uncaughtSignal { return } // cancelled

            if proc.terminationStatus != 0 || outData.isEmpty {
                let rawErr = String(data: errData, encoding: .utf8) ?? ""
                let msg: String
                if rawErr.contains("Sign in to confirm") || rawErr.contains("not a bot") {
                    msg = "YouTube requested sign-in on this IP/VPN.\nRight-click menu bar → Browser Cookies (or disable VPN)."
                } else {
                    msg = rawErr.split(separator: "\n").last.map(String.init) ?? "yt-dlp failed (code \(proc.terminationStatus))"
                }
                completion(.failure(NSError(domain: "nanoyt", code: Int(proc.terminationStatus), userInfo: [
                    NSLocalizedDescriptionKey: msg
                ])))
                return
            }
            completion(.success(outData))
        }
    }

    private static func parseTrack(_ data: Data, sourceURL: String) throws -> TrackInfo {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "nanoyt", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid yt-dlp JSON"])
        }
        let title = root["title"] as? String ?? "Untitled"
        let channel = (root["channel"] as? String) ?? (root["uploader"] as? String) ?? "YouTube"
        let duration = (root["duration"] as? Double) ?? Double(root["duration"] as? Int ?? 0)
        let formats = root["formats"] as? [[String: Any]] ?? []

        // Pick original-language audio first (language_preference == 10 or "original" in format_note).
        func audioRank(_ f: [String: Any]) -> (Int, Int, Int, Double) {
            let langPref = (f["language_preference"] as? Int) ?? 0
            let note = (f["format_note"] as? String ?? "").lowercased()
            let isOrig = note.contains("original") ? 1 : 0
            let fid = f["format_id"] as? String ?? ""
            let isHigh = fid.hasPrefix("234") ? 1 : 0
            let br = (f["abr"] as? Double) ?? (f["tbr"] as? Double) ?? 0
            return (langPref, isOrig, isHigh, br)
        }

        // 1. HLS audio track (vcodec == "none", protocol contains "m3u8", height == nil)
        let hlsAudios = formats.filter { f in
            let proto = f["protocol"] as? String ?? ""
            let vcodec = f["vcodec"] as? String ?? "none"
            return proto.contains("m3u8") && vcodec == "none" && f["height"] == nil && (f["url"] as? String) != nil
        }.sorted { audioRank($0) > audioRank($1) }
        let hlsAudioURL = hlsAudios.first?["url"] as? String

        // 2. Direct M4A audio track for ultra-low-RAM Audio-only mode
        let directAudios = formats.filter { f in
            let proto = f["protocol"] as? String ?? ""
            let ext = f["ext"] as? String ?? ""
            let vcodec = f["vcodec"] as? String ?? "none"
            let acodec = f["acodec"] as? String ?? ""
            return proto.hasPrefix("http") && ext == "m4a" && vcodec == "none" && acodec.hasPrefix("mp4a") && (f["url"] as? String) != nil
        }.sorted { audioRank($0) > audioRank($1) }
        let directAudioURL = (directAudios.first?["url"] as? String) ?? hlsAudioURL

        // 3. HLS H.264 (avc1) video tracks for hardware VideoToolbox decode
        func bestHLSVideo(maxHeight: Int) -> VideoStream? {
            let candidates = formats.compactMap { f -> VideoStream? in
                let proto = f["protocol"] as? String ?? ""
                let vcodec = f["vcodec"] as? String ?? ""
                let h = f["height"] as? Int ?? 0
                let w = f["width"] as? Int ?? 0
                guard proto.contains("m3u8"), vcodec.hasPrefix("avc1"), h > 0, h <= maxHeight,
                      let url = f["url"] as? String else { return nil }
                let acodec = f["acodec"] as? String ?? "none"
                let tbr = (f["tbr"] as? Double) ?? Double(h) * 2.5
                return VideoStream(url: url, width: w > 0 ? w : (h * 16 / 9), height: h, vcodec: vcodec, tbr: tbr, isMuxed: acodec != "none")
            }
            return candidates.sorted { ($0.height, $0.tbr) > ($1.height, $1.tbr) }.first
        }

        let hlsLow = bestHLSVideo(maxHeight: 480)
        let hls720 = bestHLSVideo(maxHeight: 720)
        let hls1080 = bestHLSVideo(maxHeight: 1080)

        // 4. Progressive muxed MP4 fallback (format 18 etc.)
        let muxedMP4s = formats.filter { f in
            let proto = f["protocol"] as? String ?? ""
            let ext = f["ext"] as? String ?? ""
            let vcodec = f["vcodec"] as? String ?? "none"
            let acodec = f["acodec"] as? String ?? "none"
            let h = f["height"] as? Int ?? 0
            return proto.hasPrefix("http") && !proto.contains("m3u8") && ext == "mp4"
                && vcodec.hasPrefix("avc1") && acodec != "none" && h <= 1080 && (f["url"] as? String) != nil
        }.sorted { (($0["height"] as? Int) ?? 0) > (($1["height"] as? Int) ?? 0) }
        let fallbackMP4 = (muxedMP4s.first?["url"] as? String) ?? (root["url"] as? String)

        let headers = (hlsAudios.first?["http_headers"] as? [String: String])
            ?? (muxedMP4s.first?["http_headers"] as? [String: String])
            ?? (root["http_headers"] as? [String: String])
            ?? [:]

        if hls720 == nil && hls1080 == nil && fallbackMP4 == nil && directAudioURL == nil {
            throw NSError(domain: "nanoyt", code: 3, userInfo: [NSLocalizedDescriptionKey: "No playable H.264/AAC stream found"])
        }

        let rawChapters = root["chapters"] as? [[String: Any]] ?? []
        let chapters: [Chapter] = rawChapters.compactMap { c in
            guard let title = c["title"] as? String else { return nil }
            let start = (c["start_time"] as? Double) ?? Double(c["start_time"] as? Int ?? 0)
            let end = (c["end_time"] as? Double) ?? Double(c["end_time"] as? Int ?? 0)
            return Chapter(start: start, end: end, title: title)
        }.sorted { $0.start < $1.start }

        return TrackInfo(
            sourceURL: sourceURL,
            title: title, channel: channel, duration: duration,
            hlsLow: hlsLow, hls720: hls720, hls1080: hls1080,
            hlsAudioURL: hlsAudioURL, directAudioURL: directAudioURL,
            fallbackMP4URL: fallbackMP4, headers: headers,
            chapters: chapters
        )
    }

    private static func parseVTT(_ raw: String) -> [CaptionCue] {
        func parseTimestamp(_ s: String) -> Double? {
            let clean = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            let parts = clean.split(separator: ":")
            guard parts.count >= 2 else { return nil }
            if parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) {
                return h * 3600 + m * 60 + sec
            }
            if parts.count == 2, let m = Double(parts[0]), let sec = Double(parts[1]) {
                return m * 60 + sec
            }
            return nil
        }

        func stripTags(_ s: String) -> String {
            var out = ""
            var inTag = false
            for ch in s {
                if ch == "<" { inTag = true; continue }
                if ch == ">" { inTag = false; continue }
                if !inTag { out.append(ch) }
            }
            return out
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&#39;", with: "'")
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var cues: [CaptionCue] = []
        let lines = raw.components(separatedBy: .newlines)
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.contains("-->") {
                let halves = line.components(separatedBy: "-->")
                if halves.count >= 2,
                   let start = parseTimestamp(halves[0]),
                   let end = parseTimestamp(halves[1].split(separator: " ").first.map(String.init) ?? "") {
                    i += 1
                    var textLines: [String] = []
                    while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        let cleaned = stripTags(lines[i])
                        if !cleaned.isEmpty && textLines.last != cleaned {
                            textLines.append(cleaned)
                        }
                        i += 1
                    }
                    // Skip 10ms YouTube ASR transition flashes.
                    if (end - start) >= 0.05 && !textLines.isEmpty {
                        let joined = textLines.suffix(2).joined(separator: "\n")
                        if cues.last?.text != joined || (start - (cues.last?.end ?? 0)) > 0.2 {
                            cues.append(CaptionCue(start: start, end: end, text: joined))
                        }
                    }
                    continue
                }
            }
            i += 1
        }
        return cues
    }

    private static func parseSearch(_ data: Data) throws -> [SearchResult] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["entries"] as? [[String: Any]] else {
            return []
        }
        // Keep only playable video entries (skip YoutubeTab channels/playlists whose UC.../PL... IDs fail).
        let videos: [SearchResult] = entries.compactMap { e in
            guard let id = e["id"] as? String,
                  let title = e["title"] as? String,
                  id.count == 11 else { return nil }
            if let ieKey = e["ie_key"] as? String, ieKey != "Youtube" { return nil }
            if (e["_type"] as? String) == "playlist" { return nil }
            let channel = (e["channel"] as? String) ?? (e["uploader"] as? String) ?? "YouTube"
            let dur = (e["duration"] as? Double) ?? (e["duration"] as? Int).map(Double.init)
            return SearchResult(id: id, title: title, channel: channel, duration: dur)
        }
        return Array(videos.prefix(5))
    }
}

// MARK: - Custom Non-Activating Panels

final class FloatingPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) == true { return }
        super.keyDown(with: event)
    }
}

// MARK: - Chapter Tick Overlay for Scrubber

final class ChapterTicksView: NSView {
    var positions: [CGFloat] = [] { didSet { needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil } // pass clicks through to NSSlider
    override func draw(_ dirtyRect: NSRect) {
        guard !positions.isEmpty else { return }
        NSColor.white.withAlphaComponent(0.65).setFill()
        let pad: CGFloat = 6
        let usable = max(1, bounds.width - pad * 2)
        for p in positions where p > 0.005 && p < 0.995 {
            let x = pad + usable * p
            NSRect(x: x, y: bounds.midY - 3, width: 1.5, height: 6).fill()
        }
    }
}

// MARK: - Hover Video Player View

final class PlayerView: NSView {
    let playerLayer = AVPlayerLayer()
    private let overlay = NSView()
    private let topBar = NSView()
    private let bottomBar = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let chapterRow = NSStackView()
    private let chapterLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "0:00 / 0:00")
    private let scrubber = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let ticksView = ChapterTicksView()
    private let playBtn = NSButton()
    private let speedBtn = NSButton()
    private let qualityBtn = NSButton()
    private let ccBtn = NSButton()
    private let muteBtn = NSButton()
    private let volumeSlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let captionBox = NSView()
    private let captionLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")

    var isScrubbing = false
    var onPlayPause: () -> Void = {}
    var onSeekDelta: (Double) -> Void = { _ in }
    var onSeekTo: (Double) -> Void = { _ in }
    var onPrevChapter: () -> Void = {}
    var onNextChapter: () -> Void = {}
    var onCycleSpeed: () -> Void = {}
    var onToggleQuality: () -> Void = {}
    var onToggleCaptions: () -> Void = {}
    var onToggleMute: () -> Void = {}
    var onVolumeChange: (Float) -> Void = { _ in }
    var onToggleAudioOnly: () -> Void = {}
    var onClose: () -> Void = {}

    private var duration: Double = 0
    private var hasChapters = false
    private var isHovered = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 10
        layer?.masksToBounds = true

        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)

        setupCaptions()
        setupOverlay()
        setupSpinner()

        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func setupCaptions() {
        captionBox.wantsLayer = true
        captionBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.74).cgColor
        captionBox.layer?.cornerRadius = 6
        captionBox.isHidden = true
        addSubview(captionBox)

        captionLabel.textColor = .white
        captionLabel.font = .systemFont(ofSize: 13, weight: .medium)
        captionLabel.alignment = .center
        captionLabel.maximumNumberOfLines = 2
        captionLabel.lineBreakMode = .byTruncatingTail
        captionLabel.translatesAutoresizingMaskIntoConstraints = false
        captionBox.addSubview(captionLabel)
        NSLayoutConstraint.activate([
            captionLabel.leadingAnchor.constraint(equalTo: captionBox.leadingAnchor, constant: 9),
            captionLabel.trailingAnchor.constraint(equalTo: captionBox.trailingAnchor, constant: -9),
            captionLabel.topAnchor.constraint(equalTo: captionBox.topAnchor, constant: 4),
            captionLabel.bottomAnchor.constraint(equalTo: captionBox.bottomAnchor, constant: -4)
        ])
    }

    private func iconBtn(_ symbol: String, size: CGFloat = 14, tip: String, action: Selector) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!, target: self, action: action)
        b.isBordered = false
        b.contentTintColor = .white
        b.symbolConfiguration = .init(pointSize: size, weight: .semibold)
        b.toolTip = tip
        return b
    }

    private func setupOverlay() {
        overlay.wantsLayer = true
        overlay.alphaValue = 0
        addSubview(overlay)

        // Top bar
        topBar.wantsLayer = true
        topBar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        overlay.addSubview(topBar)

        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let audioBtn = iconBtn("headphones", size: 13, tip: "Audio-Only Pill (A)", action: #selector(audioTap))
        let closeBtn = iconBtn("xmark", size: 12, tip: "Close", action: #selector(closeTap))
        audioBtn.setContentHuggingPriority(.required, for: .horizontal)
        closeBtn.setContentHuggingPriority(.required, for: .horizontal)

        let topSpacer = NSView()
        topSpacer.setContentHuggingPriority(.init(1), for: .horizontal)

        let topStack = NSStackView(views: [titleLabel, topSpacer, audioBtn, closeBtn])
        topStack.spacing = 8
        topStack.alignment = .centerY
        topStack.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        topStack.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(topStack)
        NSLayoutConstraint.activate([
            topStack.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            topStack.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            topStack.topAnchor.constraint(equalTo: topBar.topAnchor),
            topStack.bottomAnchor.constraint(equalTo: topBar.bottomAnchor)
        ])

        // Bottom bar
        bottomBar.wantsLayer = true
        bottomBar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.70).cgColor
        overlay.addSubview(bottomBar)

        let prevChapBtn = iconBtn("chevron.left", size: 10.5, tip: "Previous Chapter ([)", action: #selector(prevChapTap))
        let nextChapBtn = iconBtn("chevron.right", size: 10.5, tip: "Next Chapter (])", action: #selector(nextChapTap))
        chapterLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        chapterLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        chapterLabel.lineBreakMode = .byTruncatingTail
        chapterLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chapterRow.setViews([prevChapBtn, chapterLabel, nextChapBtn], in: .leading)
        chapterRow.spacing = 6
        chapterRow.alignment = .centerY
        chapterRow.isHidden = true

        let scrubWrap = NSView()
        scrubWrap.translatesAutoresizingMaskIntoConstraints = false
        scrubber.target = self
        scrubber.action = #selector(scrubChanged(_:))
        scrubber.isContinuous = true
        scrubber.controlSize = .mini
        scrubber.translatesAutoresizingMaskIntoConstraints = false
        ticksView.translatesAutoresizingMaskIntoConstraints = false
        scrubWrap.addSubview(scrubber)
        scrubWrap.addSubview(ticksView)
        NSLayoutConstraint.activate([
            scrubWrap.heightAnchor.constraint(equalToConstant: 14),
            scrubber.leadingAnchor.constraint(equalTo: scrubWrap.leadingAnchor),
            scrubber.trailingAnchor.constraint(equalTo: scrubWrap.trailingAnchor),
            scrubber.centerYAnchor.constraint(equalTo: scrubWrap.centerYAnchor),
            ticksView.leadingAnchor.constraint(equalTo: scrubWrap.leadingAnchor),
            ticksView.trailingAnchor.constraint(equalTo: scrubWrap.trailingAnchor),
            ticksView.topAnchor.constraint(equalTo: scrubWrap.topAnchor),
            ticksView.bottomAnchor.constraint(equalTo: scrubWrap.bottomAnchor)
        ])

        timeLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)

        let backBtn = iconBtn("gobackward.10", size: 13.5, tip: "Back 10s (←)", action: #selector(backTap))
        playBtn.target = self; playBtn.action = #selector(playTap)
        playBtn.isBordered = false; playBtn.contentTintColor = .white
        playBtn.symbolConfiguration = .init(pointSize: 15, weight: .bold)
        playBtn.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "Play/Pause")
        let fwdBtn = iconBtn("goforward.10", size: 13.5, tip: "Forward 10s (→)", action: #selector(fwdTap))

        func stylePill(_ b: NSButton, title: String, tip: String, action: Selector) {
            b.title = title; b.target = self; b.action = action
            b.isBordered = false; b.wantsLayer = true
            b.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
            b.layer?.cornerRadius = 4; b.contentTintColor = .white
            b.font = .monospacedSystemFont(ofSize: 10.5, weight: .semibold)
            b.toolTip = tip
        }
        stylePill(speedBtn, title: "1x", tip: "Playback Speed", action: #selector(speedTap))
        stylePill(qualityBtn, title: "720p", tip: "Toggle 720p / 1080p", action: #selector(qualityTap))
        stylePill(ccBtn, title: "CC", tip: "Toggle Subtitles (C)", action: #selector(ccTap))

        muteBtn.target = self; muteBtn.action = #selector(muteTap)
        muteBtn.isBordered = false; muteBtn.contentTintColor = .white
        muteBtn.symbolConfiguration = .init(pointSize: 12.5, weight: .semibold)
        muteBtn.image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Mute")
        muteBtn.toolTip = "Mute (M)"

        volumeSlider.target = self
        volumeSlider.action = #selector(volumeChanged(_:))
        volumeSlider.isContinuous = true
        volumeSlider.controlSize = .mini
        volumeSlider.toolTip = "Volume (↑/↓)"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let controlsRow = NSStackView(views: [backBtn, playBtn, fwdBtn, timeLabel, spacer, ccBtn, speedBtn, qualityBtn, muteBtn, volumeSlider])
        controlsRow.spacing = 7
        controlsRow.alignment = .centerY

        let vStack = NSStackView(views: [chapterRow, scrubWrap, controlsRow])
        vStack.orientation = .vertical
        vStack.spacing = 3
        vStack.alignment = .width
        vStack.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 6, right: 10)
        vStack.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(vStack)

        NSLayoutConstraint.activate([
            ccBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 28),
            speedBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 36),
            qualityBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
            volumeSlider.widthAnchor.constraint(equalToConstant: 48),
            vStack.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor),
            vStack.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor),
            vStack.topAnchor.constraint(equalTo: bottomBar.topAnchor),
            vStack.bottomAnchor.constraint(equalTo: bottomBar.bottomAnchor)
        ])
    }

    private func setupSpinner() {
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isDisplayedWhenStopped = false
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)

        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        statusLabel.alignment = .center
        statusLabel.maximumNumberOfLines = 4
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.isHidden = true
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(statusLabel)

        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            statusLabel.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 8),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32)
        ])
    }

    private var bottomBarHeight: CGFloat { hasChapters ? 70 : 50 }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
        overlay.frame = bounds
        topBar.frame = NSRect(x: 0, y: bounds.height - 30, width: bounds.width, height: 30)
        bottomBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bottomBarHeight)
        layoutCaptionBox()
    }

    private func layoutCaptionBox() {
        guard !captionBox.isHidden else { return }
        let maxW = max(120, bounds.width - 28)
        captionLabel.preferredMaxLayoutWidth = maxW - 18
        let fit = captionLabel.fittingSize
        let w = min(maxW, fit.width + 18)
        let h = fit.height + 8
        let y: CGFloat = isHovered ? (bottomBarHeight + 8) : 12
        captionBox.frame = NSRect(x: (bounds.width - w) / 2, y: y, width: w, height: h)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        layoutCaptionBox()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.14; overlay.animator().alphaValue = 1 }
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        layoutCaptionBox()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; overlay.animator().alphaValue = 0 }
    }

    func setLoading(_ loading: Bool, message: String? = nil) {
        if loading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        statusLabel.stringValue = message ?? ""
        statusLabel.isHidden = (message == nil || message!.isEmpty)
    }

    func setChapters(_ chapters: [Chapter], duration: Double) {
        hasChapters = !chapters.isEmpty
        chapterRow.isHidden = chapters.isEmpty
        if duration > 0 {
            ticksView.positions = chapters.map { CGFloat($0.start / duration) }
        } else {
            ticksView.positions = []
        }
        needsLayout = true
    }

    func setCaption(_ text: String?) {
        if let text, !text.isEmpty {
            captionLabel.stringValue = text
            captionBox.isHidden = false
            layoutCaptionBox()
        } else {
            captionBox.isHidden = true
        }
    }

    func update(title: String, chapterText: String?, elapsed: Double, duration: Double, playing: Bool, speed: Float, quality: Quality, canToggle1080: Bool, ccOn: Bool, ccLoading: Bool, muted: Bool, volume: Float) {
        titleLabel.stringValue = title
        if let chapterText { chapterLabel.stringValue = chapterText }
        self.duration = duration
        if !isScrubbing {
            scrubber.doubleValue = duration > 0 ? min(1, max(0, elapsed / duration)) : 0
        }
        timeLabel.stringValue = "\(formatTime(elapsed)) / \(formatTime(duration))"
        playBtn.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: "Play/Pause")
        speedBtn.title = speed == 1.0 ? "1x" : (speed == 2.0 ? "2x" : String(format: "%.2gx", speed))
        qualityBtn.title = quality.rawValue
        qualityBtn.isEnabled = canToggle1080
        qualityBtn.alphaValue = canToggle1080 ? 1.0 : 0.45
        ccBtn.title = ccLoading ? "…" : "CC"
        ccBtn.layer?.backgroundColor = (ccOn ? NSColor.systemRed.withAlphaComponent(0.85) : NSColor.white.withAlphaComponent(0.18)).cgColor
        let volSym = (muted || volume <= 0.001) ? "speaker.slash.fill" : (volume < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill")
        muteBtn.image = NSImage(systemSymbolName: volSym, accessibilityDescription: "Mute")
        volumeSlider.doubleValue = muted ? 0 : Double(volume)
    }

    @objc private func playTap() { onPlayPause() }
    @objc private func backTap() { onSeekDelta(-10) }
    @objc private func fwdTap() { onSeekDelta(10) }
    @objc private func prevChapTap() { onPrevChapter() }
    @objc private func nextChapTap() { onNextChapter() }
    @objc private func speedTap() { onCycleSpeed() }
    @objc private func qualityTap() { onToggleQuality() }
    @objc private func ccTap() { onToggleCaptions() }
    @objc private func muteTap() { onToggleMute() }
    @objc private func volumeChanged(_ sender: NSSlider) { onVolumeChange(Float(sender.doubleValue)) }
    @objc private func audioTap() { onToggleAudioOnly() }
    @objc private func closeTap() { onClose() }
    @objc private func scrubChanged(_ sender: NSSlider) {
        guard let ev = NSApp.currentEvent else { return }
        if ev.type == .leftMouseDown { isScrubbing = true }
        if ev.type == .leftMouseUp {
            isScrubbing = false
            onSeekTo(sender.doubleValue * duration)
        } else {
            timeLabel.stringValue = "\(formatTime(sender.doubleValue * duration)) / \(formatTime(duration))"
        }
    }
}

// MARK: - Audio-Only Floating Pill View (~280x48)

final class AudioPillView: NSView {
    private let playBtn = NSButton()
    private let titleLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "Audio-only")
    private let muteBtn = NSButton()
    private let videoBtn = NSButton()
    private let closeBtn = NSButton()

    var onPlayPause: () -> Void = {}
    var onToggleMute: () -> Void = {}
    var onRestoreVideo: () -> Void = {}
    var onClose: () -> Void = {}

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 0.92).cgColor
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        layer?.borderWidth = 1

        func config(_ b: NSButton, _ sym: String, size: CGFloat, tip: String, action: Selector) {
            b.image = NSImage(systemSymbolName: sym, accessibilityDescription: tip)
            b.isBordered = false
            b.contentTintColor = .white
            b.symbolConfiguration = .init(pointSize: size, weight: .semibold)
            b.toolTip = tip
            b.target = self
            b.action = action
        }

        config(playBtn, "pause.fill", size: 15, tip: "Play/Pause (Space)", action: #selector(playTap))
        config(muteBtn, "speaker.wave.2.fill", size: 13, tip: "Mute (M)", action: #selector(muteTap))
        config(videoBtn, "rectangle.inset.filled", size: 13, tip: "Restore Video (A)", action: #selector(videoTap))
        config(closeBtn, "xmark", size: 11, tip: "Close", action: #selector(closeTap))

        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        metaLabel.textColor = NSColor.white.withAlphaComponent(0.7)
        metaLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)

        let textStack = NSStackView(views: [titleLabel, metaLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1

        let row = NSStackView(views: [playBtn, textStack, muteBtn, videoBtn, closeBtn])
        row.spacing = 9
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(title: String, elapsed: Double, duration: Double, playing: Bool, speed: Float, muted: Bool) {
        titleLabel.stringValue = title
        let sp = speed == 1.0 ? "" : " · \(speed == 2.0 ? "2x" : String(format: "%.2gx", speed))"
        metaLabel.stringValue = "\(formatTime(elapsed)) / \(formatTime(duration))\(sp)"
        playBtn.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: "Play/Pause")
        muteBtn.image = NSImage(systemSymbolName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", accessibilityDescription: "Mute")
    }

    @objc private func playTap() { onPlayPause() }
    @objc private func muteTap() { onToggleMute() }
    @objc private func videoTap() { onRestoreVideo() }
    @objc private func closeTap() { onClose() }
}

// MARK: - Spotlight-Style Floating Launcher Panel (URL + Search over Full-Screen Spaces)

final class LauncherController: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let panel: FloatingPanel
    private let bg = NSVisualEffectView()
    private let input = NSTextField()
    private let spinner = NSProgressIndicator()
    private let hintLabel = NSTextField(labelWithString: "Enter URL or search · ⌘⇧Y toggle · Esc close")
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private var results: [SearchResult] = []
    private var previousApp: NSRunningApplication?

    var onSelectURL: (String) -> Void = { _ in }
    var onSearch: (String) -> Void = { _ in }

    override init() {
        panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 84),
            styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        super.init()
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false

        bg.material = .hudWindow
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.appearance = NSAppearance(named: .darkAqua)
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 14
        bg.layer?.masksToBounds = true
        bg.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        bg.layer?.borderWidth = 1

        let icon = NSImageView(image: NSImage(systemSymbolName: "play.rectangle.fill", accessibilityDescription: "NanoYT")!)
        icon.contentTintColor = .systemRed
        icon.symbolConfiguration = .init(pointSize: 17, weight: .semibold)
        icon.setContentHuggingPriority(.required, for: .horizontal)

        input.placeholderString = "Paste YouTube URL or search YouTube..."
        input.isBordered = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.textColor = .white
        input.font = .systemFont(ofSize: 15, weight: .regular)
        input.delegate = self

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.appearance = NSAppearance(named: .darkAqua)

        let topRow = NSStackView(views: [icon, input, spinner])
        topRow.spacing = 10
        topRow.alignment = .centerY
        topRow.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 8, right: 16)
        topRow.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("res"))
        col.width = 456
        table.addTableColumn(col)
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 46
        table.selectionHighlightStyle = .regular
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.isHidden = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        bg.addSubview(topRow)
        bg.addSubview(hintLabel)
        bg.addSubview(scroll)

        NSLayoutConstraint.activate([
            topRow.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            topRow.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            topRow.topAnchor.constraint(equalTo: bg.topAnchor),

            hintLabel.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 16),
            hintLabel.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -16),
            hintLabel.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 2),

            scroll.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: hintLabel.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: bg.bottomAnchor, constant: -8)
        ])

        panel.contentView = bg
        panel.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            self?.hide(restoreFocus: false)
        }
    }

    func toggle() {
        if panel.isVisible { hide(restoreFocus: true); return }
        show()
    }

    func show() {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }
        results = []
        table.reloadData()
        scroll.isHidden = true
        spinner.stopAnimation(nil)
        hintLabel.stringValue = "Enter URL or search · ⌘⇧Y toggle · Esc close"

        // Auto-fill clipboard if it contains a YouTube URL.
        if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           isYouTubeURL(clip) {
            input.stringValue = clip
            hintLabel.stringValue = "Clipboard YouTube link detected · Press Enter to play"
        } else {
            input.stringValue = ""
        }

        resizePanel(height: 82)
        let scr = activeScreen().visibleFrame
        let x = scr.midX - panel.frame.width / 2
        let y = scr.maxY - 170
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        // Accessory apps (LSUIElement) can activate over Full-Screen Spaces without switching Spaces.
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(input)
        input.currentEditor()?.selectAll(nil)
    }

    func hide(restoreFocus: Bool = true) {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        if restoreFocus, let prev = previousApp,
           prev.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            prev.activate()
        }
    }

    func setSearching(_ active: Bool, error: String? = nil) {
        if active {
            spinner.startAnimation(nil)
            hintLabel.stringValue = "Searching YouTube..."
        } else {
            spinner.stopAnimation(nil)
            if let error { hintLabel.stringValue = error }
        }
    }

    func showResults(_ items: [SearchResult]) {
        spinner.stopAnimation(nil)
        results = items
        table.reloadData()
        if items.isEmpty {
            scroll.isHidden = true
            hintLabel.stringValue = "No results found"
            resizePanel(height: 82)
        } else {
            scroll.isHidden = false
            hintLabel.stringValue = "↑/↓ select · Enter play · Esc close"
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            resizePanel(height: 86 + CGFloat(items.count) * 46)
        }
    }

    private func resizePanel(height: CGFloat) {
        var f = panel.frame
        let top = f.maxY
        f.size.height = height
        f.origin.y = top - height
        panel.setFrame(f, display: true)
    }

    private func submitCurrent() {
        let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if isYouTubeURL(text) {
            hide()
            onSelectURL(text)
        } else if !results.isEmpty && table.selectedRow >= 0 && table.selectedRow < results.count && text == lastSearchedQuery {
            let pick = results[table.selectedRow]
            hide()
            onSelectURL(pick.url)
        } else {
            lastSearchedQuery = text
            setSearching(true)
            onSearch(text)
        }
    }

    private var lastSearchedQuery = ""

    private func handleKey(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 { hide(); return true } // Esc
        return false
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            submitCurrent()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            hide()
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)), !results.isEmpty {
            let next = min(results.count - 1, max(0, table.selectedRow + 1))
            table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)), !results.isEmpty {
            let prev = max(0, table.selectedRow - 1)
            table.selectRowIndexes(IndexSet(integer: prev), byExtendingSelection: false)
            return true
        }
        return false
    }

    @objc private func rowClicked() {
        let row = table.clickedRow
        guard row >= 0 && row < results.count else { return }
        let pick = results[row]
        hide()
        onSelectURL(pick.url)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = results[row]
        let cell = NSView()
        let title = NSTextField(labelWithString: item.title)
        title.textColor = .white
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail

        let dur = item.duration.map(formatTime) ?? "LIVE"
        let sub = NSTextField(labelWithString: "\(item.channel)  ·  \(dur)")
        sub.textColor = NSColor.white.withAlphaComponent(0.65)
        sub.font = .systemFont(ofSize: 11)
        sub.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [title, sub])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }
}

// MARK: - Player Controller (AVPlayer + Full-Screen Floating NSPanel + Now Playing)

final class PlayerController {
    let panel: FloatingPanel
    private let videoView = PlayerView()
    private let pillView = AudioPillView()
    private let hlsBridge: HLSBridge
    private let extractor = Extractor()
    private let player = AVPlayer()
    private var timeObserver: Any?
    private var statusObs: NSKeyValueObservation?
    private var usingFallback = false
    private var isExtracting = false
    private var hasLoadedVideoStream = false
    private var timeControlObs: NSKeyValueObservation?
    private let debugEnabled = ProcessInfo.processInfo.environment["NANOYT_DEBUG"] == "1"

    private var track: TrackInfo?
    private var quality: Quality = .p720
    private var mode: PlaybackMode = .video
    private let speeds: [Float] = [1.0, 1.25, 1.5, 2.0]
    private var speedIndex = 0
    private var savedVideoFrame: NSRect?
    private var isPlayingDesired = false
    private var captionsEnabled = false
    private var captionsLoading = false
    private var captionsLoadedForURL: String?
    private var captionCues: [CaptionCue] = []
    private var captionBanner: String?

    init(hlsBridge: HLSBridge) {
        self.hlsBridge = hlsBridge
        let scr = activeScreen().visibleFrame
        let initRect = NSRect(x: scr.maxX - 500, y: scr.minY + 24, width: 480, height: 270)
        panel = FloatingPanel(
            contentRect: initRect,
            styleMask: [.nonactivatingPanel, .resizable, .borderless],
            backing: .buffered, defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentAspectRatio = NSSize(width: 16, height: 9)
        panel.minSize = NSSize(width: 288, height: 162)
        panel.setFrameAutosaveName("NanoYTVideo")
        if panel.frame.width < 320 || panel.frame.height < 180 {
            panel.setFrame(initRect, display: false)
        }
        panel.contentView = videoView

        videoView.playerLayer.player = player
        player.automaticallyWaitsToMinimizeStalling = true
        timeControlObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self, !self.isExtracting else { return }
                switch p.timeControlStatus {
                case .waitingToPlayAtSpecifiedRate:
                    if self.track != nil { self.videoView.setLoading(true, message: "Buffering...") }
                case .playing:
                    self.videoView.setLoading(false)
                case .paused:
                    if p.currentItem?.status != .failed { self.videoView.setLoading(false) }
                @unknown default:
                    break
                }
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.panel.isVisible else { return }
            self.panel.orderFrontRegardless()
        }

        wireCallbacks()
        wireMediaKeys()
        startTimeObserver()
    }

    private func wireCallbacks() {
        videoView.onPlayPause = { [weak self] in self?.togglePlayPause() }
        videoView.onSeekDelta = { [weak self] d in self?.seek(delta: d) }
        videoView.onSeekTo = { [weak self] t in self?.seek(to: t) }
        videoView.onPrevChapter = { [weak self] in self?.stepChapter(-1) }
        videoView.onNextChapter = { [weak self] in self?.stepChapter(1) }
        videoView.onCycleSpeed = { [weak self] in self?.cycleSpeed() }
        videoView.onToggleQuality = { [weak self] in self?.toggleQuality() }
        videoView.onToggleCaptions = { [weak self] in self?.toggleCaptions() }
        videoView.onToggleMute = { [weak self] in self?.toggleMute() }
        videoView.onVolumeChange = { [weak self] v in self?.setVolume(v) }
        videoView.onToggleAudioOnly = { [weak self] in self?.toggleAudioOnly() }
        videoView.onClose = { [weak self] in self?.stopAndClose() }

        pillView.onPlayPause = { [weak self] in self?.togglePlayPause() }
        pillView.onToggleMute = { [weak self] in self?.toggleMute() }
        pillView.onRestoreVideo = { [weak self] in self?.toggleAudioOnly() }
        pillView.onClose = { [weak self] in self?.stopAndClose() }

        panel.onKey = { [weak self] event in
            guard let self else { return false }
            switch event.keyCode {
            case 49: self.togglePlayPause(); return true       // Space
            case 123: self.seek(delta: -10); return true       // Left arrow
            case 124: self.seek(delta: 10); return true        // Right arrow
            case 126: self.stepVolume(0.1); return true        // Up arrow
            case 125: self.stepVolume(-0.1); return true       // Down arrow
            case 18: self.snap(to: .topLeft); return true      // 1
            case 19: self.snap(to: .topRight); return true     // 2
            case 20: self.snap(to: .bottomLeft); return true   // 3
            case 21: self.snap(to: .bottomRight); return true  // 4
            default:
                let ch = event.charactersIgnoringModifiers?.lowercased()
                if ch == "m" { self.toggleMute(); return true }
                if ch == "a" { self.toggleAudioOnly(); return true }
                if ch == "c" { self.toggleCaptions(); return true }
                if ch == "[" { self.stepChapter(-1); return true }
                if ch == "]" { self.stepChapter(1); return true }
                return false
            }
        }
    }

    private func wireMediaKeys() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.play() }
            return .success
        }
        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.pause() }
            return .success
        }
        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.togglePlayPause() }
            return .success
        }
        cc.skipForwardCommand.isEnabled = true
        cc.skipForwardCommand.preferredIntervals = [10]
        cc.skipForwardCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.seek(delta: 10) }
            return .success
        }
        cc.skipBackwardCommand.isEnabled = true
        cc.skipBackwardCommand.preferredIntervals = [10]
        cc.skipBackwardCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.seek(delta: -10) }
            return .success
        }
        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let ev = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            DispatchQueue.main.async { self?.seek(to: ev.positionTime) }
            return .success
        }
    }

    private func startTimeObserver() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        var ticks = 0
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.refreshUI()
            ticks += 1
            if self.debugEnabled && ticks % 8 == 0 {
                let t = self.player.currentTime().seconds
                let sz = self.player.currentItem?.presentationSize ?? .zero
                let f = self.panel.frame
                let chCount = self.track?.chapters.count ?? 0
                let cueText = self.activeCaption(at: t.isFinite ? t : 0)?.replacingOccurrences(of: "\n", with: " ") ?? ""
                self.debugLog(String(format: "tick t=%.1fs rate=%.2fx mode=%@ q=%@ video=%dx%d panel=%dx%d@(%d,%d) vol=%.2f ch=%d cues=%d cc=\"%@\"",
                    t.isFinite ? t : 0, self.player.rate, "\(self.mode)", self.quality.rawValue,
                    Int(sz.width), Int(sz.height), Int(f.width), Int(f.height), Int(f.origin.x), Int(f.origin.y),
                    self.player.volume, chCount, self.captionCues.count, String(cueText.prefix(40))))
            }
        }
    }

    func open(url: String, preferredQuality: Quality = .p720, audioOnly: Bool = false, enableCC: Bool = false) {
        quality = preferredQuality
        if audioOnly && mode != .audioPill { setMode(.audioPill) }
        if !audioOnly && mode != .video { setMode(.video) }

        captionCues = []
        captionsLoadedForURL = nil
        captionsLoading = false
        captionBanner = nil
        captionsEnabled = enableCC
        videoView.setCaption(nil)
        videoView.setChapters([], duration: 0)

        track = nil
        isExtracting = true
        hasLoadedVideoStream = false
        isPlayingDesired = false
        panel.orderFrontRegardless()
        videoView.setLoading(true, message: "Loading stream...")
        player.pause()
        player.replaceCurrentItem(with: nil)
        refreshUI()

        extractor.extract(url: url) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isExtracting = false
                switch result {
                case .failure(let err):
                    self.videoView.setLoading(false, message: err.localizedDescription)
                case .success(let info):
                    self.track = info
                    if self.quality == .p1080 && !info.hasDistinct1080 {
                        self.quality = .p720
                    }
                    self.videoView.setChapters(info.chapters, duration: info.duration)
                    self.videoView.setLoading(true, message: "Buffering...")
                    self.loadCurrentStream(seekTo: 0, autoPlay: true)
                    if self.captionsEnabled { self.ensureCaptionsLoaded() }
                }
            }
        }
    }

    private func streamURL(for track: TrackInfo) -> URL? {
        if mode == .audioPill {
            // Prefer HLS audio (.m3u8) for instant startup and tiny segment buffers.
            if let s = track.hlsAudioURL ?? track.directAudioURL ?? track.fallbackMP4URL {
                return URL(string: s)
            }
        }
        let chosenVideo = (quality == .p1080 ? (track.hls1080 ?? track.hls720) : (track.hls720 ?? track.hls1080))
        if let v = chosenVideo {
            if v.isMuxed { return URL(string: v.url) }
            // Put selected quality first plus a lower-bitrate ABR fallback so throttled CDNs still start fast.
            let variants = [v, track.hlsLow].compactMap { $0 }
            if let audio = track.hlsAudioURL, let local = hlsBridge.register(variants: variants, audioURL: audio) {
                return local
            }
        }
        if let fb = track.fallbackMP4URL { return URL(string: fb) }
        return nil
    }

    private func debugLog(_ msg: String) {
        guard debugEnabled else { return }
        FileHandle.standardError.write(Data("[nanoyt] \(msg)\n".utf8))
    }

    private func loadCurrentStream(seekTo seconds: Double, autoPlay: Bool, forceFallback: Bool = false) {
        guard let track else { return }
        let url: URL?
        if forceFallback, let fb = track.fallbackMP4URL {
            usingFallback = true
            url = URL(string: fb)
        } else {
            usingFallback = false
            url = streamURL(for: track)
        }
        guard let url else {
            videoView.setLoading(false, message: "No playable stream URL")
            return
        }
        hasLoadedVideoStream = (mode == .video)
        debugLog("load mode=\(mode) quality=\(quality.rawValue) fallback=\(usingFallback) url=\(url.absoluteString.prefix(80))")
        let opts: [String: Any] = track.headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": track.headers]
        let asset = AVURLAsset(url: url, options: opts)
        let item = AVPlayerItem(asset: asset)
        // Keep forward buffer lean so startup is snappy and RSS stays low on 8 GB Macs.
        item.preferredForwardBufferDuration = (mode == .audioPill) ? 2.0 : 2.5

        statusObs?.invalidate()
        statusObs = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                switch observed.status {
                case .readyToPlay:
                    let sz = observed.presentationSize
                    self.debugLog("readyToPlay size=\(Int(sz.width))x\(Int(sz.height)) dur=\(Int(observed.duration.seconds.isFinite ? observed.duration.seconds : 0))s rate=\(self.player.rate)")
                case .failed:
                    let err = observed.error?.localizedDescription ?? "Playback failed"
                    self.debugLog("failed: \(err)")
                    if !self.usingFallback && self.mode == .video && track.fallbackMP4URL != nil {
                        self.loadCurrentStream(seekTo: seconds, autoPlay: autoPlay, forceFallback: true)
                    } else {
                        self.videoView.setLoading(false, message: err)
                    }
                default:
                    break
                }
            }
        }

        player.replaceCurrentItem(with: item)
        panel.orderFrontRegardless()
        if seconds > 0.5 {
            player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        isPlayingDesired = autoPlay
        player.defaultRate = speeds[speedIndex]
        if autoPlay {
            player.rate = speeds[speedIndex]
        } else {
            player.pause()
        }
        updateNowPlaying()
        refreshUI()
    }

    func play() {
        guard player.currentItem != nil else { return }
        isPlayingDesired = true
        player.defaultRate = speeds[speedIndex]
        player.rate = speeds[speedIndex]
        updateNowPlaying()
        refreshUI()
    }

    func pause() {
        isPlayingDesired = false
        player.pause()
        updateNowPlaying()
        refreshUI()
    }

    func togglePlayPause() {
        if player.rate > 0 { pause() } else { play() }
    }

    func seek(delta: Double) {
        let cur = player.currentTime().seconds
        guard cur.isFinite else { return }
        seek(to: max(0, cur + delta))
    }

    func seek(to seconds: Double) {
        let dur = currentDuration()
        let clamped = dur > 0 ? min(dur, max(0, seconds)) : max(0, seconds)
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600)) { [weak self] _ in
            DispatchQueue.main.async {
                self?.updateNowPlaying()
                self?.refreshUI()
            }
        }
    }

    func setSpeed(_ target: Float) {
        if let idx = speeds.firstIndex(of: target) { speedIndex = idx }
        player.defaultRate = speeds[speedIndex]
        if player.rate > 0 || isPlayingDesired { player.rate = speeds[speedIndex] }
        updateNowPlaying()
        refreshUI()
    }

    func cycleSpeed() {
        speedIndex = (speedIndex + 1) % speeds.count
        player.defaultRate = speeds[speedIndex]
        if player.rate > 0 || isPlayingDesired {
            player.rate = speeds[speedIndex]
        }
        updateNowPlaying()
        refreshUI()
    }

    func toggleQuality() {
        guard let track, track.hasDistinct1080 else { return }
        let pos = player.currentTime().seconds
        let wasPlaying = player.rate > 0
        quality = (quality == .p720) ? .p1080 : .p720
        loadCurrentStream(seekTo: pos.isFinite ? pos : 0, autoPlay: wasPlaying)
    }

    func toggleMute() {
        player.isMuted.toggle()
        refreshUI()
    }

    func setVolume(_ v: Float) {
        let clamped = min(1, max(0, v))
        player.volume = clamped
        if clamped > 0.001 && player.isMuted { player.isMuted = false }
        refreshUI()
    }

    func stepVolume(_ delta: Float) {
        let base: Float = player.isMuted ? 0 : player.volume
        setVolume(base + delta)
    }

    func stepChapter(_ dir: Int) {
        guard let chapters = track?.chapters, !chapters.isEmpty else { return }
        let t = player.currentTime().seconds
        let cur = activeChapterIndex(at: t.isFinite ? t : 0) ?? 0
        if dir < 0 {
            if t.isFinite && (t - chapters[cur].start) > 3.0 {
                seek(to: chapters[cur].start)
            } else {
                seek(to: chapters[max(0, cur - 1)].start)
            }
        } else {
            seek(to: chapters[min(chapters.count - 1, cur + 1)].start)
        }
    }

    func toggleCaptions() {
        captionsEnabled.toggle()
        captionBanner = nil
        if captionsEnabled {
            ensureCaptionsLoaded()
        } else {
            videoView.setCaption(nil)
        }
        refreshUI()
    }

    private func ensureCaptionsLoaded() {
        guard let url = track?.sourceURL, !captionsLoading else { return }
        if captionsLoadedForURL == url { refreshUI(); return }
        captionsLoading = true
        refreshUI()
        extractor.fetchCaptions(url: url) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.track?.sourceURL == url else { return }
                self.captionsLoading = false
                switch result {
                case .success(let cues) where !cues.isEmpty:
                    self.captionCues = cues
                    self.captionsLoadedForURL = url
                case .success:
                    self.captionsEnabled = false
                    self.showCaptionBanner("No captions available")
                case .failure(let err):
                    self.captionsEnabled = false
                    self.showCaptionBanner(err.localizedDescription)
                }
                self.refreshUI()
            }
        }
    }

    private func showCaptionBanner(_ msg: String) {
        captionBanner = msg
        videoView.setCaption(msg)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.captionBanner == msg else { return }
            self.captionBanner = nil
            self.refreshUI()
        }
    }

    private func activeChapterIndex(at t: Double) -> Int? {
        guard let chapters = track?.chapters, !chapters.isEmpty else { return nil }
        var idx = 0
        for (i, c) in chapters.enumerated() {
            if c.start <= t + 0.25 { idx = i } else { break }
        }
        return idx
    }

    private func activeCaption(at t: Double) -> String? {
        guard captionsEnabled, !captionCues.isEmpty else { return nil }
        var lo = 0, hi = captionCues.count - 1
        var hit: Int?
        while lo <= hi {
            let mid = (lo + hi) / 2
            let c = captionCues[mid]
            if t < c.start { hi = mid - 1 }
            else if t > c.end { lo = mid + 1 }
            else { hit = mid; break }
        }
        return hit.map { captionCues[$0].text }
    }

    func toggleAudioOnly() {
        let pos = player.currentTime().seconds
        let wasPlaying = player.rate > 0
        let target: PlaybackMode = (mode == .video) ? .audioPill : .video
        setMode(target)
        guard track != nil else { return }
        if hasLoadedVideoStream {
            // Keep the active AVPlayerItem running with zero audio gap; just gate video decode.
            let enableVideo = (target == .video)
            if let tracks = player.currentItem?.tracks {
                for t in tracks where t.assetTrack?.mediaType == .video {
                    t.isEnabled = enableVideo
                }
            }
            refreshUI()
        } else if target == .video {
            // Launched directly in --audio mode: load video stream now.
            videoView.setLoading(true, message: "Buffering...")
            loadCurrentStream(seekTo: pos.isFinite ? pos : 0, autoPlay: wasPlaying)
        }
    }

    private func setMode(_ newMode: PlaybackMode) {
        guard newMode != mode else { return }
        mode = newMode
        if newMode == .audioPill {
            savedVideoFrame = panel.frame
            panel.setFrameAutosaveName("") // never overwrite saved video size with pill size
            videoView.playerLayer.player = nil // release VideoToolbox surfaces
            panel.styleMask.remove(.resizable)
            panel.contentAspectRatio = NSSize(width: 0, height: 0)
            panel.minSize = NSSize(width: 280, height: 48)
            panel.contentView = pillView
            let origin = NSPoint(x: panel.frame.maxX - 280, y: panel.frame.minY)
            panel.setFrame(NSRect(origin: origin, size: NSSize(width: 280, height: 48)), display: true, animate: true)
        } else {
            panel.styleMask.insert(.resizable)
            panel.minSize = NSSize(width: 288, height: 162)
            panel.contentAspectRatio = NSSize(width: 16, height: 9)
            panel.contentView = videoView
            videoView.playerLayer.player = player
            let target = savedVideoFrame ?? NSRect(x: panel.frame.maxX - 480, y: panel.frame.minY, width: 480, height: 270)
            panel.setFrame(target, display: true, animate: true)
            panel.setFrameAutosaveName("NanoYTVideo")
        }
    }

    func snap(to corner: Corner) {
        let scr = activeScreen().visibleFrame
        let m: CGFloat = 20
        let size = panel.frame.size
        let origin: NSPoint
        switch corner {
        case .topLeft:     origin = NSPoint(x: scr.minX + m, y: scr.maxY - size.height - m)
        case .topRight:    origin = NSPoint(x: scr.maxX - size.width - m, y: scr.maxY - size.height - m)
        case .bottomLeft:  origin = NSPoint(x: scr.minX + m, y: scr.minY + m)
        case .bottomRight: origin = NSPoint(x: scr.maxX - size.width - m, y: scr.minY + m)
        }
        panel.setFrameOrigin(origin)
    }

    func stopAndClose() {
        extractor.cancelActive()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlayingDesired = false
        track = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        panel.orderOut(nil)
    }

    private func currentDuration() -> Double {
        let itemDur = player.currentItem?.duration.seconds ?? .nan
        if itemDur.isFinite && itemDur > 0 { return itemDur }
        return track?.duration ?? 0
    }

    private func updateNowPlaying() {
        guard let track else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.channel,
            MPMediaItemPropertyPlaybackDuration: currentDuration(),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0),
            MPNowPlayingInfoPropertyPlaybackRate: player.rate
        ]
        if player.rate == 0 { info[MPNowPlayingInfoPropertyPlaybackRate] = 0.0 }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func refreshUI() {
        let elapsed = player.currentTime().seconds.isFinite ? max(0, player.currentTime().seconds) : 0
        let dur = currentDuration()
        let title = track?.title ?? "NanoYT"
        let playing = player.rate > 0
        let speed = speeds[speedIndex]
        if mode == .video {
            let chapterText: String?
            if let chapters = track?.chapters, !chapters.isEmpty, let ci = activeChapterIndex(at: elapsed) {
                chapterText = "\(ci + 1)/\(chapters.count) · \(chapters[ci].title)"
            } else {
                chapterText = nil
            }
            videoView.update(
                title: title, chapterText: chapterText, elapsed: elapsed, duration: dur,
                playing: playing, speed: speed, quality: quality,
                canToggle1080: track?.hasDistinct1080 ?? false,
                ccOn: captionsEnabled, ccLoading: captionsLoading,
                muted: player.isMuted, volume: player.volume
            )
            videoView.setCaption(captionBanner ?? activeCaption(at: elapsed))
        } else {
            pillView.update(
                title: title, elapsed: elapsed, duration: dur,
                playing: playing, speed: speed, muted: player.isMuted
            )
        }
    }
}

// MARK: - Global Hotkey (⌘⇧Y via Carbon — Zero Accessibility Permission)

private var hotKeyCallback: (() -> Void)?
private var hotKeyRef: EventHotKeyRef?

private func registerGlobalHotKey(onTrigger: @escaping () -> Void) {
    hotKeyCallback = onTrigger
    var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
        DispatchQueue.main.async { hotKeyCallback?() }
        return noErr
    }, 1, &eventSpec, nil, nil)

    let hotKeyID = EventHotKeyID(signature: OSType(0x4E595431), id: 1) // 'NYT1'
    RegisterEventHotKey(UInt32(kVK_ANSI_Y), UInt32(cmdKey | shiftKey), hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
}

// MARK: - Application Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let hlsBridge = HLSBridge()
    private let searchExtractor = Extractor()
    private var playerCtrl: PlayerController!
    private lazy var launcher: LauncherController = {
        let l = LauncherController()
        l.onSelectURL = { [weak self] url in
            self?.playerCtrl.open(url: url)
        }
        l.onSearch = { [weak self] query in
            self?.searchExtractor.search(query: query) { res in
                DispatchQueue.main.async {
                    switch res {
                    case .success(let items): self?.launcher.showResults(items)
                    case .failure(let err): self?.launcher.setSearching(false, error: err.localizedDescription)
                    }
                }
            }
        }
        return l
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        hlsBridge.start()
        playerCtrl = PlayerController(hlsBridge: hlsBridge)

        setupMenuBar()
        registerGlobalHotKey { [weak self] in self?.launcher.toggle() }

        // Optional CLI launch flags: --play <url> [--1080p] [--audio] [--cc] [--mute] [--speed 1.5] [--corner 1..4] [--cookies chrome]
        let args = CommandLine.arguments
        if let ck = args.firstIndex(of: "--cookies"), ck + 1 < args.count,
           let browser = CookieBrowser(rawValue: args[ck + 1].lowercased()) {
            CookieBrowser.current = browser
        }
        if let idx = args.firstIndex(of: "--play"), idx + 1 < args.count {
            let url = args[idx + 1]
            let q: Quality = args.contains("--1080p") ? .p1080 : .p720
            let audio = args.contains("--audio")
            let cc = args.contains("--cc")
            if args.contains("--mute") { playerCtrl.toggleMute() }
            if let si = args.firstIndex(of: "--speed"), si + 1 < args.count, let sp = Float(args[si + 1]) {
                playerCtrl.setSpeed(sp)
            }
            if let ci = args.firstIndex(of: "--corner"), ci + 1 < args.count,
               let raw = Int(args[ci + 1]), let corner = Corner(rawValue: raw) {
                playerCtrl.snap(to: corner)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.playerCtrl.open(url: url, preferredQuality: q, audioOnly: audio, enableCC: cc)
            }
        }
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = statusItem.button {
            btn.image = NSImage(systemSymbolName: "play.rectangle.fill", accessibilityDescription: "NanoYT")
            btn.image?.isTemplate = true
            btn.toolTip = "NanoYT (⌘⇧Y) — Right-click for menu"
            btn.target = self
            btn.action = #selector(statusClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: "Open Launcher (⌘⇧Y)", action: #selector(openLauncher), keyEquivalent: "")
            menu.addItem(withTitle: "Play / Pause", action: #selector(togglePlay), keyEquivalent: "")
            menu.addItem(withTitle: "Toggle Audio-Only Pill", action: #selector(toggleAudio), keyEquivalent: "")
            menu.addItem(.separator())

            let cookieMenu = NSMenu()
            let activeBrowser = CookieBrowser.current
            for b in CookieBrowser.allCases {
                let item = NSMenuItem(title: b.label, action: #selector(selectCookieBrowser(_:)), keyEquivalent: "")
                item.representedObject = b.rawValue
                item.state = (b == activeBrowser) ? .on : .off
                cookieMenu.addItem(item)
            }
            let cookieRoot = NSMenuItem(title: "Browser Cookies (\(activeBrowser.label))", action: nil, keyEquivalent: "")
            cookieRoot.submenu = cookieMenu
            menu.addItem(cookieRoot)

            menu.addItem(.separator())
            menu.addItem(withTitle: "Quit NanoYT", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            launcher.toggle()
        }
    }

    @objc private func selectCookieBrowser(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let b = CookieBrowser(rawValue: raw) {
            CookieBrowser.current = b
        }
    }

    @objc private func openLauncher() { launcher.toggle() }
    @objc private func togglePlay() { playerCtrl.togglePlayPause() }
    @objc private func toggleAudio() { playerCtrl.toggleAudioOnly() }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

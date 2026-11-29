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

struct VideoStream {
    let url: String
    let width: Int
    let height: Int
    let vcodec: String
    let tbr: Double
    let isMuxed: Bool
}

struct TrackInfo {
    let title: String
    let channel: String
    let duration: Double
    let hls720: VideoStream?
    let hls1080: VideoStream?
    let hlsAudioURL: String?
    let directAudioURL: String?
    let fallbackMP4URL: String?
    let headers: [String: String]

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

    func register(video: VideoStream, audioURL: String) -> URL? {
        guard port != 0 else { return nil }
        let bw = max(500_000, Int(video.tbr * 1000))
        let m3u8 = """
        #EXTM3U
        #EXT-X-VERSION:4
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Original",DEFAULT=YES,AUTOSELECT=YES,URI="\(audioURL)"
        #EXT-X-STREAM-INF:BANDWIDTH=\(bw),RESOLUTION=\(video.width)x\(video.height),CODECS="\(video.vcodec),mp4a.40.2",AUDIO="a"
        \(video.url)
        """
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
        let template = "%(.{title,channel,uploader,duration,url,http_headers,formats})#j"
        runYTDLP(args: ["--no-playlist", "--no-warnings", "--print", template, url]) { result in
            switch result {
            case .failure(let err):
                completion(.failure(err))
            case .success(let data):
                autoreleasepool {
                    do {
                        let info = try Self.parseTrack(data)
                        completion(.success(info))
                    } catch {
                        completion(.failure(error))
                    }
                }
            }
        }
    }

    func search(query: String, completion: @escaping (Result<[SearchResult], Error>) -> Void) {
        runYTDLP(args: ["ytsearch5:\(query)", "--flat-playlist", "-J", "--no-warnings"]) { result in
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
                let msg = String(data: errData, encoding: .utf8)?
                    .split(separator: "\n").last.map(String.init) ?? "yt-dlp failed (code \(proc.terminationStatus))"
                completion(.failure(NSError(domain: "nanoyt", code: Int(proc.terminationStatus), userInfo: [
                    NSLocalizedDescriptionKey: msg
                ])))
                return
            }
            completion(.success(outData))
        }
    }

    private static func parseTrack(_ data: Data) throws -> TrackInfo {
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

        return TrackInfo(
            title: title, channel: channel, duration: duration,
            hls720: hls720, hls1080: hls1080,
            hlsAudioURL: hlsAudioURL, directAudioURL: directAudioURL,
            fallbackMP4URL: fallbackMP4, headers: headers
        )
    }

    private static func parseSearch(_ data: Data) throws -> [SearchResult] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["entries"] as? [[String: Any]] else {
            return []
        }
        return entries.prefix(5).compactMap { e in
            guard let id = e["id"] as? String, let title = e["title"] as? String else { return nil }
            let channel = (e["channel"] as? String) ?? (e["uploader"] as? String) ?? "YouTube"
            let dur = (e["duration"] as? Double) ?? (e["duration"] as? Int).map(Double.init)
            return SearchResult(id: id, title: title, channel: channel, duration: dur)
        }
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

// MARK: - Hover Video Player View

final class PlayerView: NSView {
    let playerLayer = AVPlayerLayer()
    private let overlay = NSView()
    private let topBar = NSView()
    private let bottomBar = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "0:00 / 0:00")
    private let scrubber = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let playBtn = NSButton()
    private let speedBtn = NSButton()
    private let qualityBtn = NSButton()
    private let muteBtn = NSButton()
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")

    var isScrubbing = false
    var onPlayPause: () -> Void = {}
    var onSeekDelta: (Double) -> Void = { _ in }
    var onSeekTo: (Double) -> Void = { _ in }
    var onCycleSpeed: () -> Void = {}
    var onToggleQuality: () -> Void = {}
    var onToggleMute: () -> Void = {}
    var onToggleAudioOnly: () -> Void = {}
    var onSnap: (Corner) -> Void = { _ in }
    var onClose: () -> Void = {}

    private var duration: Double = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 10
        layer?.masksToBounds = true

        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)

        setupOverlay()
        setupSpinner()

        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
    }
    required init?(coder: NSCoder) { fatalError() }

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

        let snapIcons: [(String, Corner, String)] = [
            ("arrow.up.left", .topLeft, "Snap Top-Left (1)"),
            ("arrow.up.right", .topRight, "Snap Top-Right (2)"),
            ("arrow.down.left", .bottomLeft, "Snap Bottom-Left (3)"),
            ("arrow.down.right", .bottomRight, "Snap Bottom-Right (4)")
        ]
        let snapStack = NSStackView()
        snapStack.spacing = 4
        for (sym, corner, tip) in snapIcons {
            let b = iconBtn(sym, size: 11, tip: tip, action: #selector(snapTap(_:)))
            b.tag = corner.rawValue
            snapStack.addArrangedSubview(b)
        }

        let audioBtn = iconBtn("headphones", size: 13, tip: "Audio-Only Pill (A)", action: #selector(audioTap))
        let closeBtn = iconBtn("xmark", size: 12, tip: "Close", action: #selector(closeTap))

        let topStack = NSStackView(views: [titleLabel, snapStack, audioBtn, closeBtn])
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
        bottomBar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
        overlay.addSubview(bottomBar)

        scrubber.target = self
        scrubber.action = #selector(scrubChanged(_:))
        scrubber.isContinuous = true
        scrubber.controlSize = .mini

        timeLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)

        let backBtn = iconBtn("gobackward.10", size: 14, tip: "Back 10s (←)", action: #selector(backTap))
        playBtn.target = self; playBtn.action = #selector(playTap)
        playBtn.isBordered = false; playBtn.contentTintColor = .white
        playBtn.symbolConfiguration = .init(pointSize: 16, weight: .bold)
        playBtn.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "Play/Pause")
        let fwdBtn = iconBtn("goforward.10", size: 14, tip: "Forward 10s (→)", action: #selector(fwdTap))

        speedBtn.title = "1x"
        speedBtn.target = self; speedBtn.action = #selector(speedTap)
        speedBtn.isBordered = false; speedBtn.wantsLayer = true
        speedBtn.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        speedBtn.layer?.cornerRadius = 4; speedBtn.contentTintColor = .white
        speedBtn.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        speedBtn.toolTip = "Playback Speed"

        qualityBtn.title = "720p"
        qualityBtn.target = self; qualityBtn.action = #selector(qualityTap)
        qualityBtn.isBordered = false; qualityBtn.wantsLayer = true
        qualityBtn.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        qualityBtn.layer?.cornerRadius = 4; qualityBtn.contentTintColor = .white
        qualityBtn.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        qualityBtn.toolTip = "Toggle 720p / 1080p"

        muteBtn.target = self; muteBtn.action = #selector(muteTap)
        muteBtn.isBordered = false; muteBtn.contentTintColor = .white
        muteBtn.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        muteBtn.image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Mute")
        muteBtn.toolTip = "Mute (M)"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let controlsRow = NSStackView(views: [backBtn, playBtn, fwdBtn, timeLabel, spacer, speedBtn, qualityBtn, muteBtn])
        controlsRow.spacing = 10
        controlsRow.alignment = .centerY

        let vStack = NSStackView(views: [scrubber, controlsRow])
        vStack.orientation = .vertical
        vStack.spacing = 4
        vStack.alignment = .width
        vStack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 7, right: 10)
        vStack.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(vStack)

        NSLayoutConstraint.activate([
            speedBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
            qualityBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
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
        statusLabel.maximumNumberOfLines = 2
        statusLabel.isHidden = true
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(statusLabel)

        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            statusLabel.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 8),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24)
        ])
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
        overlay.frame = bounds
        topBar.frame = NSRect(x: 0, y: bounds.height - 30, width: bounds.width, height: 30)
        bottomBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 52)
    }

    override func mouseEntered(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { $0.duration = 0.14; overlay.animator().alphaValue = 1 }
    }

    override func mouseExited(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; overlay.animator().alphaValue = 0 }
    }

    func setLoading(_ loading: Bool, message: String? = nil) {
        if loading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        statusLabel.stringValue = message ?? ""
        statusLabel.isHidden = (message == nil || message!.isEmpty)
    }

    func update(title: String, elapsed: Double, duration: Double, playing: Bool, speed: Float, quality: Quality, canToggle1080: Bool, muted: Bool) {
        titleLabel.stringValue = title
        self.duration = duration
        if !isScrubbing && duration > 0 {
            scrubber.doubleValue = min(1, max(0, elapsed / duration))
        }
        timeLabel.stringValue = "\(formatTime(elapsed)) / \(formatTime(duration))"
        playBtn.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: "Play/Pause")
        speedBtn.title = speed == 1.0 ? "1x" : (speed == 2.0 ? "2x" : String(format: "%.2gx", speed))
        qualityBtn.title = quality.rawValue
        qualityBtn.isEnabled = canToggle1080
        qualityBtn.alphaValue = canToggle1080 ? 1.0 : 0.45
        muteBtn.image = NSImage(systemSymbolName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", accessibilityDescription: "Mute")
    }

    @objc private func playTap() { onPlayPause() }
    @objc private func backTap() { onSeekDelta(-10) }
    @objc private func fwdTap() { onSeekDelta(10) }
    @objc private func speedTap() { onCycleSpeed() }
    @objc private func qualityTap() { onToggleQuality() }
    @objc private func muteTap() { onToggleMute() }
    @objc private func audioTap() { onToggleAudioOnly() }
    @objc private func closeTap() { onClose() }
    @objc private func snapTap(_ sender: NSButton) {
        if let c = Corner(rawValue: sender.tag) { onSnap(c) }
    }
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
    private let debugEnabled = ProcessInfo.processInfo.environment["NANOYT_DEBUG"] == "1"

    private var track: TrackInfo?
    private var quality: Quality = .p720
    private var mode: PlaybackMode = .video
    private let speeds: [Float] = [1.0, 1.25, 1.5, 2.0]
    private var speedIndex = 0
    private var savedVideoFrame: NSRect?
    private var isPlayingDesired = false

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
        videoView.onCycleSpeed = { [weak self] in self?.cycleSpeed() }
        videoView.onToggleQuality = { [weak self] in self?.toggleQuality() }
        videoView.onToggleMute = { [weak self] in self?.toggleMute() }
        videoView.onToggleAudioOnly = { [weak self] in self?.toggleAudioOnly() }
        videoView.onSnap = { [weak self] c in self?.snap(to: c) }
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
            case 18: self.snap(to: .topLeft); return true      // 1
            case 19: self.snap(to: .topRight); return true     // 2
            case 20: self.snap(to: .bottomLeft); return true   // 3
            case 21: self.snap(to: .bottomRight); return true  // 4
            default:
                let ch = event.charactersIgnoringModifiers?.lowercased()
                if ch == "m" { self.toggleMute(); return true }
                if ch == "a" { self.toggleAudioOnly(); return true }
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
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        var ticks = 0
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.refreshUI()
            ticks += 1
            if self.debugEnabled && ticks % 4 == 0 {
                let t = self.player.currentTime().seconds
                let sz = self.player.currentItem?.presentationSize ?? .zero
                let f = self.panel.frame
                self.debugLog(String(format: "tick t=%.1fs rate=%.2fx mode=%@ q=%@ video=%dx%d panel=%dx%d@(%d,%d) muted=%@",
                    t.isFinite ? t : 0, self.player.rate, "\(self.mode)", self.quality.rawValue,
                    Int(sz.width), Int(sz.height), Int(f.width), Int(f.height), Int(f.origin.x), Int(f.origin.y),
                    self.player.isMuted ? "yes" : "no"))
            }
        }
    }

    func open(url: String, preferredQuality: Quality = .p720, audioOnly: Bool = false) {
        quality = preferredQuality
        if audioOnly && mode != .audioPill { setMode(.audioPill) }
        if !audioOnly && mode != .video { setMode(.video) }

        panel.orderFrontRegardless()
        videoView.setLoading(true, message: "Loading stream...")
        player.pause()
        player.replaceCurrentItem(with: nil)

        extractor.extract(url: url) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .failure(let err):
                    self.videoView.setLoading(false, message: err.localizedDescription)
                case .success(let info):
                    self.track = info
                    if self.quality == .p1080 && !info.hasDistinct1080 {
                        self.quality = .p720
                    }
                    self.videoView.setLoading(false)
                    self.loadCurrentStream(seekTo: 0, autoPlay: true)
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
            if let audio = track.hlsAudioURL, let local = hlsBridge.register(video: v, audioURL: audio) {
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
        debugLog("load mode=\(mode) quality=\(quality.rawValue) fallback=\(usingFallback) url=\(url.absoluteString.prefix(80))")
        let opts: [String: Any] = track.headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": track.headers]
        let asset = AVURLAsset(url: url, options: opts)
        let item = AVPlayerItem(asset: asset)
        // Keep forward buffer lean to hold RSS low on 8 GB Macs.
        item.preferredForwardBufferDuration = (mode == .audioPill) ? 5 : 10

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

    func toggleAudioOnly() {
        let pos = player.currentTime().seconds
        let wasPlaying = player.rate > 0
        setMode(mode == .video ? .audioPill : .video)
        if track != nil {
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
            videoView.update(
                title: title, elapsed: elapsed, duration: dur,
                playing: playing, speed: speed, quality: quality,
                canToggle1080: track?.hasDistinct1080 ?? false, muted: player.isMuted
            )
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

        // Optional CLI launch flags: --play <url> [--1080p] [--audio] [--mute] [--speed 1.5] [--seek 30] [--corner 1..4]
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--play"), idx + 1 < args.count {
            let url = args[idx + 1]
            let q: Quality = args.contains("--1080p") ? .p1080 : .p720
            let audio = args.contains("--audio")
            if args.contains("--mute") { playerCtrl.toggleMute() }
            if let si = args.firstIndex(of: "--speed"), si + 1 < args.count, let sp = Float(args[si + 1]) {
                playerCtrl.setSpeed(sp)
            }
            if let ci = args.firstIndex(of: "--corner"), ci + 1 < args.count,
               let raw = Int(args[ci + 1]), let corner = Corner(rawValue: raw) {
                playerCtrl.snap(to: corner)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.playerCtrl.open(url: url, preferredQuality: q, audioOnly: audio)
                if let sk = args.firstIndex(of: "--seek"), sk + 1 < args.count, let sec = Double(args[sk + 1]) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
                        self?.playerCtrl.seek(to: sec)
                    }
                }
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
            menu.addItem(withTitle: "Quit NanoYT", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            launcher.toggle()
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

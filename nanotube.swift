// nanotube — Minimal native macOS floating YouTube player.
// Floats over native macOS Full-Screen Spaces via borderless NSPanel + AVPlayer (VideoToolbox).
// Build: ./build.sh  |  Requires: yt-dlp (brew install yt-dlp)

import AppKit
import AVFoundation
import Carbon
import MediaPlayer
import Network
import UniformTypeIdentifiers

// MARK: - Models & Helpers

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

    private static let defaultsKey = "nanotube.cookieBrowser"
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

struct CaptionCue: Codable {
    let start: Double
    let end: Double
    let text: String
}

struct TrackInfo {
    let sourceURL: String
    let videoId: String
    let title: String
    let channel: String
    let channelId: String?
    let channelURL: String?
    let duration: Double
    let hlsLow: VideoStream?
    let hlsVideo: VideoStream?
    let hlsAudioURL: String?
    let directAudioURL: String?
    let fallbackMP4URL: String?
    let headers: [String: String]
    let chapters: [Chapter]
}

struct PinnedChannel: Codable, Equatable {
    let id: String       // UC... channel ID (used for instant YouTube RSS)
    let name: String
    let url: String
}

struct NavItem {
    let id: String
    let title: String
    let channel: String
    let channelId: String?
    let channelURL: String?
    let duration: Double?
    let publishedAt: TimeInterval?
    let viewCount: Int?
    let isShort: Bool
    let progress: Double?           // 0..1 saved progress
    let resumeSeconds: Double?
    let spacedReturns: Int
    let replayRatio: Double
    let rewindCount: Int
    let totalWatchedSeconds: Double

    var url: String { "https://www.youtube.com/watch?v=\(id)" }
}

struct ChannelListing {
    let channelId: String?
    let channelName: String
    let channelURL: String
    let items: [NavItem]
}

struct WatchRecord: Codable {
    let id: String
    var title: String
    var channel: String
    var channelId: String?
    var channelURL: String?
    var duration: Double
    var sessions: Int
    var visitTimestamps: [TimeInterval]
    var spacedReturns: Int
    var totalWatchedSeconds: Double
    var lastPosition: Double
    var maxPosition: Double
    var rewindCount: Int
    var speedWeightedSum: Double
    var speedSampleSeconds: Double
    var lastWatchedAt: TimeInterval
    var firstWatchedAt: TimeInterval

    var progress: Double {
        guard duration > 1 else { return 0 }
        return min(1.0, max(0.0, lastPosition / duration))
    }

    var replayRatio: Double {
        guard duration >= 60 else { return 0 }
        return totalWatchedSeconds / duration
    }

    var avgSpeed: Double {
        speedSampleSeconds > 1 ? (speedWeightedSum / speedSampleSeconds) : 0
    }

    var rewatchScore: Double {
        let spaced = Double(max(0, spacedReturns - 1)) * 3.0
        let replay = max(0, replayRatio - 1.0) * 4.0
        let rewind = min(3.0, Double(rewindCount) * 0.25)
        let slowBonus = (avgSpeed > 0 && avgSpeed < 1.35 && totalWatchedSeconds >= 180) ? 0.5 : 0.0
        let multiSession = Double(max(0, sessions - 1)) * 0.15
        return spaced + replay + rewind + slowBonus + multiSession
    }

    mutating func recomputeSpacedReturns() {
        let sorted = visitTimestamps.sorted()
        guard let first = sorted.first else { spacedReturns = max(1, sessions); return }
        var count = 1
        var prev = first
        let gap: TimeInterval = 7 * 86400
        for t in sorted.dropFirst() {
            if (t - prev) >= gap { count += 1 }
            prev = t
        }
        spacedReturns = count
    }
}

struct RawWatchEvent: Codable {
    let videoId: String
    let title: String
    let channel: String
    let channelId: String?
    let duration: Double
    let startedAt: TimeInterval
    let endedAt: TimeInterval
    let watchedSeconds: Double
    let endPosition: Double
    let maxPosition: Double
    let rewindCount: Int
    let avgSpeed: Double
    let source: String
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    let total = Int(seconds)
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}

func formatSpeed(_ speed: Float) -> String {
    speed.rounded() == speed ? "\(Int(speed))x" : String(format: "%.3gx", speed)
}

func formatViews(_ count: Int) -> String {
    if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
    if count >= 1_000 { return "\(count / 1_000)K" }
    return "\(count)"
}

func formatRelativeDate(_ ts: TimeInterval) -> String {
    let diff = max(0, Date().timeIntervalSince1970 - ts)
    if diff < 3600 { return "\(max(1, Int(diff / 60)))m ago" }
    if diff < 86400 { return "\(Int(diff / 3600))h ago" }
    if diff < 14 * 86400 { return "\(Int(diff / 86400))d ago" }
    if diff < 60 * 86400 { return "\(Int(diff / (7 * 86400)))w ago" }
    let df = DateFormatter()
    df.dateFormat = "MMM d"
    return df.string(from: Date(timeIntervalSince1970: ts))
}

func extractYouTubeVideoID(from raw: String) -> String? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let u = URL(string: s), let host = u.host?.lowercased() else { return nil }
    if host == "youtu.be" {
        let id = u.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return id.count == 11 ? id : nil
    }
    if let comps = URLComponents(url: u, resolvingAgainstBaseURL: false),
       let v = comps.queryItems?.first(where: { $0.name == "v" })?.value,
       v.count == 11 {
        return v
    }
    let parts = u.path.split(separator: "/").map(String.init)
    if parts.count >= 2, ["shorts", "live", "embed", "v"].contains(parts[0]), parts[1].count == 11 {
        return parts[1]
    }
    return nil
}

func parseChannelInput(_ raw: String) -> String? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    if s.hasPrefix("@") && !s.contains(" ") && s.count >= 2 {
        return "https://www.youtube.com/\(s)/videos"
    }
    guard let u = URL(string: s), let host = u.host?.lowercased(),
          ["youtube.com", "www.youtube.com", "m.youtube.com"].contains(host) else {
        return nil
    }
    let path = u.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard !path.isEmpty else { return nil }
    let first = path.split(separator: "/").first.map(String.init) ?? ""
    if first.hasPrefix("@") || first == "channel" || first == "c" || first == "user" {
        let parts = path.split(separator: "/").map(String.init)
        let base: String
        if first.hasPrefix("@") {
            base = "https://www.youtube.com/\(parts[0])"
        } else if parts.count >= 2 {
            base = "https://www.youtube.com/\(parts[0])/\(parts[1])"
        } else {
            return nil
        }
        return "\(base)/videos"
    }
    return nil
}

func isYouTubeURL(_ raw: String) -> Bool {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let u = URL(string: s), let host = u.host?.lowercased() else { return false }
    let validHosts = ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be"]
    return validHosts.contains(host)
}

/// Parses YouTube start-time parameters (`&t=90`, `&t=1m30s`, `&t=1h2m3s`, `&start=45`, `#t=2m10s`) into seconds.
func extractYouTubeTimestamp(from raw: String) -> Double? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isYouTubeURL(s), let comps = URLComponents(string: s) else { return nil }

    let queryValue = comps.queryItems?.first(where: { $0.name == "t" || $0.name == "start" })?.value
    let fragmentValue: String? = comps.fragment.flatMap { frag in
        for part in frag.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 && (kv[0] == "t" || kv[0] == "start") {
                return String(kv[1])
            }
        }
        return nil
    }
    guard let token = (queryValue ?? fragmentValue)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
          !token.isEmpty else {
        return nil
    }

    if let plain = Double(token), plain.isFinite, plain > 0 {
        return plain
    }

    var total: Double = 0
    var numBuf = ""
    var seenUnits = Set<Character>()
    for ch in token {
        if ch.isNumber || ch == "." {
            numBuf.append(ch)
        } else if ch == "h" || ch == "m" || ch == "s" {
            guard !numBuf.isEmpty, !seenUnits.contains(ch), let val = Double(numBuf), val.isFinite else {
                return nil
            }
            seenUnits.insert(ch)
            switch ch {
            case "h": total += val * 3600
            case "m": total += val * 60
            case "s": total += val
            default: break
            }
            numBuf = ""
        } else {
            return nil
        }
    }
    guard numBuf.isEmpty, !seenUnits.isEmpty, total > 0 else { return nil }
    return total
}

// MARK: - Karpathy-Style Anti-Clickbait Mid-Frame Thumbnail Loader (mq2.jpg)

final class ThumbLoader {
    static let shared = ThumbLoader()
    private let cache = NSCache<NSString, NSImage>()
    private let lock = NSLock()
    private var inFlight: [String: URLSessionDataTask] = [:]
    private let session: URLSession

    private init() {
        cache.countLimit = 48
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.httpMaximumConnectionsPerHost = 6
        session = URLSession(configuration: cfg)
    }

    func cached(videoId: String) -> NSImage? {
        cache.object(forKey: videoId as NSString)
    }

    func load(videoId: String, completion: @escaping (NSImage?) -> Void) {
        if let hit = cache.object(forKey: videoId as NSString) {
            completion(hit)
            return
        }
        // Use YouTube's auto-extracted 50% midpoint frame (mq2.jpg, ~6 KB) instead of creator clickbait thumbnails.
        fetch(urlString: "https://i.ytimg.com/vi/\(videoId)/mq2.jpg", key: videoId) { [weak self] img in
            if let img {
                completion(img)
            } else {
                // Rare fallback for brand-new livestreams without mq2.jpg yet.
                self?.fetch(urlString: "https://i.ytimg.com/vi/\(videoId)/mqdefault.jpg", key: videoId, completion: completion)
            }
        }
    }

    private func fetch(urlString: String, key: String, completion: @escaping (NSImage?) -> Void) {
        guard let url = URL(string: urlString) else { DispatchQueue.main.async { completion(nil) }; return }
        let task = session.dataTask(with: url) { [weak self] data, resp, _ in
            self?.lock.lock()
            self?.inFlight.removeValue(forKey: key)
            self?.lock.unlock()
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200, let data, let img = NSImage(data: data), img.size.width > 120 {
                self?.cache.setObject(img, forKey: key as NSString)
                DispatchQueue.main.async { completion(img) }
            } else {
                DispatchQueue.main.async { completion(nil) }
            }
        }
        lock.lock()
        inFlight[key]?.cancel()
        inFlight[key] = task
        lock.unlock()
        task.resume()
    }

    func clear() {
        lock.lock()
        for (_, t) in inFlight { t.cancel() }
        inFlight.removeAll()
        lock.unlock()
        cache.removeAllObjects()
    }
}

// MARK: - Local Disk Caption Cache (Zero-Network Replays, ~10 MB LRU Cap)

final class CaptionCache {
    static let shared = CaptionCache()
    private let dir: URL
    private let maxBytes = 10 * 1024 * 1024

    private init() {
        if let env = ProcessInfo.processInfo.environment["NANOTUBE_DATA_DIR"], !env.isEmpty {
            dir = URL(fileURLWithPath: env).appendingPathComponent("captions", isDirectory: true)
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            let newRoot = caches.appendingPathComponent("NanoTube", isDirectory: true)
            let legacyRoot = caches.appendingPathComponent("NanoYT", isDirectory: true)
            if !FileManager.default.fileExists(atPath: newRoot.path),
               FileManager.default.fileExists(atPath: legacyRoot.path) {
                try? FileManager.default.moveItem(at: legacyRoot, to: newRoot)
            }
            dir = newRoot.appendingPathComponent("captions", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func fileURL(for videoId: String) -> URL {
        dir.appendingPathComponent("\(videoId).json")
    }

    func load(videoId: String) -> [CaptionCue]? {
        guard videoId.count == 11 else { return nil }
        let u = fileURL(for: videoId)
        guard let data = try? Data(contentsOf: u),
              let cues = try? JSONDecoder().decode([CaptionCue].self, from: data),
              !cues.isEmpty else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path)
        return cues
    }

    func save(videoId: String, cues: [CaptionCue]) {
        guard videoId.count == 11, !cues.isEmpty else { return }
        if let data = try? JSONEncoder().encode(cues) {
            try? data.write(to: fileURL(for: videoId), options: .atomic)
            pruneIfNeeded()
        }
    }

    private func pruneIfNeeded() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return }
        var entries: [(url: URL, size: Int, mtime: Date)] = files.compactMap { u in
            let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (u, vals?.fileSize ?? 0, vals?.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > maxBytes else { return }
        entries.sort { $0.mtime < $1.mtime }
        for e in entries {
            try? fm.removeItem(at: e.url)
            total -= e.size
            if total <= (maxBytes * 3 / 4) { break }
        }
    }
}

// MARK: - Local Watch Ledger, Pinned Channels & Google Takeout Importer

final class WatchLedger {
    static let shared = WatchLedger()

    private let baseDir: URL
    private let ledgerURL: URL
    private let pinnedURL: URL
    private let eventsURL: URL
    private let lock = NSLock()

    private var records: [String: WatchRecord] = [:]
    private(set) var pinnedChannels: [PinnedChannel] = []

    // Active playback session state (main thread)
    private var activeId: String?
    private var activeStartedAt: TimeInterval = 0
    private var activeWatchedSeconds: Double = 0
    private var activeRewinds: Int = 0
    private var activeSpeedWeighted: Double = 0
    private var activeSpeedSeconds: Double = 0
    private var activeMaxPos: Double = 0
    private var activeLastPos: Double = 0
    private var dirtyTicks: Int = 0

    init(directory: URL? = nil) {
        if let dir = directory {
            baseDir = dir
        } else if let env = ProcessInfo.processInfo.environment["NANOTUBE_DATA_DIR"], !env.isEmpty {
            baseDir = URL(fileURLWithPath: env)
        } else {
            let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let newDir = appSup.appendingPathComponent("NanoTube", isDirectory: true)
            let legacyDir = appSup.appendingPathComponent("NanoYT", isDirectory: true)
            if !FileManager.default.fileExists(atPath: newDir.path),
               FileManager.default.fileExists(atPath: legacyDir.path) {
                try? FileManager.default.moveItem(at: legacyDir, to: newDir)
            }
            baseDir = newDir
        }
        ledgerURL = baseDir.appendingPathComponent("ledger.json")
        pinnedURL = baseDir.appendingPathComponent("pinned.json")
        eventsURL = baseDir.appendingPathComponent("events.jsonl")
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        loadAll()
    }

    private func loadAll() {
        if let data = try? Data(contentsOf: ledgerURL),
           let decoded = try? JSONDecoder().decode([String: WatchRecord].self, from: data) {
            records = decoded
        }
        if let data = try? Data(contentsOf: pinnedURL),
           let decoded = try? JSONDecoder().decode([PinnedChannel].self, from: data) {
            pinnedChannels = decoded
        }
    }

    private func saveLedger() {
        lock.lock()
        let snap = records
        lock.unlock()
        if let data = try? JSONEncoder().encode(snap) {
            try? data.write(to: ledgerURL, options: .atomic)
        }
    }

    private func savePinned() {
        if let data = try? JSONEncoder().encode(pinnedChannels) {
            try? data.write(to: pinnedURL, options: .atomic)
        }
    }

    private func appendRawEvent(_ event: RawWatchEvent) {
        guard let data = try? JSONEncoder().encode(event) else { return }
        var line = data
        line.append(0x0A)
        if FileManager.default.fileExists(atPath: eventsURL.path),
           let fh = try? FileHandle(forWritingTo: eventsURL) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: line)
        } else {
            try? line.write(to: eventsURL, options: .atomic)
        }
    }

    func record(for id: String) -> WatchRecord? {
        lock.lock(); defer { lock.unlock() }
        return records[id]
    }

    func savedResumePosition(for id: String) -> Double? {
        guard let rec = record(for: id), rec.duration > 30 else { return nil }
        let pos = rec.lastPosition
        if pos >= 10 && pos < (rec.duration - 15) { return pos }
        return nil
    }

    func isPinned(channelId: String) -> Bool {
        pinnedChannels.contains { $0.id == channelId }
    }

    func togglePin(_ ch: PinnedChannel) -> Bool {
        if let idx = pinnedChannels.firstIndex(where: { $0.id == ch.id }) {
            pinnedChannels.remove(at: idx)
            savePinned()
            return false
        } else {
            pinnedChannels.append(ch)
            savePinned()
            return true
        }
    }

    func unpin(channelId: String) {
        pinnedChannels.removeAll { $0.id == channelId }
        savePinned()
    }

    func beginSession(track: TrackInfo, startPosition: Double) {
        flushSession(endSession: true)
        guard track.videoId.count == 11 else { return }
        let now = Date().timeIntervalSince1970
        activeId = track.videoId
        activeStartedAt = now
        activeWatchedSeconds = 0
        activeRewinds = 0
        activeSpeedWeighted = 0
        activeSpeedSeconds = 0
        activeLastPos = startPosition
        activeMaxPos = startPosition
        dirtyTicks = 0

        lock.lock()
        var rec = records[track.videoId] ?? WatchRecord(
            id: track.videoId, title: track.title, channel: track.channel,
            channelId: track.channelId, channelURL: track.channelURL,
            duration: track.duration, sessions: 0, visitTimestamps: [],
            spacedReturns: 0, totalWatchedSeconds: 0, lastPosition: startPosition,
            maxPosition: startPosition, rewindCount: 0, speedWeightedSum: 0,
            speedSampleSeconds: 0, lastWatchedAt: now, firstWatchedAt: now
        )
        rec.title = track.title
        rec.channel = track.channel
        if let cid = track.channelId { rec.channelId = cid }
        if let curl = track.channelURL { rec.channelURL = curl }
        if track.duration > 0 { rec.duration = track.duration }
        // Count a new session if last visit was > 30 minutes ago or first visit.
        if rec.visitTimestamps.isEmpty || (now - (rec.visitTimestamps.max() ?? 0)) >= 1800 {
            rec.sessions += 1
            rec.visitTimestamps.append(now)
            rec.recomputeSpacedReturns()
        }
        rec.lastWatchedAt = now
        records[track.videoId] = rec
        lock.unlock()
        saveLedger()
    }

    func tickPlayback(position: Double, duration: Double, speed: Float, playing: Bool, dt: Double) {
        guard let id = activeId, position.isFinite else { return }
        activeLastPos = max(0, position)
        activeMaxPos = max(activeMaxPos, activeLastPos)

        if playing && dt > 0 && dt < 5 {
            // Track media seconds watched so replayRatio = totalWatchedSeconds / duration is speed-invariant.
            let mediaDt = dt * Double(max(0.5, speed))
            activeWatchedSeconds += mediaDt
            activeSpeedWeighted += Double(speed) * dt
            activeSpeedSeconds += dt
        }

        lock.lock()
        if var rec = records[id] {
            if duration > 0 { rec.duration = duration }
            rec.lastPosition = activeLastPos
            rec.maxPosition = max(rec.maxPosition, activeMaxPos)
            if playing && dt > 0 && dt < 5 {
                let mediaDt = dt * Double(max(0.5, speed))
                rec.totalWatchedSeconds += mediaDt
                rec.speedWeightedSum += Double(speed) * dt
                rec.speedSampleSeconds += dt
            }
            rec.lastWatchedAt = Date().timeIntervalSince1970
            records[id] = rec
        }
        lock.unlock()

        dirtyTicks += 1
        if dirtyTicks >= 20 { // Persist every ~5 seconds (0.25s observer)
            dirtyTicks = 0
            saveLedger()
        }
    }

    func recordRewind() {
        guard let id = activeId else { return }
        activeRewinds += 1
        lock.lock()
        if var rec = records[id] {
            rec.rewindCount += 1
            records[id] = rec
        }
        lock.unlock()
    }

    func flushSession(endSession: Bool) {
        guard let id = activeId else { return }
        saveLedger()
        if endSession {
            lock.lock()
            let rec = records[id]
            lock.unlock()
            if let rec, activeWatchedSeconds >= 5 {
                let avgSp = activeSpeedSeconds > 0.5 ? (activeSpeedWeighted / activeSpeedSeconds) : 1.0
                appendRawEvent(RawWatchEvent(
                    videoId: id, title: rec.title, channel: rec.channel, channelId: rec.channelId,
                    duration: rec.duration, startedAt: activeStartedAt,
                    endedAt: Date().timeIntervalSince1970, watchedSeconds: activeWatchedSeconds,
                    endPosition: activeLastPos, maxPosition: activeMaxPos,
                    rewindCount: activeRewinds, avgSpeed: avgSp, source: "nanotube"
                ))
            }
            activeId = nil
        }
    }

    func continueItems(limit: Int = 40) -> [NavItem] {
        lock.lock()
        let all = Array(records.values)
        lock.unlock()
        let filtered = all.filter { rec in
            guard rec.duration > 30 else { return false }
            let p = rec.progress
            return p >= 0.02 && p <= 0.92 && rec.lastPosition >= 10
        }.sorted { $0.lastWatchedAt > $1.lastWatchedAt }
        return filtered.prefix(limit).map { toNavItem($0) }
    }

    func rewatchedItems(longsOnly: Bool, limit: Int = 50) -> [NavItem] {
        lock.lock()
        let all = Array(records.values)
        lock.unlock()
        let candidates = all.filter { rec in
            if longsOnly && rec.duration > 0 && rec.duration < 1200 { return false }
            return rec.spacedReturns >= 2 || rec.replayRatio >= 1.15 || rec.rewindCount >= 3 || rec.sessions >= 2
        }.sorted { a, b in
            if abs(a.rewatchScore - b.rewatchScore) > 0.01 { return a.rewatchScore > b.rewatchScore }
            return a.lastWatchedAt > b.lastWatchedAt
        }
        return candidates.prefix(limit).map { toNavItem($0) }
    }

    func decorate(_ item: NavItem) -> NavItem {
        guard let rec = record(for: item.id) else { return item }
        return NavItem(
            id: item.id, title: item.title, channel: item.channel,
            channelId: item.channelId ?? rec.channelId,
            channelURL: item.channelURL ?? rec.channelURL,
            duration: item.duration ?? (rec.duration > 0 ? rec.duration : nil),
            publishedAt: item.publishedAt, viewCount: item.viewCount, isShort: item.isShort,
            progress: rec.progress > 0.02 ? rec.progress : nil,
            resumeSeconds: savedResumePosition(for: item.id),
            spacedReturns: rec.spacedReturns, replayRatio: rec.replayRatio,
            rewindCount: rec.rewindCount, totalWatchedSeconds: rec.totalWatchedSeconds
        )
    }

    private func toNavItem(_ rec: WatchRecord) -> NavItem {
        NavItem(
            id: rec.id, title: rec.title, channel: rec.channel,
            channelId: rec.channelId, channelURL: rec.channelURL,
            duration: rec.duration > 0 ? rec.duration : nil,
            publishedAt: rec.lastWatchedAt, viewCount: nil, isShort: false,
            progress: rec.progress > 0.02 ? rec.progress : nil,
            resumeSeconds: savedResumePosition(for: rec.id),
            spacedReturns: rec.spacedReturns, replayRatio: rec.replayRatio,
            rewindCount: rec.rewindCount, totalWatchedSeconds: rec.totalWatchedSeconds
        )
    }

    // Parses Google Takeout YouTube watch-history.json cleanly and idempotently.
    func importTakeout(from fileURL: URL) throws -> (events: Int, videos: Int, rewatched: Int) {
        let data = try Data(contentsOf: fileURL)
        guard let entries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw NSError(domain: "nanotube", code: 10, userInfo: [NSLocalizedDescriptionKey: "Expected JSON array from Google Takeout watch-history.json"])
        }
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        var importedCount = 0
        var touchedIds = Set<String>()

        lock.lock()
        for e in entries {
            guard let titleUrl = e["titleUrl"] as? String,
                  let vid = extractYouTubeVideoID(from: titleUrl),
                  let timeStr = e["time"] as? String else { continue }
            guard let dt = isoFrac.date(from: timeStr) ?? isoPlain.date(from: timeStr) else { continue }
            let ts = dt.timeIntervalSince1970

            var rawTitle = (e["title"] as? String) ?? "Untitled"
            if rawTitle.hasPrefix("Watched ") { rawTitle = String(rawTitle.dropFirst(8)) }
            let subs = e["subtitles"] as? [[String: Any]]
            let chName = (subs?.first?["name"] as? String) ?? "YouTube"
            let chURL = subs?.first?["url"] as? String
            var chId: String? = nil
            if let u = chURL, let r = u.range(of: "/channel/") {
                chId = String(u[r.upperBound...]).split(separator: "/").first.map(String.init)
            }

            var rec = records[vid] ?? WatchRecord(
                id: vid, title: rawTitle, channel: chName,
                channelId: chId, channelURL: chURL,
                duration: 0, sessions: 0, visitTimestamps: [],
                spacedReturns: 0, totalWatchedSeconds: 0, lastPosition: 0,
                maxPosition: 0, rewindCount: 0, speedWeightedSum: 0,
                speedSampleSeconds: 0, lastWatchedAt: ts, firstWatchedAt: ts
            )
            // Idempotent deduplication: ignore timestamps within 5s of an already-recorded visit.
            if !rec.visitTimestamps.contains(where: { abs($0 - ts) < 5 }) {
                rec.visitTimestamps.append(ts)
                importedCount += 1
            }
            if rec.title == "Untitled" || rec.title.isEmpty { rec.title = rawTitle }
            if rec.channel == "YouTube" && chName != "YouTube" { rec.channel = chName }
            if rec.channelId == nil { rec.channelId = chId }
            if rec.channelURL == nil { rec.channelURL = chURL }
            rec.firstWatchedAt = min(rec.firstWatchedAt, ts)
            rec.lastWatchedAt = max(rec.lastWatchedAt, ts)
            records[vid] = rec
            touchedIds.insert(vid)
        }

        var rewatchedCount = 0
        for vid in touchedIds {
            if var rec = records[vid] {
                // Recompute distinct sessions (>30m apart) and spaced returns (>=7d apart).
                let sorted = rec.visitTimestamps.sorted()
                var sess = 0
                var prevSess: TimeInterval = -.greatestFiniteMagnitude
                for t in sorted {
                    if (t - prevSess) >= 1800 { sess += 1; prevSess = t }
                }
                rec.sessions = max(rec.sessions, sess)
                rec.recomputeSpacedReturns()
                if rec.spacedReturns >= 2 || rec.sessions >= 2 { rewatchedCount += 1 }
                records[vid] = rec
            }
        }
        lock.unlock()
        saveLedger()
        return (importedCount, touchedIds.count, rewatchedCount)
    }
}

func findYTDLP() -> String? {
    if let env = ProcessInfo.processInfo.environment["NANOTUBE_YTDLP"],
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
// so a single AVPlayer decodes up to 1080p on hardware with zero ffmpeg and zero A/V drift.

final class HLSBridge {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "nanotube.hls")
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
            // Omit RESOLUTION so AVPlayer does not cap a small floating window to 480p; BANDWIDTH still enables ABR fallback.
            lines.append("#EXT-X-STREAM-INF:BANDWIDTH=\(bw),CODECS=\"\(v.vcodec),mp4a.40.2\",AUDIO=\"a\"")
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
    private let queue = DispatchQueue(label: "nanotube.ytdlp", qos: .userInitiated)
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
        let template = "%(.{id,title,channel,uploader,channel_id,channel_url,uploader_url,duration,url,http_headers,formats,chapters})#j"
        let browser = CookieBrowser.current
        let fallbackArgs: [String]
        if browser == .off {
            fallbackArgs = ["--no-playlist", "--no-warnings", "--print", template, url]
        } else {
            // Include web_safari so authenticated/YouTube Premium sessions still get 1080p HLS (96-*)
            // instead of DASH-only + 360p format 18.
            fallbackArgs = [
                "--cookies-from-browser", browser.rawValue,
                "--no-playlist", "--no-warnings",
                "--extractor-args", "youtube:player_client=web_safari,default",
                "--print", template, url
            ]
        }

        func parseAndComplete(_ result: Result<Data, Error>, allowFallback: Bool) {
            switch result {
            case .failure(let err):
                if allowFallback {
                    self.runYTDLP(args: fallbackArgs) { parseAndComplete($0, allowFallback: false) }
                } else {
                    completion(.failure(err))
                }
            case .success(let data):
                autoreleasepool {
                    do {
                        let info = try Self.parseTrack(data, sourceURL: url)
                        if allowFallback && info.hlsVideo == nil {
                            self.runYTDLP(args: fallbackArgs) { res in
                                switch res {
                                case .success(let fbData):
                                    autoreleasepool {
                                        if let fbInfo = try? Self.parseTrack(fbData, sourceURL: url) {
                                            completion(.success(fbInfo))
                                        } else {
                                            completion(.success(info))
                                        }
                                    }
                                case .failure:
                                    completion(.success(info))
                                }
                            }
                            return
                        }
                        completion(.success(info))
                    } catch {
                        if allowFallback {
                            self.runYTDLP(args: fallbackArgs) { parseAndComplete($0, allowFallback: false) }
                        } else {
                            completion(.failure(error))
                        }
                    }
                }
            }
        }

        // Always try visionos first (~3s, 1080p HLS, no cookie/deno overhead).
        // Fall back to browser cookies + web_safari only when a video is gated, private, or bot-blocked.
        let fastArgs = [
            "--no-playlist", "--no-warnings", "--ignore-no-formats-error",
            "--extractor-args", "youtube:player_client=visionos",
            "--print", template, url
        ]
        runYTDLP(args: fastArgs) { parseAndComplete($0, allowFallback: true) }
    }

    func fetchCaptions(url: String, videoId: String? = nil, completion: @escaping (Result<[CaptionCue], Error>) -> Void) {
        let vid = (videoId?.count == 11 ? videoId : nil) ?? extractYouTubeVideoID(from: url)

        // 1. Instant local disk cache hit (0 ms, zero network requests).
        if let vid, let cached = CaptionCache.shared.load(videoId: vid) {
            completion(.success(cached))
            return
        }

        // 2. Primary: Direct Innertube ANDROID player API -> single json3 track (~1.3s, zero yt-dlp, avoids web/tv 429s).
        if let vid {
            fetchCaptionsInnertube(videoId: vid) { [weak self] res in
                switch res {
                case .success(let cues) where !cues.isEmpty:
                    CaptionCache.shared.save(videoId: vid, cues: cues)
                    completion(.success(cues))
                default:
                    // 3. Fallback: single-track yt-dlp (handles cookie/age-gated videos if Innertube fails).
                    self?.fetchCaptionsYTDLP(url: url, videoId: vid, completion: completion)
                }
            }
            return
        }

        fetchCaptionsYTDLP(url: url, videoId: nil, completion: completion)
    }

    private func fetchCaptionsInnertube(videoId: String, completion: @escaping (Result<[CaptionCue], Error>) -> Void) {
        guard let playerURL = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else {
            completion(.failure(NSError(domain: "nanotube", code: 4, userInfo: [NSLocalizedDescriptionKey: "Invalid caption URL"])))
            return
        }
        let bodyObj: [String: Any] = [
            "context": [
                "client": [
                    "clientName": "ANDROID",
                    "clientVersion": "20.10.38",
                    "hl": "en"
                ]
            ],
            "videoId": videoId
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: bodyObj) else {
            completion(.failure(NSError(domain: "nanotube", code: 4, userInfo: [NSLocalizedDescriptionKey: "Caption request encode failed"])))
            return
        }

        let ua = "com.google.android.youtube/20.10.38"
        var req = URLRequest(url: playerURL)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(ua, forHTTPHeaderField: "User-Agent")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        let session = URLSession(configuration: cfg)

        session.dataTask(with: req) { data, resp, err in
            if let err {
                session.finishTasksAndInvalidate()
                completion(.failure(err))
                return
            }
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let captions = root["captions"] as? [String: Any],
                  let ren = captions["playerCaptionsTracklistRenderer"] as? [String: Any],
                  let tracks = ren["captionTracks"] as? [[String: Any]],
                  !tracks.isEmpty else {
                session.finishTasksAndInvalidate()
                completion(.failure(NSError(domain: "nanotube", code: 4, userInfo: [NSLocalizedDescriptionKey: "No captions available"])))
                return
            }

            guard let picked = Self.pickSpokenCaptionTrack(renderer: ren, tracks: tracks),
                  var baseURL = picked["baseUrl"] as? String else {
                session.finishTasksAndInvalidate()
                completion(.failure(NSError(domain: "nanotube", code: 4, userInfo: [NSLocalizedDescriptionKey: "No captions available"])))
                return
            }

            if baseURL.contains("fmt=srv3") {
                baseURL = baseURL.replacingOccurrences(of: "fmt=srv3", with: "fmt=json3")
            } else if !baseURL.contains("fmt=") {
                baseURL += "&fmt=json3"
            }

            guard let capURL = URL(string: baseURL) else {
                session.finishTasksAndInvalidate()
                completion(.failure(NSError(domain: "nanotube", code: 4, userInfo: [NSLocalizedDescriptionKey: "Invalid caption track URL"])))
                return
            }

            var capReq = URLRequest(url: capURL)
            capReq.setValue(ua, forHTTPHeaderField: "User-Agent")
            session.dataTask(with: capReq) { cData, cResp, cErr in
                defer { session.finishTasksAndInvalidate() }
                if let cErr { completion(.failure(cErr)); return }
                let code = (cResp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 429 {
                    completion(.failure(NSError(domain: "nanotube", code: 429, userInfo: [NSLocalizedDescriptionKey: "Captions rate-limited (429)"])))
                    return
                }
                guard code == 200, let cData else {
                    completion(.failure(NSError(domain: "nanotube", code: code, userInfo: [NSLocalizedDescriptionKey: "Caption fetch failed (HTTP \(code))"])))
                    return
                }
                let cues = Self.parseJSON3(cData)
                completion(.success(cues))
            }.resume()
        }.resume()
    }

    // Matches the video's original spoken language first (manual preferred over ASR), avoiding auto-dubbed tracks and auto-translate 429s.
    static func pickSpokenCaptionTrack(renderer: [String: Any], tracks: [[String: Any]]) -> [String: Any]? {
        let audioTracks = renderer["audioTracks"] as? [[String: Any]] ?? []
        let defAudioIdx = (renderer["defaultAudioTrackIndex"] as? Int) ?? 0
        let defAudio = (defAudioIdx >= 0 && defAudioIdx < audioTracks.count) ? audioTracks[defAudioIdx] : audioTracks.first

        func langPrefix(_ raw: String) -> String {
            raw.lowercased().split(separator: ".").first.map(String.init) ?? raw.lowercased()
        }
        func baseLang(_ raw: String) -> String {
            langPrefix(raw).split(separator: "-").first.map(String.init) ?? raw.lowercased()
        }
        func isManual(_ t: [String: Any]) -> Bool {
            (t["kind"] as? String) != "asr"
        }
        func bestForLang(_ targetBase: String) -> [String: Any]? {
            let matching = tracks.filter { t in
                guard let lc = t["languageCode"] as? String else { return false }
                return baseLang(lc) == targetBase
            }
            return matching.first(where: isManual) ?? matching.first
        }

        // 1. Original spoken audio track language (e.g. "en-US.4" -> "en", "vi.4" -> "vi").
        if let audioId = defAudio?["audioTrackId"] as? String, !audioId.isEmpty {
            if let hit = bestForLang(baseLang(audioId)) { return hit }
        }
        // 2. YouTube's default caption track for the original audio track (preferring manual of same lang).
        if let defCapIdx = defAudio?["defaultCaptionTrackIndex"] as? Int,
           defCapIdx >= 0 && defCapIdx < tracks.count {
            let t = tracks[defCapIdx]
            if let lc = t["languageCode"] as? String, let hit = bestForLang(baseLang(lc)) { return hit }
            return t
        }
        // 3. First caption index attached to default audio track (e.g. single-track Vietnamese ASR).
        if let indices = defAudio?["captionTrackIndices"] as? [Int],
           let firstIdx = indices.first, firstIdx >= 0 && firstIdx < tracks.count {
            let t = tracks[firstIdx]
            if let lc = t["languageCode"] as? String, let hit = bestForLang(baseLang(lc)) { return hit }
            return t
        }
        // 4. Fallback priority: English -> Vietnamese -> first manual -> first track.
        return bestForLang("en") ?? bestForLang("vi") ?? tracks.first(where: isManual) ?? tracks.first
    }

    static func parseJSON3(_ data: Data) -> [CaptionCue] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = root["events"] as? [[String: Any]] else { return [] }
        var cues: [CaptionCue] = []
        for ev in events {
            guard let startMs = (ev["tStartMs"] as? Double) ?? (ev["tStartMs"] as? Int).map(Double.init),
                  let segs = ev["segs"] as? [[String: Any]] else { continue }
            let durMs = (ev["dDurationMs"] as? Double) ?? (ev["dDurationMs"] as? Int).map(Double.init) ?? 3000
            guard durMs >= 50 else { continue }

            let raw = segs.compactMap { $0["utf8"] as? String }.joined()
            let cleanedLines = raw
                .replacingOccurrences(of: "\u{00A0}", with: " ")
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !cleanedLines.isEmpty else { continue }

            let text = cleanedLines.suffix(2).joined(separator: "\n")
            let start = startMs / 1000.0
            let end = (startMs + durMs) / 1000.0
            if let last = cues.last, last.text == text && (start - last.end) <= 0.2 { continue }
            cues.append(CaptionCue(start: start, end: end, text: text))
        }
        // Clamp overlapping rolling-ASR cue end times to the next cue's start so captions never flicker.
        for i in 0..<max(0, cues.count - 1) {
            if cues[i].end > cues[i + 1].start {
                cues[i] = CaptionCue(start: cues[i].start, end: max(cues[i].start + 0.05, cues[i + 1].start), text: cues[i].text)
            }
        }
        return cues
    }

    private func fetchCaptionsYTDLP(url: String, videoId: String?, completion: @escaping (Result<[CaptionCue], Error>) -> Void) {
        guard let bin = findYTDLP() else {
            completion(.failure(NSError(domain: "nanotube", code: 1, userInfo: [NSLocalizedDescriptionKey: "yt-dlp not found"])))
            return
        }
        let browser = CookieBrowser.current
        DispatchQueue.global(qos: .userInitiated).async {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nanotube-cc-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let outPrefix = dir.appendingPathComponent("sub").path
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bin)
            let cookieArgs = browser == .off ? [] : ["--cookies-from-browser", browser.rawValue]
            // Single-language request only (avoids multi-track timedtext bursts that trigger 429).
            proc.arguments = cookieArgs + [
                "--no-playlist", "--no-warnings", "--skip-download", "--ignore-no-formats-error",
                "--write-subs", "--write-auto-subs", "--sub-lang", "en",
                "--sub-format", "vtt", "-o", outPrefix, url
            ]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
            proc.environment = env
            proc.standardOutput = FileHandle.nullDevice
            let errPipe = Pipe()
            proc.standardError = errPipe

            do { try proc.run() } catch { completion(.failure(error)); return }
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()

            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            guard let vttURL = files.first(where: { $0.pathExtension == "vtt" }),
                  let raw = try? String(contentsOf: vttURL, encoding: .utf8) else {
                let errText = String(data: errData, encoding: .utf8) ?? ""
                let msg = errText.contains("429") ? "Captions rate-limited (429)" : "No captions available"
                completion(.failure(NSError(domain: "nanotube", code: 4, userInfo: [NSLocalizedDescriptionKey: msg])))
                return
            }
            let cues = Self.parseVTT(raw)
            if let videoId, !cues.isEmpty { CaptionCache.shared.save(videoId: videoId, cues: cues) }
            completion(.success(cues))
        }
    }

    func search(query: String, completion: @escaping (Result<[NavItem], Error>) -> Void) {
        // Fetch 20 candidates so we return up to 15 playable videos after filtering out channels/playlists.
        runYTDLP(args: ["ytsearch20:\(query)", "--flat-playlist", "-J", "--no-warnings"]) { result in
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

    func fetchChannel(url: String, limit: Int = 30, completion: @escaping (Result<ChannelListing, Error>) -> Void) {
        let target = parseChannelInput(url) ?? url
        runYTDLP(args: ["--flat-playlist", "--playlist-end", "\(limit)", "-J", "--no-warnings", target]) { result in
            switch result {
            case .failure(let err):
                completion(.failure(err))
            case .success(let data):
                do {
                    let listing = try Self.parseChannel(data, fallbackURL: target)
                    completion(.success(listing))
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    func fetchPinnedRSS(channels: [PinnedChannel], completion: @escaping ([NavItem]) -> Void) {
        guard !channels.isEmpty else { DispatchQueue.main.async { completion([]) }; return }
        let group = DispatchGroup()
        let lock = NSLock()
        var merged: [NavItem] = []

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        let session = URLSession(configuration: cfg)

        for ch in channels {
            guard let rssURL = URL(string: "https://www.youtube.com/feeds/videos.xml?channel_id=\(ch.id)") else { continue }
            group.enter()
            var req = URLRequest(url: rssURL)
            req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            session.dataTask(with: req) { data, resp, _ in
                defer { group.leave() }
                guard (resp as? HTTPURLResponse)?.statusCode == 200, let data else { return }
                let parsed = YouTubeRSSParser.parse(data: data, fallbackChannel: ch)
                lock.lock()
                merged.append(contentsOf: parsed)
                lock.unlock()
            }.resume()
        }

        group.notify(queue: .main) {
            session.finishTasksAndInvalidate()
            var seen = Set<String>()
            let unique = merged
                .sorted { ($0.publishedAt ?? 0) > ($1.publishedAt ?? 0) }
                .filter { seen.insert($0.id).inserted }
            completion(unique)
        }
    }

    private func runYTDLP(args: [String], completion: @escaping (Result<Data, Error>) -> Void) {
        guard let bin = findYTDLP() else {
            completion(.failure(NSError(domain: "nanotube", code: 1, userInfo: [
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

            // Drain stderr concurrently to avoid a 64 KB pipe-buffer deadlock if yt-dlp emits verbose warnings.
            var errData = Data()
            let errGroup = DispatchGroup()
            errGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                errGroup.leave()
            }
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            errGroup.wait()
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
                completion(.failure(NSError(domain: "nanotube", code: Int(proc.terminationStatus), userInfo: [
                    NSLocalizedDescriptionKey: msg
                ])))
                return
            }
            completion(.success(outData))
        }
    }

    static func parseTrack(_ data: Data, sourceURL: String) throws -> TrackInfo {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "nanotube", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid yt-dlp JSON"])
        }
        let videoId = (root["id"] as? String) ?? extractYouTubeVideoID(from: sourceURL) ?? ""
        let title = root["title"] as? String ?? "Untitled"
        let channel = (root["channel"] as? String) ?? (root["uploader"] as? String) ?? "YouTube"
        let channelId = root["channel_id"] as? String
        let channelURL = (root["channel_url"] as? String)
            ?? (root["uploader_url"] as? String)
            ?? channelId.map { "https://www.youtube.com/channel/\($0)" }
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
        func bestHLSVideo(maxHeight: Int) -> (stream: VideoStream, headers: [String: String]?)? {
            let candidates = formats.compactMap { f -> (rank: (Int, Int, Int, Int, Double), stream: VideoStream, headers: [String: String]?)? in
                let proto = f["protocol"] as? String ?? ""
                let vcodec = f["vcodec"] as? String ?? ""
                let h = f["height"] as? Int ?? 0
                let w = f["width"] as? Int ?? 0
                guard proto.contains("m3u8"), vcodec.hasPrefix("avc1"), h > 0, h <= maxHeight,
                      let url = f["url"] as? String else { return nil }
                let acodec = f["acodec"] as? String ?? "none"
                let isMuxed = (acodec != "none")
                guard isMuxed || hlsAudioURL != nil else { return nil }
                let tbr = (f["tbr"] as? Double) ?? Double(h) * 2.5
                let canPairSeparate = (!isMuxed && hlsAudioURL != nil) ? 1 : 0
                let langPref = isMuxed ? ((f["language_preference"] as? Int) ?? 0) : 10
                let note = (f["format_note"] as? String ?? "").lowercased()
                let isOrig = isMuxed ? (note.contains("original") ? 1 : 0) : 1
                let stream = VideoStream(url: url, width: w > 0 ? w : (h * 16 / 9), height: h, vcodec: vcodec, tbr: tbr, isMuxed: isMuxed)
                let hdrs = f["http_headers"] as? [String: String]
                return ((h, canPairSeparate, langPref, isOrig, tbr), stream, hdrs)
            }
            return candidates.sorted { $0.rank > $1.rank }.first.map { ($0.stream, $0.headers) }
        }

        let hlsLow = bestHLSVideo(maxHeight: 480)?.stream
        let hlsVideoPick = bestHLSVideo(maxHeight: 1080)
        let hlsVideo = hlsVideoPick?.stream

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

        let headers = hlsVideoPick?.headers
            ?? (hlsAudios.first?["http_headers"] as? [String: String])
            ?? (muxedMP4s.first?["http_headers"] as? [String: String])
            ?? (root["http_headers"] as? [String: String])
            ?? [:]

        if hlsVideo == nil && fallbackMP4 == nil && directAudioURL == nil {
            throw NSError(domain: "nanotube", code: 3, userInfo: [NSLocalizedDescriptionKey: "No playable H.264/AAC stream found"])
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
            videoId: videoId,
            title: title, channel: channel,
            channelId: channelId, channelURL: channelURL,
            duration: duration,
            hlsLow: hlsLow, hlsVideo: hlsVideo,
            hlsAudioURL: hlsAudioURL, directAudioURL: directAudioURL,
            fallbackMP4URL: fallbackMP4, headers: headers,
            chapters: chapters
        )
    }

    static func parseVTT(_ raw: String) -> [CaptionCue] {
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
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&#39;", with: "'")
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "&amp;", with: "&")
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

    static func parseSearch(_ data: Data) throws -> [NavItem] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["entries"] as? [[String: Any]] else {
            return []
        }
        // Keep only playable video entries (skip YoutubeTab channels/playlists whose UC.../PL... IDs fail).
        let videos: [NavItem] = entries.compactMap { e in
            guard let id = e["id"] as? String,
                  let title = e["title"] as? String,
                  id.count == 11 else { return nil }
            if let ieKey = e["ie_key"] as? String, ieKey != "Youtube" { return nil }
            if (e["_type"] as? String) == "playlist" { return nil }
            let channel = (e["channel"] as? String) ?? (e["uploader"] as? String) ?? "YouTube"
            let chId = e["channel_id"] as? String
            let chURL = (e["channel_url"] as? String) ?? (e["uploader_url"] as? String)
                ?? chId.map { "https://www.youtube.com/channel/\($0)" }
            let dur = (e["duration"] as? Double) ?? (e["duration"] as? Int).map(Double.init)
            let views = (e["view_count"] as? Int) ?? (e["view_count"] as? Double).map(Int.init)
            return NavItem(
                id: id, title: title, channel: channel,
                channelId: chId, channelURL: chURL,
                duration: dur, publishedAt: nil, viewCount: views, isShort: false,
                progress: nil, resumeSeconds: nil, spacedReturns: 0, replayRatio: 0,
                rewindCount: 0, totalWatchedSeconds: 0
            )
        }
        return Array(videos.prefix(15))
    }

    private static func parseChannel(_ data: Data, fallbackURL: String) throws -> ChannelListing {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "nanotube", code: 5, userInfo: [NSLocalizedDescriptionKey: "Invalid channel JSON"])
        }
        let chId = root["channel_id"] as? String
        let chName = (root["channel"] as? String)
            ?? (root["uploader"] as? String)
            ?? (root["title"] as? String)?.replacingOccurrences(of: " - Videos", with: "")
            ?? "Channel"
        let chURL = (root["channel_url"] as? String)
            ?? (root["uploader_url"] as? String)
            ?? chId.map { "https://www.youtube.com/channel/\($0)" }
            ?? fallbackURL

        var rawEntries = root["entries"] as? [[String: Any]] ?? []
        // Some channel URLs return nested tab playlists (Videos / Shorts / Live); flatten first Videos tab if needed.
        if let first = rawEntries.first, (first["_type"] as? String) == "playlist",
           let nested = first["entries"] as? [[String: Any]] {
            rawEntries = nested
        }

        let items: [NavItem] = rawEntries.compactMap { e in
            guard let id = e["id"] as? String,
                  let title = e["title"] as? String,
                  id.count == 11 else { return nil }
            let dur = (e["duration"] as? Double) ?? (e["duration"] as? Int).map(Double.init)
            let views = (e["view_count"] as? Int) ?? (e["view_count"] as? Double).map(Int.init)
            let pub = (e["timestamp"] as? Double) ?? (e["release_timestamp"] as? Double)
            return NavItem(
                id: id, title: title, channel: chName,
                channelId: chId, channelURL: chURL,
                duration: dur, publishedAt: pub, viewCount: views, isShort: false,
                progress: nil, resumeSeconds: nil, spacedReturns: 0, replayRatio: 0,
                rewindCount: 0, totalWatchedSeconds: 0
            )
        }
        return ChannelListing(channelId: chId, channelName: chName, channelURL: chURL, items: items)
    }
}

private final class YouTubeRSSParser: NSObject, XMLParserDelegate {
    private let fallbackChannel: PinnedChannel
    private var items: [NavItem] = []
    private var inEntry = false
    private var currentElement = ""
    private var currentText = ""
    private var vid = ""
    private var title = ""
    private var author = ""
    private var chId = ""
    private var published: TimeInterval?
    private var isShort = false

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init(fallbackChannel: PinnedChannel) {
        self.fallbackChannel = fallbackChannel
    }

    static func parse(data: Data, fallbackChannel: PinnedChannel) -> [NavItem] {
        let p = YouTubeRSSParser(fallbackChannel: fallbackChannel)
        let parser = XMLParser(data: data)
        parser.delegate = p
        parser.parse()
        return p.items
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        currentText = ""
        if elementName == "entry" {
            inEntry = true
            vid = ""; title = ""; author = fallbackChannel.name; chId = fallbackChannel.id
            published = nil; isShort = false
        } else if inEntry && elementName == "link", let href = attributeDict["href"] {
            if href.contains("/shorts/") { isShort = true }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inEntry { currentText += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard inEntry else { return }
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "yt:videoId": vid = trimmed
        case "title": if title.isEmpty { title = trimmed }
        case "name": if !trimmed.isEmpty { author = trimmed }
        case "yt:channelId": if !trimmed.isEmpty { chId = trimmed }
        case "published": published = Self.isoFormatter.date(from: trimmed)?.timeIntervalSince1970
        case "entry":
            inEntry = false
            if vid.count == 11 && !title.isEmpty {
                items.append(NavItem(
                    id: vid, title: title, channel: author,
                    channelId: chId, channelURL: fallbackChannel.url,
                    duration: nil, publishedAt: published, viewCount: nil, isShort: isShort,
                    progress: nil, resumeSeconds: nil, spacedReturns: 0, replayRatio: 0,
                    rewindCount: 0, totalWatchedSeconds: 0
                ))
            }
        default: break
        }
        currentText = ""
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

// MARK: - Vertical Hover Volume Slider

final class VerticalVolumeControl: NSView {
    var value: Float = 1.0 {
        didSet {
            let clamped = min(1, max(0, value))
            if clamped != value { value = clamped }
            needsDisplay = true
        }
    }
    private(set) var isDragging = false
    var onChange: (Float) -> Void = { _ in }
    var onDragEnd: () -> Void = {}

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.92).cgColor
        layer?.cornerRadius = 11
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        layer?.borderWidth = 1
        toolTip = "Volume (↑/↓)"
    }
    required init?(coder: NSCoder) { fatalError() }

    private var padY: CGFloat { 11 }
    private var trackHeight: CGFloat { max(1, bounds.height - padY * 2) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let trackW: CGFloat = 4
        let trackX = (bounds.width - trackW) / 2
        let trackRect = NSRect(x: trackX, y: padY, width: trackW, height: trackHeight)

        NSColor.white.withAlphaComponent(0.24).setFill()
        NSBezierPath(roundedRect: trackRect, xRadius: 2, yRadius: 2).fill()

        let fillH = trackHeight * CGFloat(value)
        if fillH > 0.5 {
            let fillRect = NSRect(x: trackX, y: padY, width: trackW, height: fillH)
            NSColor.white.setFill()
            NSBezierPath(roundedRect: fillRect, xRadius: 2, yRadius: 2).fill()
        }

        let knobD: CGFloat = 10
        let knobY = padY + fillH - knobD / 2
        let knobRect = NSRect(x: (bounds.width - knobD) / 2, y: knobY, width: knobD, height: knobD)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: knobRect).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func updateFromEvent(_ event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let ratio = min(1, max(0, (pt.y - padY) / trackHeight))
        value = Float(ratio)
        onChange(value)
    }

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        updateFromEvent(event)
    }

    override func mouseDragged(with event: NSEvent) {
        updateFromEvent(event)
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        onDragEnd()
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
    private let qualityBadge = NSButton()
    private let speedBtn = NSButton()
    private let ccBtn = NSButton()
    private let muteBtn = NSButton()
    private let volumePopup = VerticalVolumeControl()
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
    var onToggleCaptions: () -> Void = {}
    var onToggleMute: () -> Void = {}
    var onVolumeChange: (Float) -> Void = { _ in }
    var onBrowseChannel: () -> Void = {}
    var onToggleAudioOnly: () -> Void = {}
    var onClose: () -> Void = {}

    private var duration: Double = 0
    private var hasChapters = false
    private var isHovered = false
    private var volumePopupVisible = false
    private var volumeHideTask: DispatchWorkItem?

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

        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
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

        let channelBtn = iconBtn("person.crop.rectangle", size: 12.5, tip: "Browse Channel (G)", action: #selector(channelTap))
        let audioBtn = iconBtn("headphones", size: 13, tip: "Audio-Only Pill (A)", action: #selector(audioTap))
        let closeBtn = iconBtn("xmark", size: 12, tip: "Close", action: #selector(closeTap))
        channelBtn.setContentHuggingPriority(.required, for: .horizontal)
        audioBtn.setContentHuggingPriority(.required, for: .horizontal)
        closeBtn.setContentHuggingPriority(.required, for: .horizontal)

        let topSpacer = NSView()
        topSpacer.setContentHuggingPriority(.init(1), for: .horizontal)

        let topStack = NSStackView(views: [titleLabel, topSpacer, channelBtn, audioBtn, closeBtn])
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
        stylePill(speedBtn, title: "1x", tip: "Playback Speed (S)", action: #selector(speedTap))
        stylePill(ccBtn, title: "CC", tip: "Toggle Subtitles (C)", action: #selector(ccTap))

        qualityBadge.title = ""
        qualityBadge.isBordered = false
        qualityBadge.wantsLayer = true
        qualityBadge.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        qualityBadge.layer?.cornerRadius = 4
        qualityBadge.contentTintColor = NSColor.white.withAlphaComponent(0.88)
        qualityBadge.font = .monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        qualityBadge.refusesFirstResponder = true
        (qualityBadge.cell as? NSButtonCell)?.highlightsBy = []
        qualityBadge.isHidden = true

        muteBtn.target = self; muteBtn.action = #selector(muteTap)
        muteBtn.isBordered = false; muteBtn.contentTintColor = .white
        muteBtn.symbolConfiguration = .init(pointSize: 12.5, weight: .semibold)
        muteBtn.image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Mute")
        muteBtn.toolTip = "Mute (M) · Hover for Volume"

        volumePopup.isHidden = true
        volumePopup.alphaValue = 0
        volumePopup.onChange = { [weak self] v in self?.onVolumeChange(v) }
        volumePopup.onDragEnd = { [weak self] in self?.handleVolumeDragEnd() }
        overlay.addSubview(volumePopup)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let controlsRow = NSStackView(views: [backBtn, playBtn, fwdBtn, timeLabel, spacer, qualityBadge, ccBtn, speedBtn, muteBtn])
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
            qualityBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 38),
            ccBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 28),
            speedBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),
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
        bottomBar.layoutSubtreeIfNeeded()
        layoutVolumePopup()
        layoutCaptionBox()
    }

    private func layoutVolumePopup() {
        let muteRect = convert(muteBtn.bounds, from: muteBtn)
        guard muteRect.width > 0 else { return }
        let w: CGFloat = 28
        let y = muteRect.maxY + 4
        let topLimit = bounds.height - topBar.frame.height - 6
        let h = max(44, min(92, topLimit - y))
        let x = min(bounds.width - w - 6, max(6, muteRect.midX - w / 2))
        volumePopup.frame = NSRect(x: x, y: y, width: w, height: h)
    }

    private func isPointInVolumeZone(_ pt: NSPoint) -> Bool {
        let muteRect = convert(muteBtn.bounds, from: muteBtn).insetBy(dx: -6, dy: -6)
        if muteRect.contains(pt) { return true }
        guard volumePopupVisible else { return false }
        let pop = volumePopup.frame
        let minX = min(muteRect.minX, pop.minX) - 6
        let maxX = max(muteRect.maxX, pop.maxX) + 6
        let minY = min(muteRect.minY, pop.minY)
        let maxY = max(muteRect.maxY, pop.maxY) + 4
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).contains(pt)
    }

    private func showVolumePopup() {
        volumeHideTask?.cancel()
        volumeHideTask = nil
        guard !volumePopupVisible else { return }
        volumePopupVisible = true
        bottomBar.layoutSubtreeIfNeeded()
        layoutVolumePopup()
        volumePopup.isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            volumePopup.animator().alphaValue = 1
        }
    }

    private func scheduleHideVolumePopup() {
        guard volumePopupVisible, volumeHideTask == nil else { return }
        let task = DispatchWorkItem { [weak self] in
            guard let self, !self.volumePopup.isDragging else { return }
            self.hideVolumePopup(animated: true)
        }
        volumeHideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: task)
    }

    private func hideVolumePopup(animated: Bool) {
        volumeHideTask?.cancel()
        volumeHideTask = nil
        guard volumePopupVisible else { return }
        volumePopupVisible = false
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14
                volumePopup.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self, !self.volumePopupVisible else { return }
                self.volumePopup.isHidden = true
            })
        } else {
            volumePopup.alphaValue = 0
            volumePopup.isHidden = true
        }
    }

    private func handleVolumeDragEnd() {
        guard let win = window else { hideVolumePopup(animated: false); return }
        let pt = convert(win.mouseLocationOutsideOfEventStream, from: nil)
        if !bounds.contains(pt) {
            isHovered = false
            hideVolumePopup(animated: false)
            layoutCaptionBox()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.18; overlay.animator().alphaValue = 0 }
        } else if !isPointInVolumeZone(pt) {
            hideVolumePopup(animated: true)
        }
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

    override func mouseMoved(with event: NSEvent) {
        guard isHovered else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if isPointInVolumeZone(pt) {
            showVolumePopup()
        } else if !volumePopup.isDragging {
            scheduleHideVolumePopup()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if volumePopup.isDragging { return }
        isHovered = false
        hideVolumePopup(animated: false)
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

    func update(title: String, chapterText: String?, elapsed: Double, duration: Double, playing: Bool, speed: Float, ccOn: Bool, ccLoading: Bool, muted: Bool, volume: Float, videoSize: CGSize, usingFallback: Bool) {
        titleLabel.stringValue = title
        if let chapterText { chapterLabel.stringValue = chapterText }
        self.duration = duration
        if !isScrubbing {
            scrubber.doubleValue = duration > 0 ? min(1, max(0, elapsed / duration)) : 0
        }
        timeLabel.stringValue = "\(formatTime(elapsed)) / \(formatTime(duration))"
        playBtn.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: "Play/Pause")
        let vw = Int(round(videoSize.width)), vh = Int(round(videoSize.height))
        let shortSide = min(vw, vh)
        if shortSide > 0 {
            qualityBadge.isHidden = false
            qualityBadge.title = "\(shortSide)p"
            let isHD = shortSide >= 720
            qualityBadge.contentTintColor = isHD ? NSColor.white.withAlphaComponent(0.88) : NSColor.systemOrange
            qualityBadge.layer?.backgroundColor = (isHD ? NSColor.white.withAlphaComponent(0.14) : NSColor.systemOrange.withAlphaComponent(0.24)).cgColor
            qualityBadge.toolTip = "Live video: \(vw)×\(vh)" + (usingFallback ? " (MP4 fallback)" : " (HLS)")
        } else {
            qualityBadge.isHidden = true
        }
        speedBtn.title = formatSpeed(speed)
        ccBtn.title = ccLoading ? "…" : "CC"
        ccBtn.layer?.backgroundColor = (ccOn ? NSColor.systemRed.withAlphaComponent(0.85) : NSColor.white.withAlphaComponent(0.18)).cgColor
        let volSym = (muted || volume <= 0.001) ? "speaker.slash.fill" : (volume < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill")
        muteBtn.image = NSImage(systemSymbolName: volSym, accessibilityDescription: "Mute")
        volumePopup.value = muted ? 0 : volume
    }

    @objc private func playTap() { onPlayPause() }
    @objc private func backTap() { onSeekDelta(-10) }
    @objc private func fwdTap() { onSeekDelta(10) }
    @objc private func prevChapTap() { onPrevChapter() }
    @objc private func nextChapTap() { onNextChapter() }
    @objc private func speedTap() { onCycleSpeed() }
    @objc private func ccTap() { onToggleCaptions() }
    @objc private func muteTap() { onToggleMute() }
    @objc private func channelTap() { onBrowseChannel() }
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
        let sp = speed == 1.0 ? "" : " · \(formatSpeed(speed))"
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

// MARK: - Spotlight-Style Scrollable Navigator HUD (⌘⇧Y)

enum NavTab: Int, CaseIterable {
    case channel = 0
    case pinned = 1
    case rewatched = 2
    case continueTab = 3

    var title: String {
        switch self {
        case .channel: return "Channel"
        case .pinned: return "Pinned"
        case .rewatched: return "Rewatched"
        case .continueTab: return "Continue"
        }
    }
}

private final class PaddedPillButton: NSButton {
    override var intrinsicContentSize: NSSize {
        let s = super.intrinsicContentSize
        return NSSize(width: s.width + 14, height: max(22, s.height))
    }
}

private final class NavRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let rect = bounds.insetBy(dx: 2, dy: 1)
        let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        NSColor.white.withAlphaComponent(0.14).setFill()
        path.fill()
    }
}

private final class NavRowCellView: NSView {
    var videoId: String = ""
    let thumbBox = NSView()
    let thumbImg = NSImageView()
    let progressTrack = NSView()
    let progressFill = NSView()
    let titleLabel = NSTextField(labelWithString: "")
    let subLabel = NSTextField(labelWithString: "")
    private var progressFillWidth: NSLayoutConstraint!

    override init(frame: NSRect) {
        super.init(frame: frame)
        thumbBox.wantsLayer = true
        thumbBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        thumbBox.layer?.cornerRadius = 5
        thumbBox.layer?.masksToBounds = true
        thumbBox.translatesAutoresizingMaskIntoConstraints = false

        thumbImg.imageScaling = .scaleAxesIndependently
        thumbImg.wantsLayer = true
        thumbImg.layer?.contentsGravity = .resizeAspectFill
        thumbImg.translatesAutoresizingMaskIntoConstraints = false
        thumbBox.addSubview(thumbImg)

        progressTrack.wantsLayer = true
        progressTrack.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        progressTrack.isHidden = true
        progressTrack.translatesAutoresizingMaskIntoConstraints = false

        progressFill.wantsLayer = true
        progressFill.layer?.backgroundColor = NSColor.systemRed.cgColor
        progressFill.translatesAutoresizingMaskIntoConstraints = false
        progressTrack.addSubview(progressFill)
        thumbBox.addSubview(progressTrack)

        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subLabel.textColor = NSColor.white.withAlphaComponent(0.65)
        subLabel.font = .systemFont(ofSize: 11, weight: .regular)
        subLabel.lineBreakMode = .byTruncatingTail
        subLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel, subLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(thumbBox)
        addSubview(textStack)

        progressFillWidth = progressFill.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            thumbBox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            thumbBox.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumbBox.widthAnchor.constraint(equalToConstant: 76),
            thumbBox.heightAnchor.constraint(equalToConstant: 43),

            thumbImg.leadingAnchor.constraint(equalTo: thumbBox.leadingAnchor),
            thumbImg.trailingAnchor.constraint(equalTo: thumbBox.trailingAnchor),
            thumbImg.topAnchor.constraint(equalTo: thumbBox.topAnchor),
            thumbImg.bottomAnchor.constraint(equalTo: thumbBox.bottomAnchor),

            progressTrack.leadingAnchor.constraint(equalTo: thumbBox.leadingAnchor),
            progressTrack.trailingAnchor.constraint(equalTo: thumbBox.trailingAnchor),
            progressTrack.bottomAnchor.constraint(equalTo: thumbBox.bottomAnchor),
            progressTrack.heightAnchor.constraint(equalToConstant: 3),

            progressFill.leadingAnchor.constraint(equalTo: progressTrack.leadingAnchor),
            progressFill.topAnchor.constraint(equalTo: progressTrack.topAnchor),
            progressFill.bottomAnchor.constraint(equalTo: progressTrack.bottomAnchor),
            progressFillWidth,

            textStack.leadingAnchor.constraint(equalTo: thumbBox.trailingAnchor, constant: 10),
            textStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(item: NavItem, tab: NavTab?, isSearch: Bool) {
        videoId = item.id
        titleLabel.stringValue = item.title

        var parts: [String] = []
        if isSearch || tab != .channel {
            parts.append(item.channel)
        }
        if tab == .continueTab, let resume = item.resumeSeconds, let dur = item.duration {
            parts.append("Resume \(formatTime(resume)) / \(formatTime(dur))")
        } else if let dur = item.duration, dur > 0 {
            parts.append(formatTime(dur))
        } else if item.isShort {
            parts.append("Short")
        }

        if tab == .rewatched {
            if item.spacedReturns >= 2 { parts.append("\(item.spacedReturns)× returns") }
            if item.replayRatio >= 1.15 { parts.append(String(format: "%.1f× replayed", item.replayRatio)) }
            if item.rewindCount >= 2 { parts.append("\(item.rewindCount)↺") }
            if item.totalWatchedSeconds >= 60 {
                parts.append("\(Int(round(item.totalWatchedSeconds / 60)))m")
            }
        } else {
            if let pub = item.publishedAt { parts.append(formatRelativeDate(pub)) }
            if let views = item.viewCount, views > 0 { parts.append("\(formatViews(views)) views") }
            if item.spacedReturns >= 2 { parts.append("\(item.spacedReturns)×") }
            else if item.replayRatio >= 1.15 { parts.append(String(format: "%.1f×", item.replayRatio)) }
        }
        subLabel.stringValue = parts.joined(separator: "  ·  ")

        if let p = item.progress, p > 0.02 {
            progressTrack.isHidden = false
            progressFillWidth.constant = CGFloat(min(1, max(0, p))) * 76
        } else {
            progressTrack.isHidden = true
            progressFillWidth.constant = 0
        }

        if let cached = ThumbLoader.shared.cached(videoId: item.id) {
            thumbImg.image = cached
        } else {
            thumbImg.image = nil
            let targetId = item.id
            ThumbLoader.shared.load(videoId: targetId) { [weak self] img in
                guard let self, self.videoId == targetId else { return }
                self.thumbImg.image = img
            }
        }
    }
}

final class LauncherController: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let panel: FloatingPanel
    private let bg = NSVisualEffectView()
    private let input = NSTextField()
    private let spinner = NSProgressIndicator()
    private let tabBar = NSStackView()
    private var tabButtons: [NavTab: NSButton] = [:]
    private let subBar = NSStackView()
    private let hintLabel = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let table = NSTableView()

    private var activeTab: NavTab = .channel
    private var isSearchMode = false
    private var lastSearchedQuery = ""
    private var isShowingOpenPanel = false

    private var searchItems: [NavItem] = []
    private var channelListing: ChannelListing?
    private var pinnedFeedItems: [NavItem] = []
    private var visibleItems: [NavItem] = []

    private var longsOnly = false
    private var hideShortsInPinned = true
    private var previousApp: NSRunningApplication?

    var onSelectURL: (String, Double?) -> Void = { _, _ in }
    var onSearch: (String) -> Void = { _ in }
    var onFetchChannel: (String) -> Void = { _ in }
    var onFetchPinned: ([PinnedChannel]) -> Void = { _ in }
    var onCurrentChannel: () -> (id: String?, name: String, url: String)? = { nil }

    private let panelWidth: CGFloat = 540
    private let rowHeight: CGFloat = 56
    private let headerHeight: CGFloat = 114

    override init() {
        panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 114),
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

        let icon = NSImageView(image: NSImage(systemSymbolName: "play.rectangle.fill", accessibilityDescription: "NanoTube")!)
        icon.contentTintColor = .systemRed
        icon.symbolConfiguration = .init(pointSize: 17, weight: .semibold)
        icon.setContentHuggingPriority(.required, for: .horizontal)

        input.placeholderString = "Paste URL, @handle, or search YouTube..."
        input.isBordered = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.textColor = .white
        input.font = .systemFont(ofSize: 14.5, weight: .regular)
        input.delegate = self

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.appearance = NSAppearance(named: .darkAqua)

        let topRow = NSStackView(views: [icon, input, spinner])
        topRow.spacing = 10
        topRow.alignment = .centerY
        topRow.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 6, right: 16)
        topRow.translatesAutoresizingMaskIntoConstraints = false

        tabBar.orientation = .horizontal
        tabBar.spacing = 6
        tabBar.alignment = .centerY
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        for tab in NavTab.allCases {
            let b = makePillButton(title: tab.title, action: #selector(tabClicked(_:)))
            b.tag = tab.rawValue
            tabButtons[tab] = b
            tabBar.addArrangedSubview(b)
        }
        let tabSpacer = NSView()
        tabSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        tabBar.addArrangedSubview(tabSpacer)

        subBar.orientation = .horizontal
        subBar.spacing = 6
        subBar.alignment = .centerY
        subBar.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("nav"))
        col.width = panelWidth - 20
        table.addTableColumn(col)
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = rowHeight
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.selectionHighlightStyle = .regular
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.isHidden = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        bg.addSubview(topRow)
        bg.addSubview(tabBar)
        bg.addSubview(subBar)
        bg.addSubview(hintLabel)
        bg.addSubview(scroll)

        NSLayoutConstraint.activate([
            topRow.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            topRow.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            topRow.topAnchor.constraint(equalTo: bg.topAnchor),

            tabBar.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 14),
            tabBar.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -14),
            tabBar.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 2),
            tabBar.heightAnchor.constraint(equalToConstant: 24),

            subBar.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 14),
            subBar.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -14),
            subBar.topAnchor.constraint(equalTo: tabBar.bottomAnchor, constant: 6),
            subBar.heightAnchor.constraint(equalToConstant: 22),

            hintLabel.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 16),
            hintLabel.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -16),
            hintLabel.topAnchor.constraint(equalTo: subBar.bottomAnchor, constant: 4),

            scroll.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: hintLabel.bottomAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: bg.bottomAnchor, constant: -8)
        ])

        panel.contentView = bg
        panel.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            guard let self, !self.isShowingOpenPanel else { return }
            self.hide(restoreFocus: false)
        }
    }

    private func makePillButton(title: String, action: Selector, fontSize: CGFloat = 11) -> NSButton {
        let b = PaddedPillButton(title: title, target: self, action: action)
        b.isBordered = false
        b.wantsLayer = true
        b.layer?.cornerRadius = 6
        b.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        b.contentTintColor = NSColor.white.withAlphaComponent(0.85)
        b.font = .systemFont(ofSize: fontSize, weight: .medium)
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return b
    }

    private func stylePill(_ b: NSButton, active: Bool, accent: NSColor = NSColor.white.withAlphaComponent(0.28)) {
        b.layer?.backgroundColor = (active ? accent : NSColor.white.withAlphaComponent(0.10)).cgColor
        b.contentTintColor = active ? .white : NSColor.white.withAlphaComponent(0.78)
    }

    func toggle() {
        if panel.isVisible { hide(restoreFocus: true); return }
        show()
    }

    func openToChannel(url: String, name: String? = nil) {
        show(forcedTab: .channel, channelToLoad: (url, name))
    }

    func show(forcedTab: NavTab? = nil, channelToLoad: (String, String?)? = nil) {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }
        isSearchMode = false
        lastSearchedQuery = ""
        spinner.stopAnimation(nil)

        if let forcedTab {
            activeTab = forcedTab
        } else if onCurrentChannel() != nil && channelListing == nil {
            activeTab = .channel
        } else if !WatchLedger.shared.continueItems(limit: 1).isEmpty {
            activeTab = .continueTab
        } else if !WatchLedger.shared.pinnedChannels.isEmpty {
            activeTab = .pinned
        } else {
            activeTab = .channel
        }

        // Auto-fill clipboard if it contains a YouTube URL (unless explicitly opening a channel).
        if channelToLoad == nil,
           let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           isYouTubeURL(clip) {
            input.stringValue = clip
        } else {
            input.stringValue = ""
        }

        presentPanel()
        if let (url, name) = channelToLoad {
            loadChannel(url: url, displayName: name)
        } else {
            activateTab(activeTab)
        }
    }

    private func presentPanel() {
        let scr = activeScreen().visibleFrame
        let x = scr.midX - panelWidth / 2
        let topY = scr.maxY - 90
        let h = panel.frame.height
        panel.setFrame(NSRect(x: x, y: topY - h, width: panelWidth, height: h), display: true)
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(input)
        input.currentEditor()?.selectAll(nil)
    }

    func hide(restoreFocus: Bool = true) {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        ThumbLoader.shared.clear() // Free transient mq2.jpg cache immediately when HUD closes.
        if restoreFocus, let prev = previousApp,
           prev.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            prev.activate()
        }
    }

    func setSearching(_ active: Bool, message: String? = nil, error: String? = nil) {
        if active {
            spinner.startAnimation(nil)
            hintLabel.stringValue = message ?? "Loading..."
        } else {
            spinner.stopAnimation(nil)
            if let error { hintLabel.stringValue = error }
        }
    }

    func showSearchResults(_ items: [NavItem]) {
        spinner.stopAnimation(nil)
        isSearchMode = true
        searchItems = items.map { WatchLedger.shared.decorate($0) }
        refreshVisibleList()
    }

    func showChannelListing(_ listing: ChannelListing) {
        spinner.stopAnimation(nil)
        isSearchMode = false
        activeTab = .channel
        let decorated = listing.items.map { WatchLedger.shared.decorate($0) }
        channelListing = ChannelListing(
            channelId: listing.channelId, channelName: listing.channelName,
            channelURL: listing.channelURL, items: decorated
        )
        refreshVisibleList()
    }

    func showPinnedFeed(_ items: [NavItem]) {
        spinner.stopAnimation(nil)
        pinnedFeedItems = items.map { WatchLedger.shared.decorate($0) }
        if !isSearchMode && activeTab == .pinned {
            refreshVisibleList()
        }
    }

    private func loadChannel(url: String, displayName: String? = nil) {
        isSearchMode = false
        activeTab = .channel
        updateTabStyles()
        rebuildSubBar()
        setSearching(true, message: "Loading \(displayName ?? url)...")
        onFetchChannel(url)
    }

    private func activateTab(_ tab: NavTab) {
        isSearchMode = false
        activeTab = tab
        updateTabStyles()
        switch tab {
        case .channel:
            if let cur = onCurrentChannel() {
                if channelListing?.channelURL != cur.url && channelListing?.channelId != cur.id {
                    loadChannel(url: cur.url, displayName: cur.name)
                    return
                }
            }
            refreshVisibleList()
        case .pinned:
            let pinned = WatchLedger.shared.pinnedChannels
            if !pinned.isEmpty {
                setSearching(true, message: "Refreshing \(pinned.count) pinned channel\(pinned.count == 1 ? "" : "s")...")
                onFetchPinned(pinned)
            }
            refreshVisibleList()
        case .rewatched, .continueTab:
            spinner.stopAnimation(nil)
            refreshVisibleList()
        }
    }

    private func updateTabStyles() {
        for (tab, btn) in tabButtons {
            let on = !isSearchMode && (tab == activeTab)
            stylePill(btn, active: on, accent: NSColor.systemRed.withAlphaComponent(0.78))
        }
    }

    private func rebuildSubBar() {
        for v in subBar.arrangedSubviews {
            subBar.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        if isSearchMode {
            let lbl = makeSubLabel("Search: \"\(lastSearchedQuery)\"")
            let longsBtn = makePillButton(title: "Longs 20m+", action: #selector(toggleLongs), fontSize: 10.5)
            stylePill(longsBtn, active: longsOnly)
            let sp = NSView(); sp.setContentHuggingPriority(.init(1), for: .horizontal)
            subBar.addArrangedSubview(lbl)
            subBar.addArrangedSubview(sp)
            subBar.addArrangedSubview(longsBtn)
            return
        }

        switch activeTab {
        case .channel:
            if let listing = channelListing {
                let lbl = makeSubLabel(listing.channelName)
                subBar.addArrangedSubview(lbl)
                let sp = NSView(); sp.setContentHuggingPriority(.init(1), for: .horizontal)
                subBar.addArrangedSubview(sp)
                if let cid = listing.channelId {
                    let pinned = WatchLedger.shared.isPinned(channelId: cid)
                    let pinBtn = makePillButton(title: pinned ? "★ Pinned" : "☆ Pin", action: #selector(togglePinCurrent), fontSize: 10.5)
                    stylePill(pinBtn, active: pinned, accent: NSColor.systemOrange.withAlphaComponent(0.65))
                    subBar.addArrangedSubview(pinBtn)
                }
                let longsBtn = makePillButton(title: "Longs 20m+", action: #selector(toggleLongs), fontSize: 10.5)
                stylePill(longsBtn, active: longsOnly)
                subBar.addArrangedSubview(longsBtn)
            } else {
                subBar.addArrangedSubview(makeSubLabel("Type @handle (e.g. @DwarkeshPatel) or press G while watching"))
            }

        case .pinned:
            let pinned = WatchLedger.shared.pinnedChannels
            if pinned.isEmpty {
                subBar.addArrangedSubview(makeSubLabel("No pinned channels yet · Open any @handle and click ☆ Pin"))
            } else {
                for (i, ch) in pinned.prefix(4).enumerated() {
                    let chip = makePillButton(title: String(ch.name.prefix(14)), action: #selector(pinnedChipClicked(_:)), fontSize: 10.5)
                    chip.tag = i
                    chip.toolTip = "Open \(ch.name) full channel list"
                    subBar.addArrangedSubview(chip)
                }
                let sp = NSView(); sp.setContentHuggingPriority(.init(1), for: .horizontal)
                subBar.addArrangedSubview(sp)
                let shortsBtn = makePillButton(title: hideShortsInPinned ? "No Shorts" : "All + Shorts", action: #selector(toggleHideShorts), fontSize: 10.5)
                stylePill(shortsBtn, active: hideShortsInPinned)
                subBar.addArrangedSubview(shortsBtn)
                let refBtn = makePillButton(title: "↻", action: #selector(refreshPinnedTap), fontSize: 11)
                refBtn.toolTip = "Refresh Pinned RSS"
                subBar.addArrangedSubview(refBtn)
            }

        case .rewatched:
            let longsBtn = makePillButton(title: "Longs 20m+", action: #selector(toggleLongs), fontSize: 10.5)
            stylePill(longsBtn, active: longsOnly)
            let importBtn = makePillButton(title: "Import Takeout…", action: #selector(importTakeoutTap), fontSize: 10.5)
            importBtn.toolTip = "Import Google Takeout watch-history.json for multi-year rewatch rankings"
            let sp = NSView(); sp.setContentHuggingPriority(.init(1), for: .horizontal)
            subBar.addArrangedSubview(makeSubLabel("Ranked by Spaced Returns & Replay Depth"))
            subBar.addArrangedSubview(sp)
            subBar.addArrangedSubview(longsBtn)
            subBar.addArrangedSubview(importBtn)

        case .continueTab:
            subBar.addArrangedSubview(makeSubLabel("Unfinished videos · Click or press Enter to resume"))
        }
    }

    private func makeSubLabel(_ text: String) -> NSTextField {
        let tf = NSTextField(labelWithString: text)
        tf.textColor = NSColor.white.withAlphaComponent(0.75)
        tf.font = .systemFont(ofSize: 11, weight: .medium)
        tf.lineBreakMode = .byTruncatingTail
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return tf
    }

    private func refreshVisibleList() {
        updateTabStyles()
        rebuildSubBar()

        let raw: [NavItem]
        if isSearchMode {
            raw = longsOnly ? searchItems.filter { ($0.duration ?? 0) >= 1200 } : searchItems
        } else {
            switch activeTab {
            case .channel:
                let list = channelListing?.items ?? []
                raw = longsOnly ? list.filter { ($0.duration ?? 0) >= 1200 } : list
            case .pinned:
                raw = hideShortsInPinned ? pinnedFeedItems.filter { !$0.isShort } : pinnedFeedItems
            case .rewatched:
                raw = WatchLedger.shared.rewatchedItems(longsOnly: longsOnly)
            case .continueTab:
                raw = WatchLedger.shared.continueItems()
            }
        }

        visibleItems = raw
        table.reloadData()

        if visibleItems.isEmpty {
            scroll.isHidden = true
            let clipText = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if isYouTubeURL(clipText) {
                hintLabel.stringValue = parseChannelInput(clipText) != nil
                    ? "Clipboard channel link detected · Press Enter to browse"
                    : "Clipboard YouTube link detected · Press Enter to play"
            } else if isSearchMode {
                hintLabel.stringValue = "No matching results"
            } else {
                switch activeTab {
                case .channel: hintLabel.stringValue = "Type @handle or channel URL above · ⌘1–4 switch tabs · Esc close"
                case .pinned: hintLabel.stringValue = WatchLedger.shared.pinnedChannels.isEmpty
                    ? "Pin your favorite podcast channels for an instant RSS feed"
                    : "No non-Short videos in recent RSS · Toggle 'No Shorts' or click a channel chip"
                case .rewatched: hintLabel.stringValue = "No rewatches recorded yet · Watch in NanoTube or click Import Takeout…"
                case .continueTab: hintLabel.stringValue = "No unfinished videos yet · Play a podcast to track resume position"
                }
            }
            resizePanel(height: headerHeight)
        } else {
            scroll.isHidden = false
            let n = visibleItems.count
            hintLabel.stringValue = "\(n) video\(n == 1 ? "" : "s") · ↑/↓ select · Enter play · ⌘Enter channel · ⌘1–4 tabs"
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            table.scrollRowToVisible(0)
            let rowsHeight = min(392, CGFloat(visibleItems.count) * (rowHeight + 2))
            resizePanel(height: headerHeight + rowsHeight + 12)
        }
    }

    private func resizePanel(height: CGFloat) {
        var f = panel.frame
        let top = f.maxY
        f.size.width = panelWidth
        f.size.height = height
        f.origin.y = top - height
        panel.setFrame(f, display: true)
    }

    private func submitCurrent(openChannelInstead: Bool = false) {
        let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        if openChannelInstead {
            let row = table.selectedRow
            if row >= 0 && row < visibleItems.count {
                let pick = visibleItems[row]
                if let curl = pick.channelURL ?? pick.channelId.map({ "https://www.youtube.com/channel/\($0)/videos" }) {
                    loadChannel(url: curl, displayName: pick.channel)
                    return
                }
            }
        }

        if let chURL = parseChannelInput(text) {
            input.stringValue = ""
            loadChannel(url: chURL, displayName: text)
            return
        }
        if isYouTubeURL(text) {
            hide()
            onSelectURL(text, nil)
            return
        }
        if !text.isEmpty && (!isSearchMode || text != lastSearchedQuery) {
            lastSearchedQuery = text
            setSearching(true, message: "Searching YouTube...")
            onSearch(text)
            return
        }
        let row = table.selectedRow
        if row >= 0 && row < visibleItems.count {
            let pick = visibleItems[row]
            hide()
            onSelectURL(pick.url, pick.resumeSeconds)
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 { hide(); return true } // Esc
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers {
            case "1": activateTab(.channel); return true
            case "2": activateTab(.pinned); return true
            case "3": activateTab(.rewatched); return true
            case "4": activateTab(.continueTab); return true
            default:
                if event.keyCode == 36 || event.keyCode == 76 { // ⌘Enter -> browse selected item's channel
                    submitCurrent(openChannelInstead: true)
                    return true
                }
            }
        }
        return false
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let cmd = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
            submitCurrent(openChannelInstead: cmd)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            hide()
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)), !visibleItems.isEmpty {
            let next = min(visibleItems.count - 1, max(0, table.selectedRow + 1))
            table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            table.scrollRowToVisible(next)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)), !visibleItems.isEmpty {
            let prev = max(0, table.selectedRow - 1)
            table.selectRowIndexes(IndexSet(integer: prev), byExtendingSelection: false)
            table.scrollRowToVisible(prev)
            return true
        }
        return false
    }

    @objc private func tabClicked(_ sender: NSButton) {
        if let tab = NavTab(rawValue: sender.tag) {
            activateTab(tab)
        }
    }

    @objc private func toggleLongs() {
        longsOnly.toggle()
        refreshVisibleList()
    }

    @objc private func toggleHideShorts() {
        hideShortsInPinned.toggle()
        refreshVisibleList()
    }

    @objc private func refreshPinnedTap() {
        let pinned = WatchLedger.shared.pinnedChannels
        guard !pinned.isEmpty else { return }
        setSearching(true, message: "Refreshing \(pinned.count) pinned channels...")
        onFetchPinned(pinned)
    }

    @objc private func togglePinCurrent() {
        guard let listing = channelListing, let cid = listing.channelId else { return }
        _ = WatchLedger.shared.togglePin(PinnedChannel(id: cid, name: listing.channelName, url: listing.channelURL))
        rebuildSubBar()
    }

    @objc private func pinnedChipClicked(_ sender: NSButton) {
        let pinned = WatchLedger.shared.pinnedChannels
        guard sender.tag >= 0 && sender.tag < pinned.count else { return }
        let ch = pinned[sender.tag]
        loadChannel(url: ch.url, displayName: ch.name)
    }

    @objc private func importTakeoutTap() {
        isShowingOpenPanel = true
        let open = NSOpenPanel()
        open.title = "Import Google Takeout YouTube Watch History"
        open.message = "Select watch-history.json from Google Takeout (YouTube → History → JSON)."
        open.allowedContentTypes = [.json]
        open.canChooseFiles = true
        open.canChooseDirectories = false
        open.allowsMultipleSelection = false
        let resp = open.runModal()
        isShowingOpenPanel = false
        panel.makeKeyAndOrderFront(nil)
        guard resp == .OK, let url = open.url else { return }
        setSearching(true, message: "Importing Takeout history...")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let stats = try WatchLedger.shared.importTakeout(from: url)
                DispatchQueue.main.async {
                    self?.spinner.stopAnimation(nil)
                    self?.refreshVisibleList()
                    self?.hintLabel.stringValue = "Imported \(stats.events) events across \(stats.videos) videos (\(stats.rewatched) rewatched)"
                }
            } catch {
                DispatchQueue.main.async {
                    self?.setSearching(false, error: "Import failed: \(error.localizedDescription)")
                }
            }
        }
    }

    @objc private func rowClicked() {
        let row = table.clickedRow
        guard row >= 0 && row < visibleItems.count else { return }
        let pick = visibleItems[row]
        if NSApp.currentEvent?.modifierFlags.contains(.command) == true,
           let curl = pick.channelURL ?? pick.channelId.map({ "https://www.youtube.com/channel/\($0)/videos" }) {
            loadChannel(url: curl, displayName: pick.channel)
            return
        }
        hide()
        onSelectURL(pick.url, pick.resumeSeconds)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleItems.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        NavRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < visibleItems.count else { return nil }
        let id = NSUserInterfaceItemIdentifier("NavRowCell")
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? NavRowCellView) ?? {
            let v = NavRowCellView()
            v.identifier = id
            return v
        }()
        cell.configure(item: visibleItems[row], tab: isSearchMode ? nil : activeTab, isSearch: isSearchMode)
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
    private let debugEnabled = ProcessInfo.processInfo.environment["NANOTUBE_DEBUG"] == "1"

    private static let speedDefaultsKey = "nanotube.speed"
    private static let volumeDefaultsKey = "nanotube.volume"
    private static let ccDefaultsKey = "nanotube.cc"

    private var track: TrackInfo?
    private var mode: PlaybackMode = .video
    private let speeds: [Float] = [1.0, 2.0]
    private var speedIndex = 0
    private var savedVideoFrame: NSRect?
    private var isPlayingDesired = false
    private var captionsEnabled = false
    private var captionsLoading = false
    private var captionsLoadedForURL: String?
    private var captionCues: [CaptionCue] = []
    private var captionBanner: String?
    var onBrowseChannel: () -> Void = {}

    func currentChannelInfo() -> (id: String?, name: String, url: String)? {
        guard let t = track else { return nil }
        guard let curl = t.channelURL ?? t.channelId.map({ "https://www.youtube.com/channel/\($0)/videos" }) else { return nil }
        return (t.channelId, t.channel, curl)
    }

    init(hlsBridge: HLSBridge) {
        self.hlsBridge = hlsBridge
        let savedSpeed = UserDefaults.standard.float(forKey: Self.speedDefaultsKey)
        if let idx = speeds.firstIndex(of: savedSpeed) {
            speedIndex = idx
        } else if savedSpeed > 1.5 {
            speedIndex = speeds.count - 1
        }
        if UserDefaults.standard.object(forKey: Self.volumeDefaultsKey) != nil {
            let savedVol = UserDefaults.standard.float(forKey: Self.volumeDefaultsKey)
            player.volume = min(1, max(0, savedVol))
        }
        captionsEnabled = UserDefaults.standard.bool(forKey: Self.ccDefaultsKey)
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
        panel.setFrameAutosaveName("NanoTubeVideo")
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
        videoView.onToggleCaptions = { [weak self] in self?.toggleCaptions() }
        videoView.onToggleMute = { [weak self] in self?.toggleMute() }
        videoView.onVolumeChange = { [weak self] v in self?.setVolume(v) }
        videoView.onBrowseChannel = { [weak self] in self?.onBrowseChannel() }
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
                if ch == "s" { self.cycleSpeed(); return true }
                if ch == "g" { self.onBrowseChannel(); return true }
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
        var lastWall = Date().timeIntervalSince1970
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            guard let self else { return }
            let nowWall = Date().timeIntervalSince1970
            let dt = max(0, min(2.0, nowWall - lastWall))
            lastWall = nowWall
            let curT = self.player.currentTime().seconds
            if self.track != nil && curT.isFinite {
                WatchLedger.shared.tickPlayback(
                    position: curT, duration: self.currentDuration(),
                    speed: self.speeds[self.speedIndex],
                    playing: self.player.rate > 0, dt: dt
                )
            }
            self.refreshUI()
            ticks += 1
            if self.debugEnabled && ticks % 8 == 0 {
                let t = self.player.currentTime().seconds
                let sz = self.player.currentItem?.presentationSize ?? .zero
                let f = self.panel.frame
                let chCount = self.track?.chapters.count ?? 0
                let cueText = self.activeCaption(at: t.isFinite ? t : 0)?.replacingOccurrences(of: "\n", with: " ") ?? ""
                self.debugLog(String(format: "tick t=%.1fs rate=%.2fx mode=%@ video=%dx%d panel=%dx%d@(%d,%d) vol=%.2f ch=%d cues=%d cc=\"%@\"",
                    t.isFinite ? t : 0, self.player.rate, "\(self.mode)",
                    Int(sz.width), Int(sz.height), Int(f.width), Int(f.height), Int(f.origin.x), Int(f.origin.y),
                    self.player.volume, chCount, self.captionCues.count, String(cueText.prefix(40))))
            }
        }
    }

    func open(url: String, audioOnly: Bool = false, enableCC: Bool? = nil, resumeAt: Double? = nil) {
        WatchLedger.shared.flushSession(endSession: true)
        if audioOnly && mode != .audioPill { setMode(.audioPill) }
        if !audioOnly && mode != .video { setMode(.video) }

        captionCues = []
        captionsLoadedForURL = nil
        captionsLoading = false
        captionBanner = nil
        captionsEnabled = enableCC ?? UserDefaults.standard.bool(forKey: Self.ccDefaultsKey)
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
                    let urlTimestamp = extractYouTubeTimestamp(from: url).map { ts in
                        info.duration > 2 ? min(ts, info.duration - 1) : ts
                    }
                    let startPos = resumeAt ?? urlTimestamp ?? WatchLedger.shared.savedResumePosition(for: info.videoId) ?? 0
                    WatchLedger.shared.beginSession(track: info, startPosition: startPos)
                    self.videoView.setChapters(info.chapters, duration: info.duration)
                    self.videoView.setLoading(true, message: startPos > 10 ? "Resuming at \(formatTime(startPos))..." : "Buffering...")
                    self.loadCurrentStream(seekTo: startPos, autoPlay: true)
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
        if let v = track.hlsVideo {
            if v.isMuxed { return URL(string: v.url) }
            // Put best stream up to 1080p first plus a 480p ABR fallback so throttled CDNs still start fast.
            let variants = [v, track.hlsLow].compactMap { $0 }
            if let audio = track.hlsAudioURL, let local = hlsBridge.register(variants: variants, audioURL: audio) {
                return local
            }
        }
        if let fb = track.fallbackMP4URL { return URL(string: fb) }
        return nil
    }

    private func desiredBufferDuration() -> TimeInterval {
        let rate = Double(speeds[speedIndex])
        // Keep ~15s of wall-clock cushion (2–3 YouTube HLS segments) ahead of playback to absorb network jitter.
        return (mode == .audioPill) ? max(10.0, rate * 10.0) : max(15.0, rate * 15.0)
    }

    private func debugLog(_ msg: String) {
        guard debugEnabled else { return }
        FileHandle.standardError.write(Data("[nanotube] \(msg)\n".utf8))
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
        debugLog("load mode=\(mode) fallback=\(usingFallback) url=\(url.absoluteString.prefix(80))")
        let opts: [String: Any] = track.headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": track.headers]
        let asset = AVURLAsset(url: url, options: opts)
        let item = AVPlayerItem(asset: asset)
        // Use timeDomain pitch preservation (supports up to 32x, crisp for voice) and scale buffer with speed.
        item.audioTimePitchAlgorithm = .timeDomain
        item.startsOnFirstEligibleVariant = true
        item.preferredForwardBufferDuration = desiredBufferDuration()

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
        WatchLedger.shared.flushSession(endSession: false)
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
        let cur = player.currentTime().seconds
        let dur = currentDuration()
        let clamped = dur > 0 ? min(dur, max(0, seconds)) : max(0, seconds)
        if cur.isFinite && clamped < (cur - 3.0) {
            WatchLedger.shared.recordRewind()
        }
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600)) { [weak self] _ in
            DispatchQueue.main.async {
                self?.updateNowPlaying()
                self?.refreshUI()
            }
        }
    }

    func setSpeed(_ target: Float, persist: Bool = true) {
        if let idx = speeds.firstIndex(of: target) { speedIndex = idx }
        if persist { UserDefaults.standard.set(speeds[speedIndex], forKey: Self.speedDefaultsKey) }
        player.currentItem?.preferredForwardBufferDuration = desiredBufferDuration()
        player.defaultRate = speeds[speedIndex]
        if player.rate > 0 || isPlayingDesired { player.rate = speeds[speedIndex] }
        updateNowPlaying()
        refreshUI()
    }

    func cycleSpeed() {
        speedIndex = (speedIndex + 1) % speeds.count
        UserDefaults.standard.set(speeds[speedIndex], forKey: Self.speedDefaultsKey)
        player.currentItem?.preferredForwardBufferDuration = desiredBufferDuration()
        player.defaultRate = speeds[speedIndex]
        if player.rate > 0 || isPlayingDesired {
            player.rate = speeds[speedIndex]
        }
        updateNowPlaying()
        refreshUI()
    }

    func toggleMute() {
        player.isMuted.toggle()
        refreshUI()
    }

    func setVolume(_ v: Float) {
        let clamped = min(1, max(0, v))
        player.volume = clamped
        UserDefaults.standard.set(clamped, forKey: Self.volumeDefaultsKey)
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
        UserDefaults.standard.set(captionsEnabled, forKey: Self.ccDefaultsKey)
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
        extractor.fetchCaptions(url: url, videoId: track?.videoId) { [weak self] result in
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
            panel.setFrameAutosaveName("NanoTubeVideo")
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
        WatchLedger.shared.flushSession(endSession: true)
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
        let title = track?.title ?? "NanoTube"
        let playing = player.rate > 0
        let speed = speeds[speedIndex]
        if mode == .video {
            let chapterText: String?
            if let chapters = track?.chapters, !chapters.isEmpty, let ci = activeChapterIndex(at: elapsed) {
                chapterText = "\(ci + 1)/\(chapters.count) · \(chapters[ci].title)"
            } else {
                chapterText = nil
            }
            let sz = player.currentItem?.presentationSize ?? .zero
            let videoSize: CGSize = (sz.width > 0 && sz.height > 0) ? sz : .zero
            videoView.update(
                title: title, chapterText: chapterText, elapsed: elapsed, duration: dur,
                playing: playing, speed: speed,
                ccOn: captionsEnabled, ccLoading: captionsLoading,
                muted: player.isMuted, volume: player.volume,
                videoSize: videoSize, usingFallback: usingFallback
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
    private let navExtractor = Extractor()
    private var playerCtrl: PlayerController!
    private lazy var launcher: LauncherController = {
        let l = LauncherController()
        l.onSelectURL = { [weak self] url, resumeAt in
            self?.playerCtrl.open(url: url, resumeAt: resumeAt)
        }
        l.onSearch = { [weak self] query in
            self?.navExtractor.search(query: query) { res in
                DispatchQueue.main.async {
                    switch res {
                    case .success(let items): self?.launcher.showSearchResults(items)
                    case .failure(let err): self?.launcher.setSearching(false, error: err.localizedDescription)
                    }
                }
            }
        }
        l.onFetchChannel = { [weak self] url in
            self?.navExtractor.fetchChannel(url: url, limit: 30) { res in
                DispatchQueue.main.async {
                    switch res {
                    case .success(let listing): self?.launcher.showChannelListing(listing)
                    case .failure(let err): self?.launcher.setSearching(false, error: err.localizedDescription)
                    }
                }
            }
        }
        l.onFetchPinned = { [weak self] channels in
            self?.navExtractor.fetchPinnedRSS(channels: channels) { items in
                DispatchQueue.main.async {
                    self?.launcher.showPinnedFeed(items)
                }
            }
        }
        l.onCurrentChannel = { [weak self] in
            self?.playerCtrl.currentChannelInfo()
        }
        return l
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        hlsBridge.start()
        playerCtrl = PlayerController(hlsBridge: hlsBridge)
        playerCtrl.onBrowseChannel = { [weak self] in
            guard let self else { return }
            if let ch = self.playerCtrl.currentChannelInfo() {
                self.launcher.openToChannel(url: ch.url, name: ch.name)
            } else {
                self.launcher.show(forcedTab: .channel)
            }
        }

        setupMenuBar()
        registerGlobalHotKey { [weak self] in self?.launcher.toggle() }

        // Optional CLI launch flags: --play <url> [--1080p] [--audio] [--cc] [--mute] [--speed 1|2] [--corner 1..4] [--cookies chrome]
        let args = CommandLine.arguments
        if let ck = args.firstIndex(of: "--cookies"), ck + 1 < args.count,
           let browser = CookieBrowser(rawValue: args[ck + 1].lowercased()) {
            CookieBrowser.current = browser
        }
        if let idx = args.firstIndex(of: "--play"), idx + 1 < args.count {
            let url = args[idx + 1]
            // --1080p kept as a silent no-op for backward compatibility (1080p is always the target).
            let audio = args.contains("--audio")
            let ccOverride: Bool? = args.contains("--cc") ? true : nil
            if args.contains("--mute") { playerCtrl.toggleMute() }
            if let si = args.firstIndex(of: "--speed"), si + 1 < args.count, let sp = Float(args[si + 1]) {
                playerCtrl.setSpeed(sp, persist: false)
            }
            if let ci = args.firstIndex(of: "--corner"), ci + 1 < args.count,
               let raw = Int(args[ci + 1]), let corner = Corner(rawValue: raw) {
                playerCtrl.snap(to: corner)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.playerCtrl.open(url: url, audioOnly: audio, enableCC: ccOverride)
            }
        }
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = statusItem.button {
            btn.image = NSImage(systemSymbolName: "play.rectangle.fill", accessibilityDescription: "NanoTube")
            btn.image?.isTemplate = true
            btn.toolTip = "NanoTube (⌘⇧Y) — Right-click for menu"
            btn.target = self
            btn.action = #selector(statusClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: "Open Navigator (⌘⇧Y)", action: #selector(openLauncher), keyEquivalent: "")
            if let ch = playerCtrl.currentChannelInfo() {
                menu.addItem(withTitle: "Browse \(ch.name) (G)", action: #selector(browseCurrentChannel), keyEquivalent: "")
            }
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
            menu.addItem(withTitle: "Quit NanoTube", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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
    @objc private func browseCurrentChannel() {
        if let ch = playerCtrl.currentChannelInfo() {
            launcher.openToChannel(url: ch.url, name: ch.name)
        } else {
            launcher.show(forcedTab: .channel)
        }
    }
    @objc private func togglePlay() { playerCtrl.togglePlayPause() }
    @objc private func toggleAudio() { playerCtrl.toggleAudioOnly() }

    func applicationWillTerminate(_ notification: Notification) {
        WatchLedger.shared.flushSession(endSession: true)
    }
}

#if !NANOTUBE_TESTING
@main
private enum NanoTubeApp {
    private static let delegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
#endif

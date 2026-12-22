// Offline zero-dependency parser fixture test suite for NanoTube.
// Zero GUI launch, zero YouTube network calls.
//
// Run from the repo root:
//   swiftc -DNANOTUBE_TESTING \
//     -framework AppKit -framework AVFoundation -framework Carbon \
//     -framework MediaPlayer -framework Network \
//     nanotube.swift tests/test_nanotube.swift \
//     -o /tmp/test_nanotube && /tmp/test_nanotube

import Foundation

private var passed = 0
private var failed = 0

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if condition() {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [\(file):\(line)] \(message)\n", stderr)
    }
}

private func checkEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if actual == expected {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [\(file):\(line)] \(message)\n  expected: \(expected)\n  actual:   \(actual)\n", stderr)
    }
}

private func checkApprox(_ actual: Double?, _ expected: Double, tol: Double = 0.001, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if let actual, abs(actual - expected) <= tol {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [\(file):\(line)] \(message)\n  expected: \(expected)\n  actual:   \(String(describing: actual))\n", stderr)
    }
}

private func testYouTubeURLAndTimestampParsing() {
    // Video ID extraction
    checkEqual(extractYouTubeVideoID(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s"), "dQw4w9WgXcQ", "Standard watch URL video ID")
    checkEqual(extractYouTubeVideoID(from: "https://youtu.be/dQw4w9WgXcQ?t=1m30s"), "dQw4w9WgXcQ", "youtu.be short URL video ID")
    checkEqual(extractYouTubeVideoID(from: "https://www.youtube.com/shorts/abcdefghijk"), "abcdefghijk", "Shorts URL video ID")
    checkEqual(extractYouTubeVideoID(from: "https://www.youtube.com/live/12345678901?feature=share"), "12345678901", "Live URL video ID")
    checkEqual(extractYouTubeVideoID(from: "https://www.youtube.com/embed/12345678901"), "12345678901", "Embed URL video ID")
    checkEqual(extractYouTubeVideoID(from: "https://www.youtube.com/watch?v=short"), nil, "Rejects non-11-char video ID")

    // Timestamp extraction (&t=, &start=, #t=)
    checkApprox(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=90"), 90, "&t=90 plain seconds")
    checkApprox(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s"), 42, "&t=42s suffix")
    checkApprox(extractYouTubeTimestamp(from: "https://youtu.be/dQw4w9WgXcQ?t=1m30s"), 90, "youtu.be ?t=1m30s")
    checkApprox(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=1h2m3s"), 3723, "&t=1h2m3s")
    checkApprox(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=2H5S"), 7205, "&t=2H5S uppercase compound")
    checkApprox(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=45m"), 2700, "&t=45m minutes only")
    checkApprox(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&start=185"), 185, "&start=185")
    checkApprox(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ#t=2m10s"), 130, "#t=2m10s hash fragment")
    checkApprox(extractYouTubeTimestamp(from: "https://m.youtube.com/watch?v=dQw4w9WgXcQ&t=12.5s"), 12.5, "Fractional seconds")

    // Invalid / non-YouTube timestamps rejected
    checkEqual(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"), nil, "No timestamp returns nil")
    checkEqual(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=0"), nil, "t=0 returns nil")
    checkEqual(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=0s"), nil, "t=0s returns nil")
    checkEqual(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=-10"), nil, "Negative timestamp returns nil")
    checkEqual(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=1m2m"), nil, "Duplicate unit rejected")
    checkEqual(extractYouTubeTimestamp(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=abc"), nil, "Garbage timestamp rejected")
    checkEqual(extractYouTubeTimestamp(from: "https://example.com/watch?v=dQw4w9WgXcQ&t=90"), nil, "Non-YouTube URL rejected")

    // Channel & host helpers
    checkEqual(parseChannelInput("@karpathy"), "https://www.youtube.com/@karpathy/videos", "Handle parsed to channel /videos URL")
    checkEqual(parseChannelInput("https://youtube.com/channel/UC123456"), "https://www.youtube.com/channel/UC123456/videos", "Channel URL normalized")
    check(isYouTubeURL("https://music.youtube.com/watch?v=dQw4w9WgXcQ"), "music.youtube.com recognized")
    check(!isYouTubeURL("https://vimeo.com/12345"), "Non-YouTube URL rejected")

    // Formatters
    checkEqual(formatTime(3723), "1:02:03", "formatTime with hours")
    checkEqual(formatTime(65), "1:05", "formatTime minutes:seconds")
    checkEqual(formatSpeed(2.0), "2x", "formatSpeed integer")
    checkEqual(formatSpeed(1.25), "1.25x", "formatSpeed 1.25 fractional")
    checkEqual(formatSpeed(1.5), "1.5x", "formatSpeed 1.5 fractional")
    checkEqual(formatSpeed(1.75), "1.75x", "formatSpeed 1.75 fractional")
    checkEqual(formatViews(1_500_000), "1.5M", "formatViews millions")
}

private func testInnertubeCaptionTrackSelection() {
    // 1. Prefers original spoken audio language (Vietnamese manual over Vietnamese ASR & English)
    let tracks1: [[String: Any]] = [
        ["languageCode": "en", "baseUrl": "https://yt.example/en"],
        ["languageCode": "vi", "kind": "asr", "baseUrl": "https://yt.example/vi-asr"],
        ["languageCode": "vi-VN", "baseUrl": "https://yt.example/vi-manual"]
    ]
    let renderer1: [String: Any] = [
        "defaultAudioTrackIndex": 0,
        "audioTracks": [
            ["audioTrackId": "vi.4", "captionTrackIndices": [1, 2]]
        ]
    ]
    let picked1 = Extractor.pickSpokenCaptionTrack(renderer: renderer1, tracks: tracks1)
    checkEqual(picked1?["baseUrl"] as? String, "https://yt.example/vi-manual", "Prefers manual track of original spoken audioTrackId")

    // 2. Falls back to defaultCaptionTrackIndex when audioTrackId is absent
    let tracks2: [[String: Any]] = [
        ["languageCode": "es", "kind": "asr", "baseUrl": "https://yt.example/es-asr"],
        ["languageCode": "ja", "kind": "asr", "baseUrl": "https://yt.example/ja-asr"],
        ["languageCode": "ja", "baseUrl": "https://yt.example/ja-manual"]
    ]
    let renderer2: [String: Any] = [
        "defaultAudioTrackIndex": 0,
        "audioTracks": [
            ["defaultCaptionTrackIndex": 1]
        ]
    ]
    let picked2 = Extractor.pickSpokenCaptionTrack(renderer: renderer2, tracks: tracks2)
    checkEqual(picked2?["baseUrl"] as? String, "https://yt.example/ja-manual", "Upgrades defaultCaptionTrackIndex ASR to manual of same language")

    // 3. Fallback priority when no audioTracks metadata exists: en manual > en asr > vi > first
    let tracks3: [[String: Any]] = [
        ["languageCode": "fr", "baseUrl": "https://yt.example/fr"],
        ["languageCode": "en-US", "kind": "asr", "baseUrl": "https://yt.example/en-asr"],
        ["languageCode": "en-GB", "baseUrl": "https://yt.example/en-manual"]
    ]
    let picked3 = Extractor.pickSpokenCaptionTrack(renderer: [:], tracks: tracks3)
    checkEqual(picked3?["baseUrl"] as? String, "https://yt.example/en-manual", "Fallback prefers English manual track")

    // 4. Empty tracks returns nil
    check(Extractor.pickSpokenCaptionTrack(renderer: [:], tracks: []) == nil, "Empty caption tracks returns nil")
}

private func testJSON3CaptionParsing() {
    let json3Fixture = """
    {
      "events": [
        { "tStartMs": 0, "dDurationMs": 30, "segs": [{"utf8": "too short flash"}] },
        { "tStartMs": 1000, "dDurationMs": 4000, "segs": [{"utf8": "Hello\\u00A0"}, {"utf8": "world\\nLine 2\\nLine 3"}] },
        { "tStartMs": 3500, "dDurationMs": 2000, "segs": [{"utf8": "Second cue overlapping first"}] },
        { "tStartMs": 5550, "dDurationMs": 1000, "segs": [{"utf8": "Second cue overlapping first"}] },
        { "tStartMs": 7000, "segs": [{"utf8": "   \\n  "}] },
        { "tStartMs": 8000, "segs": [{"utf8": "Default 3s duration cue"}] }
      ]
    }
    """
    let cues = Extractor.parseJSON3(Data(json3Fixture.utf8))
    checkEqual(cues.count, 3, "parseJSON3 skips <50ms flash, blank cue, and immediate duplicate")
    if cues.count == 3 {
        checkEqual(cues[0].text, "Line 2\nLine 3", "parseJSON3 keeps last 2 lines")
        checkApprox(cues[0].start, 1.0, "Cue 0 start time")
        checkApprox(cues[0].end, 3.5, "Cue 0 overlapping end clamped to cue 1 start")
        checkEqual(cues[1].text, "Second cue overlapping first", "Cue 1 text")
        checkApprox(cues[1].end, 5.5, "Cue 1 non-overlapping end preserved")
        checkEqual(cues[2].text, "Default 3s duration cue", "Cue 2 text")
        checkApprox(cues[2].end, 11.0, "Cue 2 missing dDurationMs defaults to 3000ms")
    }

    checkEqual(Extractor.parseJSON3(Data("not json".utf8)).count, 0, "Malformed json3 returns empty array")
}

private func testVTTCaptionParsing() {
    let vttFixture = """
    WEBVTT
    Kind: captions
    Language: en

    00:00:01.000 --> 00:00:01.010 align:start position:0%
    Flash transition

    00:00:02.000 --> 00:00:05.500 align:start
    <c>Hello</c> <00:00:02.500><c>&amp;lt;Swift&amp;gt; &amp; NanoTube</c>
    Second line &#39;quoted&#39;

    01:02.500 --> 01:05.000
    Minute-only timestamp
    """
    let cues = Extractor.parseVTT(vttFixture)
    checkEqual(cues.count, 2, "parseVTT skips 10ms flash and parses 2 valid cues")
    if cues.count == 2 {
        checkApprox(cues[0].start, 2.0, "VTT cue 0 start")
        checkApprox(cues[0].end, 5.5, "VTT cue 0 end")
        checkEqual(cues[0].text, "Hello &lt;Swift&gt; & NanoTube\nSecond line 'quoted'", "VTT strips tags and decodes entities without double-decoding")
        checkApprox(cues[1].start, 62.5, "VTT MM:SS.mmm start")
        checkApprox(cues[1].end, 65.0, "VTT MM:SS.mmm end")
    }
}

private func testParseTrackFixtures() {
    // Fixture 1: Standard visionos / default yt-dlp JSON with separate HLS audio + 480p/1080p/2160p + VP9 + chapters
    let trackJSON = """
    {
      "id": "dQw4w9WgXcQ",
      "title": "Systems Engineering Deep Dive",
      "channel": "NanoChannel",
      "channel_id": "UC1234567890",
      "channel_url": "https://www.youtube.com/channel/UC1234567890",
      "duration": 1800,
      "formats": [
        {
          "format_id": "233-0",
          "protocol": "m3u8_native",
          "vcodec": "none",
          "acodec": "mp4a.40.2",
          "language_preference": -1,
          "format_note": "Spanish (auto-dubbed)",
          "abr": 128.0,
          "url": "https://cdn.example/audio_dub.m3u8"
        },
        {
          "format_id": "234-0",
          "protocol": "m3u8_native",
          "vcodec": "none",
          "acodec": "mp4a.40.2",
          "language_preference": 10,
          "format_note": "English (original)",
          "abr": 128.0,
          "url": "https://cdn.example/audio_orig.m3u8",
          "http_headers": { "User-Agent": "AudioUA" }
        },
        {
          "format_id": "140",
          "protocol": "https",
          "ext": "m4a",
          "vcodec": "none",
          "acodec": "mp4a.40.2",
          "language_preference": 10,
          "abr": 129.0,
          "url": "https://cdn.example/direct_orig.m4a"
        },
        {
          "format_id": "231",
          "protocol": "m3u8_native",
          "vcodec": "avc1.4d401f",
          "acodec": "none",
          "width": 854,
          "height": 480,
          "tbr": 750.0,
          "url": "https://cdn.example/video_480.m3u8"
        },
        {
          "format_id": "270",
          "protocol": "m3u8_native",
          "vcodec": "avc1.640028",
          "acodec": "none",
          "width": 1920,
          "height": 1080,
          "tbr": 3200.0,
          "url": "https://cdn.example/video_1080_avc.m3u8",
          "http_headers": { "User-Agent": "Video1080UA" }
        },
        {
          "format_id": "313",
          "protocol": "m3u8_native",
          "vcodec": "vp09.00.51.08",
          "acodec": "none",
          "width": 3840,
          "height": 2160,
          "tbr": 12000.0,
          "url": "https://cdn.example/video_4k_vp9.m3u8"
        },
        {
          "format_id": "96",
          "protocol": "m3u8_native",
          "vcodec": "avc1.640028",
          "acodec": "mp4a.40.2",
          "width": 1920,
          "height": 1080,
          "tbr": 3500.0,
          "language_preference": 0,
          "url": "https://cdn.example/video_1080_muxed.m3u8"
        },
        {
          "format_id": "18",
          "protocol": "https",
          "ext": "mp4",
          "vcodec": "avc1.42001E",
          "acodec": "mp4a.40.2",
          "width": 640,
          "height": 360,
          "url": "https://cdn.example/fallback_360.mp4"
        }
      ],
      "chapters": [
        { "start_time": 600, "end_time": 1800, "title": "Part 2" },
        { "start_time": 0, "end_time": 600, "title": "Intro" }
      ]
    }
    """
    do {
        let info = try Extractor.parseTrack(Data(trackJSON.utf8), sourceURL: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        checkEqual(info.videoId, "dQw4w9WgXcQ", "Parsed videoId")
        checkEqual(info.title, "Systems Engineering Deep Dive", "Parsed title")
        checkEqual(info.hlsAudioURL, "https://cdn.example/audio_orig.m3u8", "Selects original-language HLS audio over auto-dub")
        checkEqual(info.directAudioURL, "https://cdn.example/direct_orig.m4a", "Selects direct M4A for audio-only mode")
        checkEqual(info.hlsVideo?.url, "https://cdn.example/video_1080_avc.m3u8", "Prefers separate 1080p avc1 HLS paired with original HLS audio")
        checkEqual(info.hlsVideo?.height, 1080, "1080p selected (not 4K VP9)")
        checkEqual(info.hlsVideo?.isMuxed, false, "Separate HLS marked isMuxed == false")
        checkEqual(info.hlsLow?.url, "https://cdn.example/video_480.m3u8", "480p ABR fallback selected")
        checkEqual(info.fallbackMP4URL, "https://cdn.example/fallback_360.mp4", "Format 18 MP4 fallback selected")
        checkEqual(info.headers["User-Agent"], "Video1080UA", "Headers pulled from selected HLS video stream")
        checkEqual(info.chapters.count, 2, "Parsed 2 chapters")
        checkEqual(info.chapters.first?.title, "Intro", "Chapters sorted ascending by start time")
    } catch {
        check(false, "parseTrack fixture 1 threw unexpected error: \(error)")
    }

    // Fixture 2: web_safari authenticated muxed HLS (format 96-*) with no separate HLS audio
    let safariMuxedJSON = """
    {
      "id": "abcdefghijk",
      "title": "Authenticated 1080p Muxed HLS",
      "uploader": "Creator",
      "duration": 300,
      "formats": [
        {
          "format_id": "270",
          "protocol": "m3u8_native",
          "vcodec": "avc1.640028",
          "acodec": "none",
          "height": 1080,
          "url": "https://cdn.example/unpaired_video_only.m3u8"
        },
        {
          "format_id": "96-1",
          "protocol": "m3u8_native",
          "vcodec": "avc1.640028",
          "acodec": "mp4a.40.2",
          "height": 1080,
          "language_preference": 10,
          "format_note": "1080p original",
          "url": "https://cdn.example/safari_96_orig.m3u8"
        }
      ]
    }
    """
    do {
        let info = try Extractor.parseTrack(Data(safariMuxedJSON.utf8), sourceURL: "https://youtu.be/abcdefghijk")
        checkEqual(info.hlsVideo?.url, "https://cdn.example/safari_96_orig.m3u8", "Skips unpaired video-only HLS and selects muxed 96-* HLS")
        checkEqual(info.hlsVideo?.isMuxed, true, "Muxed HLS marked isMuxed == true")
    } catch {
        check(false, "parseTrack fixture 2 threw unexpected error: \(error)")
    }

    // Fixture 3: Unplayable (no H.264/AAC formats) must throw
    let emptyFormatsJSON = """
    {"id": "12345678901", "title": "AV1 Only", "formats": [{"protocol": "https", "vcodec": "av01.0.08M", "acodec": "opus", "url": "https://cdn.example/av1.webm"}]}
    """
    var threw = false
    do {
        _ = try Extractor.parseTrack(Data(emptyFormatsJSON.utf8), sourceURL: "https://youtu.be/12345678901")
    } catch {
        threw = true
    }
    check(threw, "parseTrack throws when no playable H.264/AAC stream exists")
}

private func testParseSearchFixtures() {
    let searchJSON = """
    {
      "entries": [
        {"id": "UC_channel_id_too_long", "title": "Some Channel", "ie_key": "YoutubeTab"},
        {"id": "PL123456789", "title": "A Playlist", "_type": "playlist", "ie_key": "Youtube"},
        {"id": "dQw4w9WgXcQ", "title": "Playable Video 1", "channel": "ChanA", "duration": 212, "view_count": 500000, "ie_key": "Youtube"},
        {"id": "abcdefghijk", "title": "Playable Video 2", "uploader": "ChanB", "duration": 95.5}
      ]
    }
    """
    do {
        let items = try Extractor.parseSearch(Data(searchJSON.utf8))
        checkEqual(items.count, 2, "parseSearch filters out channel & playlist entries")
        checkEqual(items[0].id, "dQw4w9WgXcQ", "First playable video ID")
        checkEqual(items[1].channel, "ChanB", "Falls back to uploader when channel missing")
    } catch {
        check(false, "parseSearch threw unexpected error: \(error)")
    }
}

private func testRunYTDLPConcurrentStderrDrain() {
    // Regression test for 64 KB stderr pipe-buffer deadlock: local mock script writes >128 KB to stderr
    // BEFORE writing valid JSON to stdout (zero network calls, zero real yt-dlp invocation).
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("nanotube-pipe-test-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let mockBin = tempDir.appendingPathComponent("mock-yt-dlp.sh")
    let script = """
    #!/bin/sh
    # Emit ~130 KB to stderr (> 64 KB macOS pipe buffer) before writing JSON to stdout.
    i=0
    line="WARNING: synthetic verbose stderr padding 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    while [ "$i" -lt 1300 ]; do
      printf '%s\\n' "$line" >&2
      i=$((i + 1))
    done
    printf '{"entries":[{"id":"dQw4w9WgXcQ","title":"Deadlock Regression OK","channel":"LocalMock","duration":42,"ie_key":"Youtube"}]}\\n'
    """
    do {
        try script.write(to: mockBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockBin.path)
    } catch {
        check(false, "Failed to create mock yt-dlp script: \(error)")
        return
    }

    let prevEnv = ProcessInfo.processInfo.environment["NANOTUBE_YTDLP"]
    setenv("NANOTUBE_YTDLP", mockBin.path, 1)
    defer {
        if let prevEnv {
            setenv("NANOTUBE_YTDLP", prevEnv, 1)
        } else {
            unsetenv("NANOTUBE_YTDLP")
        }
    }

    let extractor = Extractor()
    let sem = DispatchSemaphore(value: 0)
    var searchResult: Result<[NavItem], Error>?
    extractor.search(query: "offline-mock") { res in
        searchResult = res
        sem.signal()
    }
    let waited = sem.wait(timeout: .now() + 5.0)
    check(waited == .success, "runYTDLP completed without 64 KB stderr pipe deadlock")
    if case .success(let items) = searchResult {
        checkEqual(items.count, 1, "Mock yt-dlp search returned 1 item after >128 KB stderr")
        checkEqual(items.first?.title, "Deadlock Regression OK", "Stdout parsed cleanly alongside heavy stderr")
    } else {
        check(false, "runYTDLP with heavy stderr failed: \(String(describing: searchResult))")
    }
}

@main
enum NanoTubeTestRunner {
    static func main() {
        testYouTubeURLAndTimestampParsing()
        testInnertubeCaptionTrackSelection()
        testJSON3CaptionParsing()
        testVTTCaptionParsing()
        testParseTrackFixtures()
        testParseSearchFixtures()
        testRunYTDLPConcurrentStderrDrain()

        print("NanoTube offline tests: \(passed) passed, \(failed) failed")
        if failed > 0 {
            exit(1)
        }
    }
}

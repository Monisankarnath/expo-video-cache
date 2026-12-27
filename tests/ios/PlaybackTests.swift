import AVFoundation
import XCTest
@testable import ExpoVideoCache

/// Plays real media through the proxy with AVPlayer, the player expo-video uses on iOS.
final class PlaybackTests: ProxyTestCase {
    private static var clip: FragmentedMP4?

    private func clip() async throws -> FragmentedMP4 {
        if let clip = Self.clip { return clip }
        let clip = try await FragmentedMP4.make(seconds: 6)
        XCTAssertEqual(clip.segments.count, 6)
        Self.clip = clip
        return clip
    }

    /// Plays until `seconds` of media has elapsed.
    private func play(_ url: URL, seconds: Double, timeout: TimeInterval = 20) async throws {
        let item = AVPlayerItem(url: url)
        // Without somewhere to render, AVPlayer never starts a video-only stream.
        item.add(AVPlayerItemVideoOutput(pixelBufferAttributes: nil))
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        defer { player.replaceCurrentItem(with: nil) }
        let deadline = Date().addingTimeInterval(timeout)
        while player.currentTime().seconds < seconds {
            if item.status == .failed { return XCTFail("Playback failed: \(String(describing: item.error))") }
            guard Date() < deadline else {
                return XCTFail("Stalled at \(player.currentTime().seconds)s of \(seconds)s")
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func assertPlaysOnlineThenOffline(_ master: String) async throws {
        let clip = try await clip()
        origin.respond { clip.respond(to: $0) }
        let url = proxied(origin.url(master))
        try await play(url, seconds: 5.8)
        origin.stop()
        try await play(url, seconds: 5.8)
    }

    func testSegmentedFMP4PlaysOnlineThenOffline() async throws {
        try await assertPlaysOnlineThenOffline("master.m3u8")
    }

    func testByteRangeFMP4PlaysOnlineThenOffline() async throws {
        try await assertPlaysOnlineThenOffline("master-range.m3u8")
    }

    /// The player starts with the first quality listed, which here isn't the cached one.
    func testOfflinePlaybackStartsWithTheCachedQuality() async throws {
        let clip = try await clip()
        for playlist in ["media.m3u8", "range.m3u8"] {
            origin = try OriginServer { request in
                if request.path == "master.m3u8" {
                    let qualities = ["high/", "low/"].map {
                        "#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=320x180\n\($0)\(playlist)\n"
                    }
                    return .text("#EXTM3U\n" + qualities.joined())
                }
                let path = String(request.path.split(separator: "/").last ?? "")
                return clip.respond(to: OriginRequest(path: path, range: request.range, headers: request.headers))
            }
            try startProxy()
            _ = try await fetch("master.m3u8")
            _ = try await fetch("high/\(playlist)")
            try await play(proxied(origin.url("low/\(playlist)")), seconds: 5.8)
            origin.stop()

            try startProxy(isOffline: true)
            try await play(proxied(origin.url("master.m3u8")), seconds: 0.5, timeout: 5)
        }
    }

    func testHeadOnlyFMP4CrossesFromProxyToOrigin() async throws {
        let clip = try await clip()
        try startProxy(headOnly: true)
        origin.respond { clip.respond(to: $0) }
        try await play(proxied(origin.url("master.m3u8")), seconds: 5.8)
    }

    /// `#EXT-X-BYTERANGE:n` without an offset continues the previous segment *of the same URI*,
    /// and head-only mode changes the URI part-way through the playlist.
    func testHeadOnlyByteRangeFMP4WithImplicitOffsets() async throws {
        let clip = try await clip()
        try startProxy(headOnly: true)
        origin.respond { clip.respond(to: $0, implicitOffsets: true) }
        try await play(proxied(origin.url("master-range.m3u8")), seconds: 5.8)
    }

    // These need the network: `LIVE_HLS=1 swift test`.

    func testLiveTransportStream() async throws {
        try await assertLiveStreamPlaysTwice("bipbop_4x3/bipbop_4x3_variant.m3u8")
    }

    func testLiveByteRangeFMP4() async throws {
        try await assertLiveStreamPlaysTwice("img_bipbop_adv_example_fmp4/master.m3u8")
    }

    private func assertLiveStreamPlaysTwice(_ path: String) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LIVE_HLS"] == "1", "Set LIVE_HLS=1 to run")
        let url = proxied("https://devstreaming-cdn.apple.com/videos/streaming/examples/\(path)")
        try await play(url, seconds: 8, timeout: 60)
        try await play(url, seconds: 8, timeout: 60)
    }
}

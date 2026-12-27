import Network
import XCTest
@testable import ExpoVideoCache

final class ProxyTests: ProxyTestCase {
    private let body = ProxyTestCase.bytes(300_000)

    private func serveBody() {
        origin.respond { [body] in .file(body, for: $0) }
    }

    // MARK: - Byte ranges

    func testReplayedProbeReportsTheRealFileSize() async throws {
        serveBody()
        for _ in 0..<2 {
            let probe = try await fetch("seg.m4s", range: "0-1")
            XCTAssertEqual(probe.status, 206)
            XCTAssertEqual(probe.header("Content-Range"), "bytes 0-1/300000")
            XCTAssertEqual(probe.body, body.prefix(2))
        }
        let full = try await fetch("seg.m4s")
        XCTAssertEqual(full.status, 200)
        XCTAssertEqual(full.body, body)
    }

    /// Byte-range fMP4 only ever asks for bounded ranges. If those aren't cached, nothing is.
    func testBoundedRangesAreCachedForByteRangeFMP4() async throws {
        serveBody()
        _ = try await fetch("main.mp4", range: "0-718")
        _ = try await fetch("main.mp4", range: "719-200000")
        origin.stop()

        let initialization = try await fetch("main.mp4", range: "0-718")
        XCTAssertEqual(initialization.status, 206)
        XCTAssertEqual(initialization.body, body.subdata(in: 0..<719))
        let segment = try await fetch("main.mp4", range: "719-200000")
        XCTAssertEqual(segment.status, 206)
        XCTAssertEqual(segment.header("Content-Range"), "bytes 719-200000/300000")
        XCTAssertEqual(segment.body, body.subdata(in: 719..<200_001))
    }

    /// iOS asks for the header and the first segment together or separately, so offline playback
    /// can need the same bytes split differently than when they were saved.
    func testRangesAreServedFromOtherSavedRanges() async throws {
        serveBody()
        _ = try await fetch("main.mp4", range: "0-99999")
        _ = try await fetch("main.mp4", range: "100000-199999")
        _ = try await fetch("main.mp4", range: "250000-399999")
        origin.respond { _ in .text("gone", status: 500) }

        for (range, expected) in [("0-718", 0..<719), ("719-99999", 719..<100_000), ("50000-150000", 50_000..<150_001),
                                  ("0-199999", 0..<200_000), ("260000-399999", 260_000..<300_000)] {
            let reply = try await fetch("main.mp4", range: range)
            XCTAssertEqual(reply.status, 206, range)
            XCTAssertEqual(reply.header("Content-Range"), "bytes \(expected.lowerBound)-\(expected.upperBound - 1)/300000")
            XCTAssertEqual(reply.body, body.subdata(in: expected), range)
        }
        for range in ["150000-200000", "199999-260000", "200000-", "0-"] {
            let reply = try await fetch("main.mp4", range: range)
            XCTAssertEqual(reply.status, 500, "\(range) isn't completely saved")
        }
    }

    func testRangesOfDifferentVersionsAreNotCombined() async throws {
        origin.respond { [body] in .file(body.prefix(200_000), for: $0) }
        _ = try await fetch("main.mp4", range: "0-999")
        serveBody()
        _ = try await fetch("main.mp4", range: "1000-1999")
        origin.respond { _ in .text("gone", status: 500) }
        let reply = try await fetch("main.mp4", range: "0-1999")
        XCTAssertEqual(reply.status, 500)
    }

    func testRangesAreServedFromACompleteCachedFile() async throws {
        serveBody()
        _ = try await fetch("seg.m4s")
        origin.stop()

        let middle = try await fetch("seg.m4s", range: "100-199")
        XCTAssertEqual(middle.status, 206)
        XCTAssertEqual(middle.header("Content-Range"), "bytes 100-199/300000")
        XCTAssertEqual(middle.body, body.subdata(in: 100..<200))
        let tail = try await fetch("seg.m4s", range: "299000-")
        XCTAssertEqual(tail.header("Content-Range"), "bytes 299000-299999/300000")
        XCTAssertEqual(tail.body, body.suffix(1000))
        let pastEnd = try await fetch("seg.m4s", range: "299000-999999")
        XCTAssertEqual(pastEnd.header("Content-Range"), "bytes 299000-299999/300000")
    }

    func testOpenEndedRangeFromZeroCachesTheWholeFile() async throws {
        serveBody()
        _ = try await fetch("seg.m4s", range: "0-")
        origin.stop()
        let full = try await fetch("seg.m4s")
        XCTAssertEqual(full.status, 200)
        XCTAssertEqual(full.body, body)
    }

    func testOriginIgnoringRangeIsCachedAsTheWholeFile() async throws {
        origin.respond { [body] _ in OriginResponse(body: body) }
        let first = try await fetch("seg.ts", range: "0-1")
        XCTAssertEqual(first.status, 200)
        origin.stop()
        let probe = try await fetch("seg.ts", range: "0-1")
        XCTAssertEqual(probe.status, 206)
        XCTAssertEqual(probe.body.count, 2)
    }

    func testRangeBeyondCachedFileIsRefetched() async throws {
        origin.respond { [body] in .file(body.prefix(1000), for: $0) }
        _ = try await fetch("seg.m4s")
        serveBody()
        let grown = try await fetch("seg.m4s", range: "5000-5099")
        XCTAssertEqual(grown.status, 206)
        XCTAssertEqual(grown.body, body.subdata(in: 5000..<5100))
        let full = try await fetch("seg.m4s")
        XCTAssertEqual(full.body, body)
    }

    func testMalformedRangesFallBackToTheWholeFile() async throws {
        serveBody()
        for range in ["5-1", "0-\(Int.max)0", "abc", "-", "0-1,5-6"] {
            let reply = try await fetch("seg.m4s", range: range)
            XCTAssertEqual(reply.status, 200, range)
            XCTAssertEqual(reply.body, body, range)
        }
    }

    /// The player sees the origin's 416 rather than a made-up success.
    func testUnsatisfiableRangeIsForwarded() async throws {
        serveBody()
        let reply = try await fetch("seg.m4s", range: "300000-300001")
        XCTAssertEqual(reply.status, 416)
    }

    /// A response that stops short, other than at the end of the file, isn't what was asked for.
    func testShorterRangeThanRequestedIsNotCached() async throws {
        origin.respond { [body] _ in
            OriginResponse(status: 206, headers: ["Content-Range": "bytes 0-615/300000"], body: body.prefix(616))
        }
        _ = try await fetch("main.mp4", range: "0-718")
        serveBody()
        let retry = try await fetch("main.mp4", range: "0-718")
        XCTAssertEqual(retry.body, body.prefix(719))
    }

    /// Players request audio and video together, so the very first downloads are simultaneous.
    func testFirstSimultaneousDownloadsAreNotMixedUp() throws {
        origin.respond { .text($0.path) }
        for round in 0..<20 {
            let downloader = NetworkDownloader()
            let count = 4
            let collectors = (0..<count).map { _ in Collector() }
            let urls = (0..<count).map { URL(string: origin.url("\(round)-\($0).m3u8"))! }
            DispatchQueue.concurrentPerform(iterations: count) { index in
                _ = downloader.download(url: urls[index], range: nil, delegate: collectors[index])
            }
            for index in 0..<count {
                guard collectors[index].done.wait(timeout: .now() + 2) == .success else {
                    return XCTFail("Round \(round): download \(index) never got a response")
                }
                XCTAssertEqual(String(decoding: collectors[index].data, as: UTF8.self), "\(round)-\(index).m3u8")
            }
        }
    }

    private final class Collector: NetworkDownloaderDelegate {
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        func didReceiveResponse(task: NetworkTask, response: URLResponse) {}
        func didReceiveData(task: NetworkTask, data: Data) { self.data += data }
        func didComplete(task: NetworkTask, error: Error?) { done.signal() }
    }

    // MARK: - Incomplete downloads

    func testCancelledDownloadIsNotCached() async throws {
        origin.respond { [body] _ in OriginResponse(body: body, sendOnly: 100_000, afterTruncation: .hang) }
        let url = proxied(origin.url("seg.ts"))
        let request = Task { try await self.get(url) }
        try await waitUntil("some data is on disk") { [self] in
            cachedFiles().contains { ((try? Data(contentsOf: $0))?.count ?? 0) > 0 }
        }
        proxy.stop() // Same path as a dropped client: ClientConnectionHandler.stop()
        _ = try? await request.value
        try await waitUntil("the partial file is discarded") { [self] in cachedFiles().isEmpty }

        try startProxy()
        serveBody()
        let retry = try await fetch("seg.ts")
        XCTAssertEqual(retry.body, body)
    }

    /// Chunk 1 is saved and chunk 2 is half downloaded when the user moves to another video.
    func testSwitchingVideoMidChunkKeepsFinishedChunks() async throws {
        let second = try await downloadOneAndAHalfChunks()
        second.cancel() // The player drops its connection
        _ = try? await second.value

        try await assertFirstChunkIsKeptAndSecondIsRefetched()
    }

    /// As above, but the app is killed: no cleanup code runs, so whatever is on disk stays there.
    func testKillingTheAppMidChunkKeepsFinishedChunks() async throws {
        let second = try await downloadOneAndAHalfChunks()
        let atKill = cacheDirectory.appendingPathExtension("killed")
        try FileManager.default.copyItem(at: cacheDirectory, to: atKill)
        second.cancel()
        proxy.stop()
        try FileManager.default.removeItem(at: cacheDirectory)
        try FileManager.default.moveItem(at: atKill, to: cacheDirectory)
        XCTAssertEqual(cachedFiles().count, 2, "Expected chunk 1 and the unfinished chunk 2")

        try startProxy() // The next launch
        XCTAssertEqual(cachedFiles().count, 1, "The unfinished chunk should be gone")
        try await assertFirstChunkIsKeptAndSecondIsRefetched()
    }

    private func downloadOneAndAHalfChunks() async throws -> Task<Reply, Error> {
        origin.respond { [body] request in
            request.path == "1.m4s" ? .file(body, for: request)
                : OriginResponse(body: body, sendOnly: 100_000, afterTruncation: .hang)
        }
        _ = try await fetch("1.m4s")
        let url = proxied(origin.url("2.m4s"))
        let second = Task { try await self.get(url) }
        try await waitUntil("chunk 2 is partly on disk") { [self] in
            cachedFiles().contains { $0.pathExtension == "tmp" && ((try? Data(contentsOf: $0))?.count ?? 0) > 0 }
        }
        return second
    }

    private func assertFirstChunkIsKeptAndSecondIsRefetched() async throws {
        serveBody()
        let first = try await fetch("1.m4s")
        let second = try await fetch("2.m4s")
        XCTAssertEqual(first.body, body)
        XCTAssertEqual(second.body, body)
        XCTAssertEqual(origin.requests.filter { $0.path == "1.m4s" }.count, 1, "Chunk 1 should come from the cache")
        XCTAssertEqual(origin.requests.filter { $0.path == "2.m4s" }.count, 2, "Chunk 2 should be downloaded again")
    }

    func testRequestDuringADownloadDoesNotSeeThePartialFile() async throws {
        origin.respond { [body] _ in OriginResponse(body: body, sendOnly: 100_000, afterTruncation: .hang) }
        let url = proxied(origin.url("seg.ts"))
        let slow = Task { try await self.get(url) }
        defer { slow.cancel() }
        try await waitUntil("some data is on disk") { [self] in
            cachedFiles().contains { ((try? Data(contentsOf: $0))?.count ?? 0) > 0 }
        }
        serveBody()
        let second = try await get(url)
        XCTAssertEqual(second.body, body)
    }

    func testConnectionDroppedByOriginIsNotCached() async throws {
        origin.respond { [body] _ in OriginResponse(body: body, sendOnly: 100_000) }
        _ = try? await fetch("seg.ts")
        serveBody()
        let retry = try await fetch("seg.ts")
        XCTAssertEqual(retry.body, body)
    }

    /// Heals devices already poisoned by earlier versions (or by a kill mid-write).
    func testTruncatedCacheFileIsRefetched() async throws {
        serveBody()
        _ = try await fetch("seg.ts")
        let file = try XCTUnwrap(cachedFiles().first)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 2)
        try handle.close()
        let replay = try await fetch("seg.ts")
        XCTAssertEqual(replay.body, body)
    }

    func testFileLeftByAnEarlierVersionIsRefetched() async throws {
        serveBody()
        let storage = VideoCacheStorage(maxCacheSize: 1 << 30, directory: cacheDirectory)
        try body.prefix(2).write(to: storage.getFilePath(for: origin.url("seg.ts")))
        let reply = try await fetch("seg.ts")
        XCTAssertEqual(reply.body, body)
    }

    func testErrorResponsesAreForwardedButNotCached() async throws {
        origin.respond { _ in .text("denied", status: 403) }
        let denied = try await fetch("seg.ts")
        XCTAssertEqual(denied.status, 403)
        serveBody()
        let retry = try await fetch("seg.ts")
        XCTAssertEqual(retry.body, body)
    }

    // MARK: - Playlists

    /// Opening a second connection delays the first frame, noticeably so on slow servers.
    func testSegmentsReuseThePlaylistConnection() async throws {
        origin.respond { request in
            var response = OriginResponse.text(request.path.hasSuffix("m3u8") ? "#EXTM3U\n#EXT-X-ENDLIST" : "segment")
            response.keepAlive = true
            return response
        }
        _ = try await fetch("index.m3u8")
        let segment = try await fetch("1.ts")
        XCTAssertEqual(segment.text, "segment")
        XCTAssertEqual(origin.connectionCount, 1)
    }

    private let vod = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\na.ts\n#EXT-X-ENDLIST\n"

    func testVodPlaylistIsAvailableOffline() async throws {
        origin.respond { [vod] _ in .text(vod) }
        let online = try await fetch("v.m3u8")
        origin.stop()
        let offline = try await fetch("v.m3u8")
        XCTAssertEqual(offline.status, 200)
        XCTAssertEqual(offline.body, online.body)
    }

    private func qualities(_ playlist: Reply) -> [String] {
        ["a", "b", "c"].filter { playlist.text.contains("\($0).m3u8") }
    }

    /// Offline, the player would retry a missing quality for a long time before trying another.
    func testOfflineMasterPlaylistListsOnlyCachedQualities() async throws {
        origin.respond { request in
            switch request.path {
            case "master.m3u8":
                return .text("#EXTM3U\n" + ["a", "b", "c"].map { "#EXT-X-STREAM-INF:BANDWIDTH=1\n\($0).m3u8\n" }.joined())
            case "a.m3u8", "b.m3u8", "c.m3u8":
                let name = request.path.prefix(1)
                return .text("""
                #EXTM3U
                #EXT-X-KEY:METHOD=AES-128,URI="\(name).key"
                #EXT-X-MAP:URI="\(name).mp4",BYTERANGE="10@0"
                #EXTINF:1,
                #EXT-X-BYTERANGE:20@10
                \(name).mp4
                #EXT-X-ENDLIST
                """)
            default: return .file(ProxyTestCase.bytes(100), for: request)
            }
        }
        _ = try await fetch("master.m3u8")
        try startProxy(isOffline: true)
        var master = try await fetch("master.m3u8")
        XCTAssertEqual(qualities(master), ["a", "b", "c"], "Nothing is cached, so there is nothing to prefer")

        for name in ["a", "b", "c"] { _ = try await fetch("\(name).m3u8") }
        // a lacks its segment, and b its key.
        _ = try await fetch("a.key")
        _ = try await fetch("a.mp4", range: "0-9")
        _ = try await fetch("b.mp4", range: "0-9")
        _ = try await fetch("b.mp4", range: "10-29")
        _ = try await fetch("c.key")
        _ = try await fetch("c.mp4", range: "0-9")
        _ = try await fetch("c.mp4", range: "10-29")
        master = try await fetch("master.m3u8")
        XCTAssertEqual(qualities(master), ["c"])
        XCTAssertEqual(master.text.components(separatedBy: "#EXT-X-STREAM-INF").count, 2)

        // An iPhone can download the header and the first segment together.
        _ = try await fetch("b.key")
        _ = try await fetch("a.mp4", range: "0-29")
        master = try await fetch("master.m3u8")
        XCTAssertEqual(qualities(master), ["a", "b", "c"])

        try startProxy()
        master = try await fetch("master.m3u8")
        XCTAssertEqual(qualities(master), ["a", "b", "c"], "Online, every quality is available")
    }

    func testOfflineQualitiesNeedTheirAudio() async throws {
        origin.respond { request in
            if request.path == "master.m3u8" {
                return .text("""
                #EXTM3U
                #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="one",NAME="English",URI="one.m3u8"
                #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="two",NAME="English",URI="two.m3u8"
                #EXT-X-STREAM-INF:BANDWIDTH=1,AUDIO="one"
                a.m3u8
                #EXT-X-STREAM-INF:BANDWIDTH=2,AUDIO="two"
                a.m3u8
                """)
            }
            if request.path.hasSuffix("m3u8") {
                return .text("#EXTM3U\n#EXTINF:1,\n\(request.path.dropLast(5)).ts\n#EXT-X-ENDLIST\n")
            }
            return .file(ProxyTestCase.bytes(100), for: request)
        }
        for path in ["master.m3u8", "a.m3u8", "a.ts", "one.m3u8", "two.m3u8", "two.ts"] { _ = try await fetch(path) }
        try startProxy(isOffline: true)
        let master = try await fetch("master.m3u8")
        XCTAssertFalse(master.text.contains("BANDWIDTH=1,"))
        XCTAssertTrue(master.text.contains("BANDWIDTH=2,"))
    }

    func testFailedPlaylistIsForwardedButNotCached() async throws {
        origin.respond { _ in .text("<html>denied</html>", status: 403) }
        let denied = try await fetch("v.m3u8")
        XCTAssertEqual(denied.status, 403)
        origin.respond { _ in .text("<html>captive portal</html>") }
        _ = try await fetch("v.m3u8")
        origin.respond { [vod] _ in .text(vod) }
        let retry = try await fetch("v.m3u8")
        XCTAssertTrue(retry.text.hasPrefix("#EXTM3U"), retry.text)
    }

    func testLivePlaylistIsAlwaysRefreshed() async throws {
        for sequence in 1...3 {
            origin.respond { _ in .text("#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:\(sequence)\n#EXTINF:4,\n\(sequence).ts\n") }
            let reply = try await fetch("live.m3u8")
            XCTAssertTrue(reply.text.contains("MEDIA-SEQUENCE:\(sequence)\n"), reply.text)
        }
    }

    func testMultipleQueryParametersSurviveTheProxy() async throws {
        origin.respond { request in
            request.path.hasPrefix("v.m3u8")
                ? .text("#EXTM3U\n#EXTINF:4,\nseg.ts?Policy=a%2Bb&Signature=c+d&Key=e\n#EXT-X-ENDLIST\n") : .text("segment")
        }
        let converted = VideoProxyServer.proxyUrl(for: origin.url("v.m3u8?token=1&expires=2"), port: proxy.port)
        let playlist = try await get(URL(string: converted!)!)
        XCTAssertEqual(origin.requests.last?.path, "v.m3u8?token=1&expires=2")
        let segment = try XCTUnwrap(playlist.text.components(separatedBy: "\n").first { $0.hasPrefix("http") })
        _ = try await get(URL(string: segment)!)
        XCTAssertEqual(origin.requests.last?.path, "seg.ts?Policy=a%2Bb&Signature=c+d&Key=e")
    }

    func testHeadOnlyKeepsLaterSegmentsOnTheOrigin() async throws {
        try startProxy(headOnly: true)
        origin.respond { _ in
            .text("#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\n" + (0..<5).map { "#EXTINF:4,\n\($0).m4s\n" }.joined() + "#EXT-X-ENDLIST\n")
        }
        let lines = try await fetch("v.m3u8").text.components(separatedBy: "\n")
        XCTAssertTrue(lines[1].contains("URI=\"http://127.0.0.1:\(proxy.port)\(VideoProxyServer.requestPrefix)"))
        let segments = lines.filter { $0.hasPrefix("http") }
        XCTAssertEqual(segments.map { $0.contains(VideoProxyServer.requestPrefix) }, [true, true, true, false, false])
        XCTAssertEqual(segments[4], origin.url("4.m4s"))
    }

    // MARK: - Cache size

    func testCacheIsPrunedWhileRunningLeastRecentlyUsedFirst() async throws {
        try startProxy(maxCacheSize: 1_000_000)
        serveBody()
        for name in ["a.ts", "b.ts", "c.ts"] {
            _ = try await fetch(name)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        _ = try await fetch("a.ts") // a is now more recently used than b
        try await Task.sleep(nanoseconds: 20_000_000)
        _ = try await fetch("d.ts")
        try await waitUntil("the cache is under its limit") { [self] in cachedFiles().count <= 3 }

        origin.stop()
        let a = try? await fetch("a.ts")
        XCTAssertEqual(a?.body, body)
        let b = try? await fetch("b.ts")
        XCTAssertNil(b)
    }

    func testClearCacheEmptiesTheDirectory() async throws {
        serveBody()
        _ = try await fetch("seg.ts")
        proxy.clearCache()
        XCTAssertEqual(cachedFiles(), [])
    }

    // MARK: - Server

    func testStartFailsWhenThePortIsTaken() throws {
        let second = VideoProxyServer(port: proxy.port, maxCacheSize: 1, cacheDirectory: cacheDirectory)
        defer { second.stop() }
        XCTAssertThrowsError(try second.start())
        XCTAssertFalse(second.isRunning)
        XCTAssertTrue(proxy.isRunning)
    }

    func testInvalidPortsThrow() {
        for port in [-1, 0, 65536] {
            XCTAssertThrowsError(try VideoProxyServer(port: port, maxCacheSize: 1, cacheDirectory: cacheDirectory).start())
        }
    }

    func testSettingsCanChangeWhileRunning() async throws {
        origin.respond { _ in .text("#EXTM3U\n" + (0..<4).map { "#EXTINF:4,\n\($0).ts\n" }.joined() + "#EXT-X-ENDLIST\n") }
        func proxiedSegments() async throws -> Int {
            try await fetch("v.m3u8").text.components(separatedBy: "\n").filter { $0.contains(VideoProxyServer.requestPrefix) }.count
        }
        let all = try await proxiedSegments()
        proxy.configure(maxCacheSize: 1 << 30, headOnlyCache: true)
        let head = try await proxiedSegments()
        XCTAssertEqual([all, head], [4, 3])
    }

    func testAbandonedDownloadsAreRemovedOnStart() throws {
        let leftover = cacheDirectory.appendingPathComponent("x.ts.123.tmp")
        try body.write(to: leftover)
        try startProxy()
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
    }

    /// iOS closes the socket of a suspended app, and the server isn't told.
    func testServerRecoversAfterItsSocketWasClosed() async throws {
        serveBody()
        let url = proxied(origin.url("seg.ts"))
        proxy.listener?.cancel()
        try await waitUntil("the socket is closed") { !self.canConnect("127.0.0.1") }
        XCTAssertTrue(proxy.isRunning, "The server doesn't notice by itself")

        try proxy.restartIfUnreachable()
        let reply = try await get(url)
        XCTAssertEqual(reply.body, body, "URLs handed out earlier must keep working")
    }

    func testReachableServerIsNotRestarted() async throws {
        let listener = proxy.listener
        try proxy.restartIfUnreachable()
        XCTAssertTrue(proxy.listener === listener)
    }

    func testRestartOnTheSamePort() async throws {
        origin.respond { [vod] _ in .text(vod) }
        for _ in 0..<5 {
            proxy.stop()
            try proxy.start()
            let reply = try await fetch("v.m3u8")
            XCTAssertEqual(reply.status, 200)
        }
    }

    func testIsNotReachableFromTheNetwork() throws {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        getifaddrs(&interfaces)
        defer { freeifaddrs(interfaces) }
        let addresses = sequence(first: interfaces, next: { $0?.pointee.ifa_next }).compactMap { entry -> String? in
            guard let address = entry?.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { return nil }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            return String(cString: host)
        }
        guard let lan = addresses.first(where: { !$0.hasPrefix("127.") }) else { throw XCTSkip("No network interface") }
        XCTAssertTrue(canConnect("127.0.0.1"))
        XCTAssertFalse(canConnect(lan), "Reachable on \(lan)")
    }

    private func canConnect(_ host: String) -> Bool {
        let connection = NWConnection(host: .init(host), port: .init(rawValue: UInt16(proxy.port))!, using: .tcp)
        let ready = DispatchSemaphore(value: 0)
        connection.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        connection.start(queue: .global())
        defer { connection.cancel() }
        return ready.wait(timeout: .now() + 1) == .success
    }

    func testLocalFilesAreNotServed() async throws {
        let secret = cacheDirectory.deletingLastPathComponent().appendingPathComponent("\(UUID()).ts")
        try Data("secret".utf8).write(to: secret)
        defer { try? FileManager.default.removeItem(at: secret) }
        let reply = try? await get(proxied(secret.absoluteString))
        XCTAssertNil(reply)
    }

    /// Any app on the device can connect to the proxy, so knowing the port must not be enough.
    func testRequestsWithoutTheSecretTokenAreRefused() async throws {
        origin.respond { _ in .text("private") }
        let target = origin.url("me")
        let valid = proxied(target).absoluteString
        let token = try XCTUnwrap(URL(string: valid)).lastPathComponent
        let base = "http://127.0.0.1:\(proxy.port)"
        for url in [
            "\(base)/proxy?url=\(target)", "\(base)/proxy/?url=\(target)", "\(base)/?url=\(target)",
            "\(base)/proxy/\(UUID().uuidString)?url=\(target)", "\(base)/proxy/\(token)x?url=\(target)",
            "\(base)/proxy/\(token.dropLast())?url=\(target)", "\(base)/x?/proxy/\(token)?url=\(target)",
        ] {
            let reply = try? await get(URL(string: url)!)
            XCTAssertNil(reply, url)
        }
        XCTAssertEqual(origin.requests.count, 0, "Refused requests must never reach the origin")
        let reply = try await get(URL(string: valid)!)
        XCTAssertEqual(reply.text, "private")
    }

    func testCookiesAndCrossOriginAccessAreNotPassedToTheClient() async throws {
        let headers = ["Set-Cookie": "session=new; Path=/", "Access-Control-Allow-Origin": "*", "X-Kept": "yes"]
        origin.respond { request in
            OriginResponse(headers: headers, body: Data((request.path.hasSuffix("m3u8") ? "#EXTM3U\n#EXT-X-ENDLIST\n" : "x").utf8))
        }
        defer { deleteOriginCookies() }
        for path in ["seg.ts", "v.m3u8"] {
            let reply = try await fetch(path)
            XCTAssertNil(reply.header("Set-Cookie"), path)
            XCTAssertNil(reply.header("Access-Control-Allow-Origin"), path)
        }
        let other = try await fetch("other.ts")
        XCTAssertEqual(other.header("X-Kept"), "yes")
    }

    /// CDNs can protect streams with signed cookies, which the app receives when the user signs in.
    func testTheAppsOwnCookiesStillReachTheOrigin() async throws {
        serveBody()
        HTTPCookieStorage.shared.setCookie(HTTPCookie(properties: [
            .name: "CloudFront-Signature", .value: "abc", .domain: "127.0.0.1", .path: "/",
        ])!)
        defer { deleteOriginCookies() }
        _ = try await fetch("seg.ts")
        XCTAssertEqual(origin.requests.last?.headers["cookie"], "CloudFront-Signature=abc")
    }

    private func deleteOriginCookies() {
        let storage = HTTPCookieStorage.shared
        storage.cookies?.filter { $0.domain == "127.0.0.1" }.forEach(storage.deleteCookie)
    }

    func testCompressedOriginResponsesKeepTheirFullLength() async throws {
        let text = String(repeating: "WEBVTT cue\n", count: 500)
        let gzip = try gzipped(Data(text.utf8))
        origin.respond { _ in OriginResponse(headers: ["Content-Encoding": "gzip"], body: gzip) }
        for _ in 0..<2 {
            let reply = try await fetch("subs.vtt")
            XCTAssertEqual(reply.text, text)
        }
    }

    private func gzipped(_ data: Data) throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-c", file.path]
        process.standardOutput = pipe
        try process.run()
        return pipe.fileHandleForReading.readDataToEndOfFile()
    }
}

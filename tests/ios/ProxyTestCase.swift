import XCTest
@testable import ExpoVideoCache

/// Runs a real proxy in front of a scripted origin, with a throwaway cache directory.
class ProxyTestCase: XCTestCase {
    private(set) var cacheDirectory: URL!
    private(set) var proxy: VideoProxyServer!
    var origin: OriginServer!

    override func setUpWithError() throws {
        cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("evc-\(UUID().uuidString)")
        origin = try OriginServer { _ in .text("unscripted", status: 500) }
        try startProxy()
    }

    override func tearDown() {
        proxy?.stop()
        origin?.stop()
        try? FileManager.default.removeItem(at: cacheDirectory)
    }

    func startProxy(maxCacheSize: Int = 1 << 30, headOnly: Bool = false, isOffline: Bool = false) throws {
        proxy?.stop()
        // `swift test --parallel` runs each test in its own process, so ports can occasionally clash.
        for attempt in 1...5 {
            proxy = VideoProxyServer(port: .random(in: 20000..<40000), maxCacheSize: maxCacheSize,
                                     headOnlyCache: headOnly, cacheDirectory: cacheDirectory,
                                     isOffline: { isOffline })
            do { return try proxy.start() } catch where attempt < 5 { continue }
        }
    }

    func proxied(_ url: String) -> URL {
        URL(string: VideoProxyServer.proxyUrl(for: url, port: proxy.port)!)!
    }

    struct Reply {
        let status: Int
        let body: Data
        let http: HTTPURLResponse
        var text: String { String(decoding: body, as: UTF8.self) }
        func header(_ name: String) -> String? { http.value(forHTTPHeaderField: name) }
    }

    func get(_ url: URL, range: String? = nil) async throws -> Reply {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5)
        if let range { request.setValue("bytes=\(range)", forHTTPHeaderField: "Range") }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let http = response as! HTTPURLResponse
        return Reply(status: http.statusCode, body: data, http: http)
    }

    /// Fetches the origin's `path` through the proxy.
    func fetch(_ path: String, range: String? = nil) async throws -> Reply {
        try await get(proxied(origin.url(path)), range: range)
    }

    func cachedFiles() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)) ?? []
    }

    func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting until \(what)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Incompressible-looking but deterministic bytes, so misplaced ranges are detected.
    static func bytes(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) }) }
}

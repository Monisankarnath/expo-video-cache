import Foundation
import Network

/// A delegate protocol for receiving data transfer events from the DataSource.
protocol DataSourceDelegate: AnyObject {
    
    /// Called when the source is ready to transmit headers.
    /// - Parameters:
    ///   - headers: A dictionary of HTTP headers (e.g., `Content-Length`, `Content-Type`).
    ///   - status: The HTTP status code (e.g., 200, 206).
    func didReceiveHeaders(headers: [String: String], status: Int)
    
    /// Called when a chunk of data is available for streaming.
    /// - Parameter data: The raw data chunk.
    func didReceiveData(data: Data)
    
    /// Called when the data transfer is complete or has failed.
    /// - Parameter error: An optional error if the transfer failed.
    func didComplete(error: Error?)
}

/// The logic unit responsible for fulfilling a specific data request.
///
/// This class acts as a router that determines whether to serve data from the local disk cache
/// or fetch it from the network via `NetworkDownloader`. It also handles the rewriting of HLS
/// manifests to ensure subsequent segment requests are routed through the local proxy.
internal final class DataSource: NetworkDownloaderDelegate {
    
    // MARK: - Properties
    
    private let storage: VideoCacheStorage
    private let url: URL
    private let range: Range<Int>?
    private let port: Int
    
    weak var delegate: DataSourceDelegate?
    
    private var networkTask: NetworkTask?
    private var manifestTask: URLSessionDataTask?
    private var isManifest: Bool
    private let segmentLimit: Int
    private let isOffline: Bool
    
    /// Guards the state below: `cancel()` and network callbacks arrive on different threads.
    private let lock = NSLock()
    private var writer: CacheWriter?
    private var isCancelled = false
    
    // MARK: - Initialization
    
    /// Initializes a new data source request.
    ///
    /// - Parameters:
    ///   - storage: The cache storage manager.
    ///   - url: The target URL.
    ///   - range: The requested byte range (optional).
    ///   - port: The local proxy port (used for manifest rewriting).
    ///   - segmentLimit: The number of initial segments to cache.
    ///   - isOffline: Whether the device has no network connection.
    init(storage: VideoCacheStorage, url: URL, range: Range<Int>?, port: Int, segmentLimit: Int, isOffline: Bool) {
        self.storage = storage
        self.url = url
        self.range = range
        self.port = port
        self.segmentLimit = segmentLimit
        self.isOffline = isOffline
        
        let urlString = url.absoluteString.lowercased()
        self.isManifest = url.pathExtension.lowercased().contains("m3u8") || urlString.contains(".m3u8")
    }
    
    // MARK: - Lifecycle
    
    /// Begins the data retrieval process.
    ///
    /// Checks the disk cache first; if the data is missing, initiates a network download.
    func start() {
        if isManifest {
            if let data = storage.getCachedData(for: url.absoluteString), let content = Self.playlist(from: data) {
                sendRewrittenManifest(
                    isOffline ? OfflinePlaylist(storage: storage).keepingCachedQualities(in: content, url: url) : content
                )
            } else {
                downloadManifest()
            }
            return
        }
        
        if let files = storage.cachedFiles(for: url.absoluteString, range: range), serve(files) {
            return
        }
        startStreamDownload()
    }
    
    /// Cancels any active network tasks and discards an incomplete download.
    ///
    /// The file must be cleaned up here: this object is released right after being cancelled,
    /// so it never hears about the network task ending.
    func cancel() {
        lock.lock()
        isCancelled = true
        writer?.discard()
        writer = nil
        let tasks = (networkTask, manifestTask)
        lock.unlock()
        
        tasks.0?.cancel()
        tasks.1?.cancel()
    }
    
    // MARK: - Disk Path (Cache Hit)
    
    /// Sends cached bytes to the client.
    /// - Parameter files: At least one file, each starting where the previous one ends.
    /// - Returns: `false`, having sent nothing, if a file can't be opened.
    private func serve(_ files: [CachedFile]) -> Bool {
        var handles: [FileHandle] = []
        defer { handles.forEach { try? $0.close() } }
        for file in files {
            guard let handle = try? FileHandle(forReadingFrom: file.path) else { return false }
            handles.append(handle)
            guard (try? handle.seek(toOffset: UInt64(file.fileOffset))) != nil else { return false }
        }
        
        let length = files.reduce(0) { $0 + $1.length }
        var headers = [
            "Content-Type": getMimeType(url: url),
            "Content-Length": "\(length)",
            "Accept-Ranges": "bytes"
        ]
        if range != nil {
            let total = files[0].total.map(String.init) ?? "*"
            headers["Content-Range"] = "bytes \(files[0].start)-\(files[0].start + length - 1)/\(total)"
        }
        delegate?.didReceiveHeaders(headers: headers, status: range == nil ? 200 : 206)
        
        for (file, handle) in zip(files, handles) {
            var remaining = file.length
            while remaining > 0 {
                let data = handle.readData(ofLength: min(64 * 1024, remaining))
                if data.isEmpty {
                    delegate?.didComplete(error: NSError(domain: "DiskError", code: 500))
                    return true
                }
                remaining -= data.count
                delegate?.didReceiveData(data: data)
            }
        }
        delegate?.didComplete(error: nil)
        return true
    }
    
    // MARK: - Network Path (Cache Miss)
    
    private func startStreamDownload() {
        let task = NetworkDownloader.shared.download(url: url, range: range, delegate: self)
        lock.lock()
        networkTask = task
        let isCancelled = self.isCancelled
        lock.unlock()
        if isCancelled { task.cancel() }
    }
    
    /// Decides whether, and as what, a response can be cached.
    private func makeWriter(for response: HTTPURLResponse) -> CacheWriter? {
        let key = url.absoluteString
        
        if response.statusCode == 200 {
            // Also covers servers that ignore the Range header and send everything.
            let isEncoded = response.value(forHTTPHeaderField: "Content-Encoding") != nil
            let length = isEncoded ? nil : response.value(forHTTPHeaderField: "Content-Length").flatMap { Int($0) }
            return storage.makeWriter(for: key, range: nil, start: 0, total: length, expectedLength: length)
        }
        
        guard response.statusCode == 206, let range = range,
              let header = response.value(forHTTPHeaderField: "Content-Range"),
              let content = Self.parseContentRange(header),
              content.start == range.lowerBound,
              // Only the end of the resource may cut a range short.
              content.end == range.upperBound - 1 || content.end + 1 == content.total else { return nil }
        
        let length = content.end - content.start + 1
        let isWhole = content.start == 0 && length == content.total
        return storage.makeWriter(
            for: key,
            range: isWhole ? nil : range,
            start: content.start,
            total: content.total,
            expectedLength: length
        )
    }
    
    /// Parses `bytes 0-99/1000`, where the total may be `*`.
    private static func parseContentRange(_ header: String) -> (start: Int, end: Int, total: Int?)? {
        let fields = header.lowercased().replacingOccurrences(of: "bytes", with: "")
            .split(whereSeparator: { " -/=".contains($0) })
        guard fields.count == 3, let start = Int(fields[0]), let end = Int(fields[1]), start <= end else { return nil }
        return (start, end, Int(fields[2]))
    }
    
    // MARK: - NetworkDownloaderDelegate
    
    func didReceiveResponse(task: NetworkTask, response: URLResponse) {
        guard let response = response as? HTTPURLResponse else { return }
        
        lock.lock()
        if !isCancelled { writer = makeWriter(for: response) }
        lock.unlock()
        
        var headers = forwardedHeaders(from: response)
        headers["Content-Type"] = getMimeType(url: url)
        delegate?.didReceiveHeaders(headers: headers, status: response.statusCode)
    }
    
    func didReceiveData(task: NetworkTask, data: Data) {
        // Written first, so that a client that has everything can rely on it being cached.
        lock.lock()
        writer?.write(data)
        lock.unlock()
        
        delegate?.didReceiveData(data: data)
    }
    
    func didComplete(task: NetworkTask, error: Error?) {
        lock.lock()
        if error == nil { writer?.finish() } else { writer?.discard() }
        writer = nil
        lock.unlock()
        
        delegate?.didComplete(error: error)
    }
    
    /// Origin headers that still hold for the response this proxy sends.
    private func forwardedHeaders(from response: HTTPURLResponse) -> [String: String] {
        // These describe the origin's connection, are set by the proxy itself, or would share the
        // app's session. URLSession has already stored any cookies for later requests.
        var dropped: Set = [
            "connection", "keep-alive", "transfer-encoding", "content-type",
            "access-control-allow-origin", "set-cookie"
        ]
        // URLSession has already decompressed the body, so its original length is wrong too.
        if response.value(forHTTPHeaderField: "Content-Encoding") != nil {
            dropped.formUnion(["content-encoding", "content-length"])
        }
        
        var headers = [String: String]()
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, let value = value as? String, !dropped.contains(key.lowercased()) {
                headers[key] = value
            }
        }
        return headers
    }
    
    // MARK: - Manifest Handling
    
    /// Decodes a playlist, or returns `nil` if the data is something else, such as an error page.
    private static func playlist(from data: Data) -> String? {
        guard let content = String(data: data, encoding: .utf8) else { return nil }
        let ignored = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
        return content.trimmingCharacters(in: ignored).hasPrefix("#EXTM3U") ? content : nil
    }
    
    /// Whether a playlist can never change. Live playlists must be fetched again every time.
    private static func isStatic(_ playlist: String) -> Bool {
        playlist.contains("#EXT-X-STREAM-INF")
            || playlist.contains("#EXT-X-ENDLIST")
            || playlist.contains("#EXT-X-PLAYLIST-TYPE:VOD")
    }
    
    private func downloadManifest() {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let task = NetworkDownloader.shared.session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            guard let data = data, let response = response as? HTTPURLResponse, error == nil else {
                self.delegate?.didComplete(error: error ?? NSError(domain: "NetError", code: 500))
                return
            }
            guard response.statusCode == 200, let content = Self.playlist(from: data) else {
                // Let the player see the origin's error, and try again next time.
                let type = response.value(forHTTPHeaderField: "Content-Type") ?? self.getMimeType(url: self.url)
                self.delegate?.didReceiveHeaders(
                    headers: ["Content-Type": type, "Content-Length": "\(data.count)"],
                    status: response.statusCode
                )
                self.delegate?.didReceiveData(data: data)
                self.delegate?.didComplete(error: nil)
                return
            }
            if Self.isStatic(content) {
                self.storage.save(data: data, for: self.url.absoluteString)
            }
            self.sendRewrittenManifest(content)
        }
        lock.lock()
        manifestTask = task
        let isCancelled = self.isCancelled
        lock.unlock()
        if !isCancelled { task.resume() }
    }
    
    private func sendRewrittenManifest(_ content: String) {
        let rewritten = rewriteManifest(content, originalUrl: url)
        
        let headers = ["Content-Type": "application/vnd.apple.mpegurl"]
        delegate?.didReceiveHeaders(headers: headers, status: 200)
        
        if let data = rewritten.data(using: .utf8) {
            delegate?.didReceiveData(data: data)
        }
        
        delegate?.didComplete(error: nil)
    }
    
    /// Rewrites the HLS manifest content to route segment requests through the local proxy.
    /// - Parameters:
    ///   - content: The raw manifest string.
    ///   - originalUrl: The original URL of the manifest, used for resolving relative paths.
    /// - Returns: A modified manifest string with localhost URLs.
    private func rewriteManifest(_ content: String, originalUrl: URL) -> String {
        let lines = content.components(separatedBy: .newlines)
        var rewritten: [String] = []
        var segmentCount = 0
        
        let isMasterPlaylist = content.contains("#EXT-X-STREAM-INF")
        
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                rewritten.append(line)
                continue
            }
            
            if trimmed.hasPrefix("#") {
                if trimmed.contains("URI=\"") {
                    rewritten.append(rewriteHlsTag(line: line, originalUrl: originalUrl))
                } else {
                    rewritten.append(line)
                }
                continue
            }
            
            if isMasterPlaylist {
                rewritten.append(rewriteLineToProxy(line: line, originalUrl: originalUrl))
            } else {
                if segmentLimit == 0 || segmentCount < segmentLimit {
                    rewritten.append(rewriteLineToProxy(line: line, originalUrl: originalUrl))
                } else {
                    rewritten.append(rewriteLineToDirect(line: line, originalUrl: originalUrl))
                }
                segmentCount += 1
            }
        }
        return rewritten.joined(separator: "\n")
    }
    
    private func rewriteLineToProxy(line: String, originalUrl: URL) -> String {
        if line.hasPrefix("#") { return line }
        
        let absolute = URL(string: line, relativeTo: originalUrl)?.absoluteString ?? line
        return VideoProxyServer.proxyUrl(for: absolute, port: port) ?? line
    }

    private func rewriteLineToDirect(line: String, originalUrl: URL) -> String {
        if line.hasPrefix("#") { return line }
        return URL(string: line, relativeTo: originalUrl)?.absoluteString ?? line
    }
    
    private func rewriteHlsTag(line: String, originalUrl: URL) -> String {
        let components = line.components(separatedBy: "URI=\"")
        if components.count < 2 { return line }
        
        let prefix = components[0]
        let rest = components[1]
        
        if let quoteIndex = rest.firstIndex(of: "\"") {
            let uriPart = String(rest[..<quoteIndex])
            let suffix = String(rest[rest.index(after: quoteIndex)...])
            
            let newUri = rewriteLineToProxy(line: uriPart, originalUrl: originalUrl)
            return "\(prefix)URI=\"\(newUri)\"\(suffix)"
        }
        return line
    }
    
    private func getMimeType(url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "mp4": return "video/mp4"
        case "m4s": return "video/iso.segment"
        case "m4a": return "audio/mp4"
        case "ts": return "video/mp2t"
        default: return "application/octet-stream"
        }
    }
}
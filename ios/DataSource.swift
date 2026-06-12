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
    private var fileHandle: FileHandle?
    private var isManifest: Bool
    private let segmentLimit: Int

    private var isFullRangeRequest: Bool {
        guard let r = range else { return true }
        return r.lowerBound == 0 && r.upperBound == Int.max
    }
    
    // MARK: - Initialization
    
    /// Initializes a new data source request.
    ///
    /// - Parameters:
    ///   - storage: The cache storage manager.
    ///   - url: The target URL.
    ///   - range: The requested byte range (optional).
    ///   - port: The local proxy port (used for manifest rewriting).
    ///   - segmentLimit: The number of initial segments to cache.
    init(storage: VideoCacheStorage, url: URL, range: Range<Int>?, port: Int, segmentLimit: Int) {
        self.storage = storage
        self.url = url
        self.range = range
        self.port = port
        self.segmentLimit = segmentLimit
        
        let urlString = url.absoluteString.lowercased()
        self.isManifest = url.pathExtension.lowercased().contains("m3u8") || urlString.contains(".m3u8")
    }
    
    // MARK: - Lifecycle
    
    /// Begins the data retrieval process.
    ///
    /// Checks the disk cache first; if the data is missing, initiates a network download.
    func start() {
        if storage.exists(for: url.absoluteString) {
            if isManifest {
                serveManifestFromCache()
            } else {
                serveFileFromDisk()
            }
            return
        }

        if isManifest {
            downloadManifest()
        } else {
            startStreamDownload()
        }
    }

    /// Cancels any active network tasks or file I/O.
    func cancel() {
        networkTask?.cancel()
        let wasCaching = fileHandle != nil
        closeFileHandle()

        if wasCaching {
            storage.discardStreamFile(for: url.absoluteString)
        }
    }
    
    private func closeFileHandle() {
        try? fileHandle?.close()
        fileHandle = nil
    }
    
    // MARK: - Disk Path (Cache Hit)
    
    private func serveFileFromDisk() {
        let path = storage.getFilePath(for: url.absoluteString)

        guard let handle = try? FileHandle(forReadingFrom: path) else {
            delegate?.didComplete(error: NSError(domain: "DiskError", code: 500))
            return
        }

        let fileSize = Int((try? FileManager.default.attributesOfItem(atPath: path.path)[.size] as? UInt64) ?? 0)

        if fileSize == 0 {
            try? handle.close()
            let headers = ["Content-Length": "0", "Content-Type": getMimeType(url: url)]
            delegate?.didReceiveHeaders(headers: headers, status: 200)
            delegate?.didComplete(error: nil)
            return
        }

        var start = 0
        var end = fileSize
        var status = 200
        var headers = [
            "Content-Type": getMimeType(url: url),
            "Accept-Ranges": "bytes"
        ]

        if let r = range {
            start = r.lowerBound
            end = min(r.upperBound, fileSize)

            if start >= end {
                try? handle.close()
                storage.delete(for: url.absoluteString)
                startStreamDownload()
                return
            }

            status = 206
            headers["Content-Range"] = "bytes \(start)-\(end - 1)/\(fileSize)"
        }

        headers["Content-Length"] = "\(end - start)"
        delegate?.didReceiveHeaders(headers: headers, status: status)

        try? handle.seek(toOffset: UInt64(start))

        var remaining = end - start
        while remaining > 0 {
            let data = handle.readData(ofLength: min(64 * 1024, remaining))
            if data.isEmpty { break }
            delegate?.didReceiveData(data: data)
            remaining -= data.count
        }

        try? handle.close()
        delegate?.didComplete(error: nil)
    }
    
    // MARK: - Network Path (Cache Miss)
    
    private func startStreamDownload() {
        self.networkTask = NetworkDownloader.shared.download(url: url, range: range, delegate: self)
    }
    
    // MARK: - NetworkDownloaderDelegate
    
    func didReceiveResponse(task: NetworkTask, response: URLResponse) {
        if let httpResponse = response as? HTTPURLResponse {
            if (200...299).contains(httpResponse.statusCode) && isFullRangeRequest {
                self.fileHandle = storage.initializeStreamFile(for: url.absoluteString)
            }
            
            var headers = [String:String]()
            for (k, v) in httpResponse.allHeaderFields {
                if let ks = k as? String, let vs = v as? String { headers[ks] = vs }
            }
            
            headers["Content-Type"] = getMimeType(url: url)
            delegate?.didReceiveHeaders(headers: headers, status: httpResponse.statusCode)
        }
    }
    
    func didReceiveData(task: NetworkTask, data: Data) {
        delegate?.didReceiveData(data: data)
        if let handle = fileHandle {
            try? handle.write(contentsOf: data)
        }
    }
    
    func didComplete(task: NetworkTask, error: Error?) {
        let wasCaching = fileHandle != nil
        closeFileHandle()

        if wasCaching {
            if error == nil {
                storage.finalizeStreamFile(for: url.absoluteString)
            } else {
                storage.discardStreamFile(for: url.absoluteString)
            }
        }

        delegate?.didComplete(error: error)
    }
    
    // MARK: - Manifest Handling
    
    private func serveManifestFromCache() {
        guard let data = storage.getCachedData(for: url.absoluteString),
              let content = String(data: data, encoding: .utf8) else {
            delegate?.didComplete(error: NSError(domain: "CacheError", code: 404))
            return
        }
        sendRewrittenManifest(content)
    }

    private func downloadManifest() {
        let task = URLSession.shared.dataTask(with: url) { [weak self] data, response, error in
            guard let self = self, let data = data, let content = String(data: data, encoding: .utf8) else {
                self?.delegate?.didComplete(error: error ?? NSError(domain: "NetError", code: 500))
                return
            }
            self.storage.save(data: data, for: self.url.absoluteString)
            self.sendRewrittenManifest(content)
        }
        task.resume()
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
        guard let encoded = absolute.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return line }
        
        return "http://127.0.0.1:\(port)/proxy?url=\(encoded)"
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
import Foundation
import CryptoKit

/// Manages the disk persistence layer for video caching.
///
/// `VideoCacheStorage` is responsible for handling all filesystem-level
/// operations related to video caching, including:
/// - Generating deterministic, filesystem-safe filenames from remote URLs
/// - Reading and writing cached video data
/// - Supporting incremental (streaming) writes
/// - Enforcing a disk size limit using a Least Recently Used (LRU) strategy
///
/// This class is designed to be lightweight, deterministic, and resilient to
/// filesystem errors. All operations are best-effort and never throw, ensuring
/// that cache failures do not impact video playback.
internal final class VideoCacheStorage {
    
    // MARK: - Properties
    
    /// The file manager instance used for all filesystem operations.
    private let fileManager = FileManager.default
    
    /// The maximum allowed size of the cache, in bytes.
    ///
    /// When the total size of cached files exceeds this limit, the cache
    /// is pruned using an LRU (Least Recently Used) strategy.
    /// Only accessed on `maintenanceQueue` after initialization.
    private var maxCacheSize: Int
    
    /// The approximate size of the cache, or `nil` until it is first measured.
    /// Only accessed on `maintenanceQueue`.
    private var knownSize: Int?
    
    private let maintenanceQueue = DispatchQueue(label: "com.videocache.maintenance", qos: .utility)
    
    /// The root directory where all cached video files are stored.
    ///
    /// This directory is created inside the system Caches directory and
    /// is guaranteed to exist after initialization.
    private let cacheDirectory: URL
    
    // MARK: - Initialization
    
    /// Initializes a new video cache storage manager.
    ///
    /// During initialization, the cache directory is created if it does not
    /// already exist.
    ///
    /// - Parameters:
    ///   - maxCacheSize: The maximum allowed size of the cache in bytes.
    ///   - directory: Overrides the cache location. Used by tests for isolation.
    init(maxCacheSize: Int, directory: URL? = nil) {
        self.maxCacheSize = maxCacheSize
        
        let paths = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)
        self.cacheDirectory = directory ?? paths[0].appendingPathComponent("ExpoVideoCache")
        
        if !fileManager.fileExists(atPath: cacheDirectory.path) {
            try? fileManager.createDirectory(
                at: cacheDirectory,
                withIntermediateDirectories: true
            )
        }
    }
    
    // MARK: - Core API
    
    /// Removes all cached files from disk.
    ///
    /// This method deletes the entire cache directory and recreates it,
    /// effectively resetting the cache to an empty state.
    func clearAll() {
        try? fileManager.removeItem(at: cacheDirectory)
        try? fileManager.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true
        )
    }
    
    /// Generates a deterministic, filesystem-safe file URL for a given key.
    ///
    /// The provided string is hashed using SHA256 to ensure:
    /// - Collision resistance
    /// - Consistent file paths across launches
    /// - Compatibility with all filesystems
    ///
    /// The original file extension (if present) is preserved.
    ///
    /// - Parameter urlString: The remote URL or unique cache key.
    /// - Returns: A local file URL corresponding to the hashed key.
    func getFilePath(for urlString: String) -> URL {
        guard let data = urlString.data(using: .utf8) else {
            return cacheDirectory.appendingPathComponent("unknown.bin")
        }
        
        let hash = SHA256.hash(data: data)
        let safeFilename = hash.map { String(format: "%02x", $0) }.joined()
        
        var extensionName = "bin"
        if let url = URL(string: urlString) {
            let ext = url.pathExtension
            if !ext.isEmpty {
                extensionName = ext
            }
        }
        
        return cacheDirectory.appendingPathComponent(
            "\(safeFilename).\(extensionName)"
        )
    }
    
    // MARK: - Reading & Writing
    
    /// Finds cached bytes that satisfy a request.
    ///
    /// Byte-range fMP4 keeps every segment in one file. Players don't always split it the same way:
    /// iOS can ask for the header and the first segment together, or separately. So any files that
    /// cover the range together will do, not only one for exactly that range.
    ///
    /// - Parameters:
    ///   - urlString: The remote URL.
    ///   - range: The requested bytes, or `nil` for the whole resource.
    /// - Returns: The files to send, one after the other, or `nil` if any byte is missing.
    func cachedFiles(for urlString: String, range: Range<Int>?) -> [CachedFile]? {
        let path = getFilePath(for: urlString)
        if let whole = validFile(at: path) {
            guard let range = range else { return [whole] }
            if range.lowerBound < whole.length { return [whole.part(from: range.lowerBound, to: range.upperBound)] }
            // The resource must have changed since it was cached.
            delete(for: urlString)
        }
        
        guard let range = range else { return nil }
        if let exact = validFile(at: Self.path(path, range: range)) { return [exact] }
        return partialFiles(at: path, covering: range)
    }
    
    /// Combines partial files, starting each one where the previous one ends.
    private func partialFiles(at path: URL, covering range: Range<Int>) -> [CachedFile]? {
        let prefix = path.lastPathComponent + "-"
        let names = (try? fileManager.contentsOfDirectory(atPath: cacheDirectory.path)) ?? []
        // The file reaching furthest comes first, so that as few as possible are used.
        let candidates = names.compactMap { name -> (start: Int, end: Int)? in
            guard name.hasPrefix(prefix) else { return nil }
            let bounds = name.dropFirst(prefix.count).split(separator: "-").map { Int($0) }
            guard bounds.count == 2, let start = bounds[0], let end = bounds[1], start < end else { return nil }
            return (start, end)
        }.sorted { $0.end > $1.end }
        
        var files: [CachedFile] = []
        var position = range.lowerBound
        while position < range.upperBound, files.isEmpty || position != files[0].total {
            let next = candidates.lazy
                .filter { $0.start <= position && $0.end > position }
                .compactMap { self.validFile(at: Self.path(path, range: $0.start..<$0.end)) }
                .first { $0.start <= position && $0.start + $0.length > position && (files.isEmpty || $0.total == files[0].total) }
            guard let file = next?.part(from: position, to: range.upperBound) else { return nil }
            files.append(file)
            position += file.length
        }
        return files
    }
    
    /// Reads an entire cached resource into memory. Intended for playlists.
    func getCachedData(for urlString: String) -> Data? {
        guard let file = validFile(at: getFilePath(for: urlString)) else { return nil }
        return try? Data(contentsOf: file.path)
    }
    
    /// Saves a complete resource to disk.
    func save(data: Data, for urlString: String) {
        let writer = makeWriter(for: urlString, range: nil, start: 0, total: data.count, expectedLength: data.count)
        writer?.write(data)
    }
    
    /// Starts caching a download. Nothing is visible to readers until every byte has arrived.
    ///
    /// - Parameters:
    ///   - urlString: The remote URL.
    ///   - range: The requested range, or `nil` if the download is the whole resource.
    ///   - start: The position of the first downloaded byte within the resource.
    ///   - total: The size of the whole resource, if known.
    ///   - expectedLength: The number of bytes to be downloaded, if known.
    func makeWriter(for urlString: String, range: Range<Int>?, start: Int, total: Int?, expectedLength: Int?) -> CacheWriter? {
        let path = getFilePath(for: urlString)
        return CacheWriter(
            destination: range.map { Self.path(path, range: $0) } ?? path,
            start: start,
            total: total,
            isWholeResource: range == nil,
            expectedLength: expectedLength
        ) { [weak self] size in
            self?.didAdd(bytes: size)
        }
    }
    
    /// Where part of a resource is stored, given the path for the whole resource.
    private static func path(_ whole: URL, range: Range<Int>) -> URL {
        whole.deletingLastPathComponent()
            .appendingPathComponent("\(whole.lastPathComponent)-\(range.lowerBound)-\(range.upperBound)")
    }
    
    /// Returns the entry at a path if it is intact, and marks it as recently used.
    ///
    /// Files that don't match their recorded extent are ignored. That covers damaged files and
    /// those written by versions of this library that could leave truncated files behind.
    private func validFile(at path: URL) -> CachedFile? {
        guard let extent = CacheExtent.read(from: path),
              let size = (try? fileManager.attributesOfItem(atPath: path.path))?[.size] as? Int,
              size > 0, size == extent.length else { return nil }
        
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
        return CachedFile(path: path, fileOffset: 0, start: extent.start, length: extent.length, total: extent.total)
    }
    
    /// Deletes the cached file associated with a given key.
    ///
    /// This is typically used when a download fails or cached data becomes invalid.
    ///
    /// - Parameter urlString: The remote URL or unique cache key.
    func delete(for urlString: String) {
        let url = getFilePath(for: urlString)
        try? fileManager.removeItem(at: url)
    }
    
    // MARK: - Maintenance
    
    /// Deletes temporary files left behind if the app was killed during a download.
    func removeAbandonedDownloads() {
        let files = (try? fileManager.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == CacheWriter.temporaryExtension {
            try? fileManager.removeItem(at: file)
        }
    }
    
    /// Changes the size limit, pruning if the cache is now too large.
    func setMaxCacheSize(_ bytes: Int) {
        maintenanceQueue.async {
            self.maxCacheSize = bytes
            self.pruneNow()
        }
    }
    
    /// Prunes the cache, in the background, to enforce the configured size limit.
    func prune() {
        maintenanceQueue.async { self.pruneNow() }
    }
    
    /// Keeps a running size so that the directory is only scanned when the limit is reached.
    private func didAdd(bytes: Int) {
        maintenanceQueue.async {
            if let size = self.knownSize, size + bytes <= self.maxCacheSize {
                self.knownSize = size + bytes
            } else {
                self.pruneNow()
            }
        }
    }
    
    /// Removes the least recently used files if the cache is over its limit.
    ///
    /// Stops a little below the limit so that a full cache isn't rescanned for every new file.
    /// Failures are ignored: cache maintenance must never interfere with playback.
    private func pruneNow() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let fileUrls = (try? fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: Array(keys)
        )) ?? []
        
        var totalSize = 0
        var files: [(url: URL, size: Int, date: Date)] = []
        
        for url in fileUrls where url.pathExtension != CacheWriter.temporaryExtension {
            guard let values = try? url.resourceValues(forKeys: keys),
                  let size = values.fileSize,
                  let date = values.contentModificationDate else { continue }
            totalSize += size
            files.append((url, size, date))
        }
        
        if totalSize > maxCacheSize {
            let target = maxCacheSize / 10 * 9
            for file in files.sorted(by: { $0.date < $1.date }) where totalSize > target {
                try? fileManager.removeItem(at: file.url)
                totalSize -= file.size
            }
        }
        knownSize = totalSize
    }
}

import Foundation

/// Cached bytes that answer a request, and where they belong within the remote resource.
struct CachedFile {
    let path: URL
    /// Where to start reading in the local file.
    let fileOffset: Int
    /// The position of the first byte within the remote resource.
    let start: Int
    let length: Int
    /// The size of the whole remote resource, if known.
    let total: Int?
    
    /// Limits the file to the given positions within the remote resource.
    func part(from newStart: Int, to newEnd: Int) -> CachedFile {
        CachedFile(
            path: path,
            fileOffset: fileOffset + newStart - start,
            start: newStart,
            length: min(start + length, newEnd) - newStart,
            total: total
        )
    }
}

/// Which part of a resource a cache file holds.
///
/// Stored as an extended attribute so that it is always moved and deleted along with the file.
struct CacheExtent {
    let start: Int
    let length: Int
    let total: Int?
    
    private static let attribute = "expo.modules.videocache.extent"
    
    func write(to file: URL) -> Bool {
        let value = Array("\(start) \(length) \(total ?? -1)".utf8)
        return setxattr(file.path, Self.attribute, value, value.count, 0, 0) == 0
    }
    
    static func read(from file: URL) -> CacheExtent? {
        var buffer = [UInt8](repeating: 0, count: 128)
        let count = getxattr(file.path, attribute, &buffer, buffer.count, 0, 0)
        guard count > 0 else { return nil }
        let fields = String(decoding: buffer[..<count], as: UTF8.self).split(separator: " ").compactMap { Int($0) }
        guard fields.count == 3 else { return nil }
        return CacheExtent(start: fields[0], length: fields[1], total: fields[2] < 0 ? nil : fields[2])
    }
}

/// Writes a download to a temporary file, which only becomes a cache entry once it is complete.
///
/// Not thread-safe: `DataSource` serializes access.
final class CacheWriter {
    
    static let temporaryExtension = "tmp"
    
    private let destination: URL
    private let temporary: URL
    private let start: Int
    private let total: Int?
    private let isWholeResource: Bool
    private let expectedLength: Int?
    private let onCommit: (Int) -> Void
    
    /// `nil` once the download has been committed or discarded.
    private var handle: FileHandle?
    private var received = 0
    
    init?(destination: URL, start: Int, total: Int?, isWholeResource: Bool, expectedLength: Int?, onCommit: @escaping (Int) -> Void) {
        self.destination = destination
        // Unique, so that simultaneous requests for the same bytes don't write to the same file.
        self.temporary = destination.appendingPathExtension("\(UUID().uuidString).\(Self.temporaryExtension)")
        self.start = start
        self.total = total
        self.isWholeResource = isWholeResource
        self.expectedLength = expectedLength
        self.onCommit = onCommit
        
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: temporary) else { return nil }
        self.handle = handle
    }
    
    deinit { discard() }
    
    /// Appends data, committing as soon as the last expected byte arrives. Players often
    /// disconnect at that moment, which must not throw away a finished download.
    func write(_ data: Data) {
        guard let handle = handle else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            return discard()
        }
        received += data.count
        if received == expectedLength { commit() }
    }
    
    /// Call when the download ends without an error.
    func finish() {
        if expectedLength == nil, received > 0 { commit() } else { discard() }
    }
    
    /// Deletes the temporary file. Does nothing if the download was already committed.
    func discard() {
        guard let handle = handle else { return }
        self.handle = nil
        try? handle.close()
        try? FileManager.default.removeItem(at: temporary)
    }
    
    private func commit() {
        let extent = CacheExtent(start: start, length: received, total: isWholeResource ? received : total)
        guard let handle = handle, extent.write(to: temporary) else { return discard() }
        guard rename(temporary.path, destination.path) == 0 else { return discard() }
        self.handle = nil
        try? handle.close()
        onCommit(received)
    }
}

import Foundation

/// Limits a master playlist to the qualities that can start without a connection.
///
/// The player picks a quality without knowing which ones are cached. Offline, it retries a missing
/// one for about 15 seconds before trying the next, and may never reach the cached one.
struct OfflinePlaylist {
    
    let storage: VideoCacheStorage
    
    /// - Returns: `master` without the qualities that aren't cached, or unchanged if none are.
    func keepingCachedQualities(in master: String, url: URL) -> String {
        let lines = master.components(separatedBy: .newlines)
        let audio = lines.filter { $0.hasPrefix("#EXT-X-MEDIA:") && Self.attribute("TYPE", in: $0) == "AUDIO" }
        
        /// Whether at least one track of a group can play. Tracks without a URI are part of the video.
        func isAudioCached(_ group: String) -> Bool {
            let tracks = audio.filter { Self.attribute("GROUP-ID", in: $0) == group }
            return tracks.isEmpty || tracks.contains { track in
                Self.attribute("URI", in: track).map { canStart($0, relativeTo: url) } ?? true
            }
        }
        
        var kept: [String] = []
        var hasCachedQuality = false
        var index = 0
        while index < lines.count {
            let line = lines[index]
            guard line.hasPrefix("#EXT-X-STREAM-INF:"),
                  let uriIndex = lines[(index + 1)...].firstIndex(where: { !$0.isEmpty && !$0.hasPrefix("#") }) else {
                kept.append(line)
                index += 1
                continue
            }
            if canStart(lines[uriIndex], relativeTo: url),
               Self.attribute("AUDIO", in: line).map(isAudioCached) ?? true {
                kept.append(contentsOf: lines[index...uriIndex])
                hasCachedQuality = true
            }
            index = uriIndex + 1
        }
        return hasCachedQuality ? kept.joined(separator: "\n") : master
    }
    
    /// Whether a media playlist, its first segment and everything that segment needs are cached.
    private func canStart(_ uri: String, relativeTo master: URL) -> Bool {
        guard let url = Self.resolve(uri, relativeTo: master),
              let data = storage.getCachedData(for: url.absoluteString),
              let playlist = String(data: data, encoding: .utf8) else { return false }
        
        func isCached(_ uri: String, _ byteRange: String?) -> Bool {
            guard let file = Self.resolve(uri, relativeTo: url) else { return false }
            return storage.cachedFiles(for: file.absoluteString, range: byteRange.flatMap(Self.parseRange)) != nil
        }
        
        var byteRange: String?
        for line in playlist.components(separatedBy: .newlines) {
            if line.hasPrefix("#EXT-X-MAP:") || line.hasPrefix("#EXT-X-KEY:") {
                if let uri = Self.attribute("URI", in: line),
                   !isCached(uri, Self.attribute("BYTERANGE", in: line)) { return false }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                byteRange = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
            } else if !line.isEmpty, !line.hasPrefix("#") {
                return isCached(line, byteRange)
            }
        }
        return false
    }
    
    /// Parses `<length>[@<offset>]`. Without an offset, the first range starts at 0.
    private static func parseRange(_ value: String) -> Range<Int>? {
        let parts = value.trimmingCharacters(in: .whitespaces).split(separator: "@").map { Int($0) }
        guard let length = parts.first ?? nil, length > 0,
              let start = parts.count > 1 ? parts[1] : 0, start >= 0, start <= Int.max - length else { return nil }
        return start..<(start + length)
    }
    
    private static func resolve(_ uri: String, relativeTo base: URL) -> URL? {
        URL(string: uri.trimmingCharacters(in: .whitespaces), relativeTo: base)?.absoluteURL
    }
    
    private static func attribute(_ name: String, in tag: String) -> String? {
        guard let match = tag.range(of: "[:,]\(name)=(\"[^\"]*\"|[^,]*)", options: .regularExpression) else { return nil }
        return tag[match].dropFirst(name.count + 2).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }
}

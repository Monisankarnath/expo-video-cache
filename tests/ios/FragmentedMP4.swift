import AVFoundation

/// Encodes a short clip into real HLS fragmented MP4 (init segment + media segments).
struct FragmentedMP4 {
    let initialization: Data
    let segments: [Data]
    static let segmentSeconds = 1

    /// The layout used by Apple's sample stream: one file, addressed by byte range.
    var singleFile: Data { segments.reduce(initialization, +) }

    func playlist(byteRange: Bool, implicitOffsets: Bool = false) -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:\(Self.segmentSeconds)",
                     "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-INDEPENDENT-SEGMENTS"]
        lines.append(byteRange ? "#EXT-X-MAP:URI=\"main.mp4\",BYTERANGE=\"\(initialization.count)@0\""
                               : "#EXT-X-MAP:URI=\"init.mp4\"")
        var offset = initialization.count
        for (index, segment) in segments.enumerated() {
            lines.append("#EXTINF:\(Self.segmentSeconds).0,")
            if byteRange {
                let at = implicitOffsets && index > 0 ? "" : "@\(offset)"
                lines.append("#EXT-X-BYTERANGE:\(segment.count)\(at)")
                offset += segment.count
            }
            lines.append(byteRange ? "main.mp4" : "seg\(index).m4s")
        }
        return (lines + ["#EXT-X-ENDLIST", ""]).joined(separator: "\n")
    }

    func respond(to request: OriginRequest, implicitOffsets: Bool = false) -> OriginResponse {
        switch request.path {
        case "master.m3u8":
            return .text("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=320x180\nmedia.m3u8\n")
        case "master-range.m3u8":
            return .text("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=320x180\nrange.m3u8\n")
        case "media.m3u8": return .text(playlist(byteRange: false))
        case "range.m3u8": return .text(playlist(byteRange: true, implicitOffsets: implicitOffsets))
        case "init.mp4": return .file(initialization, for: request)
        case "main.mp4": return .file(singleFile, for: request)
        default:
            guard let index = Int(request.path.dropFirst(3).dropLast(4)), segments.indices.contains(index) else {
                return .text("not found", status: 404)
            }
            return .file(segments[index], for: request)
        }
    }

    static func make(seconds: Int) async throws -> FragmentedMP4 {
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: Double(segmentSeconds), preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero
        let collector = Collector()
        writer.delegate = collector

        let fps: Int32 = 30
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: fps, AVVideoAverageBitRateKey: 400_000],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error! }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<(seconds * Int(fps)) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            let base = CVPixelBufferGetBaseAddress(buffer!)!.assumingMemoryBound(to: UInt8.self)
            for i in 0..<CVPixelBufferGetDataSize(buffer!) { base[i] = UInt8(truncatingIfNeeded: i / 97 + frame * 5) }
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        return FragmentedMP4(initialization: collector.initialization, segments: collector.segments)
    }

    private final class Collector: NSObject, AVAssetWriterDelegate {
        var initialization = Data()
        var segments: [Data] = []
        func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data, segmentType: AVAssetSegmentType) {
            if segmentType == .initialization { initialization = data } else { segments.append(data) }
        }
    }
}

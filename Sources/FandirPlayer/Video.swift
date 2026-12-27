import CFandir
import VideoToolbox

// A packet contains one access unit. Keep the parameter sets for format creation,
// and convert start codes to the four-byte big-endian lengths VideoToolbox accepts.
struct AnnexB {
    static func units(_ bytes: UnsafeBufferPointer<UInt8>) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start: Int?
        guard let base = bytes.baseAddress else { return [] }
        var cursor = 2
        while cursor < bytes.count,
              let hit = memchr(base + cursor, 1, bytes.count - cursor) {
            let i = UnsafeRawPointer(base).distance(to: hit)
            cursor = i + 1
            guard bytes[i - 1] == 0, bytes[i - 2] == 0 else { continue }
            var end = i - 2
            while end > 0 && bytes[end - 1] == 0 { end -= 1 }
            if let start, start < end { result.append(start..<end) }
            start = cursor
        }
        if let start, start < bytes.count { result.append(start..<bytes.count) }
        return result
    }

    // One copy per NAL into Core Media's own storage, with no intermediate
    // Data joining the picture, slice and supplemental units.
    static func pack(_ ranges: [Range<Int>], from bytes: UnsafeBufferPointer<UInt8>,
                     into destination: UnsafeMutableRawBufferPointer) {
        var offset = 0
        for range in ranges {
            let length = UInt32(range.count).bigEndian
            withUnsafeBytes(of: length) {
                UnsafeMutableRawBufferPointer(rebasing: destination[offset..<(offset + 4)]).copyMemory(from: $0)
            }
            offset += 4
            let target = UnsafeMutableRawBufferPointer(rebasing: destination[offset..<(offset + range.count)])
            target.copyMemory(from: UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(bytes)[range]))
            offset += range.count
        }
        assert(offset == destination.count)
    }
}

protocol PictureDecoder: AnyObject {
    var hardware: Bool { get }
    func decode(_ input: FPSample) throws -> [CMSampleBuffer]
    func drain() throws -> [CMSampleBuffer]
}

// Resolve a route once per stream. The reader always delivers compressed access
// units. Platforms may use a different backend without changing the demuxer.
final class Video {
    private var backend: PictureDecoder?
    private let live: Bool
    private let softwareAVC: Bool
    init(live: Bool = false, softwareAVC: Bool = false) {
        self.live = live
        self.softwareAVC = softwareAVC
    }
    var hardware: Bool { backend?.hardware ?? false }
    var deinterlacing: Bool { backend is FieldDecoder }

    func decode(_ input: FPSample) throws -> [CMSampleBuffer] {
        // The reader can resolve missing field order at the first keyframe
        // after earlier packets have only supplied parameter sets.
        if backend == nil || (input.kind == FP_H264 && input.interlaced != 0 &&
                              input.key_frame != 0 && !deinterlacing) {
            if input.kind == FP_H264 && (input.interlaced != 0 || softwareAVC) {
                backend = try FieldDecoder()
            } else {
                // The H.264 decoder reports the reorder delay. Without a trusted
                // depth (including parser-only HEVC), retain conservative ordering.
                let known = input.kind == FP_H264 && input.reorder_depth > 0
                let depth = live && known ? min(16, Int(input.reorder_depth)) : 6
                backend = NativeDecoder(depth: depth)
            }
        }
        return try backend?.decode(input) ?? []
    }

    func drain() throws -> [CMSampleBuffer] { try backend?.drain() ?? [] }
}

private final class NativeDecoder: PictureDecoder {
    private let depth: Int
    init(depth: Int) { self.depth = depth }
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameters: [Int: Data] = [:]
    private(set) var hardware = false
    private var pending: [CMSampleBuffer] = []
    private var pictures = PictureBuffers()
    private var hdrTransfer: String?

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    private func configure(hevc: Bool) throws {
        let ids = hevc ? [32, 33, 34] : [7, 8]
        let sets = ids.compactMap { parameters[$0] as NSData? }
        guard sets.count == ids.count else { throw PlayerError("Missing video parameter sets") }
        let sizes = sets.map(\.length)
        let pointers = sets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let result = withExtendedLifetime(sets) {
            hevc ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil,
                parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
            : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil,
                parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        }
        try check(result, "Describe video")
        guard let format else { throw PlayerError("Missing video format") }
        let preferences = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary
        // The display layer needs shareable surfaces, including with a software decoder.
        var attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        // Keep HDR material in 10-bit YUV. Never infer HDR from bit depth alone.
        if hevc, let transfer = CMFormatDescriptionGetExtension(format,
            extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
           transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String ||
           transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String {
            hdrTransfer = transfer
            attributes[kCVPixelBufferPixelFormatTypeKey] = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        }
        try check(VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
            decoderSpecification: preferences, imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &session), "Start decoder")
        if let session {
            var value: Unmanaged<CFTypeRef>?
            VTSessionCopyProperty(session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                  allocator: nil, valueOut: &value)
            hardware = (value?.takeRetainedValue() as? Bool) == true
        }
    }

    func decode(_ input: FPSample) throws -> [CMSampleBuffer] {
        let hevc = input.kind == FP_HEVC
        let bytes = UnsafeBufferPointer(start: input.data, count: Int(input.size))
        var ranges = AnnexB.units(bytes)
        var size = 0
        var picture = false
        try ranges.removeAll { range in
            let type = Int(hevc ? (bytes[range.lowerBound] >> 1) & 63 : bytes[range.lowerBound] & 31)
            if hevc ? (32...34).contains(type) : (7...8).contains(type) {
                let set = Data(bytes[range])
                if session != nil && parameters[type] != set { throw PlayerError("Video format changed") }
                parameters[type] = set
                return true
            }
            if hevc ? type < 32 : (1...5).contains(type) { picture = true }
            size += 4 + range.count
            return false
        }
        guard picture else { return [] }
        if session == nil {
            guard input.key_frame != 0 else { return [] }
            try configure(hevc: hevc)
        }
        guard let session, let format else { throw PlayerError("Missing decoder") }
        let encoded = try buffer(byteCount: size, format: format, pts: input.time,
                                 duration: input.duration, count: 1) {
            AnnexB.pack(ranges, from: bytes, into: $0)
        }
        // No async or temporal processing flags: the output handler finishes before return.
        final class Output: @unchecked Sendable {
            var image: CVImageBuffer?
            var status: OSStatus = 0
        }
        let output = Output()
        try check(VTDecompressionSessionDecodeFrame(session, sampleBuffer: encoded, flags: [],
            infoFlagsOut: nil) { status, _, image, _, _ in
                output.status = status
                output.image = image
            }, "Decode picture")
        try check(output.status, "Video output")
        guard let image = output.image else { throw PlayerError("Decoder returned no picture") }
        if let hdrTransfer {
            // Some hardware pools omit the transfer attachment. Preserve the
            // stream's VUI, including color matrix and primaries when present.
            CVBufferSetAttachment(image, kCVImageBufferTransferFunctionKey, hdrTransfer as CFString, .shouldPropagate)
            for key in [kCVImageBufferColorPrimariesKey, kCVImageBufferYCbCrMatrixKey] {
                if let value = CMFormatDescriptionGetExtension(format, extensionKey: key) {
                    CVBufferSetAttachment(image, key, value, .shouldPropagate)
                }
            }
        }
        let decoded = try pictures.make(image, pts: input.time, duration: input.duration)
        let index = pending.lastIndex { $0.presentationTimeStamp <= input.time }.map { $0 + 1 } ?? 0
        pending.insert(decoded, at: index)
        return pending.count > depth ? [pending.removeFirst()] : []
    }

    func drain() -> [CMSampleBuffer] {
        defer { pending.removeAll() }
        return pending
    }
}

import AVFoundation
import CFandir

struct PlayerError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func check(_ status: OSStatus, _ operation: String) throws {
    if status != noErr { throw PlayerError("\(operation) failed (\(status))") }
}

extension FPSample {
    var time: CMTime { CMTime(value: pts_us, timescale: 1_000_000) }
    var duration: CMTime { CMTime(value: duration_us, timescale: 1_000_000) }
}

// Allocate the final contiguous storage once. Producers fill it synchronously
// before borrowed reader or queue bytes go out of scope.
func buffer(byteCount: Int, format: CMFormatDescription,
            pts: CMTime, duration: CMTime, count: Int,
            fill: (UnsafeMutableRawBufferPointer) -> Void) throws -> CMSampleBuffer {
    guard count > 0, byteCount > 0, byteCount % count == 0 else { throw PlayerError("Invalid buffer size") }
    var block: CMBlockBuffer?
    try check(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
        blockLength: byteCount, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
        dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block), "Allocate sample")
    guard let block else { throw PlayerError("Missing data block") }
    var address: UnsafeMutablePointer<Int8>?
    var length = 0
    try check(CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &length,
        totalLengthOut: nil, dataPointerOut: &address), "Access sample")
    guard let address, length == byteCount else { throw PlayerError("Noncontiguous sample") }
    fill(UnsafeMutableRawBufferPointer(start: address, count: byteCount))
    var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var size = byteCount / count
    var sample: CMSampleBuffer?
    try check(CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
        sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
        sampleSizeArray: &size, sampleBufferOut: &sample), "Create sample")
    guard let sample else { throw PlayerError("Missing sample") }
    return sample
}

struct Stereo {
    private var format: CMAudioFormatDescription?
    mutating func make(_ input: FPSample) throws -> CMSampleBuffer {
        if format == nil || format?.audioStreamBasicDescription?.mSampleRate != Double(input.sample_rate) {
            var stream = AudioStreamBasicDescription(mSampleRate: Double(input.sample_rate),
                mFormatID: kAudioFormatLinearPCM, mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
                mBitsPerChannel: 16, mReserved: 0)
            try check(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &stream, layoutSize: 0,
                layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &format), "Describe PCM")
        }
        guard let format else { throw PlayerError("Missing audio format") }
        guard let data = input.data, input.size > 0, input.size % 4 == 0 else { throw PlayerError("Invalid PCM") }
        return try buffer(byteCount: Int(input.size), format: format,
                          pts: input.time, duration: CMTime(value: 1, timescale: input.sample_rate),
                          count: Int(input.size) / 4) {
            $0.copyMemory(from: UnsafeRawBufferPointer(start: data, count: Int(input.size)))
        }
    }
}

// Keep the description with the decoder. A pool can change attachments
// (including color space) between pictures of the same dimensions.
struct PictureBuffers {
    private var description: CMVideoFormatDescription?

    mutating func make(_ image: CVPixelBuffer, pts: CMTime, duration: CMTime) throws -> CMSampleBuffer {
        if description.map({ CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: image) }) != true {
            try check(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                formatDescriptionOut: &description), "Describe picture")
        }
        guard let description else { throw PlayerError("No pixel format") }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        try check(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image,
            formatDescription: description, sampleTiming: &timing, sampleBufferOut: &sample), "Prepare picture")
        guard let sample else { throw PlayerError("Missing picture") }
        return sample
    }
}

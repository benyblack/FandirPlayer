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
            fill: (UnsafeMutableRawBufferPointer) throws -> Void) throws -> CMSampleBuffer {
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
    try fill(UnsafeMutableRawBufferPointer(start: address, count: byteCount))
    var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var size = byteCount / count
    var sample: CMSampleBuffer?
    try check(CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
        sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
        sampleSizeArray: &size, sampleBufferOut: &sample), "Create sample")
    guard let sample else { throw PlayerError("Missing sample") }
    return sample
}

struct PCMBufferFactory {
    private var format: CMAudioFormatDescription?
    mutating func make(_ input: FPSample, outputChannels: Int? = nil,
                       dialogueBoost: Bool = false) throws -> CMSampleBuffer {
        guard input.channels == 2 || input.channels == 6, input.sample_rate > 0 else {
            throw PlayerError("Invalid PCM format")
        }
        let output = outputChannels ?? Int(input.channels)
        guard output == 2 || (output == 6 && input.channels == 6),
              let data = input.data, input.size > 0, input.size % (input.channels * 2) == 0 else {
            throw PlayerError("Invalid PCM or output layout")
        }
        let frames = Int(input.size / (input.channels * 2))
        let channels = UInt32(output)
        let stride = channels * 2
        let asbd = format?.audioStreamBasicDescription
        if asbd?.mSampleRate != Double(input.sample_rate) || asbd?.mChannelsPerFrame != channels {
            var stream = AudioStreamBasicDescription(mSampleRate: Double(input.sample_rate),
                mFormatID: kAudioFormatLinearPCM, mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: stride, mFramesPerPacket: 1, mBytesPerFrame: stride, mChannelsPerFrame: channels,
                mBitsPerChannel: 16, mReserved: 0)
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = channels == 6 ? kAudioChannelLayoutTag_MPEG_5_1_A : kAudioChannelLayoutTag_Stereo
            try check(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &stream,
                layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout, magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &format), "Describe PCM")
        }
        guard let format else { throw PlayerError("Missing audio format") }
        let bytes = frames * Int(stride)
        return try buffer(byteCount: bytes, format: format,
                          pts: input.time, duration: CMTime(value: 1, timescale: input.sample_rate),
                          count: frames) { destination in
            if input.channels == 6 {
                let written = fp_mix_51(data, input.size, destination.bindMemory(to: UInt8.self).baseAddress,
                                        Int32(bytes), Int32(output), dialogueBoost ? 1 : 0)
                guard written == bytes else { throw PlayerError("PCM mix failed") }
            } else {
                destination.copyMemory(from: UnsafeRawBufferPointer(start: data, count: bytes))
            }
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

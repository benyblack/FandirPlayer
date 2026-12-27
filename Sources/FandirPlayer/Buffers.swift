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

// Copy before the next fp_read invalidates the borrowed bytes.
func buffer(_ bytes: UnsafeRawBufferPointer, format: CMFormatDescription,
            pts: CMTime, duration: CMTime, count: Int) throws -> CMSampleBuffer {
    guard count > 0, let base = bytes.baseAddress else { throw PlayerError("Empty buffer") }
    var block: CMBlockBuffer?
    try check(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
        blockLength: bytes.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
        dataLength: bytes.count, flags: 0, blockBufferOut: &block), "Allocate sample")
    guard let block else { throw PlayerError("Missing data block") }
    try check(CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block,
        offsetIntoDestination: 0, dataLength: bytes.count), "Copy sample")
    var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var size = bytes.count / count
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
        return try buffer(UnsafeRawBufferPointer(start: input.data, count: Int(input.size)), format: format,
                          pts: input.time, duration: CMTime(value: 1, timescale: input.sample_rate),
                          count: Int(input.size) / 4)
    }
}

func pictureBuffer(_ image: CVPixelBuffer, pts: CMTime, duration: CMTime) throws -> CMSampleBuffer {
    var description: CMVideoFormatDescription?
    try check(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
        formatDescriptionOut: &description), "Describe picture")
    guard let description else { throw PlayerError("No pixel format") }
    var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    try check(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image,
        formatDescription: description, sampleTiming: &timing, sampleBufferOut: &sample), "Prepare picture")
    guard let sample else { throw PlayerError("Missing picture") }
    return sample
}

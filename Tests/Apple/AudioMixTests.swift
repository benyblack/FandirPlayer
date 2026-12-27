import AVFoundation
import CFandir
import XCTest
@testable import FandirPlayer

final class AudioMixTests: XCTestCase {
    // Exercise the final renderer buffers, including byte count and time base.
    private func render(_ input: [Int16], from: Int = 6, to: Int = 2,
                        boost: Bool = false) throws -> [Int16] {
        var pcm = PCMBufferFactory()
        return try input.withUnsafeBytes { bytes in
            var packet = FPSample()
            packet.kind = Int32(FP_PCM)
            packet.channels = Int32(from)
            packet.size = Int32(bytes.count)
            packet.data = bytes.bindMemory(to: UInt8.self).baseAddress
            packet.sample_rate = 48_000
            packet.pts_us = 125_000
            let sample = try pcm.make(packet, outputChannels: to, dialogueBoost: boost)
            let block = try XCTUnwrap(sample.dataBuffer)
            XCTAssertEqual(sample.numSamples, input.count / from)
            XCTAssertEqual(sample.presentationTimeStamp.seconds, 0.125)
            XCTAssertEqual(sample.formatDescription?.audioStreamBasicDescription?.mChannelsPerFrame, UInt32(to))
            XCTAssertEqual(block.dataLength, sample.numSamples * to * 2)
            var output = [Int16](repeating: 0, count: sample.numSamples * to)
            try output.withUnsafeMutableBytes { raw in
                try check(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count,
                                                     destination: raw.baseAddress!), "Read PCM")
            }
            return output
        }
    }

    func testChannelPlacementAndDialogue() throws {
        for channel in 0..<6 {
            var frame = [Int16](repeating: 0, count: 6)
            frame[channel] = 24_000
            let output = try render(frame)
            let boosted = try render(frame, boost: true)
            for pair in [output, boosted] {
                XCTAssertEqual(pair[0] > 0, [0, 2, 4].contains(channel))
                XCTAssertEqual(pair[1] > 0, [1, 2, 5].contains(channel))
            }
            if channel == 2 {
                XCTAssertEqual(output[0], output[1])
                XCTAssertEqual(boosted[0], boosted[1])
                XCTAssertGreaterThan(boosted[0], output[0])
            }
            XCTAssertEqual(try render(frame, to: 6), frame)
            frame[channel] = channel == 2 ? 24_000 : 12_000
            var source = frame
            source[channel] = 24_000
            XCTAssertEqual(try render(source, to: 6, boost: true), frame)
        }
        let speech: [Int16] = [0, 0, 24000, 0, 0, 0, 24000, 0, 0, 0, 0, 0]
        let normal = try render(speech)
        let boost = try render(speech, boost: true)
        XCTAssertEqual(Double(boost[0]) / Double(boost[2]), 2 * Double(normal[0]) / Double(normal[2]), accuracy: 0.001)
    }

    func testFullScaleStereoBypassAndInvalidPackets() throws {
        let peaks: [Int16] = [.max, .max, .min, .min]
        for boost in [false, true] {
            XCTAssertEqual(try render(Array(repeating: Int16.max, count: 6) + Array(repeating: Int16.min, count: 6),
                                      boost: boost), peaks)
            XCTAssertEqual(try render(peaks, from: 2, boost: boost), peaks)
        }
        XCTAssertThrowsError(try render(peaks, from: 2, to: 6))
        XCTAssertThrowsError(try render(peaks))
    }

    func testInPlaceAndroidMixMatchesAppleBuffers() throws {
        let source = (0..<600).map { Int16(truncatingIfNeeded: $0 * 27011) }
        for channels in [2, 6] {
            for boost in [false, true] {
                var inPlace = source
                let size = inPlace.withUnsafeMutableBytes { raw in
                    let p = raw.bindMemory(to: UInt8.self).baseAddress
                    XCTAssertEqual(fp_mix_51(p, Int32(raw.count), p, 1, Int32(channels), 0), -1)
                    return fp_mix_51(p, Int32(raw.count), p, Int32(raw.count), Int32(channels), boost ? 1 : 0)
                }
                XCTAssertEqual(Int(size), 100 * channels * 2)
                XCTAssertEqual(Array(inPlace.prefix(Int(size) / 2)), try render(source, to: channels, boost: boost))
            }
        }
    }

    @MainActor
    func testStereoRouteAndSurroundSelection() async throws {
        for (mode, capacity, expected) in [(AudioOutputMode.auto, 2, 2), (.surround, 2, 2),
                                           (.stereo, 6, 2), (.surround, 6, 6), (.auto, 6, 6)] {
            let player = FandirPlayer(muted: true, audioOutput: mode, dialogueBoost: true) { requested in
                min(requested, capacity)
            }
            player.start(media("../../.build/controls/eac3.mkv").standardizedFileURL)
            for _ in 0..<100 {
                if player.position > 0.25 && player.metrics.audioFrames > 0 { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(player.metrics.audioChannels, 6)
            XCTAssertEqual(player.metrics.outputChannels, expected)
            XCTAssertGreaterThan(player.position, 0.25)
            XCTAssertGreaterThan(player.metrics.audioFrames, 0)
            player.stop()
            await player.finishStopping()
        }
    }
}

import AVFoundation
import CFandir
import XCTest
@testable import FandirPlayer

final class DecodeTests: XCTestCase {
    func testStartCodes() {
        let bytes: [UInt8] = [0,0,0,1,7,9,0,0,1,8,0,0,3,1,0,0,1]
        XCTAssertEqual(bytes.withUnsafeBufferPointer(AnnexB.units), [4..<6, 9..<14])
    }

    func testAnnexBPackingAndBoundaries() {
        let cases: [([UInt8], [UInt8])] = [
            ([], []), ([0,0,1], []), ([0,1,1,0,1], []),
            ([0,0,0,1,0,0,1,5,1,1,0,0,3,1], [0,0,0,7,5,1,1,0,0,3,1]),
            ([0,0,1,6,0,0,0,0,1,1,2], [0,0,0,1,6,0,0,0,2,1,2]),
            ([0,0,1,5] + Array(repeating: 2, count: 256), [0,0,1,1,5] + Array(repeating: 2, count: 256))
        ]
        for (input, expected) in cases {
            input.withUnsafeBufferPointer { source in
                let ranges = AnnexB.units(source)
                var packed = [UInt8](repeating: 0, count: ranges.reduce(0) { $0 + 4 + $1.count })
                packed.withUnsafeMutableBytes { AnnexB.pack(ranges, from: source, into: $0) }
                XCTAssertEqual(packed, expected)
            }
        }
    }

    func testVideoFormatCacheTracksSurfaceChanges() throws {
        var pool = PictureBuffers()
        func make(_ width: Int) throws -> CMSampleBuffer {
            var image: CVPixelBuffer?
            let rc = CVPixelBufferCreate(nil, width, 16, kCVPixelFormatType_32BGRA, nil, &image)
            XCTAssertEqual(rc, kCVReturnSuccess)
            return try pool.make(XCTUnwrap(image), pts: .zero, duration: .zero)
        }
        let first = try XCTUnwrap(make(16).formatDescription)
        let second = try XCTUnwrap(make(16).formatDescription)
        XCTAssertTrue(first === second)
        let resized = try XCTUnwrap(make(32).formatDescription)
        XCTAssertEqual(resized.dimensions.width, 32)
    }

    func testDecodeMatrix() throws {
        for name in ["h264.ts", "hevc.ts", "h264.mkv", "hevc.mkv", "h264.mp4", "tff.ts", "bff.ts"] {
            try decode(name)
        }
    }

    private func decode(_ name: String) throws {
        let reader = try XCTUnwrap(fp_create())
        defer { fp_destroy(reader) }
        guard fp_open(reader, media(name).path) == 0 else {
            throw PlayerError(String(cString: fp_error(reader)))
        }
        let video = Video()
        var audio = PCMBufferFactory()
        var item = FPSample()
        var times: [CMTime] = []
        var audioEnd = CMTime.zero
        while true {
            let code = fp_read(reader, &item)
            if code < 0 { throw PlayerError(String(cString: fp_error(reader))) }
            if code == 0 { break }
            if item.kind == FP_PCM {
                let frame = try audio.make(item)
                audioEnd = frame.presentationTimeStamp + frame.duration
            } else {
                for frame in try video.decode(item) {
                    let image = try XCTUnwrap(frame.imageBuffer)
                    XCTAssertNotNil(CVPixelBufferGetIOSurface(image), "The display layer needs shareable images")
                    times.append(frame.presentationTimeStamp)
                }
            }
        }
        times += try video.drain().map(\.presentationTimeStamp)
        let fields = name.hasSuffix("ff.ts")
        XCTAssertEqual(video.deinterlacing, fields)
        XCTAssertEqual(times.count, fields ? 300 : 180)
        if fields {
            XCTAssertFalse(video.hardware)
            for (a,b) in zip(times, times.dropFirst()) {
                XCTAssertEqual((b-a).seconds, 0.020, accuracy: 0.001)
            }
        }
        XCTAssertEqual(times, times.sorted())
        XCTAssertEqual(audioEnd.seconds, 6, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(times.last).seconds, audioEnd.seconds, accuracy: 0.1)
        print("\(name): \(times.count) pictures, hardware=\(video.hardware), audio=\(audioEnd.seconds)s")
    }
}

func media(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Demo/Media/" + name)
}

extension DecodeTests {
    private func control(_ name: String) throws -> OpaquePointer {
        let path = media("../../.build/controls/" + name + ".mkv").standardizedFileURL.path
        let reader = try XCTUnwrap(fp_create())
        guard fp_open(reader, path) == 0 else {
            defer { fp_destroy(reader) }
            throw PlayerError(String(cString: fp_error(reader)))
        }
        return reader
    }

    func testSurroundAndStereoCompatibility() throws {
        var pcm = PCMBufferFactory()
        for codec in ["eac3", "truehd", "dca", "flac"] {
            for channels in [6, 2] {
                let reader = try control(codec)
                defer { fp_destroy(reader) }
                if channels == 6 { fp_enable_surround(reader) }
                var item = FPSample()
                var samples = 0
                var signal = Array(repeating: false, count: channels)
                while true {
                    let result = fp_read(reader, &item)
                    if result <= 0 {
                        XCTAssertEqual(result, 0, String(cString: fp_error(reader)))
                        break
                    }
                    guard item.kind == FP_PCM else { continue }
                    XCTAssertEqual(Int(item.channels), channels, codec)
                    let frame = try pcm.make(item)
                    XCTAssertEqual(frame.formatDescription?.audioStreamBasicDescription?.mChannelsPerFrame, UInt32(channels))
                    samples += frame.numSamples
                    let bytes = UnsafeBufferPointer(start: item.data, count: Int(item.size))
                    for i in bytes.indices where bytes[i] != 0 { signal[(i / 2) % channels] = true }
                }
                XCTAssertTrue(signal.allSatisfy { $0 }, codec)
                XCTAssertEqual(Double(samples)/48000, 2, accuracy: 0.06, codec)
            }
        }
    }

    func testHDRTransferSurvivesDecode() throws {
        for (name, transfer) in [("smpte2084", kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ),
                                 ("arib-std-b67", kCVImageBufferTransferFunction_ITU_R_2100_HLG)] {
            let reader = try control(name)
            defer { fp_destroy(reader) }
            var item = FPSample()
            let video = Video()
            var frames = 0
            while fp_read(reader, &item) > 0 {
                for sample in try video.decode(item) {
                    let image = try XCTUnwrap(sample.imageBuffer)
                    XCTAssertEqual(CVPixelBufferGetPixelFormatType(image), kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
                    XCTAssertEqual(CVBufferCopyAttachment(image, kCVImageBufferTransferFunctionKey, nil) as? String, transfer as String)
                    frames += 1
                }
            }
            XCTAssertGreaterThan(frames, 0)
        }
    }
}

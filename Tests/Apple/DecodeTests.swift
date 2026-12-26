import AVFoundation
import CFandir
import XCTest
@testable import FandirPlayer

final class DecodeTests: XCTestCase {
    func testStartCodes() {
        let bytes: [UInt8] = [0,0,0,1,7,9,0,0,1,8,0,0,3,1,0,0,1]
        XCTAssertEqual(bytes.withUnsafeBufferPointer(AnnexB.units), [4..<6, 9..<14])
    }

    func testDecodeMatrix() throws {
        for name in ["h264.ts", "hevc.ts", "h264.mkv", "hevc.mkv"] {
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
        var audio = Stereo()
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
            } else if let frame = try video.decode(item) {
                let image = try XCTUnwrap(frame.imageBuffer)
                XCTAssertNotNil(CVPixelBufferGetIOSurface(image), "The display layer needs shareable images")
                times.append(frame.presentationTimeStamp)
            }
        }
        times += video.drain().map(\.presentationTimeStamp)
        XCTAssertEqual(times.count, 180)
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

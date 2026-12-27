import CFandir
import XCTest
@testable import FandirPlayer

final class LiveTests: XCTestCase {
    func testRecoveryHasHysteresisAndBoundedTarget() {
        var policy = LivePolicy()
        let empty = LiveBuffer.Level(seconds: 0, full: false, empty: true, closed: false)
        XCTAssertFalse(policy.update(running: false, videoAhead: 0, input: empty))
        XCTAssertFalse(policy.update(running: true, videoAhead: 0.1, input: empty))
        for _ in 1...8 {
            XCTAssertTrue(policy.update(running: true, videoAhead: 0, input: empty))
            XCTAssertTrue(policy.update(running: true, videoAhead: 0,
                input: .init(seconds: 0.1, full: false, empty: false, closed: false)))
            XCTAssertFalse(policy.update(running: true, videoAhead: 0,
                input: .init(seconds: 1, full: false, empty: false, closed: false)))
        }
        XCTAssertEqual(policy.recoverySeconds, 0.90)
        XCTAssertEqual(policy.recoveries, 8)
        XCTAssertTrue(policy.update(running: true, videoAhead: 0, input: empty))
        XCTAssertFalse(policy.update(running: true, videoAhead: 0,
            input: .init(seconds: 0, full: true, empty: false, closed: false)))
        XCTAssertTrue(policy.update(running: true, videoAhead: 0, input: empty))
        XCTAssertFalse(policy.update(running: true, videoAhead: 0,
            input: .init(seconds: 0, full: false, empty: true, closed: true)))
    }

    func testWrappedQueueKeepsFIFOAndExactLevel() throws {
        let reader = try XCTUnwrap(fp_create())
        defer { fp_destroy(reader) }
        let queue = LiveBuffer(reader: reader)
        var produced = 0, consumed = 0
        for _ in 0..<6 {
            while produced - consumed < LivePolicy.maxPackets {
                var sample = FPSample()
                sample.size = 1
                sample.kind = Int32(FP_PCM)
                sample.pts_us = Int64(produced)
                let packet = try [UInt8(truncatingIfNeeded: produced)].withUnsafeBufferPointer {
                    sample.data = $0.baseAddress
                    return try OwnedSample(sample)
                }
                XCTAssertTrue(queue.push(packet))
                produced += 1
            }
            for i in 0..<173 {
                let read = try queue.next { level in
                    XCTAssertEqual(level.bytes, produced - consumed)
                    XCTAssertEqual(level.full, i == 0)
                    XCTAssertEqual(level.seconds, 0)
                    return false
                }
                guard case .packet(let packet) = read else { return XCTFail("Missing packet") }
                packet.withSample {
                    XCTAssertEqual($0.pts_us, Int64(consumed))
                    XCTAssertEqual($0.data[0], UInt8(truncatingIfNeeded: consumed))
                }
                consumed += 1
            }
        }
        queue.finish()
    }

    func testQueuePreservesBytesAndReleasesBlockedWriter() throws {
        let reader = try XCTUnwrap(fp_create())
        defer { fp_destroy(reader) }
        let queue = LiveBuffer(reader: reader)
        var sample = FPSample()
        sample.size = 3
        sample.duration_us = 500_000
        let packet = try [UInt8(4),5,6].withUnsafeBufferPointer { bytes in
            sample.data = bytes.baseAddress
            return try OwnedSample(sample)
        }
        for _ in 0..<3 { XCTAssertTrue(queue.push(packet)) }
        guard case .packet(let copy) = try queue.next(hold: { level in
            XCTAssertTrue(level.full)
            return false
        }) else { return XCTFail("No packet") }
        copy.withSample { XCTAssertEqual($0.data[2], 6) }
        XCTAssertTrue(queue.push(packet))
        let done = expectation(description: "Writer stops when cancelled")
        DispatchQueue.global().async {
            let item = try? [UInt8(0)].withUnsafeBufferPointer { bytes in
                var sample = FPSample()
                sample.data = bytes.baseAddress
                sample.size = 1
                return try OwnedSample(sample)
            }
            XCTAssertNotNil(item)
            if let item { XCTAssertFalse(queue.push(item)) }
            done.fulfill()
        }
        queue.finish()
        wait(for: [done], timeout: 1)
    }

    @MainActor
    func testInterruptedDelivery() async throws {
        guard let source = ProcessInfo.processInfo.environment["FP_TEST_INTERRUPTED"] else {
            throw XCTSkip("Scripts/test.sh starts the loopback fixture server")
        }
        let player = FandirPlayer(muted: true)
        defer { player.stop() }
        player.start(try XCTUnwrap(URL(string: source)), mode: .live, reconnectOnEOF: false)
        var heldAt: Double?
        var resumed = false
        for _ in 0..<260 {
            if player.isBuffering {
                if let heldAt {
                    XCTAssertEqual(player.position, heldAt, accuracy: 0.05)
                } else {
                    heldAt = player.position
                    XCTAssertEqual(player.position, 2, accuracy: 0.35)
                }
            } else if let heldAt, player.position > heldAt + 0.1 { resumed = true }
            if player.state == .ended { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.state, .ended)
        XCTAssertEqual(player.rebufferCount, 1)
        XCTAssertTrue(resumed)
        XCTAssertEqual(player.position, 6, accuracy: 0.15)
    }

    @MainActor
    func testLiveFieldPlaybackAndDrain() async throws {
        let player = FandirPlayer(muted: true)
        player.start(media("tff.ts"), mode: .live)
        for _ in 0..<180 {
            if player.state == .ended { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.state, .ended)
        XCTAssertTrue(player.deinterlacing)
        XCTAssertEqual(player.position, 6, accuracy: 0.2)
        XCTAssertFalse(player.isBuffering)
    }

    @MainActor
    func testLiveStopWhilePaused() async throws {
        let player = FandirPlayer(muted: true)
        player.start(media("h264.ts"), mode: .live)
        for _ in 0..<80 {
            if player.state == .playing { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.state, .playing)
        player.pause()
        let time = player.position
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(player.position, time, accuracy: 0.04)
        player.stop()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.state, .stopped)
    }
}

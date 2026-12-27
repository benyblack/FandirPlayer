import CFandir
import XCTest
@testable import FandirPlayer

final class ReliabilityTests: XCTestCase {
    func testBoundedRetryAndJitter() {
        XCTAssertEqual((0...4).map { fp_retry_ms(Int32($0)) }, [250, 500, 1000, -1, -1])
        var policy = FPBufferPolicy()
        fp_delivery(&policy, 600000, 100000, 1)
        XCTAssertEqual(policy.jitter_us, 0)
        fp_delivery(&policy, 600000, 100000, 0)
        XCTAssertEqual(fp_hold(&policy, 1, 0, 0, 1, 0, 0), 1)
        XCTAssertEqual(policy.target_us, 620000)
        XCTAssertEqual(fp_hold(&policy, 1, 0, 300000, 0, 0, 0), 1)
        XCTAssertEqual(fp_hold(&policy, 1, 0, 620000, 0, 0, 0), 0)
    }

    func testEpochsPreserveReordering() {
        var t = FPTimeline()
        let input: [Int64] = [0,80000,40000,120000,9000000,9040000,0,40000]
        XCTAssertEqual(input.map { fp_timeline(&t, $0, 40000) },
                       [0,80000,40000,120000,160000,200000,240000,280000])
        XCTAssertEqual(t.jumps, 2)
    }

    @MainActor
    func testTrackSwitchAndSeek() async throws {
        let p = FandirPlayer(muted: true)
        defer { p.stop() }
        p.start(media("tracks.mkv"))
        func started() async throws {
            for _ in 0..<80 {
                if p.state == .playing { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTFail("Did not resume, state \(p.state)")
        }
        try await started()
        let audio = p.tracks.filter { $0.kind == .audio }
        XCTAssertEqual(audio.map(\.language), ["eng", "fra"])
        let second = try XCTUnwrap(audio.last)
        p.selectAudio(second.id)
        try await started()
        XCTAssertEqual(p.audioTrack, second.id)
        p.selectSubtitle(try XCTUnwrap(p.tracks.last { $0.kind == .subtitle }).id)
        try await started()
        p.seek(to: 2)
        p.seek(to: 3.5)
        try await started()
        XCTAssertGreaterThanOrEqual(p.position, 3.49)
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertEqual(p.subtitle, "Second cue")
        XCTAssertGreaterThan(p.metrics.audioFrames, 0)
        p.stop()
        await p.finishStopping()
        XCTAssertEqual(p.state, .stopped)
    }

    @MainActor
    func testReconnectBudgetAndCancellation() async throws {
        guard let source = ProcessInfo.processInfo.environment["FP_TEST_FAILURE"] else {
            throw XCTSkip("Use Scripts/test.sh")
        }
        let url = try XCTUnwrap(URL(string: source))
        let p = FandirPlayer(muted: true)
        p.start(url, mode: .live)
        for _ in 0..<100 {
            if case .failed = p.state { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard case .failed = p.state else { return XCTFail("Retry loop did not finish") }
        XCTAssertEqual(p.metrics.retries, 3)
        let q = FandirPlayer(muted: true)
        q.start(url, mode: .live)
        for _ in 0..<50 {
            if q.state == .recovering { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(q.state, .recovering)
        q.stop()
        await q.finishStopping()
        XCTAssertEqual(q.state, .stopped)
    }

    @MainActor
    func testPredictionHandoffAndSingleSlotStop() async throws {
        let tuner = LiveTuner(allowSpareConnection: true, muted: true)
        let first = await tuner.tune(media("h264.ts"))
        await tuner.prepare(media("hevc.ts"))
        try await Task.sleep(for: .milliseconds(500))
        let second = await tuner.tune(media("hevc.ts"))
        XCTAssertEqual(first?.state, .stopped)
        XCTAssertEqual(second?.state, .playing)
        XCTAssertTrue(second === tuner.current)
        await tuner.stop()
        XCTAssertNil(tuner.current)
        XCTAssertEqual(second?.state, .stopped)
        let single = LiveTuner(muted: true)
        let a = await single.tune(media("h264.ts"))
        await single.prepare(media("hevc.ts"))
        let b = await single.tune(media("hevc.ts"))
        XCTAssertEqual(a?.state, .stopped)
        XCTAssertEqual(b?.state, .opening)
        await single.stop()
    }

    @MainActor
    func testInterlacedSegmentsStartOnFieldDecoder() async throws {
        guard let source = ProcessInfo.processInfo.environment["FP_TEST_FIELDS"] else {
            throw XCTSkip("Use Scripts/test.sh")
        }
        let player = FandirPlayer(muted: true)
        defer { player.stop() }
        player.start(try XCTUnwrap(URL(string: source)), mode: .live, reconnectOnEOF: false)
        for _ in 0..<120 {
            if player.state == .playing && player.position > 0.4 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.state, .playing)
        XCTAssertTrue(player.deinterlacing)
        XCTAssertEqual(player.metrics.retries, 0)
    }
}

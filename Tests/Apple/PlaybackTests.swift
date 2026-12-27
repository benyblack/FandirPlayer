import XCTest
import os
@testable import FandirPlayer

final class PlaybackTests: XCTestCase {
    @MainActor
    func testAudioPreparationPrecedesPlaybackAndUsesDecodedLayout() async throws {
        let url = media("../../.build/controls/eac3.mkv").standardizedFileURL
        for channels in [6, 2] {
            let requests = OSAllocatedUnfairLock(initialState: [Int]())
            let player = FandirPlayer(muted: true, surround: channels == 6) { count in
                XCTAssertFalse(Thread.isMainThread)
                requests.withLock { $0.append(count) }
            }
            player.start(url)
            for _ in 0..<120 {
                if player.state == .playing && player.position > 0.3 { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(requests.withLock { $0 }, [channels])
            XCTAssertEqual(player.metrics.audioChannels, channels)
            XCTAssertGreaterThan(player.position, 0.3)
            player.stop()
            await player.finishStopping()
        }
    }

    @MainActor
    func testStopDuringAudioPreparationCancelsEnqueue() async throws {
        let entered = OSAllocatedUnfairLock(initialState: false)
        let resume = DispatchSemaphore(value: 0)
        let player = FandirPlayer(muted: true) { _ in
            entered.withLock { $0 = true }
            XCTAssertEqual(resume.wait(timeout: .now() + 3), .success)
        }
        player.start(media("h264.ts"))
        for _ in 0..<100 {
            if entered.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(entered.withLock { $0 })
        player.stop()
        resume.signal()
        await player.finishStopping()
        XCTAssertEqual(player.state, .stopped)
        XCTAssertEqual(player.metrics.audioFrames, 0)
    }

    @MainActor
    func testPauseResumeAndFinish() async throws {
        let player = FandirPlayer(muted: true)
        player.start(media("h264.ts"))
        for _ in 0..<100 {
            if player.state == .playing && player.position > 0.3 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.state, .playing)
        XCTAssertGreaterThan(player.position, 0.2)
        player.pause()
        let paused = player.position
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(player.state, .paused)
        XCTAssertEqual(player.position, paused, accuracy: 0.03)
        player.play()
        for _ in 0..<150 {
            if player.state != .playing { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.state, .ended)
        XCTAssertEqual(player.position, 6, accuracy: 0.15)
    }

    @MainActor
    func testStopWhileOpening() async throws {
        let player = FandirPlayer(muted: true)
        player.start(media("hevc.mkv"))
        player.stop()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(player.state, .stopped)
    }

    @MainActor
    func testMissingInput() async throws {
        let player = FandirPlayer(muted: true)
        player.start(media("missing.ts"))
        for _ in 0..<50 {
            if case .failed = player.state { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Expected failure, got \(player.state)")
    }
}

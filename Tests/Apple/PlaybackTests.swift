import XCTest
@testable import FandirPlayer

final class PlaybackTests: XCTestCase {
    @MainActor
    func testAudioPreparationPrecedesPlaybackAndUsesDecodedLayout() async throws {
        let url = media("../../.build/controls/eac3.mkv").standardizedFileURL
        for channels in [6, 2] {
            var requests: [Int] = []
            let player = FandirPlayer(muted: true, surround: channels == 6) { requests.append($0) }
            player.start(url)
            for _ in 0..<120 {
                if player.state == .playing && player.position > 0.3 { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(requests, [channels])
            XCTAssertEqual(player.metrics.audioChannels, channels)
            XCTAssertGreaterThan(player.position, 0.3)
            player.stop()
            await player.finishStopping()
        }
    }

    @MainActor
    func testStopDuringAudioPreparationCancelsEnqueue() async throws {
        var current: FandirPlayer?
        let player = FandirPlayer(muted: true) { _ in current?.stop() }
        current = player
        player.start(media("h264.ts"))
        await player.finishStopping()
        XCTAssertEqual(player.state, .stopped)
        XCTAssertEqual(player.metrics.audioFrames, 0)
        current = nil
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

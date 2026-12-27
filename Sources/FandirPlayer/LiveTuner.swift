import Foundation

/// A host may opt into one extra live connection for an explicitly predicted
/// channel. Use the default single-connection mode for slot-limited accounts.
/// Prepared playback stays muted and advances with the live edge until promoted.
@MainActor
public final class LiveTuner {
    private let spareConnection: Bool
    private let muted: Bool
    private var prepared: (url: URL, player: FandirPlayer)?
    private var expiry: Task<Void, Never>?
    private var ticket = 0
    private var closing: Task<Void, Never>?
    public private(set) var current: FandirPlayer?

    public init(allowSpareConnection: Bool = false, muted: Bool = false) {
        spareConnection = allowSpareConnection
        self.muted = muted
    }

    private func retire(_ player: FandirPlayer?) {
        guard let player else { return }
        player.stop()
        let previous = closing
        closing = Task {
            await previous?.value
            await player.finishStopping()
        }
    }

    public func prepare(_ url: URL) async {
        guard spareConnection, prepared?.url != url else { return }
        ticket += 1
        let request = ticket
        discardPrediction()
        await closing?.value
        guard ticket == request, !Task.isCancelled else { return }
        let player = FandirPlayer(muted: true)
        prepared = (url, player)
        player.start(url, mode: .live)
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.discardPrediction()
        }
    }

    /// The caller attaches the returned player's display layer. Superseded
    /// requests return nil so a late completion cannot replace a newer tune.
    public func tune(_ url: URL) async -> FandirPlayer? {
        ticket += 1
        let request = ticket
        retire(current)
        current = nil
        if let prediction = prepared, prediction.url == url,
           [.opening, .playing, .buffering].contains(prediction.player.state) {
            expiry?.cancel()
            prepared = nil
            prediction.player.setMuted(muted)
            current = prediction.player
            return prediction.player
        }
        discardPrediction()
        await closing?.value
        guard request == ticket, !Task.isCancelled else { return nil }
        let player = FandirPlayer(muted: muted)
        current = player
        player.start(url, mode: .live)
        return player
    }

    private func discardPrediction() {
        expiry?.cancel()
        expiry = nil
        retire(prepared?.player)
        prepared = nil
    }

    public func stop() async {
        ticket += 1
        discardPrediction()
        retire(current)
        current = nil
        await closing?.value
    }
}

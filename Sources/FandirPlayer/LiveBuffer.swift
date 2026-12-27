import CFandir
import Foundation

/// Startup and recovery have different costs. Start on a short run of video,
/// then require more headroom after each underrun. A full input queue or EOF
/// must always be drainable, even with missing durations or a single track.
struct LivePolicy {
    static let maxBytes = 4 * 1024 * 1024
    static let maxPackets = 256
    static let maxVideoSeconds = 1.5
    static let prerollSeconds = 0.06
    static let maxAudioPreroll = 48
    private var policy = FPBufferPolicy()
    var recoveries: Int { Int(policy.holds) }
    var buffering: Bool { policy.holding != 0 }
    var recoverySeconds: Double { Double(policy.target_us) / 1e6 }

    // After decoding the first picture, store headroom as compressed
    // packets. HEVC has a deeper reorder queue and less playable lead.
    static func needsPreroll(hevc: Bool, elapsed: Double, input: LiveBuffer.Level) -> Bool {
        guard !input.closed, !input.full, elapsed < (hevc ? 0.35 : 0.12) else { return false }
        let base = hevc ? 0.26 : 0.20
        let extra = min(0.09, Double(input.jitter) / 1e6)
        return input.seconds < base + extra
    }

    mutating func update(running: Bool, videoAhead: Double, input: LiveBuffer.Level) -> Bool {
        policy.jitter_us = input.jitter
        policy.delivered_us = input.delivered
        let ahead = videoAhead.isFinite ? Int64(min(60, max(-60, videoAhead)) * 1e6) : 0
        return fp_hold(&policy, running ? 1 : 0, ahead, Int64(input.seconds * 1e6),
                       input.empty ? 1 : 0, input.full ? 1 : 0, input.closed ? 1 : 0) != 0
    }
}

/// fp_read lends its bytes only until the next call. Copy the compressed access
/// unit or PCM once at the worker boundary. No decoded video is retained here.
struct OwnedSample {
    private var metadata: FPSample
    private let bytes: Data
    var count: Int { bytes.count }
    var videoDuration: Double {
        metadata.kind == FP_PCM || metadata.kind == FP_TEXT ? 0 : Double(max(0, metadata.duration_us)) / 1_000_000
    }

    init(_ input: FPSample) throws {
        guard let data = input.data, input.size > 0, input.size <= LivePolicy.maxBytes else {
            throw PlayerError("Invalid live packet size")
        }
        metadata = input
        metadata.data = nil
        bytes = Data(bytes: data, count: Int(input.size))
    }

    func withSample(_ body: (FPSample) throws -> Void) rethrows {
        try bytes.withUnsafeBytes { raw in
            var value = metadata
            value.data = raw.bindMemory(to: UInt8.self).baseAddress
            try body(value)
        }
    }
}

/// The producer owns the reader between start() and finish(). The presentation
/// worker is the sole consumer. All queue state is protected by the condition.
final class LiveBuffer: @unchecked Sendable {
    struct Level {
        let seconds: Double
        let full, empty, closed: Bool
        var jitter: Int64 = 0
        var delivered: Int64 = 0
        var bytes = 0
        var corrupt = 0
        var jumps = 0
    }

    private let reader: OpaquePointer
    private let condition = NSCondition()
    private let group = DispatchGroup()
    // Single-producer/single-consumer ring. Clearing slots immediately
    // releases the payload, including when a channel goes idle.
    private var packets = [OwnedSample?](repeating: nil, count: LivePolicy.maxPackets)
    private var head = 0
    private var count = 0
    private var bytes = 0
    private var duration = 0.0
    private var blocked = false
    private var delivery = FPBufferPolicy()
    private var lastVideo = ProcessInfo.processInfo.systemUptime
    private var backpressure = false
    private var corrupt = 0
    private var jumps = 0
    private var closed = false
    private var cancelled = false
    private var failure: PlayerError?

    init(reader: OpaquePointer) { self.reader = reader }

    func start() {
        DispatchQueue.global(qos: .userInitiated).async(group: group) { [self] in
            var input = FPSample()
            do {
                while true {
                    let status = fp_read(reader, &input)
                    if status < 0 { throw PlayerError(String(cString: fp_error(reader))) }
                    if status == 0 { break }
                    guard push(try OwnedSample(input)) else { return }
                }
                close(nil)
            } catch {
                close(PlayerError(error.localizedDescription))
            }
        }
    }

    func finish() {
        fp_cancel(reader)
        condition.lock()
        cancelled = true
        condition.broadcast()
        condition.unlock()
        group.wait()
    }

    private var full: Bool {
        count == packets.count || duration >= LivePolicy.maxVideoSeconds
    }

    func push(_ sample: OwnedSample) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while !cancelled && (full || bytes + sample.count > LivePolicy.maxBytes) {
            blocked = true
            backpressure = true
            condition.broadcast()
            condition.wait()
        }
        blocked = false
        guard !cancelled else { return false }
        if sample.videoDuration > 0 {
            let now = ProcessInfo.processInfo.systemUptime
            fp_delivery(&delivery, Int64((now - lastVideo) * 1e6), Int64(sample.videoDuration * 1e6), backpressure ? 1 : 0)
            lastVideo = now
            backpressure = false
        }
        corrupt = Int(fp_corrupt_packets(reader))
        jumps = Int(fp_discontinuities(reader))
        packets[(head + count) % packets.count] = sample
        count += 1
        bytes += sample.count
        duration += sample.videoDuration
        condition.signal()
        return true
    }

    private func close(_ error: PlayerError?) {
        condition.lock()
        failure = error
        closed = true
        condition.broadcast()
        condition.unlock()
    }

    enum Read { case wait, end, packet(OwnedSample) }

    // Timed waits let the consumer check cancellation, playback position and
    // renderer health even if the network is blocked inside av_read_frame.
    func next(hold: (Level) -> Bool) throws -> Read {
        condition.lock()
        defer { condition.unlock() }
        let level = Level(seconds: duration, full: full || blocked, empty: count == 0, closed: closed,
                          jitter: delivery.jitter_us, delivered: delivery.delivered_us,
                          bytes: bytes, corrupt: corrupt, jumps: jumps)
        let holding = hold(level)
        if count == 0 && closed {
            if let failure { throw failure }
            return .end
        }
        if holding || count == 0 {
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.015))
            return .wait
        }
        guard let packet = packets[head] else { throw PlayerError("Missing live packet") }
        packets[head] = nil
        head = (head + 1) % packets.count
        count -= 1
        bytes -= packet.count
        duration = max(0, duration - packet.videoDuration)
        if blocked { condition.signal() }
        return .packet(packet)
    }
}

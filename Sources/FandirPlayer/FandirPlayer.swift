import AVFoundation
import CFandir
import Combine

/// One player per load. Attach displayLayer before starting, then stop before replacing it.
/// The host app owns audio session policy and background handling.
@MainActor
public final class FandirPlayer: ObservableObject {
    public enum Mode: Sendable { case onDemand, live }
    public enum State: Equatable, Sendable {
        case idle, opening, playing, paused, ended, stopped, failed(String)
    }

    @Published public private(set) var state: State = .idle
    @Published public private(set) var hardwareDecoding = false
    @Published public private(set) var deinterlacing = false
    @Published public private(set) var isBuffering = false
    @Published public private(set) var rebufferCount = 0
    public let displayLayer = AVSampleBufferDisplayLayer()
    private let pipeline: Pipeline
    public var position: TimeInterval { pipeline.clock.currentTime().seconds }

    public init(muted: Bool = false) {
        displayLayer.videoGravity = .resizeAspect
        pipeline = Pipeline(renderer: displayLayer.sampleBufferRenderer, muted: muted)
    }

    deinit { pipeline.cancel() }

    public func start(_ url: URL, mode: Mode = .onDemand) {
        guard state == .idle else { return }
        state = .opening
        let source = url.isFileURL ? url.path : url.absoluteString
        pipeline.start(source, live: mode == .live) { [weak self] event in
            guard let self, self.state != .stopped else { return }
            self.isBuffering = false
            switch event {
            case .started(let hardware, let fields):
                self.deinterlacing = fields
                self.hardwareDecoding = hardware
                self.state = .playing
            case .buffering(let waiting, let count):
                self.isBuffering = waiting
                self.rebufferCount = count
            case .finished: self.state = .ended
            case .failed(let reason): self.state = .failed(reason)
            }
        }
    }

    public func pause() {
        guard state == .playing else { return }
        pipeline.setPaused(true)
        state = .paused
    }

    public func play() {
        guard state == .paused else { return }
        pipeline.setPaused(false)
        state = .playing
    }

    public func stop() {
        pipeline.cancel()
        isBuffering = false
        state = .stopped
    }
}

// Decode and enqueue on the presentation worker. The lock protects cancellation, pause,
// and rate changes. Reader lifetime extends through the worker's last read.
private final class Pipeline: @unchecked Sendable {
    enum Event: Sendable { case started(Bool, Bool), buffering(Bool, Int), finished, failed(String) }
    typealias Listener = @MainActor @Sendable (Event) -> Void
    let clock = AVSampleBufferRenderSynchronizer()
    private let audio = AVSampleBufferAudioRenderer()
    private let screen: AVSampleBufferVideoRenderer
    private var reader: OpaquePointer?
    private let lock = NSLock()
    private var stopped = false
    private var paused = false
    private var running = false
    private var held = false
    private var live = false
    private var anchor: CMTime?
    private var videoEnd = CMTime.zero
    private var stagedAudio: [CMSampleBuffer] = []
    private var end = CMTime.zero
    private var videoCount = 0
    private var audioCount = 0
    private var decoder = Video()
    private var stereo = Stereo()

    init(renderer: AVSampleBufferVideoRenderer, muted: Bool) {
        screen = renderer
        audio.isMuted = muted
        clock.delaysRateChangeUntilHasSufficientMediaData = false
        clock.addRenderer(screen)
    }

    func cancel() {
        lock.withLock {
            stopped = true
            if let reader { fp_cancel(reader) }
            clock.rate = 0
        }
    }

    func setPaused(_ value: Bool) {
        lock.withLock {
            guard !stopped else { return }
            paused = value
            clock.rate = value || held ? 0 : 1
        }
    }

    func start(_ source: String, live: Bool, listener: @escaping Listener) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            self.live = live
            decoder = Video(live: live)
            do {
                try run(source, listener: listener)
                cancel()
                DispatchQueue.main.async { listener(.finished) }
            } catch {
                cancel()
                let reason = error.localizedDescription
                DispatchQueue.main.async { listener(.failed(reason)) }
            }
            audio.flush()
            screen.flush(removingDisplayedImage: false, completionHandler: nil)
        }
    }

    private func checkPlayback() throws {
        while true {
            let (cancelled, waiting) = lock.withLock { (stopped, paused) }
            if cancelled { throw CancellationError() }
            if !waiting { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        if screen.status == .failed { throw screen.error ?? PlayerError("Video renderer failed") }
        if audio.status == .failed { throw audio.error ?? PlayerError("Audio renderer failed") }
    }

    private func begin(_ listener: @escaping Listener) throws {
        guard !running else { return }
        try lock.withLock {
            if stopped { throw CancellationError() }
            running = true
            clock.setRate(1, time: anchor ?? .zero)
        }
        let hardware = decoder.hardware, fields = decoder.deinterlacing
        DispatchQueue.main.async { listener(.started(hardware, fields)) }
    }

    private func enqueue(_ frame: CMSampleBuffer, video: Bool, listener: @escaping Listener) throws {
        let pts = frame.presentationTimeStamp
        let duration = frame.duration.isNumeric ? frame.duration : .zero
        if live && anchor == nil {
            if !video {
                if stagedAudio.count == LivePolicy.maxAudioPreroll { stagedAudio.removeFirst() }
                stagedAudio.append(frame)
                return
            }
            // Join at the first displayable picture. A live source may have
            // seconds of undecodable material before the first random access point.
            anchor = pts
            clock.setRate(0, time: pts)
        }
        if let anchor, !video && pts + duration <= anchor { return }
        // Bound read-ahead and break preroll if either renderer fills first.
        while !(video ? screen.isReadyForMoreMediaData : audio.isReadyForMoreMediaData)
                || (running && pts.seconds > clock.currentTime().seconds + 0.75) {
            try checkPlayback()
            try begin(listener)
            Thread.sleep(forTimeInterval: 0.005)
        }
        if video {
            screen.enqueue(frame)
            videoCount += 1
            videoEnd = max(videoEnd, pts + duration)
            if live && videoCount == 1 {
                let staged = stagedAudio
                stagedAudio.removeAll()
                for sample in staged { try enqueue(sample, video: false, listener: listener) }
            }
        } else {
            audio.enqueue(frame)
            audioCount += 1
        }
        end = max(end, pts + duration)
        if let anchor {
            if (videoEnd - anchor).seconds >= LivePolicy.prerollSeconds || videoCount >= 4 {
                try begin(listener)
            }
        } else if videoCount >= 3 && (audioCount > 0 || videoCount >= 6) {
            try begin(listener)
        }
    }

    private func consume(_ input: FPSample, listener: @escaping Listener) throws {
        try autoreleasepool {
            if input.kind == FP_PCM {
                try enqueue(stereo.make(input), video: false, listener: listener)
            } else {
                for frame in try decoder.decode(input) {
                    try enqueue(frame, video: true, listener: listener)
                }
            }
        }
    }

    private func stream(_ buffer: LiveBuffer, listener: @escaping Listener) throws {
        var policy = LivePolicy()
        buffer.start()
        defer { buffer.finish() }
        while true {
            try checkPlayback()
            let ahead = (videoEnd - clock.currentTime()).seconds
            let read = try buffer.next { level in
                policy.update(running: running, videoAhead: ahead, input: level)
            }
            let waiting = policy.buffering
            if waiting != held {
                lock.withLock {
                    held = waiting
                    clock.rate = held || paused || stopped ? 0 : 1
                }
                let count = policy.recoveries
                DispatchQueue.main.async { listener(.buffering(waiting, count)) }
            }
            switch read {
            case .wait: continue
            case .end: return
            case .packet(let packet):
                try packet.withSample { try consume($0, listener: listener) }
            }
        }
    }

    private func run(_ source: String, listener: @escaping Listener) throws {
        guard let reader = fp_create() else { throw PlayerError("Cannot allocate reader") }
        defer {
            lock.withLock { self.reader = nil }
            fp_destroy(reader)
            decoder = Video() // Release the VT session even if the host retains a stopped player.
        }
        try lock.withLock {
            if stopped { throw CancellationError() }
            self.reader = reader
        }
        let status = live ? fp_open_live(reader, source) : fp_open(reader, source)
        guard status == 0 else { throw PlayerError(String(cString: fp_error(reader))) }
        if fp_has_audio(reader) != 0 { clock.addRenderer(audio) }
        if live {
            try stream(LiveBuffer(reader: reader), listener: listener)
        } else {
            var input = FPSample()
            while true {
                try checkPlayback()
                let result = fp_read(reader, &input)
                if result < 0 { throw PlayerError(String(cString: fp_error(reader))) }
                if result == 0 { break }
                try consume(input, listener: listener)
            }
        }
        for frame in try decoder.drain() { try enqueue(frame, video: true, listener: listener) }
        guard videoCount > 0 else { throw PlayerError("No decodable video frames") }
        try begin(listener)
        while clock.currentTime() < end {
            try checkPlayback()
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
}

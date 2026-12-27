import AVFoundation
import CFandir
import Combine

public enum AudioOutputMode: String, Sendable, CaseIterable {
    case auto, stereo, surround
}

public struct PlaybackMetrics: Sendable {
    public internal(set) var videoFrames = 0, lateFrames = 0, audioFrames = 0
    public internal(set) var retries = 0, holds = 0, jumps = 0, corruptPackets = 0
    public internal(set) var queueBytes = 0, peakQueueBytes = 0
    public internal(set) var queueSeconds = 0.0, recoveryTarget = 0.0
    public internal(set) var holdSeconds = 0.0, decodeSeconds = 0.0
    public internal(set) var audioEnd = 0.0, videoEnd = 0.0
    /// Decoded PCM and the mix actually enqueued, respectively.
    public internal(set) var audioChannels = 0
    public internal(set) var outputChannels = 0
    public internal(set) var openSeconds = 0.0
    public internal(set) var maxAudioGap = 0.0
}

public struct MediaTrack: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable { case audio, subtitle }
    public let id: Int
    public let kind: Kind
    public let language: String
}

private struct Selection: Sendable {
    var position = 0.0
    var audio: Int?
    var subtitle: Int?
}

/// One player per URL. The host owns the audio session and interruption policy.
@MainActor
public final class FandirPlayer: ObservableObject {
    public enum Mode: Sendable { case onDemand, live }
    public enum State: Equatable, Sendable {
        case idle, opening, playing, paused, buffering, recovering, seeking, ended, stopped, failed(String)
    }

    @Published public private(set) var state: State = .idle
    @Published public private(set) var hardwareDecoding = false
    @Published public private(set) var deinterlacing = false
    @Published public private(set) var tracks: [MediaTrack] = []
    @Published public private(set) var duration: Double?
    @Published public private(set) var audioTrack: Int?
    @Published public private(set) var subtitleTrack: Int?
    @Published public private(set) var subtitle: String?
    @Published public private(set) var isBuffering = false
    @Published public private(set) var rebufferCount = 0
    public let displayLayer = AVSampleBufferDisplayLayer()
    private let pipeline: Pipeline
    private var generation = 0
    private var live = false
    private var source = ""
    private var continuous = false
    private var wantsPause = false
    private var activeState: State = .idle
    public var position: TimeInterval { pipeline.clock.currentTime().seconds }
    public var metrics: PlaybackMetrics { pipeline.snapshot }

    /// The optional host callback runs on the serial playback worker before the first PCM
    /// buffer of each format. Configure the active audio route here, before
    /// the audio renderer starts driving the playback clock.
    public init(muted: Bool = false, surround: Bool = false,
                prepareAudioOutput: (@Sendable (Int) -> Void)? = nil) {
        displayLayer.videoGravity = .resizeAspect
        pipeline = Pipeline(renderer: displayLayer.sampleBufferRenderer, muted: muted, surround: surround,
                            dialogueBoost: false, prepareAudioOutput: prepareAudioOutput.map { prepare in
                                { @Sendable channels in prepare(channels); return channels }
                            })
    }

    /// The host resolves the requested channel count on the active route
    /// before rendering. Return 2 when 5.1 is unavailable. Without a host,
    /// Auto is conservative and Surround delegates hardware routing to the OS.
    public init(muted: Bool = false, audioOutput: AudioOutputMode, dialogueBoost: Bool = false,
                selectOutput: (@Sendable (Int) -> Int)? = nil) {
        displayLayer.videoGravity = .resizeAspect
        pipeline = Pipeline(renderer: displayLayer.sampleBufferRenderer, muted: muted, surround: true,
                            dialogueBoost: dialogueBoost) { decoded in
            let requested = audioOutput == .stereo ? 2 : decoded
            let selected = selectOutput?(requested) ?? (audioOutput == .surround ? requested : 2)
            return requested == 6 && selected == 6 ? 6 : 2
        }
    }

    deinit { pipeline.cancel() }

    public func start(_ url: URL, mode: Mode = .onDemand, reconnectOnEOF: Bool = true) {
        guard state == .idle else { return }
        source = url.isFileURL ? url.path : url.absoluteString
        live = mode == .live
        continuous = live && !url.isFileURL && reconnectOnEOF
        load(Selection(), state: .opening)
    }

    private func load(_ selection: Selection, state initial: State) {
        generation += 1
        let current = generation
        activeState = initial
        state = initial
        isBuffering = false
        subtitle = nil
        subtitleTrack = selection.subtitle
        pipeline.start(source, live: live, continuous: continuous, selection: selection,
                       generation: current, paused: wantsPause) { [weak self] event in
            guard let self, self.generation == current else { return }
            switch event {
            case .tracks(let tracks, let duration, let selected):
                self.tracks = tracks
                self.duration = duration
                self.audioTrack = selected
                return
            case .cue(let text): self.subtitle = text; return
            case .started(let hardware, let fields):
                self.deinterlacing = fields
                self.hardwareDecoding = hardware
                self.activeState = .playing
            case .buffering(let waiting, let count):
                self.rebufferCount = count
                self.activeState = waiting ? .buffering : .playing
            case .recovering:
                self.subtitle = nil
                self.activeState = .recovering
            case .finished:
                self.subtitle = nil
                self.activeState = .ended
            case .failed(let reason): self.activeState = .failed(reason)
            }
            self.isBuffering = self.activeState == .buffering || self.activeState == .recovering
            if case .failed = self.activeState { self.wantsPause = false }
            if self.activeState == .ended { self.wantsPause = false }
            self.state = self.wantsPause ? .paused : self.activeState
        }
    }

    private var loaded: Bool {
        switch state {
        case .playing, .buffering, .paused, .seeking, .ended: true
        default: false
        }
    }

    public func seek(to seconds: Double) {
        guard loaded, !live, seconds.isFinite, seconds >= 0, seconds < (duration ?? 1e9) else { return }
        load(Selection(position: seconds, audio: audioTrack, subtitle: subtitleTrack), state: .seeking)
    }

    public func selectAudio(_ id: Int) {
        guard loaded, tracks.contains(where: { $0.id == id && $0.kind == .audio }) else { return }
        load(Selection(position: live ? 0 : max(0, position), audio: id, subtitle: subtitleTrack), state: .seeking)
    }

    public func selectSubtitle(_ id: Int?) {
        guard loaded, id == nil || tracks.contains(where: { $0.id == id && $0.kind == .subtitle }) else { return }
        load(Selection(position: live ? 0 : max(0, position), audio: audioTrack, subtitle: id), state: .seeking)
    }

    public func setMuted(_ muted: Bool) { pipeline.setMuted(muted) }

    public func setRate(_ rate: Float) {
        guard !live, rate.isFinite, (0.5...2).contains(rate) else { return }
        pipeline.setRate(rate)
    }

    public func pause() {
        guard state == .playing || state == .buffering || state == .recovering else { return }
        wantsPause = true
        pipeline.setPaused(true)
        state = .paused
    }

    public func play() {
        guard wantsPause else { return }
        wantsPause = false
        pipeline.setPaused(false)
        state = activeState
    }

    public func stop() {
        generation += 1
        pipeline.cancel()
        isBuffering = false
        wantsPause = false
        subtitle = nil
        state = .stopped
    }

    public func finishStopping() async { await pipeline.join() }
}

// A serial worker owns decoder, clock setup, cues and sample queues. Commands
// invalidate an epoch under the lock and interrupt the reader, even during open.
// A replacement cannot touch the renderers until the old producer has joined.
private final class Pipeline: @unchecked Sendable {
    enum Event: Sendable {
        case started(Bool, Bool), buffering(Bool, Int), recovering, finished, failed(String)
        case tracks([MediaTrack], Double?, Int?), cue(String?)
    }
    typealias Listener = @MainActor @Sendable (Event) -> Void
    let clock = AVSampleBufferRenderSynchronizer()
    private let worker = DispatchQueue(label: "dev.fandir.playback", qos: .userInitiated)
    private let audio = AVSampleBufferAudioRenderer()
    private let screen: AVSampleBufferVideoRenderer
    private var reader: OpaquePointer?
    private let lock = NSLock()
    private var requested = 0, epoch = 0
    private var paused = false, running = false, held = false
    private var live = false, audioAttached = false
    private var anchor: CMTime?
    private var videoEnd = CMTime.zero, end = CMTime.zero
    private var stagedAudio: [CMSampleBuffer] = []
    private var videoCount = 0, audioCount = 0
    private var decoder = Video()
    private var hevc = false
    private let surround: Bool
    private let dialogueBoost: Bool
    private let prepareAudioOutput: (@Sendable (Int) -> Int)?
    private var preparedChannels = 0
    private var pcm = PCMBufferFactory()
    private var target = 0.0
    private var stats = PlaybackMetrics()
    private var published = PlaybackMetrics()
    private var canRetry = false
    private var softwareAVC = false
    private var speed: Float = 1
    private var startedAt = 0.0
    private var lastPictureTime = 0.0
    private var cues: [(start: Double, end: Double, text: String)] = []
    private var showing: String?
    private var callback: Listener?
    private var now: Double { CACurrentMediaTime() }
    var snapshot: PlaybackMetrics { lock.withLock { published } }

    init(renderer: AVSampleBufferVideoRenderer, muted: Bool, surround: Bool,
         dialogueBoost: Bool, prepareAudioOutput: (@Sendable (Int) -> Int)?) {
        self.dialogueBoost = dialogueBoost
        self.prepareAudioOutput = prepareAudioOutput
        self.surround = surround
        screen = renderer
        audio.isMuted = muted
        clock.delaysRateChangeUntilHasSufficientMediaData = false
        clock.addRenderer(screen)
    }

    func join() async {
        await withCheckedContinuation { continuation in worker.async { continuation.resume() } }
    }

    func cancel() {
        lock.withLock {
            requested = -1
            if let reader { fp_cancel(reader) }
            clock.rate = 0
        }
    }

    func setMuted(_ muted: Bool) { audio.isMuted = muted }

    func setRate(_ rate: Float) {
        lock.withLock {
            speed = rate
            if running && !held && !paused && requested == epoch { clock.rate = speed }
        }
    }

    func setPaused(_ value: Bool) {
        lock.withLock {
            paused = value
            clock.rate = value || held || !running || epoch != requested ? 0 : speed
        }
    }

    func start(_ source: String, live: Bool, continuous: Bool, selection: Selection, generation: Int,
               paused: Bool, listener: @escaping Listener) {
        lock.withLock {
            requested = generation
            self.paused = paused
            if let reader { fp_cancel(reader) }
            clock.rate = 0
        }
        worker.async { [self] in
            guard lock.withLock({ epoch = generation; return requested == epoch }) else { return }
            self.live = live
            callback = listener
            defer { callback = nil }
            var failures: Int32 = 0
            while lock.withLock({ requested == epoch }) {
                reset(selection.position)
                var failure: Error?
                do {
                    try run(source, selection: selection, listener: listener)
                    if continuous {
                        canRetry = true
                        throw PlayerError("Live connection closed")
                    }
                } catch { failure = error }
                lock.withLock { clock.rate = 0; running = false; held = false; published = stats }
                audio.flush()
                screen.flush(removingDisplayedImage: false, completionHandler: nil)
                guard lock.withLock({ requested == epoch }) else { return }
                guard let failure else {
                    DispatchQueue.main.async { listener(.finished) }
                    return
                }
                if startedAt > 0 && now - startedAt >= 30 && videoCount >= 100 { failures = 0 }
                let delay = fp_retry_ms(failures)
                guard live, source.first != "/", canRetry, delay >= 0 else {
                    let reason = failure.localizedDescription
                    DispatchQueue.main.async { listener(.failed(reason)) }
                    return
                }
                failures += 1
                stats.retries += 1
                lock.withLock { published = stats }
                DispatchQueue.main.async { listener(.recovering) }
                let until = now + Double(delay) / 1000
                while now < until {
                    if !lock.withLock({ requested == epoch }) { return }
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
        }
    }

    private func reset(_ seconds: Double) {
        target = seconds
        startedAt = 0
        lastPictureTime = now
        canRetry = false
        videoCount = 0
        audioCount = 0
        preparedChannels = 0
        end = .zero
        videoEnd = .zero
        stats.audioEnd = 0
        stats.videoEnd = 0
        anchor = nil
        stagedAudio.removeAll()
        cues.removeAll()
        showing = nil
        decoder = Video(live: live, softwareAVC: softwareAVC)
        pcm = PCMBufferFactory()
        clock.setRate(0, time: CMTime(seconds: seconds, preferredTimescale: 1_000_000))
    }

    private func checkPlayback() throws {
        let beforePause = now
        var waited = false
        while true {
            let (cancelled, waiting) = lock.withLock { (requested != epoch, paused && running) }
            if cancelled { throw CancellationError() }
            if !waiting { break }
            waited = true
            Thread.sleep(forTimeInterval: 0.02)
        }
        if waited { lastPictureTime += now - beforePause }
        if live && now - lastPictureTime > 12 {
            canRetry = true
            throw PlayerError("Video progress timeout")
        }
        if screen.status == .failed { throw screen.error ?? PlayerError("Video renderer failed") }
        if audio.status == .failed { throw audio.error ?? PlayerError("Audio renderer failed") }
        if !cues.isEmpty || showing != nil {
            let time = clock.currentTime().seconds
            cues.removeAll { $0.end <= time }
            let text = cues.last { $0.start <= time }?.text
            if text != showing, let callback {
                showing = text
                DispatchQueue.main.async { callback(.cue(text)) }
            }
        }
    }

    private func begin(_ listener: @escaping Listener) throws {
        guard !running else { return }
        try lock.withLock {
            if requested != epoch { throw CancellationError() }
            running = true
            startedAt = now
            clock.setRate(paused ? 0 : speed, time: anchor ?? CMTime(seconds: target, preferredTimescale: 1_000_000))
        }
        let hardware = decoder.hardware, fields = decoder.deinterlacing
        DispatchQueue.main.async { listener(.started(hardware, fields)) }
    }

    private func enqueue(_ frame: CMSampleBuffer, video: Bool, listener: @escaping Listener) throws {
        let pts = frame.presentationTimeStamp
        let duration = frame.duration.isNumeric ? frame.duration : .zero
        if target > 0 && (video ? pts.seconds < target : (pts + duration).seconds <= target) { return }
        if running && video && pts.seconds < clock.currentTime().seconds - 0.15 {
            stats.lateFrames += 1
            return
        }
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
        // Keep live headroom primarily in the compressed queue. Only tighten
        // the decoded lead when the other track has enough runway too.
        while true {
            let time = running ? clock.currentTime().seconds : 0
            let otherEnd = video ? stats.audioEnd : stats.videoEnd
            let enough = (video && !audioAttached) || otherEnd - time > 0.12
            let lead = live && enough ? 0.32 : 0.75
            let excess = running && time.isFinite ? pts.seconds - time - lead : 0
            let ready = video ? screen.isReadyForMoreMediaData : audio.isReadyForMoreMediaData
            if ready && excess <= 0 { break }
            try checkPlayback()
            if !live && running && pts.seconds - time > 30 {
                throw PlayerError("Source timestamp discontinuity")
            }
            try begin(listener)
            // A known future timestamp gives a deadline. Use short retries
            // only for renderer backpressure and cap delay for pause/stop.
            let delay = excess > 0 ? min(0.02, max(0.001, excess / Double(lock.withLock { speed }))) : 0.005
            Thread.sleep(forTimeInterval: delay)
        }
        if video {
            screen.enqueue(frame)
            videoCount += 1
            lastPictureTime = now
            stats.videoFrames += 1
            stats.videoEnd = (pts + duration).seconds
            lock.withLock { published = stats }
            videoEnd = max(videoEnd, pts + duration)
            if live && videoCount == 1 {
                let staged = stagedAudio
                stagedAudio.removeAll()
                for sample in staged { try enqueue(sample, video: false, listener: listener) }
            }
        } else {
            audio.enqueue(frame)
            audioCount += 1
            stats.audioFrames += frame.numSamples
            if stats.audioEnd > 0 {
                stats.maxAudioGap = max(stats.maxAudioGap, abs(pts.seconds - stats.audioEnd))
            }
            stats.audioEnd = (pts + duration).seconds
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

    private func prepareAudio(channels: Int) throws {
        guard preparedChannels != channels else { return }
        guard let prepareAudioOutput else {
            preparedChannels = channels
            stats.outputChannels = channels
            return
        }
        // A route change can take hundreds of milliseconds. Keep it off
        // the UI thread, outside the lock and before renderer attachment.
        guard lock.withLock({ requested == epoch }) else { throw CancellationError() }
        stats.outputChannels = prepareAudioOutput(channels)
        guard lock.withLock({ requested == epoch }) else { throw CancellationError() }
        preparedChannels = channels
        if !audioAttached {
            clock.addRenderer(audio)
            audioAttached = true
        }
    }

    private func consume(_ input: FPSample, listener: @escaping Listener) throws {
        try autoreleasepool {
            if input.kind == FP_TEXT {
                if cues.count < 64, let data = input.data {
                    let text = String(decoding: UnsafeBufferPointer(start: data, count: Int(input.size)), as: UTF8.self)
                    let start = input.time.seconds
                    cues.append((start, start + max(0.1, input.duration.seconds), text))
                }
            } else if input.kind == FP_PCM {
                try prepareAudio(channels: Int(input.channels))
                stats.audioChannels = Int(input.channels)
                let frame = try pcm.make(input, outputChannels: stats.outputChannels, dialogueBoost: dialogueBoost)
                try enqueue(frame, video: false, listener: listener)
            } else {
                let start = now
                hevc = input.kind == FP_HEVC
                let decoded: [CMSampleBuffer]
                do { decoded = try decoder.decode(input) }
                catch {
                    // A short HLS probe can miss field coding. On the next live
                    // attempt use the frame-aware AVC path for this session only.
                    if live && input.kind == FP_H264 && !decoder.deinterlacing { softwareAVC = true }
                    canRetry = live
                    throw error
                }
                stats.decodeSeconds += now - start
                for frame in decoded { try enqueue(frame, video: true, listener: listener) }
            }
        }
    }

    private func stream(_ buffer: LiveBuffer, listener: @escaping Listener) throws {
        var policy = LivePolicy()
        var since: Double?
        let previousJumps = stats.jumps, previousCorrupt = stats.corruptPackets
        buffer.start()
        defer {
            buffer.finish()
            if let since { stats.holdSeconds += now - since }
        }
        while true {
            try checkPlayback()
            let ahead = (videoEnd - clock.currentTime()).seconds
            let read = try buffer.next { level in
                stats.queueBytes = level.bytes
                stats.peakQueueBytes = max(stats.peakQueueBytes, level.bytes)
                stats.queueSeconds = level.seconds
                stats.jumps = previousJumps + level.jumps
                stats.corruptPackets = previousCorrupt + level.corrupt
                if !running && videoCount == 1 &&
                    LivePolicy.needsPreroll(hevc: hevc, elapsed: now - lastPictureTime, input: level) {
                    return true
                }
                return policy.update(running: running, videoAhead: ahead, input: level)
            }
            let waiting = policy.buffering
            if waiting || held { stats.recoveryTarget = policy.recoverySeconds }
            if waiting != held {
                if waiting {
                    stats.holds += 1
                    since = now
                } else if let start = since {
                    stats.holdSeconds += now - start
                    since = nil
                }
                lock.withLock {
                    held = waiting
                    published = stats
                    clock.rate = held || paused || requested != epoch ? 0 : speed
                }
                let count = stats.holds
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

    private func run(_ source: String, selection: Selection, listener: @escaping Listener) throws {
        guard let reader = fp_create() else { throw PlayerError("Cannot allocate reader") }
        defer {
            lock.withLock { self.reader = nil }
            canRetry = canRetry || fp_retryable(reader) != 0
            fp_destroy(reader)
            decoder = Video()
            stagedAudio.removeAll()
        }
        try lock.withLock {
            if requested != epoch { throw CancellationError() }
            self.reader = reader
        }
        if surround { fp_enable_surround(reader) }
        let opening = now
        let status = live ? fp_open_live(reader, source) : fp_open(reader, source)
        stats.openSeconds = now - opening
        guard status == 0 else { throw PlayerError(String(cString: fp_error(reader))) }
        let index = selection.audio.map(Int32.init) ?? fp_audio_index(reader)
        guard fp_select(reader, index, Int32(selection.subtitle ?? -1)) == 0 else {
            throw PlayerError(String(cString: fp_error(reader)))
        }
        let tracks: [MediaTrack] = (0..<fp_stream_count(reader)).compactMap { i in
            guard let language = fp_language(reader, i) else { return nil }
            return MediaTrack(id: Int(i), kind: fp_track_kind(reader, i) == FP_PCM ? .audio : .subtitle,
                              language: String(cString: language))
        }
        let duration = Double(fp_duration_us(reader)) / 1e6
        DispatchQueue.main.async { listener(.tracks(tracks, duration > 0 ? duration : nil, index < 0 ? nil : Int(index))) }
        if target > 0 && fp_seek(reader, Int64(target * 1e6)) < 0 {
            throw PlayerError(String(cString: fp_error(reader)))
        }
        if prepareAudioOutput == nil && !audioAttached && fp_has_audio(reader) != 0 {
            clock.addRenderer(audio)
            audioAttached = true
        }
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
        guard videoCount > 0 else {
            canRetry = live
            throw PlayerError("No decodable video frames")
        }
        try begin(listener)
        while clock.currentTime() < end {
            try checkPlayback()
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
}

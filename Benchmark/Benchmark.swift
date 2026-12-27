import UIKit
import AVFoundation
import CoreImage
import FandirPlayer
import TVVLCKit

enum Engine: String, Codable { case fandir, vlc, avplayer }
struct Trial: Decodable {
    let engine: Engine
    let url: URL
    let timeout: Double
    let watch: Double
    let live: Bool?
    let verifyMotion: Bool?
    let switches: Int?
    let channels: [URL]?
    let finite: Bool?
    let startAt: Double?
}

struct Result: Encodable {
    let schema = 2
    var status = "timeout"
    var initialRSSMiB = 0, peakRSSMiB = 0, finalRSSMiB = 0
    var cpuPercent: Double?
    var retries: Int?, jumps: Int?, corruptPackets: Int?, peakQueueBytes: Int?
    var holdMs: Int?, decodedVideo: Int?, lateFrames: Int?, decodeMs: Int?
    var pcmFrames: Int?, maxAudioGapMs: Int?, maxEnqueueSkewMs: Int?
    var switchMs: [Int]?
    var failures: Int?
    var warmup: String?
    var startAt: Double?
    var checkpoints: [Checkpoint] = []
    var appRevision = Bundle.main.object(forInfoDictionaryKey: "FPRevision") as? String
    var pixelCheck: Bool?
    var pictureMs: Int?
    var motionMs: Int?
    var clockMs: Int?
    var longestVideoGapMs = 0
    var longestClockGapMs = 0
    var gapMediaStartMs: Int?, gapMediaEndMs: Int?
    var gapEnqueuedFrames: Int?, gapSurfaceChanges: Int?
    var updates = 0
    var lastVideoMs: Int?
    var lastClockMs: Int?
    var observedMs = 0
    var hardware: Bool?
    var deinterlacing: Bool?
    var rebuffers: Int?
    var error: String?
}

struct Checkpoint: Encodable {
    let elapsedMs: Int, rssMiB: Int, updates: Int, rebuffers: Int
    let cpuPercent: Double
}

private func residentMiB() -> Int {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return status == KERN_SUCCESS ? Int(info.resident_size / 1048576) : 0
}

private func cpuSeconds() -> Double {
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
         + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
}

@main
final class App: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: session.role)
        config.delegateClass = Scene.self
        return config
    }
}

final class Scene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: scene)
        w.rootViewController = Bench()
        w.makeKeyAndVisible()
        window = w
        UIApplication.shared.isIdleTimerDisabled = true
    }
}

final class Bench: UIViewController {
    private var started = false
    private var fandir: FandirPlayer?
    private var av: AVPlayer?
    private var output: AVPlayerItemVideoOutput?
    private var vlc: VLCMediaPlayer?
    private var previous: CVPixelBuffer?
    private var surfaceChanges = 0
    private var pictures = 0
    private let titleLabel = UILabel()
    private let surface = UIView()

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        view.backgroundColor = .black
        surface.frame = view.bounds
        view.addSubview(surface)
        titleLabel.frame = CGRect(x: 70, y: 45, width: 1250, height: 66)
        titleLabel.textColor = .white
        titleLabel.backgroundColor = .black.withAlphaComponent(0.7)
        titleLabel.font = .monospacedSystemFont(ofSize: 28, weight: .medium)
        view.addSubview(titleLabel)
        Task { await run() }
    }

    private func run() async {
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let command = ProcessInfo.processInfo.arguments.contains("--device-trial")
        let input = (command ? FileManager.default.temporaryDirectory : cache).appendingPathComponent("trial.json")
        guard let data = try? Data(contentsOf: input),
              let trial = try? JSONDecoder().decode(Trial.self, from: data) else {
            titleLabel.text = "Run Scripts/benchmark.py to supply a trial."
            return
        }
        try? FileManager.default.removeItem(at: input)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        let result: Result
        if let n = trial.switches, n > 0, let channels = trial.channels, channels.count >= 2 {
            result = await switchChannels(trial, count: n, channels: channels)
        } else {
            result = await measure(trial)
        }
        // The host terminates the isolated process before starting the next trial.
        titleLabel.text = "  \(trial.engine.rawValue)   •   \(result.status)"
        if command, let data = try? JSONEncoder().encode(result) {
            let message = "\nFPRESULT:" + data.base64EncodedString() + "\n"
            FileHandle.standardOutput.write(Data(message.utf8))
            exit(0)
        }
        let file = cache.appendingPathComponent("result.json")
        try? JSONEncoder().encode(result).write(to: file, options: .atomic)
        av?.pause()
        fandir?.stop()
        vlc?.stop()
    }

    // Keep the process and window alive. Include teardown of the previous
    // session in switch latency. A failed tune is -1 and stays in the sample.
    private func switchChannels(_ trial: Trial, count: Int, channels: [URL]) async -> Result {
        var summary = Result()
        let start = CACurrentMediaTime(), cpu = cpuSeconds()
        summary.initialRSSMiB = residentMiB()
        var samples = [Int]()
        for i in 0...count {
            let at = CACurrentMediaTime()
            if let p = fandir {
                p.stop()
                await p.finishStopping()
                p.displayLayer.removeFromSuperlayer()
                fandir = nil
            }
            previous = nil
            lastPattern = nil
            let teardown = Int((CACurrentMediaTime() - at) * 1000)
            let channel = Trial(engine: .fandir, url: channels[i % channels.count], timeout: trial.timeout,
                                watch: trial.watch, live: true, verifyMotion: trial.verifyMotion,
                                switches: nil, channels: nil, finite: trial.finite, startAt: nil)
            let result = await measure(channel)
            if i == 0 { summary.pictureMs = result.pictureMs; summary.warmup = result.status }
            else { samples.append(result.status == "played" ? teardown + (result.pictureMs ?? 0) : -1) }
            summary.peakRSSMiB = max(summary.peakRSSMiB, result.peakRSSMiB)
            if i % 10 == 0 {
                summary.checkpoints.append(Checkpoint(elapsedMs: Int((CACurrentMediaTime() - start) * 1000),
                    rssMiB: residentMiB(), updates: i, rebuffers: result.rebuffers ?? 0, cpuPercent: result.cpuPercent ?? 0))
            }
        }
        summary.switchMs = samples
        summary.failures = samples.filter { $0 < 0 }.count
        summary.status = summary.failures == 0 && summary.warmup == "played" ? "played" : "failed"
        summary.finalRSSMiB = residentMiB()
        summary.observedMs = Int((CACurrentMediaTime() - start) * 1000)
        summary.cpuPercent = 100 * (cpuSeconds() - cpu) / (CACurrentMediaTime() - start)
        return summary
    }

    private func load(_ trial: Trial) {
        switch trial.engine {
        case .fandir:
            let p = FandirPlayer(muted: true)
            p.displayLayer.frame = surface.bounds
            surface.layer.addSublayer(p.displayLayer)
            fandir = p
            p.start(trial.url, mode: trial.live == true ? .live : .onDemand, reconnectOnEOF: trial.finite != true)
        case .avplayer:
            let item = AVPlayerItem(url: trial.url)
            let tap = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
            item.add(tap)
            output = tap
            let p = AVPlayer(playerItem: item)
            p.isMuted = true
            let layer = AVPlayerLayer(player: p)
            layer.frame = surface.bounds
            surface.layer.addSublayer(layer)
            av = p
            p.play()
        case .vlc:
            let p = VLCMediaPlayer()
            vlc = p
            p.drawable = surface
            let m = VLCMedia(url: trial.url)
            m.addOption(":network-caching=2000")
            p.media = m
            p.audio?.isMuted = true
            p.play()
        }
    }

    // tvOS may return a new CVPixelBuffer wrapper for a paused image.
    // Use sampled pixel changes for moving test patterns. This is deliberately
    // opt-in because a legitimate still scene can also have identical pixels.
    // No image or sample values leave this process.
    // Hardware surfaces can use a tiled or compressed layout. Core Image
    // converts those into a small, owned, linear raster before comparison.
    private lazy var sampler = CIContext(options: [.cacheIntermediates: false])
    private var lastPattern: [UInt8]?
    private func contentChanged(_ image: CVPixelBuffer) -> Bool {
        let input = CIImage(cvPixelBuffer: image)
        let size = input.extent.size
        guard size.width > 0, size.height > 0 else { return false }
        let scaled = input.transformed(by: CGAffineTransform(scaleX: 32 / size.width, y: 18 / size.height))
        var pattern = [UInt8](repeating: 0, count: 32 * 18 * 4)
        pattern.withUnsafeMutableBytes { raw in
            sampler.render(scaled, toBitmap: raw.baseAddress!, rowBytes: 32 * 4,
                           bounds: CGRect(x: 0, y: 0, width: 32, height: 18),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        }
        defer { lastPattern = pattern }
        return lastPattern != pattern
    }

    private func sample(verifyMotion: Bool) -> (picture: Bool, time: Double?, error: String?) {
        var image: CVPixelBuffer?
        var time: Double?
        if let p = fandir {
            if case .failed(let reason) = p.state {
                let allowed = ["Open input", "Read stream information", "Find video", "Expected H.264 or HEVC",
                               "Unsupported audio", "Decode audio", "Invalid audio frame", "Start decoder",
                               "Decode fields", "Deinterlace", "Missing video parameter sets", "Video format changed", "Decode picture",
                               "Video output", "Read stream", "No decodable video frames"]
                let stage = allowed.first { reason.hasPrefix($0) } ?? "playback failure"
                let code = reason.split(separator: "(").last.flatMap { Int($0.dropLast()) }
                return (false, nil, stage + (code.map { " (\($0))" } ?? ""))
            }
            image = p.displayLayer.sampleBufferRenderer.displayedPixelBuffer()
            time = p.position
        } else if let p = av, let item = p.currentItem, let output {
            if item.status == .failed || p.status == .failed {
                return (false, nil, "AV error \((item.error as NSError?)?.code ?? 0)")
            }
            let t = item.currentTime()
            if t.isNumeric && output.hasNewPixelBuffer(forItemTime: t) {
                image = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil)
            }
            time = t.seconds
        } else if let p = vlc {
            if p.state == .error { return (false, nil, "VLC error") }
            let count = Int(p.media?.statistics.displayedPictures ?? 0)
            let changed = count > pictures
            pictures = count
            let ms = p.time.intValue
            return (changed, ms >= 0 ? Double(ms) / 1000 : nil, nil)
        }
        guard let image else { return (false, time, nil) }
        let changed: Bool
        if let previous, let old = CVPixelBufferGetIOSurface(previous),
           let current = CVPixelBufferGetIOSurface(image) {
            changed = old.toOpaque() != current.toOpaque()
        } else {
            changed = previous !== image
        }
        previous = image
        if changed { surfaceChanges += 1 }
        return (verifyMotion ? contentChanged(image) : changed, time, nil)
    }

    private func measure(_ trial: Trial) async -> Result {
        var result = Result()
        let verifyMotion = trial.verifyMotion == true && trial.engine == .fandir
        if verifyMotion { result.pixelCheck = true }
        let start = CACurrentMediaTime()
        let cpu = cpuSeconds()
        result.initialRSSMiB = residentMiB()
        result.peakRSSMiB = result.initialRSSMiB
        var nextSample = 0, nextCheckpoint = 60000
        load(trial)
        if let position = trial.startAt, let p = fandir {
            result.startAt = position
            var requested = false
            while CACurrentMediaTime() - start < trial.timeout {
                if case .failed = p.state {
                    result.status = "failed"
                    result.error = "Seek failed"
                    return result
                }
                if p.state == .playing {
                    if !requested {
                        p.seek(to: position)
                        requested = true
                    } else if p.position >= position && p.position < position + 2 { break }
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            guard requested, p.state == .playing, p.position >= position, p.position < position + 2 else {
                result.error = "Seek not confirmed"
                return result
            }
        }
        var lastPicture: Int?
        var lastPictureTime: Double?
        var lastEnqueued = 0, lastSurface = 0
        var lastClock: Int?
        var lastTime: Double?
        var confirmed: Int?
        while true {
            try? await Task.sleep(nanoseconds: 50_000_000)
            let s = sample(verifyMotion: verifyMotion)
            let ms = Int((CACurrentMediaTime() - start) * 1000)
            result.observedMs = ms
            if ms >= nextSample {
                nextSample = ms + 500
                let rss = residentMiB()
                result.peakRSSMiB = max(result.peakRSSMiB, rss)
                if ms >= nextCheckpoint {
                    nextCheckpoint += 60000
                    result.checkpoints.append(Checkpoint(elapsedMs: ms, rssMiB: rss, updates: result.updates,
                        rebuffers: fandir?.rebufferCount ?? 0, cpuPercent: 100 * (cpuSeconds() - cpu) / (CACurrentMediaTime() - start)))
                }
                if let m = fandir?.metrics, m.audioEnd > 0, m.videoEnd > 0 {
                    result.maxEnqueueSkewMs = max(result.maxEnqueueSkewMs ?? 0, Int(abs(m.videoEnd - m.audioEnd) * 1000))
                }
            }
            if let error = s.error {
                result.status = "failed"
                result.error = error
                break
            }
            // Preserve the original stall threshold while distinguishing a
            // still scene from a stalled clock or an empty output queue.
            if let prev = lastPicture, ms - prev > result.longestVideoGapMs {
                result.longestVideoGapMs = ms - prev
                if verifyMotion, let start = lastPictureTime, let end = s.time,
                   start.isFinite, end.isFinite, abs(start) < 1e12, abs(end) < 1e12, let p = fandir {
                    result.gapMediaStartMs = Int(start * 1000)
                    result.gapMediaEndMs = Int(end * 1000)
                    result.gapEnqueuedFrames = p.metrics.videoFrames - lastEnqueued
                    result.gapSurfaceChanges = surfaceChanges - lastSurface
                }
            }
            if let prev = lastClock { result.longestClockGapMs = max(result.longestClockGapMs, ms - prev) }
            if s.picture {
                result.updates += 1
                lastPicture = ms
                lastPictureTime = s.time
                lastSurface = surfaceChanges
                lastEnqueued = fandir?.metrics.videoFrames ?? 0
                if result.pictureMs == nil { result.pictureMs = ms }
                if result.updates == 2 { result.motionMs = ms }
            }
            if let t = s.time, t.isFinite && t >= 0 {
                if let prev = lastTime, t > prev + 0.001 {
                    lastClock = ms
                    if result.clockMs == nil { result.clockMs = ms }
                }
                lastTime = t
            }
            titleLabel.text = "  Fandir Benchmark   /   \(trial.engine.rawValue)   •   \(ms) ms   •   \(result.updates) video updates"
            if confirmed == nil {
                if ms >= Int(trial.timeout * 1000) { break }
                if result.motionMs != nil && result.clockMs != nil { confirmed = ms }
            }
            if let confirmed, ms - confirmed >= Int(trial.watch * 1000) {
                result.status = max(result.longestVideoGapMs, result.longestClockGapMs) >= 1500 ? "stalled" : "played"
                break
            }
        }
        result.finalRSSMiB = residentMiB()
        result.peakRSSMiB = max(result.peakRSSMiB, result.finalRSSMiB)
        result.cpuPercent = 100 * (cpuSeconds() - cpu) / (CACurrentMediaTime() - start)
        result.lastVideoMs = lastPicture
        result.lastClockMs = lastClock
        if let p = fandir {
            let m = p.metrics
            result.retries = m.retries
            result.jumps = m.jumps
            result.corruptPackets = m.corruptPackets
            result.holdMs = Int(m.holdSeconds * 1000)
            result.decodedVideo = m.videoFrames + m.lateFrames
            result.lateFrames = m.lateFrames
            result.decodeMs = Int(m.decodeSeconds * 1000)
            result.pcmFrames = m.audioFrames
            result.maxAudioGapMs = Int(m.maxAudioGap * 1000)
            result.peakQueueBytes = m.peakQueueBytes
            result.hardware = p.hardwareDecoding
            result.deinterlacing = p.deinterlacing
            result.rebuffers = p.rebufferCount
        }
        return result
    }
}

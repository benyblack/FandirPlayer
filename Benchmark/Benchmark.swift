import UIKit
import AVFoundation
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
}

struct Result: Encodable {
    var status = "timeout"
    var appRevision = Bundle.main.object(forInfoDictionaryKey: "FPRevision") as? String
    var pixelCheck: Bool?
    var pictureMs: Int?
    var motionMs: Int?
    var clockMs: Int?
    var longestVideoGapMs = 0
    var longestClockGapMs = 0
    var updates = 0
    var lastVideoMs: Int?
    var lastClockMs: Int?
    var observedMs = 0
    var hardware: Bool?
    var deinterlacing: Bool?
    var rebuffers: Int?
    var error: String?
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
        let result = await measure(trial)
        // The host terminates the isolated process before starting the next trial.
        titleLabel.text = "  \(trial.engine.rawValue)   •   \(result.status)"
        if command, let data = try? JSONEncoder().encode(result) {
            print("FPRESULT:" + data.base64EncodedString())
            fflush(stdout)
            exit(0)
        }
        let file = cache.appendingPathComponent("result.json")
        try? JSONEncoder().encode(result).write(to: file, options: .atomic)
        av?.pause()
        fandir?.stop()
        vlc?.stop()
    }

    private func load(_ trial: Trial) {
        switch trial.engine {
        case .fandir:
            let p = FandirPlayer(muted: true)
            p.displayLayer.frame = surface.bounds
            surface.layer.addSublayer(p.displayLayer)
            fandir = p
            p.start(trial.url, mode: trial.live == true ? .live : .onDemand)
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
    private var lastPattern: [UInt8]?
    private func contentChanged(_ image: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let planar = CVPixelBufferIsPlanar(image)
        let base = planar ? CVPixelBufferGetBaseAddressOfPlane(image, 0) : CVPixelBufferGetBaseAddress(image)
        let pitch = planar ? CVPixelBufferGetBytesPerRowOfPlane(image, 0) : CVPixelBufferGetBytesPerRow(image)
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        let pixelBytes: Int
        switch CVPixelBufferGetPixelFormatType(image) {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: pixelBytes = 2
        case kCVPixelFormatType_32BGRA: pixelBytes = 4
        default: pixelBytes = 1
        }
        guard let base, pitch >= width * pixelBytes, width > 0, height > 0 else { return false }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var pattern = [UInt8]()
        pattern.reserveCapacity(32 * 18)
        for y in 0..<18 {
            let start = (2 * y + 1) * height / 36 * pitch
            for x in 0..<32 {
                let column = (2 * x + 1) * width / 64
                pattern.append(bytes[start + column * pixelBytes + (pixelBytes > 1 ? 1 : 0)])
            }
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
        if verifyMotion { return (contentChanged(image), time, nil) }
        let changed: Bool
        if let previous, let old = CVPixelBufferGetIOSurface(previous),
           let current = CVPixelBufferGetIOSurface(image) {
            changed = old.toOpaque() != current.toOpaque()
        } else {
            changed = previous !== image
        }
        previous = image
        return (changed, time, nil)
    }

    private func measure(_ trial: Trial) async -> Result {
        var result = Result()
        let verifyMotion = trial.verifyMotion == true && trial.engine == .fandir
        if verifyMotion { result.pixelCheck = true }
        let start = CACurrentMediaTime()
        load(trial)
        var lastPicture: Int?
        var lastClock: Int?
        var lastTime: Double?
        var confirmed: Int?
        while true {
            try? await Task.sleep(nanoseconds: 50_000_000)
            let s = sample(verifyMotion: verifyMotion)
            let ms = Int((CACurrentMediaTime() - start) * 1000)
            result.observedMs = ms
            if let error = s.error {
                result.status = "failed"
                result.error = error
                break
            }
            if let prev = lastPicture { result.longestVideoGapMs = max(result.longestVideoGapMs, ms - prev) }
            if let prev = lastClock { result.longestClockGapMs = max(result.longestClockGapMs, ms - prev) }
            if s.picture {
                result.updates += 1
                lastPicture = ms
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
        result.lastVideoMs = lastPicture
        result.lastClockMs = lastClock
        if let p = fandir, result.pictureMs != nil {
            result.hardware = p.hardwareDecoding
            result.deinterlacing = p.deinterlacing
            result.rebuffers = p.rebufferCount
        }
        return result
    }
}

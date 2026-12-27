import AVFoundation
import FandirPlayer
import SwiftUI

@main
struct Lab: App {
    var body: some Scene {
        WindowGroup { Library().preferredColorScheme(.dark) }
    }
}

private struct Clip: Identifiable {
    let id: String
    var codec: String { id.hasPrefix("hevc") ? "HEVC" : "H.264" }
    var format: String { id.hasSuffix("ts") ? "MPEG-TS / AAC" : "MKV / AC-3" }
    var url: URL { Bundle.main.resourceURL!.appending(path: "Media/\(id)") }
    static let all = ["h264.ts", "hevc.ts", "h264.mkv", "hevc.mkv"].map(Clip.init)
}

private struct Library: View {
    @State private var selected = Clip.all.first {
        ProcessInfo.processInfo.arguments.contains($0.id)
    } ?? Clip.all[0]
    @State private var load = UUID()
    private let accent = Color(red: 0.35, green: 0.91, blue: 0.8)

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width > proxy.size.height
            let layout = wide ? AnyLayout(HStackLayout(spacing: 32)) : AnyLayout(VStackLayout(spacing: 26))
            layout {
                Preview(clip: selected) { load = UUID() }
                    .id(load)
                VStack(alignment: .leading, spacing: 16) {
                    Label("Fandir Player", systemImage: "play.square.stack.fill")
                        .font(.title2.bold())
                    Text("TEST CLIPS").font(.caption.bold()).tracking(2).foregroundStyle(.secondary)
                    ForEach(Clip.all) { clip in
                        Button {
                            selected = clip
                            load = UUID()
                        } label: {
                            HStack {
                                Text(clip.codec).fontWeight(.semibold)
                                Spacer()
                                Text(clip.format).font(.caption.monospaced()).lineLimit(1).minimumScaleFactor(0.7)
                                Image(systemName: selected.id == clip.id ? "waveform" : "play.fill")
                                    .frame(width: 24)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                        .tint(selected.id == clip.id ? accent : .white)
                    }
                }
                .frame(width: wide ? min(550, proxy.size.width * 0.35) : nil)
            }
            .padding(wide ? 24 : 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(LinearGradient(colors: [Color(red: 0.06, green: 0.12, blue: 0.17), .black],
                                   startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea())
        .tint(accent)
    }
}

private struct Preview: View {
    let clip: Clip
    let replay: () -> Void
    @StateObject private var player = FandirPlayer(muted: ProcessInfo.processInfo.arguments.contains("--muted"))
    @Environment(\.scenePhase) private var phase

    private var status: String {
        switch player.state {
        case .idle, .opening: "Opening"
        case .playing: player.hardwareDecoding ? "Hardware" : "Software"
        case .paused: "Paused"
        case .buffering: "Buffering"
        case .recovering: "Reconnecting"
        case .seeking: "Seeking"
        case .ended: "Finished"
        case .stopped: "Stopped"
        case .failed(let reason): reason
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            Surface(layer: player.displayLayer)
                .aspectRatio(16/9, contentMode: .fit)
                .background(.black)
                .clipShape(RoundedRectangle(cornerRadius: 16))
            HStack {
                Button(action: toggle) {
                    Image(systemName: player.state == .playing ? "pause.fill" : "play.fill")
                        .frame(width: 32)
                }
                .buttonStyle(.borderedProminent)
                .disabled(player.state == .opening)
                TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                    Text(String(format: "%.1f s", player.position)).monospacedDigit()
                }
                Spacer()
                Text(status).foregroundStyle(.secondary)
            }
            .font(.callout)
        }
        .onAppear {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            player.start(clip.url)
        }
        .onDisappear { player.stop() }
        .onChange(of: phase) { _, value in if value == .background { player.pause() } }
        #if os(tvOS)
        .onPlayPauseCommand(perform: toggle)
        #endif
    }

    private func toggle() {
        switch player.state {
        case .playing: player.pause()
        case .paused: player.play()
        default: replay()
        }
    }
}

private struct Surface: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    func makeUIView(context: Context) -> Container {
        let view = Container()
        view.layer.addSublayer(layer)
        return view
    }
    func updateUIView(_ uiView: Container, context: Context) {}
    final class Container: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.sublayers?.first?.frame = bounds
            CATransaction.commit()
        }
    }
}

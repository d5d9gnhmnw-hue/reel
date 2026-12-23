import AppKit
import AVFoundation
import Foundation

/// `Reel --capture-test list`             → every camera, capture card and microphone with sizes and frame rates, and what the permission says
///                                         (never asks for it)
/// `Reel --capture-test fake [SECONDS]`   → runs the whole live path on synthetic frames (fake camera with sound): frames shown, dropped,
///                                         frames handed to a sink, the sound level, CPU
/// `Reel --capture-test camera|microphone [SECONDS]` → the same for the first real device, only when Reel already has permission
///                                         (it never shows the system question; run it from the installed app after allowing it once)
/// The screen needs the system picker, which a command cannot drive: it is reported as "needs the picker".
@MainActor
enum CaptureReport {
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--capture-test") else { return false }
        let what = i + 1 < args.count ? args[i + 1] : "list"
        let seconds = i + 2 < args.count ? Double(args[i + 2]) ?? 3 : 3
        switch what {
        case "list":
            print(listing(SystemLiveDeviceCatalog()), terminator: "")
            exit(0)
        case "fake":
            run(seconds: seconds) { FakeCaptureBackend(width: 1280, height: 720, frameRate: 30, withAudio: true, title: "Test Camera") }
        case "camera", "microphone":
            let catalog = SystemLiveDeviceCatalog()
            let kind: LiveSourceKind = what == "camera" ? .camera : .microphone
            let device = (kind == .camera ? catalog.cameras() : catalog.microphones()).first
            guard let device else { print("No \(what) found."); exit(0) }
            let access = catalog.access(for: kind)
            guard access == .allowed else {
                print("\(device.name): \(access == .notAsked ? "Reel has not been allowed to use \(kind.accessWord) yet. Open it once from File ▸ Open Other ▸ Capture Device… and answer the system question; this command never asks." : access.sentence(for: kind))")
                exit(0)
            }
            var request = LiveRequest(kind: kind, deviceID: device.id, monitorAudio: false, title: device.name)
            if kind == .camera, let choice = LiveFormatList.defaultChoice(for: device.formats) {
                request.width = choice.format.width; request.height = choice.format.height; request.frameRate = choice.rate
            }
            guard let backend = catalog.makeBackend(for: request) else { print("The device is gone."); exit(0) }
            run(seconds: seconds, request: request) { backend }
        case "screen":
            print("A screen or window is chosen in the system picker (File ▸ Open Other ▸ Capture Device… ▸ Screen or Window); a command cannot drive it.")
            exit(0)
        default:
            print("usage: --capture-test list | fake [S] | camera [S] | microphone [S] | screen")
            exit(2)
        }
        return true
    }

    static func listing(_ catalog: LiveDeviceCatalog) -> String {
        var out = ""
        func access(_ kind: LiveSourceKind) -> String {
            switch catalog.access(for: kind) {
            case .allowed: "allowed"
            case .notAsked: "not asked yet"
            case .denied: "denied"
            case .restricted: "restricted"
            }
        }
        let cameras = catalog.cameras()
        out += "Cameras and capture cards (\(cameras.count)) · permission: \(access(.camera))\n"
        for camera in cameras {
            out += "  \(camera.name)\(camera.isExternal ? " (external)" : "")\(camera.isBuiltIn ? " (built in)" : "") · id \(camera.id)\n"
            for format in camera.formats.prefix(8) {
                out += "    \(format.label): \(format.frameRates.map { LiveFormatList.rateLabel($0) }.joined(separator: ", "))\n"
            }
            if camera.formats.count > 8 { out += "    … \(camera.formats.count - 8) more sizes\n" }
        }
        let mics = catalog.microphones()
        out += "Microphones (\(mics.count)) · permission: \(access(.microphone))\n"
        for mic in mics { out += "  \(mic.name)\(mic.isExternal ? " (external)" : "")\(mic.isBuiltIn ? " (built in)" : "") · id \(mic.id)\n" }
        out += "Screen recording · permission: \(access(.screen)) (a screen or window is chosen in the system picker)\n"
        return out
    }

    /// A sink that only counts, standing in for Stream to Network or Record.
    final class CountingSink: LiveFrameSink, @unchecked Sendable {
        private let lock = NSLock()
        private var _video = 0, _audio = 0
        var counts: (video: Int, audio: Int) { lock.withLock { (_video, _audio) } }
        func liveSource(didOutputVideo sample: CMSampleBuffer) { lock.withLock { _video += 1 } }
        func liveSource(didOutputAudio sample: CMSampleBuffer) { lock.withLock { _audio += 1 } }
    }

    private static func run(seconds: Double, request: LiveRequest? = nil, backend: @escaping () -> LiveCaptureBackend) {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let request = request ?? LiveRequest(kind: .camera, title: "Test Camera")
        let sink = CountingSink()
        model.startLive(backend: backend(), request: request)
        model.liveEngine?.addSink(sink)
        let monitor = SystemMonitor()
        let started = Date()
        var ticks = 0
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
            MainActor.assumeIsolated {
                ticks += 1
                if ticks == 2 { _ = monitor.sample() }
                let elapsed = Date().timeIntervalSince(started)
                if let stats = model.liveEngine?.statistics(), let live = stats.live {
                    print(String(format: "t+%.1fs status=%@ playing=%@ delivered=%@ dropped=%d fps=%@ sink=%d/%d", elapsed, "\(model.status)", model.isPlaying ? "yes" : "no",
                                 stats.framesDelivered.map(String.init) ?? "-", live.droppedFrames, stats.deliveryRate.map { String(format: "%.1f", $0) } ?? "-", sink.counts.video, sink.counts.audio))
                } else { print(String(format: "t+%.1fs status=%@", elapsed, "\(model.status)")) }
                if elapsed >= seconds {
                    timer.invalidate()
                    let cpu = monitor.sample().processCPU
                    if let engine = model.liveEngine {
                        let stats = engine.statistics()
                        print("device: \(stats.live?.deviceText ?? "-")")
                        print("format: \(stats.live?.format ?? "-")")
                        print("decoder: \(engine.decoderDescription)")
                        print("frames: \(StatisticsOverlay.framesSummary(stats) ?? "-")")
                        print("audio: \(stats.audioCodec ?? "none") · \(stats.audioPath ?? "")")
                        print("sink received: \(sink.counts.video) frames, \(sink.counts.audio) sound buffers")
                        print(String(format: "process CPU: %.0f%% of one core", cpu))
                        print("status: \(model.status)")
                    } else {
                        print("no live engine: \(model.status)")
                    }
                    model.shutdown()
                    exit(0)
                }
            }
        }
    }
}

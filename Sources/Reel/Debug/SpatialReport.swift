import AppKit
import Darwin
import Foundation

/// `Reel --spatial-report FILE [SECONDS] [--extended]`: plays a spatial video (MV-HEVC) in a real window and goes through every 3D mode of Video ▸ Projection,
/// printing for each one the engine, the decoder, how many pictures were drawn a second, the GPU time of a drawing, how many left and right pairs
/// the decoder handed out a second, and the process's CPU and wakeups. A last line pauses on the right eye and counts wakeups, which must stay
/// as low as a paused flat video's.
@MainActor
enum SpatialReport {
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--spatial-report"), i + 1 < args.count else { return false }
        let url = URL(fileURLWithPath: args[i + 1])
        let seconds = i + 2 < args.count ? Double(args[i + 2]) ?? 3 : 3  // a flag in this position falls back to 3
        if args.contains("--extended") { Preferences.shared.engineMode = .extended }
        run(url, seconds: seconds)
        return true
    }

    private static func usage() -> (cpu: Double, wakeups: UInt64) {
        var info = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        guard ok == 0 else { return (0, 0) }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let ns = Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom)
        return (ns / 1e9, info.ri_pkg_idle_wkups + info.ri_interrupt_wkups)
    }

    private static func run(_ url: URL, seconds: Double) {
        NSApp.setActivationPolicy(.regular)
        Task { @MainActor in
            let controller = WindowManager.shared.newWindow()
            controller.window?.makeKeyAndOrderFront(nil)
            let model = controller.model
            model.volume = 0
            // The clip is short and the report runs far longer: it loops, and the folder's next file never takes its place (a fixture folder has many).
            model.preferences.queueNextEpisodes = false
            model.loopEnabled = true
            model.open(url, autoplay: true)
            for _ in 0..<150 where model.status != .ready { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .seconds(1.5))
            guard model.status == .ready else { print("spatial: the file did not open"); exit(1) }
            let projection = model.projection
            print("file: \(url.lastPathComponent) · engine \(model.engineKind.map { "\($0)" } ?? "-") · decoder \(model.engine?.decoderDescription ?? "-")")
            print("detected: \(projection.hasTwoViews ? "two views (MV-HEVC)" : "one view") · \(projection.detection.source ?? "no tag")")
            guard projection.hasTwoViews else { print("spatial: this file has only one view"); exit(0) }
            let modes: [(String, StereoView, Bool)] = [("Left Eye (system player, nothing extra)", .leftEye, false), ("Right Eye", .rightEye, false),
                                                        ("Left Eye, eyes swapped", .leftEye, true), ("Side by Side", .sideBySide, false),
                                                        ("Top and Bottom", .topBottom, false), ("Red/Cyan Glasses", .anaglyphRedCyan, false),
                                                        ("Green/Magenta Glasses", .anaglyphGreenMagenta, false)]
            @MainActor func line(_ name: String) async {
                try? await Task.sleep(for: .seconds(1.2))
                let a = usage(), t0 = Date()
                try? await Task.sleep(for: .seconds(seconds))
                let b = usage(), dt = Date().timeIntervalSince(t0)
                let rows = Dictionary(projection.statisticsRows.map { ($0.label, $0.value) }, uniquingKeysWith: { _, last in last })
                print(String(format: "%@ · CPU %.1f%% of one core · %.0f wakeups/s · %@ · %@", name.padding(toLength: 40, withPad: " ", startingAt: 0), (b.cpu - a.cpu) / dt * 100,
                             Double(b.wakeups - a.wakeups) / dt, rows["Projection GPU"] ?? "no renderer", rows["Spatial video"] ?? "-"))
            }
            for (name, view, swap) in modes {
                projection.choose(view: view)
                if projection.setup.swapEyes != swap { projection.toggleSwapEyes() }
                await line(name)
            }
            projection.choose(view: .rightEye)
            if projection.setup.swapEyes { projection.toggleSwapEyes() }
            model.pause()
            try? await Task.sleep(for: .seconds(1.5))
            await line("Right Eye, paused")
            projection.useDetected()
            model.shutdown()
            exit(0)
        }
    }
}

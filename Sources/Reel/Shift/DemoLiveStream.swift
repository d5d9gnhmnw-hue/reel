#if DEBUG
import Foundation

/// A generated "live" stream on 127.0.0.1 for the debug reports (never in a release build): an MPEG-TS made by the Homebrew ffmpeg CLI, served with no length at real speed.
enum DemoLiveStream {
    static func start(seconds: Int = 40) -> (url: URL, stop: () -> Void)? {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else { return nil }
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-demo-live-\(getpid()).ts")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                       "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-keyint_min", "25", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "64k",
                       "-t", "\(seconds)", "-f", "mpegts", file.path]
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        guard let data = try? Data(contentsOf: file), !data.isEmpty, let server = try? StubServer() else { return nil }
        try? FileManager.default.removeItem(at: file)
        var behavior = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        behavior.unknownLength = true
        behavior.chunk = 9400
        behavior.pace = 9400 / (Double(data.count) / Double(seconds))
        server.serve("/live.ts", data: data, behavior)
        return (server.base("/live.ts"), { server.stop() })
    }
}
#endif

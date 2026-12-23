import AppKit
import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// `Reel --hardware-report [DIR] [--only TEXT] [--sizes 1080,2160] [--seconds N]` generates a short sample of every codec and
/// profile Reel can open (with the Homebrew ffmpeg command, nothing downloaded), plays each one in its own process, and prints a
/// table: which engine, where the pictures were decoded (VideoToolbox hardware, VideoToolbox software, or FFmpeg software),
/// whether the pictures stayed in the decoder's own buffers (zero copy) or were copied, and what it cost (CPU as a percentage of
/// one core, GPU, dropped and late frames, whether it kept real time) at 1080p and 4K.
///
/// "VideoToolbox hardware" is not taken from the decoder's own word. A separate probe asks VideoToolbox for a session that
/// REQUIRES the hardware decoder for the file's real format description; the answer is printed next to what the player did.
/// The child is `Reel --hardware-one FILE`.
@MainActor
enum HardwareReport {
    struct Sample {
        var id: String
        var label: String
        var ext: String
        var video: [String]
        /// Why no sample can be made on this Mac (no encoder in the installed ffmpeg), nil when it can.
        var cannotMake: String?
        var vtFourCC: String?
    }

    /// Everything Reel can open that the installed ffmpeg can also make. The first two lines of arguments are the encoder and pixel format.
    nonisolated static let samples: [Sample] = {
        func x264(_ fmt: String) -> [String] { ["-c:v", "libx264", "-preset", "ultrafast", "-crf", "20", "-g", "48", "-pix_fmt", fmt] }
        func x265(_ fmt: String) -> [String] { ["-c:v", "libx265", "-preset", "ultrafast", "-crf", "22", "-g", "48", "-x265-params", "log-level=none:pools=4", "-pix_fmt", fmt, "-tag:v", "hvc1"] }
        func prores(_ profile: Int, _ fmt: String) -> [String] { ["-c:v", "prores_ks", "-profile:v", "\(profile)", "-pix_fmt", fmt, "-vendor", "apl0"] }
        func vp9(_ fmt: String, profile: Int) -> [String] { ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-row-mt", "1", "-crf", "30", "-b:v", "0", "-g", "48", "-profile:v", "\(profile)", "-pix_fmt", fmt] }
        return [
            Sample(id: "h264-8-420", label: "H.264 High 8-bit 4:2:0", ext: "mp4", video: x264("yuv420p"), vtFourCC: "avc1"),
            Sample(id: "h264-10-420", label: "H.264 High 10 10-bit 4:2:0", ext: "mp4", video: x264("yuv420p10le"), vtFourCC: "avc1"),
            Sample(id: "h264-8-422", label: "H.264 High 4:2:2 8-bit", ext: "mp4", video: x264("yuv422p"), vtFourCC: "avc1"),
            Sample(id: "h264-10-422", label: "H.264 High 4:2:2 10-bit", ext: "mp4", video: x264("yuv422p10le"), vtFourCC: "avc1"),
            Sample(id: "h264-8-444", label: "H.264 High 4:4:4 8-bit", ext: "mp4", video: x264("yuv444p"), vtFourCC: "avc1"),
            Sample(id: "hevc-8-420", label: "HEVC Main 8-bit 4:2:0", ext: "mp4", video: x265("yuv420p"), vtFourCC: "hvc1"),
            Sample(id: "hevc-10-420", label: "HEVC Main 10 10-bit 4:2:0", ext: "mp4", video: x265("yuv420p10le"), vtFourCC: "hvc1"),
            Sample(id: "hevc-12-420", label: "HEVC Main 12 12-bit 4:2:0", ext: "mp4", video: x265("yuv420p12le"), vtFourCC: "hvc1"),
            Sample(id: "hevc-10-422", label: "HEVC Main 4:2:2 10-bit", ext: "mp4", video: x265("yuv422p10le"), vtFourCC: "hvc1"),
            Sample(id: "hevc-12-422", label: "HEVC Main 4:2:2 12-bit", ext: "mp4", video: x265("yuv422p12le"), vtFourCC: "hvc1"),
            Sample(id: "hevc-8-444", label: "HEVC Main 4:4:4 8-bit", ext: "mp4", video: x265("yuv444p"), vtFourCC: "hvc1"),
            Sample(id: "hevc-10-444", label: "HEVC Main 4:4:4 10-bit", ext: "mp4", video: x265("yuv444p10le"), vtFourCC: "hvc1"),
            Sample(id: "hevc-12-444", label: "HEVC Main 4:4:4 12-bit", ext: "mp4", video: x265("yuv444p12le"), vtFourCC: "hvc1"),
            Sample(id: "av1-8", label: "AV1 Main 8-bit", ext: "mp4", video: ["-c:v", "libsvtav1", "-preset", "12", "-crf", "35", "-g", "48", "-pix_fmt", "yuv420p"], vtFourCC: "av01"),
            Sample(id: "av1-10", label: "AV1 Main 10-bit", ext: "mp4", video: ["-c:v", "libsvtav1", "-preset", "12", "-crf", "35", "-g", "48", "-pix_fmt", "yuv420p10le"], vtFourCC: "av01"),
            Sample(id: "vp9-p0", label: "VP9 profile 0 (8-bit 4:2:0)", ext: "mkv", video: vp9("yuv420p", profile: 0), vtFourCC: "vp09"),
            Sample(id: "vp9-p2", label: "VP9 profile 2 (10-bit 4:2:0)", ext: "mkv", video: vp9("yuv420p10le", profile: 2), vtFourCC: "vp09"),
            Sample(id: "vp8", label: "VP8", ext: "mkv", video: ["-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8", "-crf", "20", "-b:v", "8M", "-g", "48", "-pix_fmt", "yuv420p"]),
            Sample(id: "mpeg2", label: "MPEG-2 Main", ext: "mkv", video: ["-c:v", "mpeg2video", "-b:v", "20M", "-g", "12", "-pix_fmt", "yuv420p"], vtFourCC: "mp2v"),
            Sample(id: "mpeg4-asp", label: "MPEG-4 Part 2 (ASP)", ext: "mp4", video: ["-c:v", "mpeg4", "-q:v", "4", "-g", "48", "-pix_fmt", "yuv420p"], vtFourCC: "mp4v"),
            Sample(id: "prores-proxy", label: "ProRes 422 Proxy", ext: "mov", video: prores(0, "yuv422p10le"), vtFourCC: "apco"),
            Sample(id: "prores-lt", label: "ProRes 422 LT", ext: "mov", video: prores(1, "yuv422p10le"), vtFourCC: "apcs"),
            Sample(id: "prores-422", label: "ProRes 422", ext: "mov", video: prores(2, "yuv422p10le"), vtFourCC: "apcn"),
            Sample(id: "prores-hq", label: "ProRes 422 HQ", ext: "mov", video: prores(3, "yuv422p10le"), vtFourCC: "apch"),
            Sample(id: "prores-4444", label: "ProRes 4444 (alpha)", ext: "mov", video: prores(4, "yuva444p10le"), vtFourCC: "ap4h"),
            Sample(id: "prores-4444xq", label: "ProRes 4444 XQ", ext: "mov", video: prores(5, "yuv444p10le"), vtFourCC: "ap4x"),
            Sample(id: "dnxhr-hq", label: "DNxHR HQ", ext: "mkv", video: ["-c:v", "dnxhd", "-profile:v", "dnxhr_hq", "-pix_fmt", "yuv422p"]),
            Sample(id: "mjpeg", label: "Motion JPEG", ext: "mov", video: ["-c:v", "mjpeg", "-q:v", "4", "-pix_fmt", "yuvj420p"], vtFourCC: "jpeg"),
            Sample(id: "ffv1", label: "FFV1 (lossless)", ext: "mkv", video: ["-c:v", "ffv1", "-level", "3", "-slices", "16", "-pix_fmt", "yuv420p"]),
            Sample(id: "huffyuv", label: "HuffYUV (lossless)", ext: "avi", video: ["-c:v", "huffyuv", "-pix_fmt", "yuv422p"]),
            Sample(id: "vc1", label: "VC-1 / WMV3", ext: "wmv", video: [], cannotMake: "the installed ffmpeg has no VC-1 encoder"),
            Sample(id: "theora", label: "Theora", ext: "ogv", video: [], cannotMake: "the installed ffmpeg has no Theora encoder"),
        ]
    }()

    static func runIfRequested(_ args: [String]) -> Bool {
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        if let i = args.firstIndex(of: "--hardware-one"), i + 1 < args.count {
            HardwareProbe(url: URL(fileURLWithPath: args[i + 1]), seconds: value("--seconds").flatMap(Double.init) ?? 5, label: value("--label") ?? "").start()
            return true
        }
        guard let i = args.firstIndex(of: "--hardware-report") else { return false }
        let directory = i + 1 < args.count && !args[i + 1].hasPrefix("--") ? URL(fileURLWithPath: args[i + 1], isDirectory: true)
            : FileManager.default.temporaryDirectory.appendingPathComponent("reel-hardware-samples", isDirectory: true)
        let keepSamples = i + 1 < args.count && !args[i + 1].hasPrefix("--")
        let only = value("--only")
        let sizes = (value("--sizes") ?? "1080,2160").split(separator: ",").compactMap { Int($0) }
        let seconds = value("--seconds").flatMap(Double.init) ?? 5
        Task.detached { runAll(directory: directory, keepSamples: keepSamples, only: only, sizes: sizes, seconds: seconds) }
        return true
    }

    nonisolated static func ffmpegPath() -> String? {
        ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    nonisolated static func fileName(_ sample: Sample, height: Int) -> String { "\(sample.id)-\(height == 2160 ? "4k" : "\(height)p").\(sample.ext)" }

    /// Makes one sample (6 seconds, 24 fps, video only, some noise so the decoder has real work). True when the file exists afterwards.
    nonisolated static func generate(_ sample: Sample, height: Int, in directory: URL) -> Bool {
        let url = directory.appendingPathComponent(fileName(sample, height: height))
        if FileManager.default.fileExists(atPath: url.path) { return true }
        guard let ffmpeg = ffmpegPath(), sample.cannotMake == nil else { return false }
        let width = height * 16 / 9
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=\(width)x\(height):rate=24:duration=6,noise=alls=9:allf=t",
                             "-an", "-t", "6"] + sample.video + [url.path]
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        if process.terminationStatus != 0 { try? FileManager.default.removeItem(at: url); return false }
        return true
    }

    struct Row {
        var sample: Sample
        var height: Int
        var fields: [String: String]
        var forced: Bool
    }

    nonisolated static func runChild(file: URL, label: String, seconds: Double, engine: String?) -> [String: String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0].hasPrefix("/") ? CommandLine.arguments[0] : (Bundle.main.executablePath ?? CommandLine.arguments[0]))
        process.arguments = ["--hardware-one", file.path, "--seconds", "\(seconds)", "--label", label]
        var environment = ProcessInfo.processInfo.environment
        if let engine { environment["REEL_ENGINE"] = engine } else { environment.removeValue(forKey: "REEL_ENGINE") }
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        var data = Data()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue(label: "hardware.read").async { data = pipe.fileHandleForReading.readDataToEndOfFile(); readDone.signal() }
        do { try process.run() } catch { return nil }
        if done.wait(timeout: .now() + seconds + 60) == .timedOut { kill(process.processIdentifier, SIGKILL); _ = done.wait(timeout: .now() + 5) }
        _ = readDone.wait(timeout: .now() + 5)
        guard let line = String(decoding: data, as: UTF8.self).split(separator: "\n").last(where: { $0.hasPrefix("HARDWARE ") }) else { return nil }
        return parse(String(line))
    }

    nonisolated static func parse(_ line: String) -> [String: String] {
        var result: [String: String] = [:]
        var rest = Substring(line.dropFirst("HARDWARE ".count))
        // Values may contain spaces when quoted: key="a b".
        while !rest.isEmpty {
            rest = rest.drop(while: { $0 == " " })
            guard let eq = rest.firstIndex(of: "=") else { break }
            let key = String(rest[..<eq])
            rest = rest[rest.index(after: eq)...]
            if rest.first == "\"" {
                rest = rest.dropFirst()
                let end = rest.firstIndex(of: "\"") ?? rest.endIndex
                result[key] = String(rest[..<end])
                rest = end < rest.endIndex ? rest[rest.index(after: end)...] : ""
            } else {
                let end = rest.firstIndex(of: " ") ?? rest.endIndex
                result[key] = String(rest[..<end])
                rest = rest[end...]
            }
        }
        return result
    }

    nonisolated static func runAll(directory: URL, keepSamples: Bool, only: String?, sizes: [Int], seconds: Double) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard ffmpegPath() != nil else {
            print("hardware report: ffmpeg (Homebrew) is needed to make the samples and is not installed here")
            exit(2)
        }
        var rows: [Row] = []
        let selected = samples.filter { only == nil || $0.id.contains(only!) }
        for sample in selected {
            for height in sizes {
                if let reason = sample.cannotMake {
                    rows.append(Row(sample: sample, height: height, fields: ["verdict": "no sample: \(reason)"], forced: false))
                    continue
                }
                guard generate(sample, height: height, in: directory) else {
                    rows.append(Row(sample: sample, height: height, fields: ["verdict": "no sample: ffmpeg could not make it on this Mac"], forced: false))
                    continue
                }
                let file = directory.appendingPathComponent(fileName(sample, height: height))
                let label = "\(sample.label) \(height == 2160 ? "4K" : "1080p")"
                if var fields = runChild(file: file, label: label, seconds: seconds, engine: nil) {
                    fields["vtfourcc"] = sample.vtFourCC ?? "-"
                    rows.append(Row(sample: sample, height: height, fields: fields, forced: false))
                    if fields["engine"] == "native", var again = runChild(file: file, label: label, seconds: seconds, engine: "extended") {
                        again["vtfourcc"] = sample.vtFourCC ?? "-"
                        rows.append(Row(sample: sample, height: height, fields: again, forced: true))
                    }
                } else {
                    rows.append(Row(sample: sample, height: height, fields: ["verdict": "CRASH or no result"], forced: false))
                }
                if let last = rows.last { print(tableLine(last)); fflush(stdout) }
            }
        }
        print("")
        print(header)
        for row in rows { print(tableLine(row)) }
        if !keepSamples { try? FileManager.default.removeItem(at: directory) }
        exit(0)
    }

    nonisolated static let header = "| Format | Size | Engine | Decoded by | Zero copy | VT hardware probe | CPU (one core) | GPU | Dropped / late / audio underruns | Real time | Output |\n|---|---|---|---|---|---|---|---|---|---|---|"

    nonisolated static func tableLine(_ row: Row) -> String {
        let f = row.fields
        let size = row.height == 2160 ? "4K" : "1080p"
        if f["engine"] == nil { return "| \(row.sample.label) | \(size) | - | \(f["verdict"] ?? "?") | | | | | | | |" }
        let engine = (f["engine"] ?? "-") + (row.forced ? " (forced)" : "")
        return "| \(row.sample.label) | \(size) | \(engine) | \(f["path"] ?? "-") | \(f["zerocopy"] ?? "-") | \(f["probe"] ?? "-") | \(f["cpu"] ?? "-")% | \(f["gpu"] ?? "-") | \(f["dropped"] ?? "-") / \(f["late"] ?? "-") / \(f["underruns"] ?? "-") | \(f["realtime"] ?? "-") | \(f["output"] ?? "-") |"
    }
}

/// The child: plays one sample and prints one `HARDWARE` line.
@MainActor
final class HardwareProbe {
    let url: URL
    let seconds: Double
    let label: String
    let model = PlayerModel()
    let monitor = SystemMonitor()

    init(url: URL, seconds: Double, label: String) {
        self.url = url
        self.seconds = seconds
        self.label = label
    }

    func start() {
        if let forced = ProcessInfo.processInfo.environment["REEL_ENGINE"], let mode = EngineSelector.Mode(rawValue: forced) { Preferences.shared.engineMode = mode }
        Preferences.shared.queueNextEpisodes = false
        Preferences.shared.autoAdvance = false
        Preferences.shared.resumePlayback = false
        Task { @MainActor in await self.run() }
    }

    private func finish(_ fields: [String: String]) {
        var line = "HARDWARE"
        for (k, v) in fields.sorted(by: { $0.key < $1.key }) { line += " \(k)=" + (v.contains(" ") ? "\"\(v)\"" : v) }
        print(line)
        fflush(stdout)
        model.shutdown()
        exit(0)
    }

    private func run() async {
        // Watchdog.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds + 40))
            self.finish(["verdict": "timeout"])
        }
        var probe = "-"
        model.open(url, autoplay: true)
        var waited = 0.0
        while model.status == .loading || model.status == .empty, waited < 20 { try? await Task.sleep(for: .milliseconds(50)); waited += 0.05 }
        if case .failed(let message) = model.status { finish(["verdict": "failed: \(message)", "probe": probe]); return }
        guard model.status == .ready else { finish(["verdict": "loading", "probe": probe]); return }
        if ProcessInfo.processInfo.environment["REEL_HW_DEBUG"] != nil { FileHandle.standardError.write(Data("ready engine=\(model.engineKind?.rawValue ?? "-")\n".utf8)) }
        // A caption fixture (file name with "cc-") plays with its closed captions chosen, so the report shows that reading them
        // (from the compressed packets, before the decoder) keeps the decoder where it was: hardware, zero copy.
        var captionsNote = "-"
        if url.lastPathComponent.contains("cc-") {
            var listed = 0.0
            while listed < 2.0, !model.subtitleTracks.contains(where: { $0.id.hasPrefix("cc:") }) { try? await Task.sleep(for: .milliseconds(50)); listed += 0.05 }
            if let option = model.subtitleTracks.first(where: { $0.id.hasPrefix("cc:") }) { model.selectSubtitleTrack(option.id); captionsNote = option.title } else { captionsNote = "none listed" }
        }
        // Warm up 1.5 s, then measure the rest.
        try? await Task.sleep(for: .milliseconds(1500))
        _ = monitor.sample()
        let clock0 = model.currentTime
        let stats0 = model.engine?.statistics()
        let counts0 = (model.engine as? HybridEngine)?.decodePathCounts
        let reader = model.keepNativeStatisticsRead()
        defer { reader.cancel() }
        let started = Date()
        var gpuSum = 0.0, gpuCount = 0
        while Date().timeIntervalSince(started) < max(1, seconds - 1.5) {
            try? await Task.sleep(for: .milliseconds(250))
            if let g = SystemMonitor.gpuUtilization() { gpuSum += g; gpuCount += 1 }
        }
        let elapsed = Date().timeIntervalSince(started)
        let sys = monitor.sample()
        let advanced = model.currentTime - clock0
        await model.engine?.settleStatistics()
        let st = model.engine?.statistics()
        let counts = (model.engine as? HybridEngine)?.decodePathCounts
        let engine = model.engineKind?.rawValue ?? "-"
        // The hardware probe runs last: a hardware session of its own, made first, made the system player fall back to FFmpeg.
        model.pause()
        // The GPU reading is system wide: what the machine uses while this player is paused is the baseline.
        try? await Task.sleep(for: .milliseconds(800))
        let baseline = SystemMonitor.gpuUtilization() ?? 0
        probe = await VideoToolboxProbe.hardwareDecode(of: url)
        var fields: [String: String] = ["engine": engine, "probe": probe, "cpu": String(format: "%.0f", sys.processCPU)]
        if captionsNote != "-" { fields["captions"] = captionsNote }
        let gpu = gpuCount > 0 ? gpuSum / Double(gpuCount) : nil
        fields["gpu"] = gpu.map { String(format: "%.0f%% (idle %.0f%%)", $0, baseline) } ?? "n/a"
        fields["dropped"] = st?.droppedFrames.map(String.init) ?? "-"
        if let dropped = st?.droppedFrames, let unchecked = st?.uncheckedFrames { fields["dropped"] = "\(dropped) (\(unchecked) not checked)" }
        fields["late"] = st?.lateFrames.map(String.init) ?? "-"
        fields["underruns"] = st?.audioUnderruns.map(String.init) ?? "-"
        let sourceFormat = model.info?.primaryVideo?.pixelFormat ?? "?"
        fields["output"] = "\(sourceFormat) → \(st?.pixelFormat ?? "-")"
        var path = "n/a"
        var zeroCopy = "n/a"
        if let counts, let c0 = counts0 {
            let hw = counts.hardware - c0.hardware, sw = counts.software - c0.software, copied = counts.copied - c0.copied
            let total = hw + sw
            if total > 0 {
                if hw > 0, sw == 0 { path = "VideoToolbox (hardware)" } else if hw == 0 { path = "FFmpeg \(counts.decoder) (software)" } else { path = "mixed" }
                zeroCopy = copied == 0 ? "yes" : (copied >= total ? "no (copied)" : "partly")
                if let delivered = st?.framesDelivered, let first = stats0?.framesDelivered {
                    fields["fps"] = String(format: "%.1f", Double(delivered - first) / elapsed)
                }
            } else { path = "no frames decoded" }
        } else if engine == "native" {
            // The system player does not report its decoder; the probe above is the evidence. Its decoding may run in a system
            // process, so this process's CPU column understates the total for it.
            path = probe.hasPrefix("hardware") ? "AVFoundation (hardware, per the probe)" : "AVFoundation (system decoder, no hardware for this stream)"
            zeroCopy = "n/a (system player)"
        }
        fields["path"] = path
        fields["zerocopy"] = zeroCopy
        let drops = st?.droppedFrames ?? 0
        let wanted = elapsed
        let keptUp = advanced >= wanted * 0.95 && drops <= 2
        fields["realtime"] = keptUp ? "yes" : String(format: "NO (clock %.1f of %.1f s)", advanced, wanted)
        fields["label"] = label
        fields["verdict"] = "measured"
        finish(fields)
    }
}

/// Asks VideoToolbox, not the player, whether the chip decodes this file's video: a decompression session that REQUIRES the
/// hardware decoder, built from the file's own format description. Works for files AVFoundation can read the track of.
enum VideoToolboxProbe {
    static func hardwareDecode(of url: URL) async -> String {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let description = try? await track.load(.formatDescriptions).first else { return "n/a (AVFoundation cannot read the track)" }
        var session: VTDecompressionSession?
        let spec: [CFString: Any] = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: description, decoderSpecification: spec as CFDictionary,
                                                  imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
        guard status == noErr, let session else { return "no hardware decoder (\(status))" }
        defer { VTDecompressionSessionInvalidate(session) }
        var value: Unmanaged<CFBoolean>?
        let read = withUnsafeMutablePointer(to: &value) {
            VTSessionCopyProperty(session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil, valueOut: $0)
        }
        if read == noErr, let flag = value?.takeRetainedValue() { return CFBooleanGetValue(flag) ? "hardware" : "software" }
        return "hardware (session created with hardware required)"
    }
}

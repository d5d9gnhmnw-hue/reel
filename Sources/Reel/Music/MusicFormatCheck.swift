import CFFmpeg
import CoreMedia
import Foundation

/// Opens a music file the way the extended engine does, decodes all of it and seeks around in it, and reports what came out:
/// duration, sample rate, bit depth, channels, whether channels were folded, and how exactly each seek landed. The
/// two-tone test signal of tools/make-music-fixtures.sh lets the content itself prove the timestamps: after a seek to T the
/// decoded samples must equal the signal at T, not merely "close to the right second".
struct MusicFormatReport {
    var file: String
    var container = ""
    var codec = ""
    var engine: EngineKind?
    var probedDuration = 0.0
    var decodedDuration = 0.0
    var sampleRate = 0
    var outputRate = 0
    var channels = 0
    var outputChannels = 0
    var bits = 0
    var downmixed = false
    /// `error`: RMS difference between the samples after the seek and the same instants of a straight decode (0 = identical);
    /// `lagSamples`: the shift that would make them match best (a container that rounds timestamps to milliseconds shows up here).
    struct Seek { var target: Double; var landed: Double; var error: Double?; var lagSamples = 0 }
    var seeks: [Seek] = []
    var issues: [String] = []

    var line: String {
        let bitsText = bits > 0 ? "\(bits)-bit" : "lossy"
        var text = "\(file): \(codec) in \(container) · \(bitsText) · \(sampleRate) Hz · \(channels) ch → renderer \(outputRate) Hz \(outputChannels) ch\(downmixed ? " (DOWNMIXED)" : "")"
        text += String(format: " · duration probe %.3f s, decoded %.3f s · engine %@", probedDuration, decodedDuration, engine?.rawValue ?? "?")
        for s in seeks {
            text += String(format: "\n    seek %.2f → lands %.4f (%+.1f ms)", s.target, s.landed, (s.landed - s.target) * 1000)
            if let e = s.error { text += String(format: ", differs from a straight decode by %.5f%@", e, s.lagSamples != 0 ? " (best fit at \(s.lagSamples) samples)" : "") }
        }
        if !issues.isEmpty { text += "\n    ISSUES: " + issues.joined(separator: "; ") }
        return text
    }
}

enum MusicFormatCheck {
    /// `expectedDuration`: what the fixture was made to last (nil: only compare the probe with the decode).
    /// `preroll`: how far before a target the decoder starts (what the extended engine does for sound-only files).
    /// `tolerance`: the largest accepted RMS difference between the samples after a seek and the same instants of a straight decode.
    /// `lagAllowance`: samples of shift tolerated (containers whose timestamps are whole milliseconds).
    static func check(_ url: URL, expectedDuration: Double?, tolerance: Double, lagAllowance: Int = 1, preroll: Double = HybridEngine.audioPreroll) -> MusicFormatReport {
        var report = MusicFormatReport(file: url.lastPathComponent)
        guard let demuxer = try? Demuxer(url: url) else { report.issues.append("cannot open"); return report }
        let info = MediaProbe.refined(demuxer.info, using: demuxer)
        report.container = info.container
        report.probedDuration = info.duration
        guard let stream = info.audioStreams.first else { report.issues.append("no audio stream"); return report }
        report.codec = stream.codecName
        report.sampleRate = stream.sampleRate
        report.channels = stream.channels
        report.bits = stream.bitsPerSample
        report.engine = EngineSelector.choose(for: info)
        demuxer.setActiveStreams([stream.index])
        guard let decoder = try? AudioDecoder(parameters: demuxer.codecParameters(stream.index), timeBase: demuxer.timeBase(stream.index),
                                              startOffsetSeconds: demuxer.startOffsetSeconds, preferStereo: false) else {
            report.issues.append("no decoder"); return report
        }

        /// Reads on from the demuxer and returns every decoded buffer's samples (left channel) with their time, up to `limit` frames.
        func decode(limit: Int, wholeFile: Bool = false) -> (first: Double?, left: [(time: Double, value: Float)], frames: Int) {
            var first: Double?
            var left: [(Double, Float)] = []
            var frames = 0
            var done = false
            func drain() {
                while case .sample(let output) = decoder.receive() {
                    let rate = Double(decoder.sampleRate)
                    let channels = Int(decoder.channels)
                    if first == nil { first = output.start.seconds }
                    guard let block = CMSampleBufferGetDataBuffer(output.sampleBuffer) else { continue }
                    let count = CMSampleBufferGetNumSamples(output.sampleBuffer)
                    frames += count
                    if left.count < limit {
                        var data = [Float](repeating: 0, count: count * channels)
                        data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * channels * 4, destination: $0.baseAddress!) }
                        for i in 0..<count where left.count < limit { left.append((output.start.seconds + Double(i) / rate, data[i * channels])) }
                    }
                    if !wholeFile, left.count >= limit { done = true }
                }
            }
            reading: while !done {
                switch demuxer.readPacket() {
                case .packet(let p):
                    guard p.streamIndex == stream.index else { continue }
                    _ = decoder.send(p)
                    drain()
                case .endOfStream, .failure:
                    break reading
                }
            }
            if !done { _ = decoder.send(nil); drain() }
            return (first, left, frames)
        }

        // The whole file.
        let whole = decode(limit: 20 * 192_000, wholeFile: true)
        let referenceStart = whole.first ?? 0
        let rate = Double(decoder.sampleRate)
        report.outputRate = Int(decoder.sampleRate)
        report.outputChannels = Int(decoder.channels)
        report.downmixed = decoder.outputReport?.downmixed ?? false
        report.decodedDuration = rate > 0 ? Double(whole.frames) / rate : 0
        if whole.frames == 0 { report.issues.append("decoded nothing"); return report }
        if let expected = expectedDuration, abs(report.decodedDuration - expected) > 0.06 {
            report.issues.append(String(format: "decoded %.3f s, expected %.3f s", report.decodedDuration, expected))
        }
        if abs(report.probedDuration - report.decodedDuration) > 0.1 {
            report.issues.append(String(format: "probe says %.3f s but the decode is %.3f s", report.probedDuration, report.decodedDuration))
        }
        if report.downmixed { report.issues.append("channels were folded") }
        if report.outputChannels != report.channels { report.issues.append("\(report.channels) channels became \(report.outputChannels)") }
        if report.outputRate != report.sampleRate, report.sampleRate > 0 { report.issues.append("rate \(report.sampleRate) became \(report.outputRate)") }

        // Seeks: the samples at and after each target must be the ones a straight decode has there.
        let reference = whole.left.map(\.value)
        for fraction in [0.0, 0.31, 0.66, 0.93] {
            let target = fraction * max(0, report.probedDuration - 0.3)
            do { try demuxer.seek(to: target, preroll: preroll) } catch { report.issues.append("seek to \(target) failed"); continue }
            decoder.flush()
            let run = decode(limit: Int(rate * (preroll + 0.6)))
            guard let first = run.first, !run.left.isEmpty else { report.issues.append("nothing after the seek to \(target)"); continue }
            var seek = MusicFormatReport.Seek(target: target, landed: first)
            // What the engine plays starts exactly at the target (the head of the straddling buffer is trimmed).
            let audible = run.left.filter { $0.time >= target }.prefix(Int(rate * 0.2))
            func error(lag: Int) -> Double? {
                var sum = 0.0, n = 0
                for sample in audible {
                    let index = Int(((sample.time - referenceStart) * rate).rounded()) + lag
                    guard reference.indices.contains(index) else { continue }
                    sum += pow(Double(sample.value) - Double(reference[index]), 2); n += 1
                }
                return n > 256 ? (sum / Double(n)).squareRoot() : nil
            }
            if let direct = error(lag: 0) {
                seek.error = direct
                if direct > tolerance {
                    var best = (lag: 0, error: direct)
                    for lag in -lagAllowance...lagAllowance { if let e = error(lag: lag), e < best.error { best = (lag, e) } }
                    seek.lagSamples = best.lag
                    if best.error > tolerance { report.issues.append(String(format: "after the seek to %.2f the samples differ from a straight decode by %.5f (RMS)", target, direct)) }
                }
            }
            if first > target + 0.001 { report.issues.append(String(format: "seek to %.2f: sound starts %.0f ms late", target, (first - target) * 1000)) }
            report.seeks.append(seek)
        }
        return report
    }

    /// The expectation for each fixture of tools/make-music-fixtures.sh, by file name: (duration, tolerance, lag allowance).
    static func expectation(for name: String) -> (duration: Double, tolerance: Double, lag: Int) {
        let n = name.lowercased()
        let ext = (n as NSString).pathExtension
        if ext == "dsf" || ext == "dff" || ext == "amr" { return (2.0, 0.01, 1) }
        let lossy = ["mp3", "m4a", "aac", "ogg", "opus", "ac3", "eac3", "dts", "wma", "mp2", "wav"].contains(ext) && !n.hasPrefix("alac") && !n.hasPrefix("wav-")
        // Matroska stamps every block in whole milliseconds: up to 1.1 ms of shift at 192 kHz is the format's, not the decoder's.
        let lag = ext == "mka" || ext == "mkv" ? 215 : 1
        return (3.0, lossy ? 0.01 : 0.000_01, lag)
    }

    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--music-formats"), i + 1 < args.count else { return false }
        let folder = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { MediaTypes.isMedia($0) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var failed = 0
        let preroll = args.firstIndex(of: "--preroll").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? HybridEngine.audioPreroll
        for file in files {
            let e = expectation(for: file.lastPathComponent)
            let report = check(file, expectedDuration: e.duration, tolerance: e.tolerance, lagAllowance: args.firstIndex(of: "--lag").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? e.lag, preroll: preroll)
            print(report.line)
            if !report.issues.isEmpty { failed += 1 }
        }
        print("\(files.count) files, \(failed) with issues")
        exit(failed == 0 ? 0 : 1)
    }
}

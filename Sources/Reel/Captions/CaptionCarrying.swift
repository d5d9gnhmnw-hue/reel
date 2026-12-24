import CFFmpeg
import Foundation

/// Keeping closed captions when a file is converted or recorded. Embedded captions live inside the video's own packets (an SEI message or user data
/// beside each picture), so what happens to them depends only on what is done to the video:
///
///  * stream copy: the packets are untouched, the captions stay (any container that takes the codec);
///  * a software re-encode through FFmpeg's libx264: the encoder writes the A53 side data of each frame back as SEI, the captions stay;
///  * a hardware re-encode (VideoToolbox): measured, the HEVC encoder writes none, the captions are gone. The H.264 encoder did not run on the measuring
///    machine, so it is treated the same way: lost;
///  * any other re-encode: lost.
///
/// When they would be lost, the fallback is a SubRip sidecar written from the source's captions (`writeSidecar`), so nothing is silently dropped.
/// Callers (a converter, the recorder, the stream sheets) ask `plan` before they start, show `Plan.note` to the viewer, and call `verify` on the result.
enum CaptionCarrying {
    enum VideoPath: Equatable {
        case streamCopy
        case softwareEncode(encoder: String)
        case hardwareEncode
    }

    enum Outcome: Equatable {
        /// The source has no embedded captions: nothing to keep.
        case nothingToKeep
        /// They stay inside the new file.
        case kept
        /// They cannot stay inside the new file: write a sidecar next to it.
        case lostUseSidecar
    }

    struct Plan: Equatable {
        var outcome: Outcome
        /// One plain sentence for the sheet that starts the job.
        var note: String?
    }

    /// Encoders (by FFmpeg name) known to carry the A53 side data of a frame into the new stream.
    static let carryingEncoders: Set<String> = ["libx264", "libx264rgb"]

    /// Video codecs and the containers that take their in-band caption data unchanged.
    static func containerKeepsCaptions(codec: String, container: String) -> Bool {
        let c = container.lowercased()
        switch codec.lowercased() {
        case "h264", "hevc", "av1", "vvc": return ["mp4", "m4v", "mov", "mkv", "mka", "webm", "ts", "m2ts", "mts"].contains(c) && !(c == "webm" && !["av1"].contains(codec.lowercased()))
        case "mpeg2video", "mpeg2": return ["ts", "m2ts", "mts", "mpg", "mpeg", "vob", "mkv", "mp4", "m4v", "mov"].contains(c)   // mp4 and mov measured: the user-data captions survive a copy
        default: return false
        }
    }

    static func plan(sourceCarriesCaptions: Bool, videoCodec: String, outputContainer: String, path: VideoPath) -> Plan {
        guard sourceCarriesCaptions else { return Plan(outcome: .nothingToKeep, note: nil) }
        switch path {
        case .streamCopy:
            if containerKeepsCaptions(codec: videoCodec, container: outputContainer) { return Plan(outcome: .kept, note: "Closed captions stay in the new file.") }
            return Plan(outcome: .lostUseSidecar, note: "This container cannot hold the closed captions. They are saved beside the file as a .srt.")
        case .softwareEncode(let encoder):
            if carryingEncoders.contains(encoder.lowercased()), containerKeepsCaptions(codec: "h264", container: outputContainer) {
                return Plan(outcome: .kept, note: "Closed captions stay in the new file.")
            }
            return Plan(outcome: .lostUseSidecar, note: "This encoder drops the closed captions. They are saved beside the file as a .srt.")
        case .hardwareEncode:
            return Plan(outcome: .lostUseSidecar, note: "The hardware encoder drops the closed captions. They are saved beside the file as a .srt.")
        }
    }

    /// The channels an embedded-caption file carries (empty when none, or when the file is not local or cannot hold captions). Blocking.
    static func channels(of url: URL, from: Double? = nil, to: Double? = nil, stream: Int? = nil, interrupt: IOInterruptToken? = nil) -> [CaptionChannel] {
        CaptionDetector.scan(url: url, from: from, to: to, stream: stream, interrupt: interrupt)?.channels ?? []
    }

    /// True when `output` carries every channel in `expected` (a converted file is checked after the job).
    static func verify(output: URL, expected: [CaptionChannel], interrupt: IOInterruptToken? = nil) -> Bool {
        let found = Set(channels(of: output, interrupt: interrupt))
        return expected.allSatisfy { found.contains($0) }
    }

    /// Writes the captions of `source` that the viewer would see by default (Service 1, else CC1) as `<output name>.srt` beside `output`. Returns the file, nil when the
    /// source has none. Blocking.
    @discardableResult
    static func writeSidecar(source: URL, beside output: URL, from: Double? = nil, to: Double? = nil, stream: Int? = nil, interrupt: IOInterruptToken? = nil, isCancelled: () -> Bool = { false }) throws -> URL? {
        let list = channels(of: source, from: from, to: to, stream: stream, interrupt: interrupt)
        guard let channel = list.contains(.service(1)) ? .service(1) : list.first else { return nil }
        // A file that is already there (another conversion of the same name, or the owner's own subtitles) is never replaced: the next free number is used.
        let stem = output.deletingPathExtension()
        var target = stem.appendingPathExtension("srt")
        var n = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = URL(fileURLWithPath: stem.path + " \(n)").appendingPathExtension("srt")
            n += 1
        }
        try CaptionExport.export(url: source, source: .channel(channel), to: target, format: .srt, clip: from.map { (from: $0, to: to) } ?? to.map { (from: 0, to: $0) }, stream: stream, interrupt: interrupt, isCancelled: isCancelled)
        return target
    }

    /// A packet-for-packet copy of `input` into the container named by `output`'s extension: the hook's own stream-copy path, used by tests and by callers that
    /// only change the container. Nothing is decoded. Throws with a plain sentence.
    static func remux(input: URL, output: URL, interrupt: IOInterruptToken = IOInterruptToken()) throws {
        _ = FFmpeg.configure
        try? FileManager.default.removeItem(at: output)
        let maxStreams = 64
        var counts = [Int64](repeating: 0, count: maxStreams)
        var sources = [Int32](repeating: -1, count: maxStreams)
        var streamCount: Int32 = 0
        var error = [CChar](repeating: 0, count: 256)
        let result = reel_remux_edit(input.path, output.path, nil, nil, 0, 0, nil, 0, 0, 0, 0, interrupt.flag, nil, nil, &counts, &sources, Int32(maxStreams), &streamCount, &error, error.count, -1, nil, nil, nil)
        if result < 0 {
            try? FileManager.default.removeItem(at: output)
            throw FFmpegError(result, "Could not copy the video: " + String(cString: error))
        }
    }
}

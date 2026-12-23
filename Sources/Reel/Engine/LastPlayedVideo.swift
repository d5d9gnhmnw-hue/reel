import Foundation

/// The HDR facts of the video that was playing last, kept after its window closes so the HDR report
/// (Help ▸ HDR Test Pattern ▸ Copy Report, `--hdr-report`) can still tell the whole story in one paste.
@MainActor
enum LastPlayedVideo {
    struct Entry: Equatable {
        var fileName: String
        var engine: String
        var hdrFormat: String
        var dynamicRange: String
        var dynamicHDR: String
    }

    private(set) static var latest: Entry?

    static func record(fileName: String, engine: EngineKind, hdr: HDRStatus) {
        latest = entry(fileName: fileName, engine: engine, hdr: hdr)
    }

    static func entry(fileName: String, engine: EngineKind, hdr: HDRStatus) -> Entry {
        Entry(fileName: fileName,
              engine: engine == .native ? "Native · AVFoundation" : "Extended · FFmpeg + AVFoundation",
              hdrFormat: hdr.format.isHDR ? hdr.metadata.formatLabel : "SDR",
              dynamicRange: hdr.summary,
              dynamicHDR: engine == .extended ? hdr.dynamic.line : "not applicable (AVFoundation decodes and applies it)")
    }

    static func reset() { latest = nil }
}

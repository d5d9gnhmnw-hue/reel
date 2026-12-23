import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Renders one frame at full resolution for Save/Copy Current Frame and the `--save-frame` flag.
///
/// Which decoder: SDR frames of files the native engine plays come from AVFoundation. HDR sources (and
/// anything the native engine does not open) are decoded by a private FFmpeg demuxer/decoder, because that
/// path keeps the 10-bit pixels, which a 10-bit HDR HEIC needs; the PNG of an HDR frame is tone-mapped to SDR.
///
/// Dolby Vision profile 5 is the exception: its decoded values are not ordinary Y'CbCr, and only the system knows how to read them. Its
/// frames come from AVFoundation when it can open the file, and are not made at all otherwise.
enum FrameExporter {
    enum Source: Equatable { case native, ffmpeg, unavailable }

    static let dolbyVisionFiveReason = "Reel cannot make pictures from Dolby Vision profile 5 in this kind of file"

    static func source(info: MediaInfo?, engine: EngineKind?) -> Source {
        if let info, info.primaryVideo?.hdr.needsDolbyVisionProcessing == true {
            let containers = Set(info.container.split(separator: ",").map { $0.lowercased() })
            return containers.isDisjoint(with: EngineSelector.nativeContainers) ? .unavailable : .native
        }
        if let info, info.primaryVideo?.hdr.format.isHDR == true { return .ffmpeg }
        switch engine {
        case .native: return .native
        case .extended: return .ffmpeg
        case nil: return .native
        }
    }

    /// The frame at `seconds`, decoded exactly. Local files only (no extra network connections).
    static func render(url: URL, info: MediaInfo?, engine: EngineKind?, seconds: Double, maxDimension: Int? = nil,
                       wantsHDRData: Bool = false) async throws -> RenderedFrame {
        guard url.isFileURL else { throw FrameError("Frames can only be saved from local files") }
        let request = FrameRequest(seconds: max(0, seconds), maxDimension: maxDimension, exact: true, wantsHDRData: wantsHDRData)
        func ffmpeg() async throws -> RenderedFrame { try await exactFrame(url, request) }
        // FFmpeg's values would be wrong for profile 5, so it has no fallback.
        let onlySystem = info?.primaryVideo?.hdr.needsDolbyVisionProcessing == true
        switch source(info: info, engine: engine) {
        case .unavailable: throw FrameError(dolbyVisionFiveReason)
        case .ffmpeg:
            do { return try await ffmpeg() } catch {
                // FFmpeg could not open it; AVFoundation may still (the system also tone-maps HDR for a PNG).
                if let native = try? await NativeFrameGenerator(url: url).frame(request) { return native }
                throw error
            }
        case .native:
            do { return try await NativeFrameGenerator(url: url).frame(request) } catch {
                if !onlySystem, let frame = try? await ffmpeg() { return frame }
                throw error
            }
        }
    }

    /// A small picture only to look for black bars in, never shown: how bright it is holds for Dolby Vision profile 5 too, whatever its colors.
    static func measuringFrame(url: URL, info: MediaInfo?, engine: EngineKind?, seconds: Double, maxDimension: Int) async throws -> RenderedFrame {
        guard source(info: info, engine: engine) == .unavailable else {
            return try await render(url: url, info: info, engine: engine, seconds: seconds, maxDimension: maxDimension)
        }
        return try await exactFrame(url, FrameRequest(seconds: seconds, maxDimension: maxDimension, exact: true))
    }

    /// Ends with the task that asked: in a file without an index the decoding can go on for minutes after the one who wanted the picture has given up.
    private static func exactFrame(_ url: URL, _ request: FrameRequest) async throws -> RenderedFrame {
        let stop = IOInterruptToken()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) { try FFmpegFrameGenerator(url: url).frame(request, isCancelled: { stop.isCancelled }) }.value
        } onCancel: { stop.cancel() }
    }

    /// A small preview exactly as the timeline would make it (used by `--thumbnail`).
    static func thumbnail(url: URL, info: MediaInfo?, engine: EngineKind, seconds: Double) async throws -> RenderedFrame {
        guard ThumbnailProvider.isEligible(url: url, info: info) else { throw FrameError("No previews for streams or audio files") }
        let request = FrameRequest(seconds: seconds, maxDimension: ThumbnailProvider.previewDimension, exact: false)
        switch source(info: info, engine: engine) {
        case .native:
            do { return try await NativeFrameGenerator(url: url).frame(request) } catch {
                // A picture the system cannot decode: the file plays in the extended engine (see SystemPlayerCheck), so it can make this one too.
                guard !Task.isCancelled, info?.primaryVideo?.hdr.needsDolbyVisionProcessing != true,
                      let frame = try? await Task.detached(priority: .utility, operation: { try FFmpegFrameGenerator(url: url).frame(request) }).value else { throw error }
                return frame
            }
        case .unavailable: throw FrameError(dolbyVisionFiveReason)
        case .ffmpeg:
            return try await Task.detached(priority: .utility) { try FFmpegFrameGenerator(url: url).frame(request) }.value
        }
    }

    static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    static func heicData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// "<video name> <timecode>.png", with the timecode as `H-MM-SS.mmm` / `MM-SS.mmm` (colons are not file-name safe).
    /// Left-to-right and right-to-left marks, embeddings, overrides and isolates: a title can use them to make "name.exe.png" read as another name in the Finder.
    private static func isDirectionOverride(_ scalar: Unicode.Scalar) -> Bool {
        (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value) || scalar.value == 0x200E || scalar.value == 0x200F
    }

    static func fileName(title: String, seconds: Double, ext: String) -> String {
        let suffix = " \(timecode(seconds)).\(ext)"
        var cleaned = String(title.unicodeScalars.map { scalar -> Character in
            scalar == "/" || scalar == ":" || scalar.properties.generalCategory == .control || CharacterSet.newlines.contains(scalar) || isDirectionOverride(scalar) ? "-" : Character(scalar)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        // A leading dot would make a hidden file.
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        // File names top out at 255 bytes; cut the title (on a character boundary), never the timecode or extension.
        let room = max(1, 255 - suffix.utf8.count)
        while cleaned.utf8.count > room { cleaned.removeLast() }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        return "\(cleaned.isEmpty ? "Frame" : cleaned)\(suffix)"
    }

    static func timecode(_ seconds: Double) -> String {
        let total = Int((max(0, seconds.isFinite ? seconds : 0) * 1000).rounded())
        let ms = total % 1000, s = (total / 1000) % 60, m = (total / 60_000) % 60, h = total / 3_600_000
        return h > 0 ? String(format: "%d-%02d-%02d.%03d", h, m, s, ms) : String(format: "%02d-%02d.%03d", m, s, ms)
    }
}

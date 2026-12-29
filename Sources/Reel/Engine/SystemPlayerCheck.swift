import AVFoundation
import Foundation

/// What the system player will really show and play of a file. AVPlayer calls a file ready and lets its clock run although it cannot decode the picture (black),
/// left the sound track out (silent), or plays two languages at once. It says so only when asked. `NativeEngine` asks before it reports a file ready.
struct SystemPlayerCheck: Equatable {
    struct Sound: Equatable {
        var isDecodable: Bool
        /// Plays without being chosen. AVFoundation has already taken the groups of choices into account: of two tracks in one group, one is on.
        var isEnabled: Bool
        var language: String?
    }

    /// Whether the system can decode each picture track.
    var pictures: [Bool] = []
    var sounds: [Sound] = []
    /// The languages of the sound tracks the player offers as a choice (its own name for one without a language). Fewer than there are tracks is normal:
    /// a film with the same language in two formats has one choice for both.
    var choices: Set<String> = []
    var isProtected = false

    /// Why the file is better off in the extended engine; nil when the system player shows and plays what is in it. Only what the extended engine can do
    /// better counts: a codec it has no decoder for either is no reason to leave.
    func missing(from info: MediaInfo, everyLanguage: Bool = true) -> String? {
        // A stream (HLS) lists no tracks, and only the system can open a protected file.
        guard !isProtected, !pictures.isEmpty || !sounds.isEmpty else { return nil }
        // (Raw pictures whose arrangement the file does not name: FFmpeg cannot open them either, and the sound at least plays here.)
        if let video = info.primaryVideo, !pictures.contains(true), FFmpeg.canDecode(video.codecName), video.codecName != "rawvideo" || video.pixelFormat != nil {
            return "AVFoundation cannot decode the picture"
        }
        let sound = info.audioStreams.filter { FFmpeg.canDecode($0.codecName) }
        guard !sound.isEmpty else { return nil }
        if !sounds.contains(where: { $0.isDecodable && ($0.isEnabled || !choices.isEmpty) }) { return "AVFoundation plays none of the sound tracks" }
        // Languages are never meant to be heard together. Tracks without one are left to the system, which mixes them as it should: a camera's microphones,
        // system sound beside a microphone, music beside effects.
        let languages = Set(sound.compactMap { LanguageCodes.normalize($0.language) })
        guard languages.count > 1 else { return nil }
        if Set(sounds.filter(\.isEnabled).compactMap(\.language)).count > 1 { return "AVFoundation plays two languages at once" }
        return everyLanguage && choices.count < languages.count ? "AVFoundation does not offer every language" : nil
    }

    @MainActor static func ask(_ asset: AVURLAsset, choices: AVMediaSelectionGroup?) async throws -> SystemPlayerCheck {
        var check = SystemPlayerCheck()
        check.choices = Set((choices?.options ?? []).map { NativeEngine.language(of: $0) ?? $0.displayName })
        check.isProtected = try await asset.load(.hasProtectedContent)
        for track in try await asset.loadTracks(withMediaType: .video) { check.pictures.append(try await track.load(.isDecodable)) }
        for track in try await asset.loadTracks(withMediaType: .audio) {
            let (decodable, enabled, language) = try await track.load(.isDecodable, .isEnabled, .languageCode)
            check.sounds.append(Sound(isDecodable: decodable, isEnabled: enabled, language: LanguageCodes.normalize(language)))
        }
        return check
    }

    /// The last word on a file that plays and stays black: the system says plainly that it cannot make a picture of it, and the extended engine makes one.
    /// Anything else (a drive that does not answer, a file that is gone, a damaged one) is no proof.
    static func staysBlack(_ url: URL, at seconds: Double) async -> Bool {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: SourceItems.addressForSystem(url), options: NetworkSource.assetOptions(for: url)))
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        generator.maximumSize = CGSize(width: 160, height: 160)
        do {
            _ = try await generator.image(at: CMTime(seconds: max(0, seconds), preferredTimescale: 600))
            return false
        } catch let error as AVError where [.decodeFailed, .decoderNotFound, .noSourceTrack].contains(error.code) {
            let request = FrameRequest(seconds: seconds, maxDimension: 160, exact: false)
            return (try? await Task.detached(priority: .utility) { try FFmpegFrameGenerator(url: url).frame(request) }.value) != nil
        } catch {
            return false
        }
    }
}

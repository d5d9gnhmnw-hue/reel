import Foundation

// Convert, Export Clip, Extract Audio and Record: the pure parts (what can be asked for, what a plan looks like, names, size estimates).
// Nothing here opens a file; `ConvertPlanner` turns a request plus a probed file into a plan and `MediaConverter` carries it out.

/// What the owner picks in the Convert sheet. Names (`cliName`) are what `--preset` takes.
enum ConvertPreset: String, CaseIterable, Identifiable, Sendable {
    case keepQuality, appleHEVC, appleH264, smaller1080, smaller720, editing
    case audioAAC, audioALAC, audioFLAC, audioMP3, audioOpus, audioCopy

    var id: String { rawValue }

    var cliName: String {
        switch self {
        case .keepQuality: "keep"
        case .appleHEVC: "apple-hevc"
        case .appleH264: "apple-h264"
        case .smaller1080: "smaller-1080"
        case .smaller720: "smaller-720"
        case .editing: "prores"
        case .audioAAC: "aac"
        case .audioALAC: "alac"
        case .audioFLAC: "flac"
        case .audioMP3: "mp3"
        case .audioOpus: "opus"
        case .audioCopy: "audio-copy"
        }
    }

    static func named(_ text: String) -> ConvertPreset? {
        let lowered = text.lowercased()
        return allCases.first { $0.cliName == lowered || $0.rawValue.lowercased() == lowered }
    }

    var title: String {
        switch self {
        case .keepQuality: "Keep Quality (No Re-encoding)"
        case .appleHEVC: "Apple Devices (HEVC)"
        case .appleH264: "Apple Devices (H.264)"
        case .smaller1080: "Smaller File (HEVC, 1080p)"
        case .smaller720: "Smaller File (HEVC, 720p)"
        case .editing: "Editing (ProRes)"
        case .audioAAC: "Audio Only (AAC)"
        case .audioALAC: "Audio Only (Apple Lossless)"
        case .audioFLAC: "Audio Only (FLAC)"
        case .audioMP3: "Audio Only (MP3)"
        case .audioOpus: "Audio Only (Opus)"
        case .audioCopy: "Audio Only (Keep As Is)"
        }
    }

    /// One plain sentence under the choice.
    var summary: String {
        switch self {
        case .keepQuality: "Moves everything into a new file without touching the picture or sound. Fast, and nothing is lost."
        case .appleHEVC: "Plays on every recent iPhone, iPad, Apple TV and Mac. HDR stays HDR."
        case .appleH264: "Plays almost everywhere. HDR video is converted to standard range."
        case .smaller1080: "Much smaller files, at most 1080p. HDR stays HDR."
        case .smaller720: "Smallest files, at most 720p. HDR stays HDR."
        case .editing: "Large, easy-to-edit files for Final Cut Pro and other editors."
        case .audioAAC: "Just the sound, as an AAC file."
        case .audioALAC: "Just the sound, with no loss, as an Apple Lossless file."
        case .audioFLAC: "Just the sound, with no loss, as a FLAC file."
        case .audioMP3: "Just the sound, as an MP3 file."
        case .audioOpus: "Just the sound, as an Opus file: small, and very good at low bit rates. Stereo."
        case .audioCopy: "Just the sound, exactly as it is in the video."
        }
    }

    var isAudioOnly: Bool {
        switch self {
        case .audioAAC, .audioALAC, .audioFLAC, .audioMP3, .audioOpus, .audioCopy: true
        default: false
        }
    }

    var isStreamCopy: Bool { self == .keepQuality || self == .audioCopy }

    /// Presets that re-encode the picture with a hardware encoder.
    var reencodesVideo: Bool {
        switch self {
        case .appleHEVC, .appleH264, .smaller1080, .smaller720, .editing: true
        default: false
        }
    }

    var maxHeight: Int? {
        switch self {
        case .smaller1080: 1080
        case .smaller720: 720
        default: nil
        }
    }

    /// Whether the quality slider means anything for this preset.
    var usesQualitySlider: Bool {
        switch self {
        case .appleHEVC, .appleH264, .smaller1080, .smaller720: true
        default: false
        }
    }
}

/// The file type written. Raw names are the libavformat muxer names.
enum OutputContainer: String, CaseIterable, Identifiable, Sendable {
    case mp4, mov, matroska, ipod, flac, mp3, mka, ac3, eac3, opus, adts

    var id: String { rawValue }
    var formatName: String { self == .mka ? "matroska" : rawValue }

    var fileExtension: String {
        switch self {
        case .mp4: "mp4"
        case .mov: "mov"
        case .matroska: "mkv"
        case .ipod: "m4a"
        case .flac: "flac"
        case .mp3: "mp3"
        case .mka: "mka"
        case .ac3: "ac3"
        case .eac3: "eac3"
        case .opus: "opus"
        case .adts: "aac"
        }
    }

    var title: String {
        switch self {
        case .mp4: "MP4"
        case .mov: "QuickTime (MOV)"
        case .matroska: "Matroska (MKV)"
        case .ipod: "M4A"
        case .flac: "FLAC"
        case .mp3: "MP3"
        case .mka: "Matroska Audio (MKA)"
        case .ac3: "AC-3"
        case .eac3: "E-AC-3"
        case .opus: "Opus"
        case .adts: "AAC"
        }
    }

    /// The containers Keep Quality offers for a video.
    static let videoChoices: [OutputContainer] = [.mp4, .mov, .matroska]
    var isAppleBox: Bool { self == .mp4 || self == .mov || self == .ipod }
    var isMatroska: Bool { self == .matroska || self == .mka }
}

/// How the picture is turned or cut before it is written. The player's rotation, mirror and crop connect here (`PlayerModel.convertPicture`): rotation in
/// degrees clockwise (0, 90, 180, 270), mirror flags, and a crop as fractions of the picture (x, y, width, height from the top left).
struct ConvertPicture: Equatable, Sendable {
    var rotationDegrees = 0
    var flipHorizontal = false
    var flipVertical = false
    var crop: CGRect?

    static let neutral = ConvertPicture()

    /// `--rotate 90 --flip-h --flip-v --crop x,y,w,h` (fractions of the picture from the top left) of the command lines.
    static func parse(arguments args: [String]) -> ConvertPicture {
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        var crop: CGRect?
        if let text = value("--crop") {
            let n = text.split(separator: ",").compactMap { Double($0) }
            if n.count == 4, n[2] > 0, n[3] > 0 { crop = CGRect(x: n[0], y: n[1], width: n[2], height: n[3]) }
        }
        return ConvertPicture(rotationDegrees: value("--rotate").flatMap(Int.init) ?? 0, flipHorizontal: args.contains("--flip-h"),
                              flipVertical: args.contains("--flip-v"), crop: crop)
    }

    /// The player's geometry (crop, then mirror, then clockwise quarter turns, all on the picture as it is SHOWN, after the file's own rotation
    /// flag) as the picture stage needs it. The stage works on the STORED picture and the file's rotation flag turns the result afterwards, so for a
    /// file turned by `fileTurnsClockwise` quarter turns the crop rectangle is moved into stored space and the two mirrors swap when the file is
    /// turned a quarter. Turning commutes with the flag, so the owner's turns carry over unchanged.
    static func make(from geometry: VideoGeometry, shownSize: CGSize, fileTurnsClockwise: Int) -> ConvertPicture {
        guard !geometry.isDefault else { return .neutral }
        var picture = ConvertPicture()
        picture.rotationDegrees = ((geometry.turns % 4 + 4) % 4) * 90
        let f = ((fileTurnsClockwise % 4) + 4) % 4
        let swapped = f % 2 == 1
        picture.flipHorizontal = swapped ? geometry.flipVertical : geometry.flipHorizontal
        picture.flipVertical = swapped ? geometry.flipHorizontal : geometry.flipVertical
        let r = geometry.crop.rect(natural: shownSize)
        if !r.isWhole {
            let u0 = r.x, u1 = r.x + r.width, v0 = r.y, v1 = r.y + r.height
            let stored: CGRect
            switch f {
            case 1: stored = CGRect(x: v0, y: 1 - u1, width: v1 - v0, height: u1 - u0)
            case 2: stored = CGRect(x: 1 - u1, y: 1 - v1, width: u1 - u0, height: v1 - v0)
            case 3: stored = CGRect(x: 1 - v1, y: u0, width: v1 - v0, height: u1 - u0)
            default: stored = CGRect(x: u0, y: v0, width: u1 - u0, height: v1 - v0)
            }
            picture.crop = stored
        }
        return picture
    }
    var isNeutral: Bool { (rotationDegrees % 360 == 0) && !flipHorizontal && !flipVertical && (crop == nil || crop == CGRect(x: 0, y: 0, width: 1, height: 1)) }
}

enum HDRHandling: String, Sendable, CaseIterable { case automatic, toneMap }

/// Everything a job needs to know.
/// The permission to replace a file, given for that file and no other: its path, size, change date and file number.
enum Replaceable: Sendable, Equatable {
    case nothing
    case file(path: String, size: Int64, modified: Int64, number: UInt64)

    /// What is at `url` now.
    static func now(_ url: URL) -> Replaceable {
        var status = stat()
        // A folder is never something to replace.
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT != S_IFDIR else { return .nothing }
        return .file(path: url.path, size: Int64(status.st_size), modified: Int64(status.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(status.st_mtimespec.tv_nsec),
                     number: UInt64(status.st_ino))
    }
}

struct ConvertRequest: Sendable {
    var source: URL
    var destination: URL
    /// The program of a broadcast, or the quality of a list, to keep; nil keeps the one a player starts in, or the best.
    var program: ShownProgram?
    var preset: ConvertPreset = .keepQuality
    /// Keep Quality only: which container to write.
    var container: OutputContainer = .mp4
    /// 0 (smallest) to 1 (best).
    var quality = 0.6
    /// Cap on the picture height; nil keeps the size.
    var maxHeight: Int?
    /// Source stream indices to keep. Nil keeps every audio / subtitle track that can go in.
    var audioStreams: [Int]?
    /// With no tracks chosen by number: keep the sound in this language (any spelling: en, eng, English…); a file without it keeps its default track.
    var audioLanguage: String?
    var subtitleStreams: [Int]?
    /// A subtitle track drawn into the picture (re-encoding only).
    var burnSubtitle: Int?
    var subtitleStyle = ConvertSubtitleStyle()
    var picture = ConvertPicture.neutral
    /// The Video Adjustments (brightness ... deband) to apply with the player's own Metal stage, on the file's encoded values, before the picture is
    /// turned, cropped or scaled. Nil (or neutral) leaves the stage out of the path.
    var adjustments: PictureAdjustments?
    /// Convert to at most this many pictures a second (nil keeps the rate).
    var maxFrameRate: Double?
    /// HDR video: `.automatic` keeps HDR where the preset can hold it; `.toneMap` converts to standard range with the same GPU tone mapping as the H.264 preset.
    var hdrHandling = HDRHandling.automatic
    /// Deinterlace the picture (bwdif) while converting.
    var deinterlace = false
    /// "Automatic": look at the first pictures and deinterlace only if they really are interlaced (the plan sets `deinterlace` on its own copy).
    var deinterlaceAutomatic = false
    /// The sheet re-plans on every redraw on the main thread: it only reads a verdict already found (the probe finds it off the main thread) and never decodes pictures there.
    var interlaceFromCacheOnly = false
    /// Seconds in the source timeline; nil is the start / the end.
    var from: Double?
    var to: Double?
    /// Set by Record and by "convert" of a clip with a label to show in the Conversions window.
    var title: String?
    /// Everything that can go wrong is described, never thrown away; a recording of a live source uses the same writer.
    var isClip = false
    /// The destination's folder is made if it is gone (the recording folder, put in the Trash while a recording ran).
    var makesFolder = false
    /// What may be replaced at the destination: the one file that was there when the job was agreed to (the queue notes it), or nothing.
    /// nil: looked at when the run starts.
    var replaceable: Replaceable?

    var hasAdjustments: Bool { adjustments.map { !$0.isNeutral } ?? false }
    var trimmed: Bool { (from ?? 0) > 0.0005 || to != nil }
}

struct ConvertSubtitleStyle: Equatable, Sendable {
    var textColor: SubtitleStyle.TextColor = .white
    var background: SubtitleStyle.Background = .box
    var bottomMargin = SubtitleStyle.defaultMargin
    var scale = 1.0
    /// From the top of the picture to the lines that their author put there.
    var topMargin = 0.04
    /// Every line goes where the ordinary ones go.
    var ignoresPlaces = false

    /// The style of one of two tracks that are drawn into the same picture: the second one at the top, and below it the first one's own lines for the top.
    func ofTwo(second: Bool) -> ConvertSubtitleStyle {
        var style = self
        if second { style.bottomMargin = 0.84; style.ignoresPlaces = true } else { style.topMargin = 0.17 }
        return style
    }
}

/// What happens to one source track.
enum TrackAction: Equatable, Sendable {
    /// Packets go across untouched.
    case copy
    /// Packets go across untouched, with the HEVC tag Apple devices need.
    case copyRetagged(String)
    case encodeVideo(VideoEncode)
    case encodeAudio(AudioEncode)
    /// Text subtitles written as the MP4 text format.
    case convertSubtitle(String)
    /// The track is drawn into the picture.
    case burnIn
    case drop(String)

    var isDropped: Bool { if case .drop = self { true } else { false } }
}

struct VideoEncode: Equatable, Sendable {
    /// libavcodec encoder name: hevc_videotoolbox, h264_videotoolbox, prores_videotoolbox.
    var encoder: String
    var tenBit: Bool
    /// HDR video converted to standard range with Core Image.
    var toneMap: Bool
    var width: Int
    var height: Int
    /// Picture work that cannot stay on the video chip (burn-in, rotate, crop, tone mapping): frames go through Core Image on the GPU.
    var usesCoreImage: Bool
    /// The new file never goes above this many pictures a second (nil: the source's own rate).
    var frameRateCap: Double? = nil
    /// Interlaced pictures are deinterlaced (bwdif) before anything else; the frames come off the video chip for it.
    var deinterlace = false
    var hardwareEncoder: Bool { encoder.hasSuffix("_videotoolbox") }
}

struct AudioEncode: Equatable, Sendable {
    var encoder: String
    var bitRate: Int
    var channels: Int
    var hardwareEncoder: Bool { encoder.hasSuffix("_at") }
}

struct TrackPlan: Equatable, Identifiable, Sendable {
    var id: Int { sourceIndex }
    var sourceIndex: Int
    var kind: StreamInfo.Kind
    var title: String
    var action: TrackAction
    /// Plain words for the sheet and the report.
    var note: String?

    /// "Copy", "Encode with hevc_videotoolbox (hardware)", "Leave out".
    var actionDescription: String {
        switch action {
        case .copy: return "copy"
        case .copyRetagged: return "copy (tagged for Apple devices)"
        case .encodeVideo(let v): return "encode with \(v.encoder) (\(v.hardwareEncoder ? "hardware" : "software"))" + (v.usesCoreImage ? ", picture through Core Image on the GPU" : "") + (v.toneMap ? ", tone mapped to standard range" : "")
        case .encodeAudio(let a): return "encode with \(a.encoder) (\(a.hardwareEncoder ? "hardware" : "software"))"
        case .convertSubtitle(let name): return "convert to \(name)"
        case .burnIn: return "draw into the picture"
        case .drop(let why): return "leave out (\(why))"
        }
    }
}

struct ConvertPlan: Equatable, Sendable {
    var container: OutputContainer
    var tracks: [TrackPlan]
    /// Sentences for the sheet, in the order they matter.
    var notes: [String]
    var estimatedBytes: Int64
    var duration: Double
    /// Set when the job cannot run, with the reason in plain words.
    var blocker: String?
    var trimStart: Double?
    var trimEnd: Double?

    /// Tracks that end up as tracks of the new file (a subtitle drawn into the picture is not one).
    var keptTracks: [TrackPlan] { tracks.filter { if case .drop = $0.action { false } else if case .burnIn = $0.action { false } else { true } } }
    /// In an MP4 or MOV a sound track marked default is one that is switched on, and all of those play together; each marked track also gets a group of choices
    /// of its own, so the menus list only one. Sound and subtitles that are a choice keep the mark on the first one only (in an MKV every track has it).
    func keepsDefaultMark(_ track: TrackPlan, of source: MediaInfo) -> Bool {
        guard container.isAppleBox, track.kind == .audio || track.kind == .subtitle, let stream = source.streams.first(where: { $0.index == track.sourceIndex }) else { return true }
        let marked = keptTracks.prefix { $0.sourceIndex != track.sourceIndex }.compactMap { kept in source.streams.first { $0.index == kept.sourceIndex } }
            .filter { $0.kind == track.kind && $0.isDefault }
        if marked.isEmpty { return true }
        // A camera's microphones, music beside effects: from a file of the same family and without two languages, they are meant to be heard together.
        return track.kind == .audio && source.container.contains("mov") && Set((marked + [stream]).compactMap { LanguageCodes.normalize($0.language) }).count < 2
    }
    var isPureCopy: Bool { keptTracks.allSatisfy { if case .copy = $0.action { true } else if case .copyRetagged = $0.action { true } else { false } } }
    var reencodesVideo: Bool { keptTracks.contains { if case .encodeVideo = $0.action { true } else { false } } }
    var videoEncode: VideoEncode? {
        for t in keptTracks { if case .encodeVideo(let v) = t.action { return v } }
        return nil
    }
}

enum ConvertError: LocalizedError, Equatable {
    case cannot(String)
    case wouldOverwriteSource
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cannot(let why): why
        case .wouldOverwriteSource: "The new file would replace the original. Choose another name or folder."
        case .cancelled: "Canceled."
        case .failed(let why): why
        }
    }
}

/// Helpers for names and paths.
enum ConvertNaming {
    /// "Movie" + "mp4" in `folder`, numbered ("Movie 2.mp4") while a file of that name exists. Used for suggestions and for recordings.
    static func uniqueURL(in folder: URL, base: String, ext: String) -> URL {
        let safe = sanitized(base)
        var candidate = folder.appendingPathComponent(safe).appendingPathExtension(ext)
        var n = 2
        while isTaken(candidate) {
            candidate = folder.appendingPathComponent("\(safe) \(n)").appendingPathExtension(ext)
            n += 1
        }
        return candidate
    }

    /// True when the folder has an entry of this name, whatever it is. A link counts by itself, also one that leads nowhere: a writer that opens the
    /// name would otherwise write wherever the link points.
    static func isTaken(_ url: URL) -> Bool {
        var entry = stat()
        return lstat(url.path, &entry) == 0
    }

    /// How long a name made here may be, counted as the file system counts (a file name ends at 255): room is left for " part 02", a number, the
    /// extension and the hidden name a conversion writes under. 120 characters are usually far less; Korean ones, or one made of hundreds of marks, are not.
    static let nameUnits = 200

    /// The first `characters` of a name, fewer when they come to more than `units` for the file system: it counts a letter with its accents, or a
    /// Korean syllable, as the parts it is made of (é is two, 각 is three).
    static func fitting(_ name: String, characters: Int, units: Int) -> String {
        var out = "", left = units
        for character in name.prefix(characters) {
            left -= String(character).decomposedStringWithCanonicalMapping.utf16.count
            if left < 0 { break }
            out.append(character)
        }
        return out
    }

    /// A name without the dots and spaces in front: a dot there hides the file. Looked at code by code, because a dot with a mark on it is another
    /// character to Swift and still a dot to the file system; marks left without a letter go too.
    static func withoutLeadingDots(_ name: String) -> String {
        let codes = name.unicodeScalars
        let start = codes.firstIndex { code in
            !(code == "." || code.properties.isWhitespace || code.properties.generalCategory == .nonspacingMark || code.properties.generalCategory == .enclosingMark)
        }
        return String(codes[(start ?? codes.endIndex)...])
    }

    /// A title (of a video, a station, a playlist entry: text from outside) as a file name. No folder separators, control characters or direction
    /// marks; no dot in front, which would hide the file; never longer than a file name may be.
    static func sanitized(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/:\\\0").union(.controlCharacters)
        let cleaned = withoutLeadingDots(name.components(separatedBy: bad).joined(separator: " "))
        let limited = fitting(cleaned, characters: 120, units: nameUnits).trimmingCharacters(in: .whitespaces)
        return limited.isEmpty ? "Untitled" : limited
    }

    /// A recording's name: "Station 2026-12-17 at 14.05.33" (colons are not allowed in file names on a Mac).
    static func recordingBase(_ title: String, date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        // A long title is cut before the date is added: names end at 120 characters, and without its date every recording of that video would ask for
        // the same name. 88 leaves room for " part 02" as well.
        // Counted as the file system does too: 160 for the title leaves room for the date and " part 02".
        return "\(sanitized(fitting(sanitized(title), characters: 88, units: 160))) \(f.string(from: date))"
    }

    /// True when both names reach the same file (symbolic links, ../ and case on this volume included).
    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let ra = a.resolvingSymlinksInPath().standardizedFileURL
        let rb = b.resolvingSymlinksInPath().standardizedFileURL
        if ra.path == rb.path { return true }
        if let ida = try? ra.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
           let idb = try? rb.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier {
            return ida.isEqual(idb)
        }
        // The destination does not exist yet: its folder plus name decide (case-insensitive volume).
        let fa = ra.deletingLastPathComponent().path.lowercased() + "/" + ra.lastPathComponent.lowercased()
        let fb = rb.deletingLastPathComponent().path.lowercased() + "/" + rb.lastPathComponent.lowercased()
        return fa == fb
    }
}

/// The size a conversion is expected to reach, for the sheet. Constant-quality encodes cannot know it exactly, so this is "about".
enum ConvertEstimate {
    /// Bits per pixel per frame for the quality slider (0...1), by codec.
    static func bitsPerPixel(codec: String, quality: Double) -> Double {
        let q = min(max(quality, 0), 1)
        switch codec {
        case "h264_videotoolbox": return 0.03 + q * q * 0.20
        case "hevc_videotoolbox": return 0.015 + q * q * 0.12
        case "prores_videotoolbox": return 0.0   // fixed rate, see proResRate
        default: return 0.05
        }
    }

    /// ProRes 422 is about 147 Mbit/s at 1080p30; it scales with the pixel count and frame rate.
    static func proResBitsPerSecond(width: Int, height: Int, fps: Double) -> Double {
        147_000_000 * Double(width * height) / (1920 * 1080) * (fps / 30)
    }

    static func videoBitsPerSecond(encode: VideoEncode, fps: Double, quality: Double) -> Double {
        let f = fps > 0 ? fps : 30
        if encode.encoder == "prores_videotoolbox" { return proResBitsPerSecond(width: encode.width, height: encode.height, fps: f) }
        return bitsPerPixel(codec: encode.encoder, quality: quality) * Double(encode.width * encode.height) * f
    }

    static func describe(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

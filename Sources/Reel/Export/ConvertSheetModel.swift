import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// What the Convert, Export Clip and Extract Audio sheets edit. Pure state plus the planner: the view only shows it.
@MainActor
@Observable
final class ConvertSheetModel {
    enum Mode: Equatable {
        case convert, clip, extractAudio

        var title: String {
            switch self {
            case .convert: "Convert"
            case .clip: "Export Clip"
            case .extractAudio: "Extract Audio"
            }
        }

        var presets: [ConvertPreset] {
            switch self {
            case .convert, .clip: [.keepQuality, .appleHEVC, .appleH264, .smaller1080, .smaller720, .editing, .audioAAC, .audioALAC, .audioFLAC, .audioMP3, .audioOpus]
            case .extractAudio: [.audioCopy, .audioAAC, .audioALAC, .audioFLAC, .audioMP3, .audioOpus]
            }
        }

        var actionTitle: String { self == .extractAudio ? "Extract…" : (self == .clip ? "Export…" : "Convert…") }
    }

    /// What the playing video offers (nil when the sheet was opened without a video).
    struct Context: Sendable {
        var audioStreamIndex: Int?
        var subtitleStreamIndex: Int?
        var loopStart: Double?
        var loopEnd: Double?
        var picture = ConvertPicture.neutral
        /// The Video Adjustments sliders that are set (nil when none are): they go into the new file through the player's own stage.
        var adjustments: PictureAdjustments?
        var style = ConvertSubtitleStyle()
        var clipStart: Double?
        var clipEnd: Double?
        /// The length the player shows for a recording whose clock jumps (nil: the file's own figure holds).
        var joinedLength: Double?
        /// The program or quality the window shows: only its tracks are offered and kept.
        var program: ShownProgram?
    }

    let mode: Mode
    private(set) var source: URL
    private(set) var info: MediaInfo?
    private(set) var probeError: String?
    private(set) var isProbing = false
    /// The closed-caption channels inside the source's picture data (found while the file is read; empty when it has none or is not a local file).
    private(set) var captionChannels: [CaptionChannel] = []
    var context: Context

    var preset: ConvertPreset { didSet { presetChanged() } }
    var container: OutputContainer = .mp4
    var quality: Double
    /// 0 keeps the size.
    var maxHeight = 0
    /// 0 keeps the picture rate; otherwise the most pictures a second the new file has.
    var maxFrameRate = 0
    var toneMapHDR = false
    /// Automatic (the default) deinterlaces only a picture that really is interlaced; Always and Never are the owner's word.
    var deinterlaceMode = DeinterlaceChoice.Mode.automatic
    var deinterlace: Bool {
        get { deinterlaceMode == .on }
        set { deinterlaceMode = newValue ? .on : .off }
    }
    static let frameRateChoices = [0, 60, 30, 25, 24]
    var audioSelection: Set<Int> = []
    /// Keep the sound in this language (a code as the file spells it, normalized); nil keeps the tracks ticked below. In a batch it is the choice that
    /// carries to every file, since track numbers differ from file to file.
    var audioLanguage: String?
    /// The other files of a batch (the first one is `source`, whose tracks the lists show); empty for a single conversion.
    var batchSources: [URL] = []
    var isBatch: Bool { batchSources.count > 1 }
    var subtitleSelection: Set<Int> = []
    var burnSubtitle: Int?
    var fromText = ""
    var toText = ""
    private(set) var sourceBytes: Int64?

    static let heightChoices = [0, 2160, 1440, 1080, 720, 480]

    init(mode: Mode, source: URL, context: Context = Context(), defaults: ExportPreferences? = nil) {
        self.mode = mode
        self.source = Self.withoutDiscMenu(source)
        self.context = context
        quality = (defaults ?? ExportPreferences.shared).defaultQuality
        preset = mode.presets.first!
        if mode == .extractAudio { preset = .audioCopy }
        if mode == .convert { preset = .appleHEVC }
        if mode == .clip { preset = .keepQuality }
        if let a = context.clipStart { fromText = Self.timeText(a) }
        if let b = context.clipEnd { toText = Self.timeText(b) }
    }

    /// The languages the file's sound tracks are in: (normalized code, name).
    var languageChoices: [(code: String, name: String)] {
        var seen = Set<String>()
        var out: [(String, String)] = []
        for stream in info?.audioStreams ?? [] {
            guard let code = LanguageCodes.normalize(stream.language), seen.insert(code).inserted else { continue }
            out.append((code, Locale(identifier: "en_US").localizedString(forLanguageCode: code)?.capitalized ?? code))
        }
        return out
    }

    /// Chooses the sound language (nil: the ticked tracks) and ticks the tracks of this file that are in it.
    func selectAudioLanguage(_ code: String?) {
        audioLanguage = code
        guard let code, let streams = info?.audioStreams else { return }
        let matching = streams.filter { LanguageCodes.normalize($0.language) == code }.map(\.index)
        if !matching.isEmpty { audioSelection = Set(matching) }
    }

    /// A time as the From and To fields show it: with the fraction of a second when there is one, so a cut taken from a loop or a bookmark is not moved.
    static func timeText(_ seconds: Double) -> String {
        let millis = (min(max(0, seconds), TimeFormatting.maximumSeconds) * 1000).rounded()
        let whole = (millis / 1000).rounded(.down)
        let text = clockText(whole)
        let fraction = Int(millis - whole * 1000)
        guard fraction > 0 else { return text }
        var digits = String(format: "%03d", fraction)
        while digits.hasSuffix("0") { digits.removeLast() }
        return "\(text).\(digits)"
    }

    private static func clockText(_ seconds: Double) -> String { TimeFormatting.clock(seconds, forceHours: seconds >= 3600) }

    // MARK: Probing

    @ObservationIgnored private var readingCount = 0
    /// What the window shows, for the reading in hand.
    @TaskLocal private nonisolated static var readingProgram: ShownProgram?
    /// The reading of one file (replaced in tests); run off the main thread.
    @ObservationIgnored var read: @Sendable (URL, _ wantsCaptions: Bool) -> Result<(MediaInfo, [CaptionChannel]), Error> = { url, wantsCaptions in
        Result {
            let info = try MediaProbe.probe(url, sharesNetworkSession: false)
            guard wantsCaptions else { return (info, []) }
            // Judged and searched in the picture that is kept, which need not be the file's first.
            var kept = info
            let elsewhere = info.streamsOfOtherPrograms(ConvertSheetModel.readingProgram)
            kept.streams.removeAll { elsewhere.contains($0.index) }
            _ = InterlaceDetector.detect(info: kept)
            return (info, url.isFileURL ? CaptionCarrying.channels(of: url, stream: kept.primaryVideo?.index) : [])
        }
    }

    /// Reads the file's tracks off the main thread. The result decides the track lists and the plan.
    func probe() async {
        readingCount += 1
        let reading = readingCount
        isProbing = true
        probeError = nil
        let url = source
        let wantsCaptions = mode != .extractAudio
        let read = read
        let program = context.program
        let result = await Task.detached(priority: .userInitiated) { Self.$readingProgram.withValue(program) { read(url, wantsCaptions) } }.value
        // Another file was chosen while this one was being read: its own reading answers for it.
        guard reading == readingCount else { return }
        isProbing = false
        switch result {
        case .success((var found, let channels)):
            if let length = context.joinedLength { found.duration = length }
            // A broadcast with several programs, a list with several qualities: the sheet offers the tracks of the one the window shows.
            let whole = found
            let elsewhere = found.streamsOfOtherPrograms(context.program)
            found.streams.removeAll { elsewhere.contains($0.index) }
            info = found
            captionChannels = channels
            sourceBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            audioSelection = Set(found.audioStreams.map(\.index))
            if mode == .extractAudio {
                // The window's sound may be one of the quality or program left out (a list with several qualities plays the first of them).
                let window = context.audioStreamIndex.flatMap { whole.counterpart(ofSound: $0, leavingOut: elsewhere) }
                audioSelection = Set([window ?? found.audioStreams.first(where: \.isDefault)?.index ?? found.audioStreams.first?.index].compactMap { $0 })
            } else if let chosen = context.audioStreamIndex, found.audioStreams.contains(where: { $0.index == chosen }) {
                audioSelection = Set(found.audioStreams.map(\.index))
            }
            subtitleSelection = Set(found.subtitleStreams.map(\.index))
            presetChanged()
        case .failure(let error):
            info = nil
            captionChannels = []
            probeError = "Reel cannot read this file (\(error.localizedDescription))."
        }
    }

    /// A disc menu has no end (a held picture or a loop), so the disc's film stands in for it.
    static func withoutDiscMenu(_ url: URL) -> URL {
        // A whole disc opens at its menu when the Settings say so; a bare address would be read that way by the converter too.
        let atMenu = DiscSelection.choice(from: url)?.menu != nil || (url.fragment == nil && DiscSelection.startsAtMenu && DiscDetector.detect(url) != nil)
        return atMenu ? DiscSelection.url(url, choosing: nil, explicitMain: true) : url
    }

    func choose(source url: URL) async {
        source = Self.withoutDiscMenu(url)
        context.joinedLength = nil
        context.program = nil
        info = nil
        captionChannels = []
        burnSubtitle = nil
        await probe()
    }

    private func presetChanged() {
        if !preset.reencodesVideo { burnSubtitle = nil }
        if preset == .keepQuality, let info, let v = info.primaryVideo {
            // The container that suits the picture: MP4 for what Apple plays, otherwise Matroska.
            if !ContainerFit.videoFits(v.codecName, in: container) { container = .matroska }
        }
    }

    // MARK: Request and plan

    var fromSeconds: Double? { Self.parse(fromText) }
    var toSeconds: Double? { Self.parse(toText) }
    var timesAreValid: Bool {
        (fromText.trimmingCharacters(in: .whitespaces).isEmpty || fromSeconds != nil) && (toText.trimmingCharacters(in: .whitespaces).isEmpty || toSeconds != nil)
    }

    private static func parse(_ text: String) -> Double? {
        if case .absolute(let s)? = TimeExpression.parse(text) { return s }
        return nil
    }

    func request(destination: URL) -> ConvertRequest {
        var r = ConvertRequest(source: source, destination: destination, preset: preset)
        r.container = container
        r.quality = quality
        r.maxHeight = maxHeight == 0 ? nil : maxHeight
        r.maxFrameRate = maxFrameRate == 0 || !preset.reencodesVideo ? nil : Double(maxFrameRate)
        r.hdrHandling = toneMapHDR && preset.reencodesVideo ? .toneMap : .automatic
        r.deinterlace = deinterlaceMode == .on && preset.reencodesVideo
        r.deinterlaceAutomatic = deinterlaceMode == .automatic && preset.reencodesVideo
        r.interlaceFromCacheOnly = true
        r.program = context.program
        r.audioStreams = Array(audioSelection).sorted()
        r.audioLanguage = audioLanguage
        r.subtitleStreams = Array(subtitleSelection).sorted()
        r.burnSubtitle = burnSubtitle
        r.subtitleStyle = context.style
        r.picture = context.picture
        r.adjustments = context.adjustments
        r.from = fromSeconds
        r.to = toSeconds
        r.isClip = mode == .clip
        return r
    }

    func plan(for preset: ConvertPreset? = nil) -> ConvertPlan? {
        guard let info else { return nil }
        var r = request(destination: source.deletingLastPathComponent().appendingPathComponent("x"))
        if let preset { r.preset = preset }
        var plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: sourceBytes)
        if !timesAreValid { plan.blocker = "A time is not in a form Reel knows. Try 1:23, 83.5 or 1h2m." }
        return plan
    }

    var currentPlan: ConvertPlan? { plan() }

    /// Where a copied cut would really begin, once it has been looked up: the question and how many seconds early the answer is.
    private(set) var cutStartFound: (key: String, seconds: Double)?

    /// What the look-up depends on; nil when no picture is copied from a time later than the start.
    var cutStartKey: String? {
        guard let plan = currentPlan, plan.blocker == nil, let trim = plan.trimStart, trim > 0, let video = info?.primaryVideo, 
              plan.keptTracks.contains(where: { track in
                  guard track.sourceIndex == video.index else { return false }
                  if case .copy = track.action { return true }
                  if case .copyRetagged = track.action { return true }
                  return false
              }) else { return nil }
        return "\(source.absoluteString)|\(video.index)|\(trim)"
    }

    func findCutStart() async {
        guard let key = cutStartKey, cutStartFound?.key != key, let plan = currentPlan, let trim = plan.trimStart, let index = info?.primaryVideo?.index else { return }
        // Not for every letter typed into the From field.
        try? await Task.sleep(for: .milliseconds(250))
        if Task.isCancelled { return }
        let url = source
        let found = await Task.detached(priority: .userInitiated) { MediaConverter.earlierStart(of: url, videoIndex: index, trim: trim) }.value
        if let found, cutStartKey == key { cutStartFound = (key, found) }
    }

    /// The plan's notes, with the general warning about a copied cut replaced by the figure once it is known.
    func notes(of plan: ConvertPlan) -> [String] {
        guard let found = cutStartFound, found.key == cutStartKey else { return plan.notes }
        return plan.notes.compactMap { note in
            guard note == ConvertPlanner.keyFrameNote else { return note }
            return found.seconds >= 0.1 ? String(format: "The new file begins %.1f seconds earlier than asked, at the nearest complete picture.", found.seconds) : nil
        }
    }

    /// What happens to the source's closed captions in the file the current choices make (nil without any, or when only sound is kept).
    var captionPlan: CaptionCarrying.Plan? {
        guard mode != .extractAudio, let info, let plan = currentPlan, plan.blocker == nil else { return nil }
        let result = ConvertCaptions.plan(channels: captionChannels, info: info, convertPlan: plan)
        return result.outcome == .nothingToKeep ? nil : result
    }

    /// "about 1.2 GB" for a preset, for the pop-up.
    func sizeText(for preset: ConvertPreset) -> String {
        guard let p = plan(for: preset), p.blocker == nil, p.estimatedBytes > 0 else { return "" }
        return "about " + ConvertEstimate.describe(bytes: p.estimatedBytes)
    }

    func useLoopRange() {
        guard let a = context.loopStart, let b = context.loopEnd else { return }
        fromText = Self.timeText(a)
        toText = Self.timeText(b)
    }

    var hasLoopRange: Bool { context.loopStart != nil && context.loopEnd != nil }

    // MARK: Destination

    /// The name offered in the save panel.
    func suggestedName(for plan: ConvertPlan) -> String {
        var base = source.deletingPathExtension().lastPathComponent
        if mode == .clip {
            let a = fromSeconds ?? 0
            let b = toSeconds ?? info?.duration ?? 0
            base += " clip \(Self.clockText(a).replacingOccurrences(of: ":", with: "."))-\(Self.clockText(b).replacingOccurrences(of: ":", with: "."))"
        } else if mode == .extractAudio {
            base += " audio"
        } else if plan.container.fileExtension == source.pathExtension.lowercased() {
            base += " converted"
        }
        return ConvertNaming.sanitized(base) + "." + plan.container.fileExtension
    }

    func startingFolder() -> URL {
        let saved = ExportPreferences.shared.exportFolderPath
        if !saved.isEmpty, FileManager.default.fileExists(atPath: saved) { return URL(fileURLWithPath: saved, isDirectory: true) }
        return source.isFileURL ? source.deletingLastPathComponent() : ExportPreferences.defaultRecordingFolder
    }
}

import SwiftUI
import Translation

/// What the Translate Subtitles sheet knows: the languages this Mac can translate between, which pair is chosen and whether its models are on
/// this Mac.
@MainActor
@Observable
final class TranslateSubtitlesChoices {
    struct Language: Identifiable, Equatable {
        let id: String
        let name: String
    }

    private(set) var languages: [Language] = []
    var sourceID = "" { didSet { if sourceID != oldValue { Task { await refreshStatus() } } } }
    var targetID = "" { didSet { if targetID != oldValue { Task { await refreshStatus() } } } }
    private(set) var status: TranslationPairStatus?
    private(set) var isLoading = true
    private(set) var isDownloading = false
    private(set) var failure: String?
    /// Set when the viewer asks for the download: an invisible view in the sheet turns it into the system's own download window.
    var downloadConfiguration: TranslationSession.Configuration?
    private(set) var sourceNote = ""

    private let translator: any SubtitleTranslating
    let sourceTitle: String
    let generatesFirst: Bool

    init(translator: any SubtitleTranslating, sourceTitle: String, generatesFirst: Bool) {
        self.translator = translator
        self.sourceTitle = sourceTitle
        self.generatesFirst = generatesFirst
    }

    var canTranslate: Bool { status == .installed && !sourceID.isEmpty && !targetID.isEmpty && !isDownloading && !isLoading }
    var canDownload: Bool { status == .needsDownload && !isDownloading }

    private func name(_ id: String) -> String { languages.first { $0.id == id }?.name ?? TranslationLanguages.name(id) }

    /// The line under the pickers. One fixed place, so nothing moves when it changes.
    var statusText: String {
        if isLoading { return "Looking for the languages this Mac can translate…" }
        if let failure { return failure }
        if languages.isEmpty { return "This Mac cannot translate on the device." }
        if isDownloading { return "Downloading the language models… macOS shows the progress." }
        guard !sourceID.isEmpty, !targetID.isEmpty else { return "Choose the language of the subtitles and the language you want." }
        if TranslationLanguages.sameLanguage(sourceID, targetID) { return "Choose two different languages." }
        let pair = "\(name(sourceID)) to \(name(targetID))"
        switch status {
        case .installed:
            return generatesFirst ? "Ready: \(pair) is on this Mac. Reel makes the subtitles from the sound first, then translates them. Nothing is sent anywhere."
                                  : "Ready: \(pair) is on this Mac. Nothing is sent anywhere."
        case .needsDownload: return "\(pair) is not on this Mac yet. Download it first; macOS does the download and shows its progress."
        case .unsupported: return "This Mac cannot translate \(pair)."
        case nil: return sourceNote
        }
    }

    func load(sourceLanguage: String?, preferredTarget: String, sampleTexts: @Sendable () async -> [String]) async {
        isLoading = true
        let ids = await translator.supportedLanguages()
        languages = ids.map { Language(id: $0, name: TranslationLanguages.name($0)) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        var source = TranslationLanguages.match(sourceLanguage, in: ids)
        if source == nil {
            let samples = await sampleTexts()
            source = TranslationLanguages.match(TranslationLanguages.detect(samples), in: ids)
            if source != nil { sourceNote = "" }
        }
        let target = TranslationLanguages.defaultTarget(preferred: preferredTarget, supported: ids, source: source)
        sourceID = source ?? ""
        targetID = target ?? ""
        isLoading = false
        await refreshStatus()
    }

    func refreshStatus() async {
        guard !sourceID.isEmpty, !targetID.isEmpty, !TranslationLanguages.sameLanguage(sourceID, targetID) else { status = nil; return }
        let pair = (sourceID, targetID)
        let result = await translator.status(from: pair.0, to: pair.1)
        if (sourceID, targetID) == pair { status = result }
    }

    func requestDownload() {
        guard canDownload else { return }
        isDownloading = true
        failure = nil
        downloadConfiguration = TranslationSession.Configuration(source: Locale.Language(identifier: sourceID), target: Locale.Language(identifier: targetID))
    }

    /// The system's window closed (the models are on this Mac, or the viewer said no).
    func downloadEnded(error: Error?) async {
        downloadConfiguration = nil
        isDownloading = false
        if let error, !(error is CancellationError) { failure = "The download did not finish: \(error.localizedDescription)" }
        await refreshStatus()
    }
}

/// Subtitles ▸ Translate Subtitles…: choose the two languages, then start. Every control keeps its size whatever the state.
struct TranslateSubtitlesSheet: View {
    let model: PlayerModel
    @State private var choices: TranslateSubtitlesChoices
    @Environment(\.dismiss) private var dismiss

    init(model: PlayerModel) {
        self.model = model
        let source = model.translationSourceResult.source
        _choices = State(initialValue: TranslateSubtitlesChoices(translator: model.subtitleTranslator, sourceTitle: source?.title ?? "", generatesFirst: source?.kind == .generateFirst))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Translate Subtitles")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.hdrWhite)
                .accessibilityAddTraits(.isHeader)
            Text(introduction)
                .font(.callout)
                .foregroundStyle(.hdrWhite(0.7))
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: 62, alignment: .topLeading)
            languageRow("Translate from", selection: $choices.sourceID, label: "Language of the subtitles")
            languageRow("Translate to", selection: $choices.targetID, label: "Language to translate into")
            Text(choices.statusText)
                .font(.callout)
                .foregroundStyle(.hdrWhite(0.7))
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: 48, alignment: .topLeading)
                .accessibilityLabel("Status")
                .accessibilityValue(choices.statusText)
            HStack(spacing: 10) {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 90)
                Spacer(minLength: 0)
                Button("Download Languages") { choices.requestDownload() }
                    .frame(width: 170)
                    .disabled(!choices.canDownload)
                    .accessibilityHint("Downloads the translation models for this pair through macOS")
                Button("Translate") {
                    let (source, target) = (choices.sourceID, choices.targetID)
                    dismiss()
                    model.translateSubtitles(from: source, to: target)
                }
                .keyboardShortcut(.defaultAction)
                .frame(width: 110)
                .disabled(!choices.canTranslate)
            }
        }
        .padding(20)
        .frame(width: 460, height: 340)
        // The system's own download window hangs off this invisible view; it exists only while the viewer has asked for a download.
        .background(
            Color.clear
                .frame(width: 0, height: 0)
                .translationTask(choices.downloadConfiguration) { session in
                    do {
                        try await session.prepareTranslation()
                        await choices.downloadEnded(error: nil)
                    } catch {
                        await choices.downloadEnded(error: error)
                    }
                }
                .accessibilityHidden(true)
        )
        .task {
            let source = model.translationSourceResult.source
            let model = model
            await choices.load(sourceLanguage: source?.language, preferredTarget: model.preferences.preferredSubtitleLanguage) { await model.sampleTextsForLanguageDetection() }
        }
    }

    private var introduction: String {
        if choices.generatesFirst {
            return "This video has no subtitles. Reel makes them from the sound on this Mac, then translates them into the language you choose. Nothing leaves the Mac."
        }
        return "Reel translates the subtitle track \u{201C}\(choices.sourceTitle)\u{201D} on this Mac and adds the result as a new track. The text never leaves the Mac."
    }

    private func languageRow(_ title: String, selection: Binding<String>, label: String) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .foregroundStyle(.hdrWhite)
                .frame(width: 120, alignment: .leading)
            Picker(title, selection: selection) {
                if selection.wrappedValue.isEmpty { Text("Choose a language").tag("") }
                ForEach(choices.languages) { language in
                    Text(language.name).tag(language.id)
                }
            }
            .hdrControl()
            .labelsHidden()
            .frame(width: 280)
            .disabled(choices.isLoading || choices.isDownloading)
            .accessibilityLabel(label)
        }
    }
}

extension PlayerModel {
    /// The first lines of the source track, for finding out which language they are in when the track does not say.
    func sampleTextsForLanguageDetection() async -> [String] {
        guard let source = translationSourceResult.source else { return [] }
        switch source.kind {
        case .external(let id):
            return externalSubtitles.first { $0.id == id }.map { Array($0.track.all.compactMap(\.text).prefix(200)) } ?? []
        case .generated:
            return generated.cues.prefix(200).map(\.text)
        case .embedded(let index):
            guard let url else { return [] }
            let interrupt = newSubtitleRead("language"), systemClock = engineKind == .native
            return await Task.detached(priority: .utility) {
                let cues: [SubtitleCue]
                do { cues = try SubtitleFile.$systemClock.withValue(systemClock) { try SubtitleFile.loadEmbedded(of: url, streamIndex: index, interrupt: interrupt) } }
                catch { cues = (error as? PartialSubtitleTrack)?.cues ?? [] }
                return Array(cues.compactMap(\.text).prefix(200))
            }.value
        case .generateFirst:
            return []
        }
    }
}

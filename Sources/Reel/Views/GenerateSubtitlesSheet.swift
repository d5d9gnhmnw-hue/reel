import SwiftUI

/// What the language sheet knows: the languages the speech engine offers on this Mac, which ones are installed, and the download in progress.
@MainActor
@Observable
final class GenerateSubtitlesChoices {
    struct Choice: Identifiable, Equatable {
        let id: String
        let locale: Locale
        let name: String
        let isInstalled: Bool
    }

    private(set) var choices: [Choice] = []
    var selectedID = ""
    private(set) var isLoading = true
    private(set) var isDownloading = false
    private(set) var downloadFraction = 0.0
    private(set) var failure: String?

    private let transcriber: any SpeechTranscribing

    init(transcriber: any SpeechTranscribing) { self.transcriber = transcriber }

    var selected: Choice? { choices.first { $0.id == selectedID } }
    var canGenerate: Bool { selected?.isInstalled == true && !isDownloading }
    var canDownload: Bool { selected.map { !$0.isInstalled } == true && !isDownloading }

    /// The line under the language list. One fixed place, so nothing moves when it changes.
    var statusText: String {
        if isLoading { return "Looking for the languages this Mac can transcribe…" }
        if let failure { return failure }
        if choices.isEmpty { return "This Mac cannot transcribe speech on the device." }
        if isDownloading { return "Downloading the language model… \(Int((downloadFraction * 100).rounded(.down)))%" }
        guard let selected else { return "Choose the language spoken in this video." }
        if selected.isInstalled { return "Ready: the \(selected.name) model is on this Mac. Nothing is sent anywhere." }
        return "The \(selected.name) model is not on this Mac yet. Download it first; macOS does the download and shows its progress."
    }

    func load(trackLanguage: String?) async {
        isLoading = true
        guard let lists = await transcriber.languageLists() else {
            choices = []
            failure = SpeechWording.notAnswering
            isLoading = false
            return
        }
        failure = nil
        let supported = lists.supported, installed = lists.installed
        choices = supported.map {
            Choice(id: SpeechLocalePicker.key($0), locale: $0, name: SpeechLocalePicker.displayName($0), isInstalled: SpeechLocalePicker.isInstalled($0, in: installed))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if let pick = SpeechLocalePicker.defaultLocale(trackLanguage: trackLanguage, supported: supported, installed: installed) {
            selectedID = SpeechLocalePicker.key(pick)
        } else {
            selectedID = choices.first?.id ?? ""
        }
        isLoading = false
    }

    func download() async {
        guard let selected, !selected.isInstalled else { return }
        isDownloading = true
        downloadFraction = 0
        failure = nil
        do {
            try await transcriber.installModel(for: selected.locale) { [weak self] fraction in
                Task { @MainActor in self?.downloadFraction = fraction }
            }
            let installed = await transcriber.installedLocales()
            choices = choices.map { Choice(id: $0.id, locale: $0.locale, name: $0.name, isInstalled: SpeechLocalePicker.isInstalled($0.locale, in: installed)) }
        } catch {
            failure = "The download did not finish: \(error.localizedDescription)"
        }
        isDownloading = false
    }
}

/// Subtitles ▸ Generate Subtitles…: pick the spoken language, then start. Every control keeps its size whatever the state.
struct GenerateSubtitlesSheet: View {
    let model: PlayerModel
    @State private var choices: GenerateSubtitlesChoices
    @Environment(\.dismiss) private var dismiss

    init(model: PlayerModel) {
        self.model = model
        _choices = State(initialValue: GenerateSubtitlesChoices(transcriber: model.speechTranscriber))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Generate Subtitles")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.hdrWhite)
                .accessibilityAddTraits(.isHeader)
            Text("Reel listens to the sound of this video on this Mac and writes the words as subtitles. The sound and the text never leave the Mac. It starts where you are watching, then does the rest.")
                .font(.callout)
                .foregroundStyle(.hdrWhite(0.7))
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: 62, alignment: .topLeading)
            HStack(spacing: 10) {
                Text("Language spoken")
                    .foregroundStyle(.hdrWhite)
                    .frame(width: 120, alignment: .leading)
                Picker("Language spoken", selection: $choices.selectedID) {
                    ForEach(choices.choices) { choice in
                        Text(choice.isInstalled ? choice.name : choice.name + " (download needed)").tag(choice.id)
                    }
                }
                .hdrControl()
                .labelsHidden()
                .frame(width: 280)
                .disabled(choices.isLoading || choices.isDownloading)
                .accessibilityLabel("Language spoken in this video")
            }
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
                Button("Download Language") { Task { await choices.download() } }
                    .frame(width: 160)
                    .disabled(!choices.canDownload)
                    .accessibilityHint("Downloads the speech model for the chosen language through macOS")
                Button("Generate") {
                    if let locale = choices.selected?.locale {
                        dismiss()
                        model.generateSubtitles(locale: locale)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .frame(width: 110)
                .disabled(!choices.canGenerate)
            }
        }
        .padding(20)
        .frame(width: 460, height: 262)
        .task { await choices.load(trackLanguage: model.selectedAudioStream?.language) }
    }
}

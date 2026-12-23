import SwiftUI

/// Subtitles ▸ Find Subtitles Online… (off until the owner adds their own OpenSubtitles API key in Settings).
struct SubtitleSearchMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        let reason = model?.onlineSubtitlesUnavailableReason ?? MenuReasons.noVideo
        Button("Find Subtitles Online…") { model?.openOnlineSearch() }
            .disabled(model?.onlineSubtitlesUnavailableReason != nil || model == nil)
            .help(model?.onlineSubtitlesUnavailableReason == nil && model != nil ? "" : reason)
    }
}

/// The sheet of Find Subtitles Online…: first what is sent (once), then the results, then the offer to sync. One fixed size for every step.
struct SubtitleSearchSheet: View {
    @Bindable var model: PlayerModel

    static let size = CGSize(width: 560, height: 430)
    private static let listHeight: CGFloat = 220

    private var state: OnlineSubtitleState { model.online }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Find Subtitles Online")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.hdrWhite)
                .accessibilityAddTraits(.isHeader)
            Group {
                switch state.phase {
                case .consent: consent
                case .done: done
                default: search
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            buttons
        }
        .padding(20)
        .frame(width: Self.size.width, height: Self.size.height)
    }

    // MARK: Consent

    static func sentLines(for query: OnlineSubtitleQuery?, size: UInt64?) -> [String] {
        guard let query else { return ["Working out what to send…"] }
        var lines: [String] = []
        if let hash = query.movieHash { lines.append("File fingerprint: \(hash) (made from the file size \(size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "") and 128 KB of the file)") }
        else { lines.append("No file fingerprint (the file is too small or not on this Mac)") }
        lines.append("Title from the file name: \(query.title ?? "") " + [query.year.map { "(\($0))" }, query.season.map { "season \($0)" }, query.episode.map { "episode \($0)" }].compactMap { $0 }.joined(separator: ", "))
        return lines
    }

    private var consent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Reel will contact OpenSubtitles with your own API key. This is what it sends, and nothing else:")
                .foregroundStyle(.hdrWhite(0.8))
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Self.sentLines(for: state.query, size: state.fileSize), id: \.self) { line in
                    Text("\u{2022} " + line).foregroundStyle(.hdrWhite).fixedSize(horizontal: false, vertical: true)
                }
                Text("\u{2022} The language you pick, and your API key (and your account when you download).").foregroundStyle(.hdrWhite)
            }
            Text("Not sent: the file's name beyond that title, its folder or any other path, or anything about what you watch. Requests go only to api.opensubtitles.com over HTTPS; the files come from opensubtitles.com. This question is asked once.")
                .font(.callout)
                .foregroundStyle(.hdrWhite(0.7))
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }

    // MARK: Search and results

    private var search: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("Language").foregroundStyle(.hdrWhite).frame(width: 80, alignment: .leading)
                Picker("Language", selection: $model.online.language) {
                    ForEach(OnlineSubtitleLanguages.all, id: \.code) { Text($0.name).tag($0.code) }
                }
                .labelsHidden()
                .frame(width: 240)
                .disabled(state.isBusy)
                .accessibilityLabel("Subtitle language")
                Button("Search") { model.runOnlineSearch() }
                    .frame(width: 90)
                    .disabled(state.isBusy || state.query == nil)
            }
            List(selection: $model.online.selectedID) {
                ForEach(state.results) { result in
                    resultRow(result).tag(result.id)
                }
            }
            .listStyle(.bordered)
            .frame(height: Self.listHeight)
            .accessibilityLabel("Results")
            .overlay {
                if state.phase == .searching || state.phase == .downloading {
                    ProgressView(state.phase == .searching ? "Searching…" : "Downloading…").controlSize(.small)
                }
            }
            Text(state.message ?? statusText)
                .font(.callout)
                .foregroundStyle(state.phase == .failed || state.message != nil ? .hdrWhite : .hdrWhite(0.7))
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: 40, alignment: .topLeading)
                .accessibilityLabel("Status")
        }
    }

    private var statusText: String {
        switch state.phase {
        case .results: state.results.isEmpty ? "" : "\(state.results.count) found. Downloading needs your OpenSubtitles account (Settings ▸ Online Subtitles)."
        default: ""
        }
    }

    private func resultRow(_ r: OnlineSubtitleResult) -> some View {
        HStack(spacing: 8) {
            Text(r.language.uppercased()).font(.system(size: 11, weight: .medium, design: .rounded)).frame(width: 44, alignment: .leading).foregroundStyle(.hdrSecondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(r.release.isEmpty ? r.fileName : r.release).lineLimit(1).truncationMode(.middle).foregroundStyle(.hdrWhite)
                Text([r.hashMatch ? "Matches this file" : nil, r.hearingImpaired ? "For the hard of hearing" : nil, r.fromTrusted ? "Trusted uploader" : nil].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(.hdrSecondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Text("\(r.downloadCount) downloads").font(.system(size: 11)).monospacedDigit().foregroundStyle(.hdrSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(r.release.isEmpty ? r.fileName : r.release), \(r.language)" + (r.hearingImpaired ? ", for the hard of hearing" : "") + ", \(r.downloadCount) downloads")
    }

    // MARK: Done

    private var done: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Saved and loaded: \(state.savedName ?? "the subtitle").")
                .foregroundStyle(.hdrWhite)
                .fixedSize(horizontal: false, vertical: true)
            Text("Downloaded subtitles are sometimes timed for another cut of the film. Sync Subtitles to Sound can line them up with the speech, on this Mac.")
                .font(.callout)
                .foregroundStyle(.hdrWhite(0.7))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Buttons

    private var buttons: some View {
        HStack(spacing: 10) {
            switch state.phase {
            case .consent:
                Button("Cancel") { model.closeOnlineSearch() }.keyboardShortcut(.cancelAction).frame(width: 90)
                Spacer(minLength: 0)
                Button("Continue") { model.giveOnlineConsent() }.keyboardShortcut(.defaultAction).frame(width: 110).disabled(state.query == nil)
            case .done:
                Button("Close") { model.closeOnlineSearch() }.keyboardShortcut(.cancelAction).frame(width: 90)
                Spacer(minLength: 0)
                Button("Sync Subtitles to Sound…") { model.offerSyncAfterOnlineDownload() }
                    .keyboardShortcut(.defaultAction).frame(width: 220)
                    .disabled(model.syncSubtitlesUnavailableReason != nil)
                    .help(model.syncSubtitlesUnavailableReason ?? "")
            default:
                Button("Cancel") { model.closeOnlineSearch() }.keyboardShortcut(.cancelAction).frame(width: 90)
                Spacer(minLength: 0)
                Button("Download") {
                    if let r = state.results.first(where: { $0.id == state.selectedID }) { model.downloadOnlineSubtitle(r) }
                }
                .keyboardShortcut(.defaultAction).frame(width: 110)
                .disabled(state.isBusy || state.selectedID == nil)
            }
        }
    }
}

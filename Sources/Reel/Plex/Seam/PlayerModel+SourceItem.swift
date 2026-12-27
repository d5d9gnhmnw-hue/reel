import Foundation

/// What the player asks and tells the source of a title. For a file or a web address `sourceProvider` is nil and each of these returns at its first line.
extension PlayerModel {
    func noteSource(_ event: @autoclosure () -> PlaybackEvent) {
        guard let sourceProvider, let url else { return }
        sourceProvider.note(event(), of: url, in: self)
    }

    /// The place of the start, asked once the server has answered: it may have moved on another device a moment ago. A film that goes on after a break
    /// keeps its own.
    func takeSourcePlace(_ item: URL) {
        guard let sourceProvider, fallbackSeek == nil, networkPlayback.resumeAt == nil else { return }
        pendingSeek = sourceProvider.resumePlace(item)
    }

    /// Where the title stands; nil while it has not got going. While a film reconnects the clock reads 0, and its place waits for the retry.
    var sourcePlace: Double? { status == .ready ? currentTime : fallbackSeek ?? networkPlayback.resumeAt }

    var sourceTitle: String? { url.flatMap { $0.isSourceItem ? SourceItems.name($0) : nil } }

    /// Why nothing is copied from what is playing (Convert, Record, Export); nil for everything that is not a title of a source.
    var fromSourceReason: String? { url?.isSourceItem == true ? MenuReasons.fromPlex : nil }

    func sourceChapters(fromFile: [ChapterInfo], duration: Double) -> [ChapterInfo]? {
        guard let sourceProvider, let url else { return nil }
        return sourceProvider.chapters(url, fromFile: fromFile, duration: duration)
    }

    /// For the statistics panel, between Engine and Video.
    var sourceRows: [(String, String)] {
        guard let sourceProvider, let url else { return [] }
        return sourceProvider.statisticsRows(url)
    }

    /// The server did send something, and FFmpeg can make nothing of it: only then may the system player try a title. After a refusal, a redirect or a
    /// certificate nobody trusts it would ask again, by rules Reel does not set.
    nonisolated static func isContentFailure(_ error: Error) -> Bool {
        guard let code = (error as? FFmpegError)?.code else { return false }
        return code == NetworkError.invalidData || code == NetworkError.demuxerNotFound
    }

    /// The server is there and has spoken about a title that Next or the list came to. True: this one is skipped, the next may well play. False: the list stays here. A refusal
    /// may be meant for all of them (no pass for watching away from home): the second in a row is not skipped. nil: it said nothing about the title.
    func isLeftOutOfList(_ error: Error) -> Bool? {
        switch error as? PlexError {
        case .gone, .tooLarge: true
        case .refused: skipsInARow == 0
        default: nil
        }
    }
}

/// What the server has selected is where a title starts, until somebody makes a choice in Reel, for the film or for its show. It is only read.
extension PlayerModel {
    struct SourceSubtitles {
        /// As in Settings: a language, or "off".
        var preferred: String
        var forced: ForcedSubtitleRule.Pick?
        /// The server names a full track: Reel's own rule about forced subtitles is not asked.
        var overridesForced = false
    }

    static var sourceSubtitleWhy: String { "Selected on the server" }

    /// nil for every file and web address, and as soon as there is a choice.
    var sourceAudioLanguage: String? {
        guard let sourceProvider, let url, carriedAudioChoice == nil, rememberedForFile?.audio == nil, seriesCarry?.audio == nil else { return nil }
        return LanguageCodes.normalize(sourceProvider.serverTracks(url)?.audioLanguage)
    }

    var sourceSubtitles: SourceSubtitles? {
        guard let sourceProvider, let url, carriedSubtitleChoice == nil, rememberedForFile?.subtitle == nil, seriesCarry?.subtitle == nil,
              let selected = sourceProvider.serverTracks(url) else { return nil }
        if selected.subtitlesOff { return SourceSubtitles(preferred: "off") }
        guard let language = LanguageCodes.normalize(selected.subtitleLanguage) else { return nil }
        guard selected.forcedOnly else { return SourceSubtitles(preferred: language, overridesForced: true) }
        let forced = seriesCandidates(audio: false).first { ForcedSubtitleRule.looksForced($0) && LanguageCodes.normalize($0.language) == language }
        return SourceSubtitles(preferred: "off", forced: forced.map { ForcedSubtitleRule.Pick(trackID: $0.id, language: language, why: Self.sourceSubtitleWhy) })
    }
}

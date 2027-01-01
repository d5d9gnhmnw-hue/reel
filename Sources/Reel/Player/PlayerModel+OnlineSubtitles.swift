import Foundation

/// Where the sheet is in Subtitles ▸ Find Subtitles Online….
struct OnlineSubtitleState: Equatable {
    enum Phase: Equatable { case idle, consent, searching, results, downloading, done, failed }
    var phase = Phase.idle
    var results: [OnlineSubtitleResult] = []
    var selectedID: Int?
    var message: String?
    /// ISO code of the language filter ("" = any).
    var language = "en"
    /// What a search would send: shown in the consent step and under the results.
    var query: OnlineSubtitleQuery?
    var fileSize: UInt64?
    /// The file that was saved and loaded, for the "Sync to Sound" offer.
    var savedName: String?
    var isBusy: Bool { phase == .searching || phase == .downloading }
}

/// The parts of the online search that tests replace: the keys, the folder, the client.
final class OnlineSubtitleEnvironment {
    var credentials = OpenSubtitlesCredentials.shared
    var store = OnlineSubtitleStore.shared
    var makeClient: (String) -> OpenSubtitlesClient = { OpenSubtitlesClient(apiKey: $0) }
    var task: Task<Void, Never>?
    var token = 0
}

/// Downloaded subtitles: one plain file per download in Reel's own folder under Application Support (never beside the viewer's video).
final class OnlineSubtitleStore: @unchecked Sendable {
    static let shared: OnlineSubtitleStore = {
        if StateIsolation.isActive {
            return OnlineSubtitleStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("reel-online-subs-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true))
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return OnlineSubtitleStore(directory: base.appendingPathComponent(TrialCopy.name("Reel"), isDirectory: true).appendingPathComponent("Downloaded Subtitles", isDirectory: true))
    }()

    let directory: URL
    init(directory: URL) { self.directory = directory }

    /// Saves `data` under a name made from the video's name and the language; returns the file.
    func save(_ data: Data, videoName: String, language: String, fileID: Int) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func safe(_ s: String) -> String { String(s.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == " " || $0 == "." ? Character($0) : "_" }.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }
        let base = safe((videoName as NSString).deletingPathExtension)
        let lang = safe(language).isEmpty ? "und" : safe(language)
        let url = directory.appendingPathComponent("\(base.isEmpty ? "subtitle" : base).\(lang).\(fileID).srt")
        try data.write(to: url, options: .atomic)
        prune()
        return url
    }

    /// Keeps the 300 newest files.
    private func prune(limit: Int = 300) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]), files.count > limit else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }.sorted { $0.1 < $1.1 }
        for (file, _) in dated.prefix(files.count - limit) { try? FileManager.default.removeItem(at: file) }
    }
}

enum OnlineSubtitleLanguages {
    /// The languages offered in the sheet: the service's own codes.
    static let all: [(code: String, name: String)] = [
        ("", "Any language"), ("en", "English"), ("de", "German"), ("fr", "French"), ("es", "Spanish"), ("it", "Italian"), ("pt-pt", "Portuguese"), ("pt-br", "Portuguese (Brazil)"),
        ("nl", "Dutch"), ("pl", "Polish"), ("ru", "Russian"), ("uk", "Ukrainian"), ("cs", "Czech"), ("sk", "Slovak"), ("hu", "Hungarian"), ("ro", "Romanian"), ("el", "Greek"), ("tr", "Turkish"),
        ("sv", "Swedish"), ("da", "Danish"), ("no", "Norwegian"), ("fi", "Finnish"), ("he", "Hebrew"), ("ar", "Arabic"), ("fa", "Persian"), ("hi", "Hindi"),
        ("ja", "Japanese"), ("ko", "Korean"), ("zh-cn", "Chinese (Simplified)"), ("zh-tw", "Chinese (Traditional)"), ("th", "Thai"), ("vi", "Vietnamese"), ("id", "Indonesian"),
    ]

    /// The code that fits a language setting like "de", "de-DE" or "System Default"; English when nothing fits.
    static func code(forPreference preference: String) -> String {
        let lower = preference.lowercased()
        if let exact = all.first(where: { !$0.code.isEmpty && $0.code == lower }) { return exact.code }
        let primary = lower.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        if let match = all.first(where: { !$0.code.isEmpty && ($0.code == primary || $0.code.hasPrefix(primary + "-")) }) { return match.code }
        if let system = Locale.preferredLanguages.first?.split(separator: "-").first.map(String.init), let match = all.first(where: { $0.code == system || $0.code.hasPrefix(system + "-") }), !system.isEmpty, primary.isEmpty || primary == "off" { return match.code }
        return "en"
    }
}

extension PlayerModel {
    static let onlineConsentKey = "onlineSubtitlesConsent"

    var hasOnlineConsent: Bool { preferences.defaults.bool(forKey: Self.onlineConsentKey) }

    /// Why Find Subtitles Online is not available (nil: it is). Short, for the menu tooltip.
    var onlineSubtitlesUnavailableReason: String? {
        if isFailed { return MenuReasons.failed }
        guard hasMedia else { return "Open a video first" }
        guard onlineEnv.credentials.isOn else { return "Add your API key in Settings" }
        if online.isBusy { return "Already searching" }
        return nil
    }

    /// Opens the sheet: works out what a search would send (off the main thread), asks once for consent, then searches.
    func openOnlineSearch() {
        guard hasMedia, let url else { return }
        let env = onlineEnv
        online = OnlineSubtitleState(language: OnlineSubtitleLanguages.code(forPreference: preferences.preferredSubtitleLanguage))
        showsOnlineSearch = true
        env.token += 1
        let token = env.token
        Task { [weak self] in
            let prepared = await Task.detached(priority: .userInitiated) { () -> (OnlineSubtitleQuery, UInt64?) in
                let parsed = ReleaseNameParser.parse(fileName: url.shownFileName)
                var q = OnlineSubtitleQuery(title: parsed.title, year: parsed.year, season: parsed.season, episode: parsed.episode)
                var size: UInt64?
                if url.isFileURL, let h = OpenSubtitlesHash.hash(of: url) { q.movieHash = h.hash; size = h.size }
                return (q, size)
            }.value
            guard let self, env.token == token else { return }
            self.online.query = prepared.0
            self.online.fileSize = prepared.1
            if self.hasOnlineConsent { self.runOnlineSearch() } else { self.online.phase = .consent }
        }
    }

    /// The viewer saw what is sent and agreed: remembered, so the question is not asked again.
    func giveOnlineConsent() {
        preferences.defaults.set(true, forKey: Self.onlineConsentKey)
        runOnlineSearch()
    }

    func closeOnlineSearch() {
        onlineEnv.task?.cancel()
        onlineEnv.token += 1
        showsOnlineSearch = false
        online.phase = .idle
    }

    /// Another video or source takes the window: the sheet, its search and any download belonged to the old one.
    func dropOnlineSearch() {
        if showsOnlineSearch || online.phase != .idle { closeOnlineSearch() }
    }

    func runOnlineSearch() {
        guard var base = online.query, onlineEnv.credentials.isOn else {
            online.phase = .failed
            online.message = OnlineSubtitleError.notConfigured.errorDescription
            return
        }
        base.languages = online.language.isEmpty ? [] : [online.language]
        let query = base
        online.phase = .searching
        online.message = nil
        online.results = []
        let env = onlineEnv
        env.task?.cancel()
        env.token += 1
        let token = env.token
        env.task = Task { [weak self] in
            do {
                // The key is read here and not before: macOS may ask the person first. No time limit runs meanwhile.
                guard let key = await env.credentials.reading({ $0.apiKey }) else { throw OnlineSubtitleError.secretsNotRead }
                try Task.checkCancellation()
                let client = env.makeClient(key)
                let results = try await Self.withTimeout(seconds: 45) { try await client.search(query) }
                guard let self, env.token == token else { return }
                self.online.results = results
                self.online.selectedID = results.first?.id
                self.online.phase = .results
                if results.isEmpty { self.online.message = "No subtitles found. Try another language, or Any language." }
            } catch is CancellationError {
            } catch {
                guard let self, env.token == token else { return }
                self.online.phase = .failed
                self.online.message = (error as? OnlineSubtitleError)?.errorDescription ?? OnlineSubtitleError.network.errorDescription
            }
        }
    }

    func downloadOnlineSubtitle(_ result: OnlineSubtitleResult) {
        let env = onlineEnv
        guard env.credentials.isOn else { return }
        guard env.credentials.canDownload else {
            online.message = OnlineSubtitleError.needsLogin.errorDescription
            return
        }
        online.phase = .downloading
        online.message = nil
        env.task?.cancel()
        env.token += 1
        let token = env.token
        let videoName = url?.shownFileName ?? "video"
        let store = env.store
        env.task = Task { [weak self] in
            do {
                let secrets = await env.credentials.reading { c -> [String]? in
                    guard let key = c.apiKey, let user = c.username, let pass = c.password else { return nil }
                    return [key, user, pass]
                }
                guard let secrets else { throw OnlineSubtitleError.secretsNotRead }
                try Task.checkCancellation()
                let client = env.makeClient(secrets[0]), user = secrets[1], pass = secrets[2]
                let saved: URL = try await Self.withTimeout(seconds: 60) {
                    try await client.login(username: user, password: pass)
                    let file = try await client.download(fileID: result.fileID)
                    // A page of the site ("Checking your browser") or an empty file: nothing is saved, and an earlier download stays.
                    guard Self.hasLines(file.data) else { throw OnlineSubtitleError.unsupportedFile }
                    return try store.save(file.data, videoName: videoName, language: result.language, fileID: result.fileID)
                }
                guard let self, env.token == token else { return }
                self.loadSubtitleFile(saved)
                self.online.savedName = result.release.isEmpty ? saved.lastPathComponent : result.release
                self.online.phase = .done
            } catch is CancellationError {
            } catch {
                guard let self, env.token == token else { return }
                self.online.phase = .results
                self.online.message = (error as? OnlineSubtitleError)?.errorDescription ?? "The subtitle could not be saved."
            }
        }
    }

    /// Whether what was downloaded can be read as a subtitle, by the reader that will show it.
    nonisolated static func hasLines(_ data: Data) -> Bool {
        let look = FileManager.default.temporaryDirectory.appendingPathComponent("reel-sub-look-\(UUID().uuidString).srt")
        defer { try? FileManager.default.removeItem(at: look) }
        do { try data.write(to: look) } catch { return true }   // (No room to look: saving says so.)
        return (try? SubtitleFile.load(look))?.isEmpty == false
    }

    /// Every wait on the network has a limit of its own, on top of the session's timeouts.
    static func withTimeout<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); throw OnlineSubtitleError.network }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw OnlineSubtitleError.network }
            return first
        }
    }

    /// The sheet's "Sync to Sound" offer after a download.
    func offerSyncAfterOnlineDownload() {
        closeOnlineSearch()
        if syncSubtitlesUnavailableReason == nil { showsSyncSheet = true }
    }
}

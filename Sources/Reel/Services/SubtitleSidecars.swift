import Foundation

/// The subtitle files beside a video: what each one's name says it is, which one to show first, and the languages inside a VobSub index.
/// Everything here reads folders and files, so it is called off the main thread. Nothing about a name is ever logged.
enum SubtitleSidecars {
    struct File: Equatable {
        var url: URL
        /// Which track of the file; only a VobSub index (.idx) holds more than one.
        var stream = 0
        var language: String?
        var isForced = false
        var isHearingImpaired = false
        /// What the menu shows instead of the file name (one of several languages of a .idx).
        var title: String?
        /// What its name has after the film's ("es-419").
        var tag: String?

        var reference: URL { SubtitleSidecars.reference(url, stream: stream) }
    }

    /// What the viewer is after: what the last episode showed, then the language of Settings.
    struct Wanted: Equatable {
        var carried: String?
        var carriedForced = false
        var carriedHearingImpaired = false
        var carriedTag: String?
        var preferred: String?

        init(series: SeriesSubtitleChoice?, preferred: String) {
            if let series, series.kind == .track || series.kind == .external, let language = LanguageCodes.normalize(series.language) {
                carried = language
                carriedForced = series.isForced
                carriedHearingImpaired = series.isHearingImpaired
                if series.kind == .external { carriedTag = series.title }
            }
            if preferred != "off" { self.preferred = LanguageCodes.normalize(preferred) }
        }
    }

    /// The most files loaded for one video, and the most bytes of them together (each also has its own limit, SubtitleFile.maximumTextBytes).
    static let maximumFiles = 64
    static let maximumTotalBytes = 64 * 1024 * 1024

    /// Picture formats: every cue is an image in memory, so these are read only when their track is chosen.
    static let pictureExtensions: Set<String> = ["idx", "sup"]

    // MARK: A reference to one track of a file

    /// The first track is the file's own address (what has always been remembered); another one adds "#stream=N".
    static func reference(_ url: URL, stream: Int) -> URL {
        stream == 0 ? url : URL(string: url.absoluteString + "#stream=\(stream)") ?? url
    }

    static func split(_ reference: URL) -> (file: URL, stream: Int) {
        guard reference.isFileURL, let fragment = reference.fragment, fragment.hasPrefix("stream="), let stream = Int(fragment.dropFirst(7)), stream >= 0,
              let hash = reference.absoluteString.lastIndex(of: "#"), let file = URL(string: String(reference.absoluteString[..<hash])) else { return (reference, 0) }
        return (file, stream)
    }

    // MARK: What a name says

    private static let languageNames: [String: String] = {
        var names: [String: String] = [:]
        for code in LanguageCodes.known {
            for locale in [Locale(identifier: "en_US"), Locale(identifier: code)] {
                if let name = locale.localizedString(forLanguageCode: code)?.lowercased(), name.count >= 4 { names[name] = code }
            }
        }
        return names
    }()

    /// Language, forced and hearing-impaired from the part of the name after the video's own ("Movie.en.forced.srt"). A file not named after
    /// the video is judged by its last part only. An ending that is not a language counts as none.
    static func nameInfo(of subtitle: URL, video: URL) -> (language: String?, forced: Bool, hearingImpaired: Bool) {
        let name = subtitle.deletingPathExtension().lastPathComponent.lowercased()
        let base = video.deletingPathExtension().lastPathComponent.lowercased()
        let separators: Set<Character> = [".", "_", "-", " ", "[", "]", "(", ")"]
        let related = name.hasPrefix(base)
        let tokens = (related ? String(name.dropFirst(base.count)) : name).split(whereSeparator: { separators.contains($0) }).map(String.init)
        var language: String?
        var forced = false, hearingImpaired = false
        for token in related ? tokens[...] : tokens.suffix(1) {
            if token == "forced" { forced = true; continue }
            if token == "sdh" || token == "cc" || (token == "hi" && language != nil) { hearingImpaired = true; continue }
            guard language == nil else { continue }
            if token.count == 2 || token.count == 3, let code = LanguageCodes.normalize(token), LanguageCodes.known.contains(code) { language = code }
            else if let code = languageNames[token] { language = code }
        }
        return (language, forced, hearingImpaired)
    }

    /// What the name of a subtitle file has after the film's ("Movie.es-419.srt": "es-419"); nil for one not named after it.
    static func tag(of subtitle: URL, video: URL) -> String? {
        let name = subtitle.deletingPathExtension().lastPathComponent.lowercased(), base = video.deletingPathExtension().lastPathComponent.lowercased()
        guard name.hasPrefix(base), name.count > base.count else { return nil }
        return String(name.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: ".-_ []()"))
    }

    // MARK: Finding them

    /// Why a folder cannot be listed. macOS says "not permitted" for its own privacy setting and "denied" for the folder's permissions.
    enum FolderRefusal: Sendable, Equatable {
        case privacy, permissions

        /// What Media Info says. The setting is named only where it is the cause.
        var words: String {
            switch self {
            case .privacy: "Reel can’t look into it, so it finds no subtitle files or next episodes there. To allow it: System Settings ▸ Privacy & Security ▸ Files & Folders ▸ Reel."
            case .permissions: "Reel can’t look into it, so it finds no subtitle files or next episodes there. The folder’s permissions do not allow it."
            }
        }

        init?(errorNumber: Int32) {
            switch errorNumber {
            case EPERM: self = .privacy
            case EACCES: self = .permissions
            default: return nil   // (a folder that is gone, a drive that does not answer)
            }
        }
    }

    /// Stands in for `opendir` (tests): the error it failed with, or 0.
    nonisolated(unsafe) static var listErrorForTests: ((URL) -> Int32)?

    /// macOS refused to list the folder ("Don't Allow", or its permissions). Nil for a folder that is gone.
    static func refusal(_ folder: URL) -> FolderRefusal? {
        if let listErrorForTests { return FolderRefusal(errorNumber: listErrorForTests(folder)) }
        guard let list = opendir(folder.path) else { return FolderRefusal(errorNumber: errno) }
        closedir(list)
        return nil
    }

    /// Every subtitle track beside `video`, in name order. The .sub of a VobSub pair is not a second file: its .idx stands for both.
    static func discover(for video: URL) -> [File] {
        let all = SubtitleFile.siblings(of: video)
        func stem(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent.lowercased() }
        let indexed = Set(all.filter { $0.pathExtension.lowercased() == "idx" }.map(stem))
        var files: [File] = []
        for url in all {
            let ext = url.pathExtension.lowercased()
            if ext == "sub", indexed.contains(stem(url)), isProgramStream(url) { continue }
            let info = nameInfo(of: url, video: video)
            let plain = File(url: url, language: info.language, isForced: info.forced, isHearingImpaired: info.hearingImpaired, tag: tag(of: url, video: video))
            if ext == "idx" || ext == "smi" { files += tracks(of: plain) } else { files.append(plain) }
            if files.count >= maximumFiles { break }
        }
        return Array(files.prefix(maximumFiles))
    }

    /// One entry per language of a VobSub index; the index as it is when it cannot be read (its load then fails quietly).
    static func tracks(of index: File) -> [File] {
        if index.url.pathExtension.lowercased() == "smi" { return languages(ofSami: index) }
        guard let demuxer = try? Demuxer(url: index.url) else { return [index] }
        let streams = demuxer.info.subtitleStreams
        guard streams.count > 1 else {
            var only = index
            only.language = LanguageCodes.normalize(streams.first?.language) ?? index.language
            return [only]
        }
        return streams.prefix(maximumFiles).enumerated().map { number, stream in
            var file = index
            file.stream = number
            file.language = LanguageCodes.normalize(stream.language)
            let label = SeriesMatching.languageName(file.language) ?? "track \(number + 1)"
            file.title = "\(index.url.lastPathComponent) (\(label))"
            return file
        }
    }

    /// One entry per language of a SAMI file that has several; the file as it is otherwise.
    private static func languages(ofSami file: File) -> [File] {
        let languages = SubtitleRepairs.samiLanguages(SubtitleFile.decodedText(of: file.url)?.text ?? "")
        guard languages.count > 1 else { return [file] }
        return languages.prefix(maximumFiles).enumerated().map { number, language in
            var one = file
            one.stream = number
            one.language = language.language
            one.title = "\(file.url.lastPathComponent) (\(SeriesMatching.languageName(language.language) ?? language.className))"
            return one
        }
    }

    /// An MPEG program stream starts with a pack header; a text .sub (MicroDVD) does not.
    static func isProgramStream(_ url: URL) -> Bool {
        guard !Demuxer.isUnreadableSpecialFile(url), let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data([0x00, 0x00, 0x01, 0xBA])
    }

    // MARK: Which first

    /// The files with the one to show first: the last episode's language and kind (a full subtitle never stands in for a forced one, or the
    /// other way round), then the language of Settings (full before forced), then one that names no language. Otherwise the name order stays.
    static func ordered(_ files: [File], wanted: Wanted) -> [File] {
        func rank(_ file: File) -> Int {
            let carriesOn = wanted.carried != nil && file.language == wanted.carried
            if carriesOn, file.isForced == wanted.carriedForced {
                guard file.isHearingImpaired == wanted.carriedHearingImpaired else { return 1 }
                // Of several files of one language (the Spanish of Spain and of Latin America) the one named like the last episode's.
                return wanted.carriedTag != nil && file.tag == wanted.carriedTag ? -1 : 0
            }
            guard wanted.carried != nil || wanted.preferred != nil else { return 0 }
            if let preferred = wanted.preferred, file.language == preferred { return file.isForced ? 6 : (file.isHearingImpaired ? 4 : 3) }
            if carriesOn { return file.isForced ? 6 : 4 }
            return file.language == nil ? 5 : 7
        }
        return files.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }
}

/// A subtitle file as it was when it was read, to notice that it was edited or replaced.
struct SubtitleFileStamp: Equatable {
    var size: Int
    var modified: Date

    static func of(_ url: URL) -> SubtitleFileStamp? {
        guard url.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int, let modified = attributes[.modificationDate] as? Date else { return nil }
        return SubtitleFileStamp(size: size, modified: modified)
    }
}

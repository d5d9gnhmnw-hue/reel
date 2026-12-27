import CryptoKit
import Foundation

/// The saved copies of generated subtitles: one WebVTT file per video, in Reel's own folder under Application Support, named by a code made
/// from the video's identity (its size and a few bytes from its start, middle and end; never its name or place, so a renamed or moved file
/// keeps its subtitles and a different film at the same path does not inherit them). Nothing is ever written beside the viewer's video.
///
/// Tests and debug flags use `StateIsolation`: the shared store then keeps everything in memory.
final class GeneratedSubtitleStore: @unchecked Sendable {
    struct Entry: Equatable, Sendable {
        var cues: [GeneratedCue]
        /// The language the transcriber used, as a locale identifier ("en-US").
        var language: String?
    }

    private enum Backing {
        case directory(URL)
        case memory
    }

    private let backing: Backing
    private let lock = NSLock()
    private var memory: [String: String] = [:]

    /// The folder the real app uses.
    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(TrialCopy.name("Reel"), isDirectory: true).appendingPathComponent("Generated Subtitles", isDirectory: true)
    }

    /// The store the app uses: on disk normally, in memory while a test or a debug flag runs.
    static let shared: GeneratedSubtitleStore = {
        if StateIsolation.isActive { return GeneratedSubtitleStore() }
        return defaultDirectory.map { GeneratedSubtitleStore(directory: $0) } ?? GeneratedSubtitleStore()
    }()

    /// An in-memory store.
    init() { backing = .memory }

    /// A store in `directory` (created when something is saved).
    init(directory: URL) { backing = .directory(directory) }

    var directory: URL? { if case .directory(let url) = backing { return url }; return nil }

    // MARK: Identity

    /// How much of the file goes into its identity: this many bytes at the start, the middle and the end.
    static let sampleBytes = 64 * 1024

    /// A code for a video that survives renaming and moving it: a hash of its size and three samples of its content. Nil for anything that is not
    /// a readable local file (a stream has no identity to key a saved file on).
    static func key(for url: URL) -> String? {
        // A disc title has its own code; the file (an image) or folder holds many titles.
        if url.isFileURL, let source = DiscDetector.detect(url) { return DiscTitleKeys.key(for: url, source: source) }
        return contentKey(for: url)
    }

    /// The code of a file's bytes.
    static func contentKey(for url: URL) -> String? {
        guard url.isFileURL, !Demuxer.isUnreadableSpecialFile(url), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = (try? handle.seekToEnd()).map(Int.init), size > 0 else { return nil }
        var hasher = SHA256()
        hasher.update(data: Data("reel-generated-subtitles|\(size)".utf8))
        let length = min(sampleBytes, size)
        for offset in [0, max(0, size / 2 - length / 2), max(0, size - length)] {
            guard (try? handle.seek(toOffset: UInt64(offset))) != nil, let chunk = try? handle.read(upToCount: length) else { return nil }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Reading and writing

    private func fileURL(_ key: String) -> URL? { directory?.appendingPathComponent(key + ".vtt") }

    /// The saved subtitles of the video with this key, nil when there are none.
    func load(key: String) -> Entry? {
        guard let text = readText(key) else { return nil }
        return Self.parse(text)
    }

    /// Whether something is saved for the key (cheap; the file is not read).
    func contains(key: String) -> Bool {
        switch backing {
        case .memory: lock.lock(); defer { lock.unlock() }; return memory[key] != nil
        case .directory: return fileURL(key).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        }
    }

    /// Saves the cues, replacing what was saved before. Throws when the folder cannot be written. The folder keeps at most `maximumEntries`
    /// saved lists: the ones opened least recently are removed first.
    func save(_ cues: [GeneratedCue], language: String?, key: String) throws {
        try saveText(SubtitleExport.webVTT(cues, language: language), key: key)
    }

    /// Saves a ready-made WebVTT text (translated lists carry their own header line).
    func saveText(_ text: String, key: String) throws {
        switch backing {
        case .memory:
            lock.lock(); memory[key] = text; lock.unlock()
        case .directory(let directory):
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: directory.appendingPathComponent(key + ".vtt"), options: .atomic)
            evictOldest(in: directory)
        }
    }

    /// The most saved lists kept at once (generated and translated together), and the biggest file that is read back. A real list is a few
    /// hundred kilobytes; a feature film has some thousand lines.
    static let maximumEntries = 200
    static let maximumFileBytes = 8 * 1024 * 1024

    private func evictOldest(in directory: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys).filter({ $0.pathExtension == "vtt" }),
              files.count > Self.maximumEntries else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast) }.sorted { $0.1 < $1.1 }
        for (file, _) in dated.prefix(files.count - Self.maximumEntries) { try? FileManager.default.removeItem(at: file) }
    }

    /// The keys of everything saved that starts with `prefix` (the lists made for one video share the start of their names).
    func keys(withPrefix prefix: String) -> [String] {
        switch backing {
        case .memory:
            lock.lock(); defer { lock.unlock() }
            return memory.keys.filter { $0.hasPrefix(prefix) }.sorted()
        case .directory(let directory):
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            return names.filter { $0.hasSuffix(".vtt") && $0.hasPrefix(prefix) }.map { String($0.dropLast(4)) }.sorted()
        }
    }

    /// Removes the saved subtitles of the video; true when there were some.
    @discardableResult
    func remove(key: String) -> Bool {
        switch backing {
        case .memory:
            lock.lock(); defer { lock.unlock() }
            return memory.removeValue(forKey: key) != nil
        case .directory:
            guard let url = fileURL(key), FileManager.default.fileExists(atPath: url.path) else { return false }
            return (try? FileManager.default.removeItem(at: url)) != nil
        }
    }

    /// The saved text of a key as it is on disk (translated lists read their header line from it).
    func loadText(key: String) -> String? { readText(key) }

    private func readText(_ key: String) -> String? {
        switch backing {
        case .memory:
            lock.lock(); defer { lock.unlock() }
            return memory[key]
        case .directory:
            guard let url = fileURL(key), let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= Self.maximumFileBytes,
                  let data = try? Data(contentsOf: url) else { return nil }
            // Opening a video again counts as using its list: the ones nobody opens are the first to go.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return String(data: data, encoding: .utf8)
        }
    }

    // MARK: WebVTT reading

    /// Reads a file written by `SubtitleExport.webVTT`. Not a general WebVTT parser: the saved file has one shape.
    static func parse(_ text: String) -> Entry? {
        guard text.hasPrefix("WEBVTT") else { return nil }
        let language = SubtitleExport.generatedLanguage(inVTT: text)
        var cues: [GeneratedCue] = []
        for block in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n") {
            let lines = block.components(separatedBy: "\n").filter { !$0.isEmpty }
            guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timing].components(separatedBy: "-->")
            guard parts.count == 2, let start = parseTime(parts[0]), let end = parseTime(parts[1]), start >= 0, end > start, end <= maximumTime else { continue }
            let body = lines[(timing + 1)...].joined(separator: "\n")
                .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
            guard !body.isEmpty else { continue }
            cues.append(GeneratedCue(start: start, end: end, text: body))
        }
        return Entry(cues: cues, language: language)
    }

    /// No list of subtitles runs past a hundred hours; a time beyond that (or one that is not a number) is a damaged file.
    private static let maximumTime = 360_000.0

    private static func parseTime(_ raw: String) -> Double? {
        // "00:01:02.345" or "01:02.345", with trailing cue settings ignored.
        let token = raw.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
        let pieces = token.replacingOccurrences(of: ",", with: ".").split(separator: ":").map(String.init)
        guard pieces.count == 2 || pieces.count == 3 else { return nil }
        var seconds = 0.0
        for piece in pieces {
            guard let value = Double(piece) else { return nil }
            guard value.isFinite, value >= 0 else { return nil }
            seconds = seconds * 60 + value
        }
        return seconds
    }
}

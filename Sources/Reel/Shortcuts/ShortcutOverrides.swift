import AppKit
import Foundation

extension Notification.Name {
    /// Posted when the set of changed shortcuts changes (a recording, a restore, an import).
    static let shortcutOverridesChanged = Notification.Name("ReelShortcutOverridesChanged")
}

/// The shortcuts the owner changed: command identifier to a key (or "none"). Commands are named by their menu path with the stable
/// names of `MenuTitles` ("Playback ▸ Play or Pause"), so a title that flips between Show and Hide, or a skip interval, keeps one identity.
/// Everything not in here keeps the shortcut the code gave it. Safe to use from any thread.
final class ShortcutOverrides: @unchecked Sendable {
    static let shared = ShortcutOverrides(defaults: StateIsolation.defaults)

    static let defaultsKey = "shortcutOverrides"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var table: [String: ShortcutBinding] = [:]
    private var knownDefaults: [String: ShortcutBinding] = [:]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        table = Self.decode(defaults.string(forKey: Self.defaultsKey)) ?? [:]
        yieldNewDefaults()
    }

    /// The keys that commands got when the menus were rearranged, and those of the commands that came with 2.0. A viewer who already uses one of them for
    /// another command keeps theirs: the command that was given the key has none until they choose one.
    static var newDefaults: [(id: String, binding: ShortcutBinding)] { PlexFeature.isShown ? rearranged + of20 : rearranged }

    private static let rearranged: [(id: String, binding: ShortcutBinding)] = [
        ("View ▸ Show or Hide Playback Statistics", ShortcutBinding(key: "1", flags: [.command])),
        ("View ▸ Half Size", ShortcutBinding(key: "2", flags: [.command, .shift])),
        ("Subtitles ▸ Load Subtitle File…", ShortcutBinding(key: "l", flags: [.command, .option])),
        ("Subtitles ▸ Larger", ShortcutBinding(key: "=", flags: [.option])),
        ("Subtitles ▸ Smaller", ShortcutBinding(key: "-", flags: [.option])),
        ("Subtitles ▸ Default Size", ShortcutBinding(key: "0", flags: [.option])),
    ]

    private static let of20: [(id: String, binding: ShortcutBinding)] = [
        ("View ▸ \(MenuTitles.sidebar.stable)", ShortcutBinding(key: "s", flags: [.command, .control])),
        ("\(PlexFeature.shortName) ▸ Load Again", ShortcutBinding(key: "r", flags: [.command])),
        ("Window ▸ \(PlexFeature.name)", ShortcutBinding(key: "p", flags: [.command, .shift])),
    ]

    /// Whether `id` gives `binding` up as soon as another command is given it.
    static func yields(_ id: String, _ binding: ShortcutBinding) -> Bool { newDefaults.contains { $0.id == id && $0.binding == binding } }

    private func yieldNewDefaults() {
        for new in Self.newDefaults where table[new.id] == nil {
            guard table.contains(where: { $0.key != new.id && !$0.key.hasPrefix(NonMenuShortcuts.keyGroup + " ▸ ") && $0.value == new.binding }) else { continue }
            knownDefaults[new.id] = new.binding
            table[new.id] = ShortcutBinding.none
        }
    }

    /// The changed shortcuts.
    var overrides: [String: ShortcutBinding] { lock.lock(); defer { lock.unlock() }; return table }
    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return table.isEmpty }
    func override(for id: String) -> ShortcutBinding? { lock.lock(); defer { lock.unlock() }; return table[id] }

    /// The shortcut a command had before it was changed, as far as this run has seen it.
    func defaultBinding(for id: String) -> ShortcutBinding? { lock.lock(); defer { lock.unlock() }; return knownDefaults[id] }
    func recordDefault(_ binding: ShortcutBinding, for id: String) {
        lock.lock(); defer { lock.unlock() }
        if knownDefaults[id] == nil { knownDefaults[id] = binding }
    }

    /// Whether any changed shortcut is a bare key (see `ShortcutApplier`'s guard for text fields).
    var hasPlainKeys: Bool { lock.lock(); defer { lock.unlock() }; return table.values.contains { $0.isPlainKey } }

    /// Changes `id` to `binding`. Setting a command back to its default removes the entry.
    func set(_ binding: ShortcutBinding, for id: String, default original: ShortcutBinding) {
        lock.lock()
        if knownDefaults[id] == nil { knownDefaults[id] = original }
        let base = knownDefaults[id] ?? original
        if binding == base { table.removeValue(forKey: id) } else { table[id] = binding }
        lock.unlock()
        persist()
    }

    func remove(_ id: String) {
        lock.lock(); table.removeValue(forKey: id); lock.unlock()
        persist()
    }

    func removeAll() {
        lock.lock(); table.removeAll(); lock.unlock()
        persist()
    }

    /// Replaces the whole set (an import).
    func replaceAll(with new: [String: ShortcutBinding], defaults base: [String: ShortcutBinding]) {
        lock.lock()
        for (id, binding) in base where knownDefaults[id] == nil { knownDefaults[id] = binding }
        table = new
        yieldNewDefaults()
        lock.unlock()
        persist()
    }

    private func persist() {
        lock.lock(); let json = Self.encode(table); lock.unlock()
        defaults.set(json, forKey: Self.defaultsKey)
        NotificationCenter.default.post(name: .shortcutOverridesChanged, object: self)
    }

    // MARK: File and defaults form

    /// Commands of earlier versions, by the name they have since the menus were rearranged.
    static let movedCommands: [String: String] = {
        var map: [String: String] = [
            "\(PlexFeature.shortName) ▸ Play or Pause": "\(PlexFeature.shortName) ▸ Play",
            "File ▸ Open from Clipboard": "File ▸ Open Other ▸ From Clipboard",
            "File ▸ Open Playlist…": "File ▸ Open Other ▸ Playlist File…",
            "File ▸ Open Podcast Feed…": "File ▸ Open Other ▸ Podcast Feed…",
            "File ▸ Browse Network…": "File ▸ Open Other ▸ Browse Network…",
            "File ▸ Open Capture Device…": "File ▸ Open Other ▸ Capture Device…",
            "File ▸ Stop Background Recordings": "Playback ▸ Recording ▸ Stop Background Recordings",
            "File ▸ Load Subtitle File…": "Subtitles ▸ Load Subtitle File…",
            "File ▸ Copy Current Frame": "Edit ▸ Copy Current Frame",
            "File ▸ Export Clip…": "File ▸ Export ▸ Export Clip…",
            "File ▸ Extract Audio…": "File ▸ Export ▸ Extract Audio…",
            "File ▸ Export Animated GIF…": "File ▸ Export ▸ Animated GIF…",
            "File ▸ Convert Several Files…": "File ▸ Export ▸ Convert Several Files…",
            "File ▸ Convert Playlist…": "File ▸ Export ▸ Convert Playlist…",
            "File ▸ Show Conversions": "Window ▸ Conversions",
            "View ▸ Find in Transcript": "Edit ▸ Find ▸ Find in Transcript…",
            "View ▸ Find Next in Transcript": "Edit ▸ Find ▸ Find Next",
            "View ▸ Find Previous in Transcript": "Edit ▸ Find ▸ Find Previous",
            "View ▸ Go to Live": "Playback ▸ Go to Live",
            "View ▸ Go to End": "Playback ▸ Go to End",
            "Playback ▸ Start or Stop Recording": "Playback ▸ Recording ▸ Start or Stop Recording",
            "Playback ▸ Show Last Recording": "Playback ▸ Recording ▸ Show Last Recording",
            "Playback ▸ Previous Chapter": "Playback ▸ Chapters ▸ Previous Chapter",
            "Playback ▸ Next Chapter": "Playback ▸ Chapters ▸ Next Chapter",
            "Playback ▸ Play Next": "Playback ▸ Playlist ▸ Play Next",
            "Playback ▸ Add to Queue": "Playback ▸ Playlist ▸ Add to Queue",
            "Playback ▸ Stop After Current": "Playback ▸ Playlist ▸ Stop After Current",
            "Playback ▸ Clear Playlist": "Playback ▸ Playlist ▸ Clear",
        ]
        for title in ["Keep the Last 30 Seconds of This Stream", "Stop Keeping the Last 30 Seconds", "Record from 30 Seconds Ago"] {
            map["File ▸ Last 30 Seconds of a Stream ▸ \(title)"] = "Playback ▸ Recording ▸ \(title)"
        }
        for title in ["Name", "Natural Episode Order", "Duration", "Date Added", "Shuffle Order", "Undo Sort"] {
            map["Playback ▸ Sort Playlist ▸ \(title)"] = "Playback ▸ Playlist ▸ Sort ▸ \(title)"
        }
        return map
    }()

    /// The version of the file this app writes and reads.
    static let fileVersion = 1
    static let fileFormat = "Reel Shortcuts"
    /// Bounds for a file that is read: it is the owner's own export, but a file is a file.
    static let maxFileBytes = 256 * 1024
    static let maxEntries = 2000
    static let maxCommandLength = 300

    struct FileEntry: Codable, Equatable {
        var command: String
        var key: String
        var modifiers: [String]
    }

    struct File: Codable {
        var format: String
        var version: Int
        var shortcuts: [FileEntry]
    }

    static func entries(for table: [String: ShortcutBinding]) -> [FileEntry] {
        table.sorted { $0.key < $1.key }.map { FileEntry(command: $0.key, key: $0.value.fileKey, modifiers: $0.value.fileModifiers) }
    }

    private static func encode(_ table: [String: ShortcutBinding]) -> String {
        let file = File(format: fileFormat, version: fileVersion, shortcuts: entries(for: table))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? String(decoding: encoder.encode(file), as: UTF8.self)) ?? ""
    }

    /// The stored form: the same JSON as an exported file, read with the same limits. A damaged value is dropped as a whole.
    private static func decode(_ text: String?) -> [String: ShortcutBinding]? {
        guard let text, let data = text.data(using: .utf8), let parsed = try? parse(data) else { return nil }
        return parsed.accepted
    }

    /// The pretty JSON an Export writes.
    func exportData() throws -> Data {
        let file = File(format: Self.fileFormat, version: Self.fileVersion, shortcuts: Self.entries(for: overrides))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(file)
    }

    struct ParseResult {
        var accepted: [String: ShortcutBinding] = [:]
        /// Entries left out: a key this app does not know, a reserved combination, a repeated command.
        var skipped: [String] = []
    }

    struct FileError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Reads a shortcut file with limits on size, entry count and field length. Entries that cannot be used are skipped and named.
    static func parse(_ data: Data) throws -> ParseResult {
        guard data.count <= maxFileBytes else { throw FileError(message: "This file is too large to be a shortcut file.") }
        let file: File
        do { file = try JSONDecoder().decode(File.self, from: data) } catch { throw FileError(message: "This is not a Reel shortcut file.") }
        guard file.format == fileFormat else { throw FileError(message: "This is not a Reel shortcut file.") }
        guard file.version <= fileVersion else { throw FileError(message: "This file was made by a newer version of Reel.") }
        guard file.shortcuts.count <= maxEntries else { throw FileError(message: "This file lists too many shortcuts.") }
        var result = ParseResult()
        // Commands that moved or were renamed keep the viewer's key. An entry under the new name wins over one under the old name.
        let entries = file.shortcuts.filter { movedCommands[$0.command] == nil } + file.shortcuts.filter { movedCommands[$0.command] != nil }
        for var entry in entries {
            if let now = movedCommands[entry.command] {
                if result.accepted[now] != nil { continue }
                entry.command = now
            }
            guard !entry.command.isEmpty, entry.command.count <= maxCommandLength, entry.key.count <= 16, entry.modifiers.count <= 4 else {
                result.skipped.append(String(entry.command.prefix(60))); continue
            }
            guard let binding = ShortcutBinding.fromFile(key: entry.key, modifiers: entry.modifiers) else { result.skipped.append(entry.command); continue }
            guard result.accepted[entry.command] == nil else { result.skipped.append(entry.command); continue }
            if ShortcutReserved.reason(for: binding) != nil { result.skipped.append(entry.command); continue }
            result.accepted[entry.command] = binding
        }
        return result
    }
}

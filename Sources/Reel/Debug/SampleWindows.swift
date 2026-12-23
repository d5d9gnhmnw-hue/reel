import AppKit
import SwiftUI

/// Sample content for the windows that are not the player: the Library, the log, and the shortcut editor. The accessibility dump and the
/// whole-interface HDR report both use these, so they read the same views with the same content. Nothing here touches the owner's
/// settings, library, log or shortcuts: every model gets private folders, an in-memory store, or its own `LogStore`.
@MainActor
enum SampleWindows {
    // MARK: Library

    /// A folder of empty video and music files (two shows, a movie, a song), in a private temporary folder removed at exit.
    static func libraryFolder() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reel-sample-library-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        ScratchFiles.removeAtExit(root)
        var names = (1...6).map { "Show One/Season 1/Episode \($0).mkv" } + (1...3).map { "Show Two/Episode \($0).mp4" }
        names += ["Movie Night.mp4", "Songs/Opening Theme.m4a"]
        for name in names {
            let url = root.appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: Data())
        }
        return root
    }

    /// A Library model on private storage with `folder` added and scanned.
    static func libraryModel(folder: URL) async -> LibraryModel {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("reel-sample-library-store-\(UUID().uuidString.prefix(6))", isDirectory: true)
        ScratchFiles.removeAtExit(base)
        let model = LibraryModel(store: LibraryStore(directory: base.appendingPathComponent("support")), history: LibraryHistory(directory: base.appendingPathComponent("history")),
                                 durations: LibraryDurations(directory: base.appendingPathComponent("cache")),
                                 posters: LibraryPosters(directory: base.appendingPathComponent("cache/Posters")), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                                 facts: LibraryFactsStore(directory: base.appendingPathComponent("cache")), smartFolders: SmartFolderStore(directory: base.appendingPathComponent("support")),
                                 exclusions: LibraryExclusions(directory: base.appendingPathComponent("support")))
        model.open()
        _ = model.addFolder(folder)
        for _ in 0..<200 {
            await model.deriveNow()
            if model.totalFiles > 0, !model.isScanning { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return model
    }

    /// The same, for code that cannot await (the whole-interface scenes): the main loop runs until the scan is done. Built once.
    private static var cachedLibrary: LibraryModel?
    static func libraryModelNow() -> LibraryModel {
        if let cachedLibrary { return cachedLibrary }
        var made: LibraryModel?
        Task { @MainActor in made = await libraryModel(folder: libraryFolder()) }
        let deadline = Date().addingTimeInterval(15)
        while made == nil, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        let model = made ?? LibraryModel(store: LibraryStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("reel-sample-library-empty-\(UUID().uuidString.prefix(6))")),
                                         preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults())
        cachedLibrary = model
        return model
    }

    // MARK: Log

    /// A log view model over a private store with a few lines of every level and subsystem.
    static func logModel() -> LogViewModel {
        let store = LogStore(capacity: 200)
        let now = Date()
        let samples: [(LogLevel, String, String)] = [
            (.error, "Video", "Video renderer failed: the picture could not be shown"),
            (.warning, "Damage", "Skipped a damaged picture (1 so far)"),
            (.warning, "FFmpeg/matroska,webm", "Read error at pos. 402193: invalid as first byte of an EBML number"),
            (.warning, "Audio", "Dolby audio falls back to PCM"),
            (.info, "Engine", "Opened Episode 3.mkv with the extended engine"),
            (.info, "App", "Settings changed: Interface HDR brightness"),
            (.debug, "FFmpeg/h264", "nal_unit_type: 1(Coded slice of a non-IDR picture), nal_ref_idc: 2"),
        ]
        for (i, sample) in samples.enumerated() { store.record(sample.0, sample.1, sample.2, at: now.addingTimeInterval(Double(i) - 8)) }
        let model = LogViewModel(store: store, defaults: MemoryDefaults())
        model.level = .debug
        model.refresh(force: true)
        return model
    }

    // MARK: Shortcut editor

    private final class Target: NSObject { @objc func run(_ sender: Any?) {} }
    private static let target = Target()

    /// A small menu bar with keyed and unkeyed commands, one locked system command, and a submenu.
    static func sampleMenu() -> NSMenu {
        let menu = NSMenu(title: "Main")
        menu.autoenablesItems = false
        func add(_ title: String, _ key: String, _ flags: NSEvent.ModifierFlags = [], to sub: NSMenu, action: Selector = #selector(Target.run(_:))) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = flags
            item.target = target
            sub.addItem(item)
        }
        let file = NSMenu(title: "File")
        add("Open…", "o", [.command], to: file)
        add("Media Info", "i", [.command], to: file)
        add("Edit Details…", "", to: file)
        let playback = NSMenu(title: "Playback")
        add("Play or Pause", " ", to: playback)
        add("Mute", "m", to: playback)
        add("Add Bookmark", "d", [.command], to: playback)
        let window = NSMenu(title: "Window")
        add("Library", "l", [.control, .command], to: window)
        add("Minimize", "m", [.command], to: window, action: #selector(NSWindow.performMiniaturize(_:)))
        let help = NSMenu(title: "Help")
        add("Show Log", "", to: help)
        for (title, sub) in [("File", file), ("Playback", playback), ("Window", window), ("Help", help)] {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            top.submenu = sub
            menu.addItem(top)
        }
        return menu
    }

    enum EditorState { case editing, recording, refused, conflict }

    /// An editor over the sample menu and an in-memory store, put into `state`.
    static func shortcutEditor(_ state: EditorState = .editing) -> ShortcutEditor {
        let menu = sampleMenu()
        let editor = ShortcutEditor(store: ShortcutOverrides(defaults: MemoryDefaults()), applier: nil, menu: { menu }, usesApp: false)
        guard state != .editing else { return editor }
        let mute = "Playback ▸ Mute"
        let id = editor.shortcuts.first { $0.action == "Mute" }?.id ?? mute
        editor.beginRecording(id)
        switch state {
        case .recording, .editing: break
        case .refused: editor.record(ShortcutBinding(key: "q", flags: [.command]))
        case .conflict: editor.record(ShortcutBinding(key: "d", flags: [.command]))
        }
        return editor
    }

    /// The rows the read-only list shows for the sample menu.
    static func shortcutRows() -> [ShortcutRow] { ShortcutCatalog.menuRows(from: sampleMenu()) + ShortcutCatalog.keyRows() }
}

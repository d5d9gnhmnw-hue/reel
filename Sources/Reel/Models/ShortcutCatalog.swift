import AppKit
import Foundation

/// How a key is written in each place it appears: the `--menus` dump, key caps in the Keyboard Shortcuts window, and what VoiceOver says.
enum ShortcutKeys {
    /// The key characters a menu item (or this file's own key list) uses for keys that have no printable character.
    static let up = "\u{F700}", down = "\u{F701}", left = "\u{F702}", right = "\u{F703}"
    static let home = "\u{F729}", end = "\u{F72B}", pageUp = "\u{F72C}", pageDown = "\u{F72D}"
    static let escape = "\u{1B}", `return` = "\r", delete = "\u{8}", forwardDelete = "\u{7F}", tab = "\t"

    private static let dumpNames: [String: String] = [
        " ": "Space", up: "Up", down: "Down", left: "Left", right: "Right", "\u{8}": "Delete", "\u{7F}": "Delete", "\r": "Return",
        "\u{1B}": "Escape", "\t": "Tab", home: "Home", end: "End", pageUp: "Page Up", pageDown: "Page Down",
    ]
    private static let capNames: [String: String] = [
        " ": "Space", up: "↑", down: "↓", left: "←", right: "→", "\u{8}": "⌫", "\u{7F}": "⌦", "\r": "Return",
        "\u{1B}": "Esc", "\t": "Tab", home: "Home", end: "End", pageUp: "Page Up", pageDown: "Page Down",
    ]
    private static let spokenNames: [String: String] = [
        " ": "Space", up: "Up Arrow", down: "Down Arrow", left: "Left Arrow", right: "Right Arrow", "\u{8}": "Delete", "\u{7F}": "Forward Delete",
        "\r": "Return", "\u{1B}": "Escape", "\t": "Tab", home: "Home", end: "End", pageUp: "Page Up", pageDown: "Page Down",
        "[": "Left Bracket", "]": "Right Bracket", "\\": "Backslash", ",": "Comma", ".": "Period", "/": "Slash", "+": "Plus", "-": "Minus",
        "`": "Grave Accent", ";": "Semicolon", "'": "Apostrophe", "=": "Equals", "?": "Question Mark",
    ]

    /// Modifier glyphs and names in the order macOS writes them: control, option, shift, command.
    private static let modifiers: [(NSEvent.ModifierFlags, glyph: String, name: String)] = [
        (.control, "⌃", "Control"), (.option, "⌥", "Option"), (.shift, "⇧", "Shift"), (.command, "⌘", "Command"),
    ]

    /// "⌥⌘Right", the form `Reel --menus` prints.
    static func dump(key: String, flags: NSEvent.ModifierFlags) -> String {
        if key.isEmpty { return "-" }
        let glyphs = modifiers.filter { flags.contains($0.0) }.map(\.glyph).joined()
        return glyphs + (dumpNames[key] ?? key.uppercased())
    }

    /// The key caps to draw: each modifier, then the key.
    static func caps(key: String, flags: NSEvent.ModifierFlags) -> [String] {
        modifiers.filter { flags.contains($0.0) }.map(\.glyph) + [capNames[key] ?? key.uppercased()]
    }

    /// What VoiceOver reads: "Option Command Right Arrow", "Command D", never a glyph's name.
    static func spoken(key: String, flags: NSEvent.ModifierFlags) -> String {
        (modifiers.filter { flags.contains($0.0) }.map(\.name) + [spokenNames[key] ?? key.uppercased()]).joined(separator: " ")
    }
}

/// One line of the Keyboard Shortcuts window.
struct ShortcutRow: Identifiable, Equatable {
    enum Kind: String { case menu, key, gesture }

    let kind: Kind
    /// The menu it belongs to ("Playback"), or "Other Keys" / "Trackpad and Mouse".
    let group: String
    /// What it does, under a name that never changes with the state ("Play or Pause").
    let action: String
    /// The key caps to draw (one cap per key), or the words of a gesture.
    let caps: [String]
    /// What VoiceOver reads for the shortcut.
    let spoken: String
    /// The `--menus` form of a key (menu rows and key rows), empty for a gesture.
    let dump: String
    /// A short note shown after the action ("Off in Settings"), empty when there is none.
    var note = ""
    /// The command's identity in the changed-shortcuts store (see `ShortcutOverrides`), empty for a gesture.
    var commandID = ""

    var id: String { "\(group)|\(action)|\(dump.isEmpty ? spoken : dump)" }
    var accessibilityLabel: String { note.isEmpty ? "\(action), \(spoken)" : "\(action), \(spoken), \(note)" }
}

/// Keys that act without being menu items, and the gestures. Everything with a menu item is read live from the menu bar instead
/// (`ShortcutCatalog.rows`), so a menu item can never be missing here or stale.
enum NonMenuShortcuts {
    struct KeyEntry {
        let group: String
        let action: String
        let key: String
        let flags: NSEvent.ModifierFlags
    }

    static let keyGroup = "Other Keys"
    static let gestureGroup = "Trackpad and Mouse"

    /// Every key the player handles outside the menu bar: Escape peeling off a panel, the transcript list's keys while it has the keyboard,
    /// and the playlist list's Return and Delete.
    static let keys: [KeyEntry] = [
        KeyEntry(group: keyGroup, action: "Close the Playlist or Transcript Panel", key: ShortcutKeys.escape, flags: []),
        KeyEntry(group: keyGroup, action: "Transcript: Previous Line", key: ShortcutKeys.up, flags: []),
        KeyEntry(group: keyGroup, action: "Transcript: Next Line", key: ShortcutKeys.down, flags: []),
        KeyEntry(group: keyGroup, action: "Transcript: Page Up", key: ShortcutKeys.pageUp, flags: []),
        KeyEntry(group: keyGroup, action: "Transcript: Page Down", key: ShortcutKeys.pageDown, flags: []),
        KeyEntry(group: keyGroup, action: "Transcript: First Line", key: ShortcutKeys.home, flags: []),
        KeyEntry(group: keyGroup, action: "Transcript: Last Line", key: ShortcutKeys.end, flags: []),
        KeyEntry(group: keyGroup, action: "Transcript: Go to the Selected Line", key: ShortcutKeys.return, flags: []),
        KeyEntry(group: keyGroup, action: "Transcript: Extend the Selection by a Line", key: ShortcutKeys.down, flags: [.shift]),
        KeyEntry(group: keyGroup, action: "Transcript: Select All Lines", key: "a", flags: [.command]),
        KeyEntry(group: keyGroup, action: "Playlist: Play the Selected File", key: ShortcutKeys.return, flags: []),
        KeyEntry(group: keyGroup, action: "Playlist: Remove the Selected Files", key: ShortcutKeys.delete, flags: []),
    ]

    /// The gestures, in the order of Settings ▸ Gestures. Their switch titles come from here too.
    enum Gesture: CaseIterable {
        case seek, volume, pinchZoom, smartMagnify, swipePlaylist

        /// The switch in Settings ▸ Gestures.
        var settingsTitle: String {
            switch self {
            case .seek: "Scroll sideways with two fingers to seek"
            case .volume: "Scroll up and down with two fingers to change the volume"
            case .pinchZoom: "Pinch to zoom the picture"
            case .smartMagnify: "Double-tap with two fingers to switch between Fit and Fill"
            case .swipePlaylist: "Swipe left or right with three fingers for the next or previous video in the playlist"
            }
        }

        /// What the fingers do.
        var how: String {
            switch self {
            case .seek: "Scroll sideways with two fingers"
            case .volume: "Scroll up or down with two fingers"
            case .pinchZoom: "Pinch with two fingers"
            case .smartMagnify: "Double-tap with two fingers"
            case .swipePlaylist: "Swipe left or right with three fingers"
            }
        }

        /// What happens.
        var action: String {
            switch self {
            case .seek: "Seek"
            case .volume: "Change the Volume"
            case .pinchZoom: "Zoom the Picture"
            case .smartMagnify: "Switch Between Fit and Fill"
            case .swipePlaylist: "Next or Previous in Playlist"
            }
        }

        @MainActor
        func isOn(_ prefs: Preferences) -> Bool {
            switch self {
            case .seek: prefs.gestureSeek
            case .volume: prefs.gestureVolume
            case .pinchZoom: prefs.gesturePinchZoom
            case .smartMagnify: prefs.gestureSmartMagnify
            case .swipePlaylist: prefs.gestureSwipePlaylist
            }
        }
    }

    /// The mouse, which has no setting: a wheel click moves 5 seconds sideways and changes the volume up and down.
    static let mouse: [(action: String, how: String)] = [
        ("Seek 5 Seconds a Click", "Mouse wheel sideways"),
        ("Change the Volume", "Mouse wheel up or down"),
        ("Enter or Exit Full Screen", "Double-click the picture"),
    ]
}

/// Everything the Keyboard Shortcuts window lists, built from the live menu bar plus `NonMenuShortcuts`.
enum ShortcutCatalog {
    /// Menu items the system fills in with a key that is not the one it answers to (Edit ▸ Emoji & Symbols is reported as Command-Space, which
    /// belongs to Spotlight; the real keys are the Globe key) and the window-tiling items of the Window menu (Globe-key combinations).
    /// Listing them would teach a wrong key.
    static let systemOwnedTitles: Set<String> = ["Emoji & Symbols", "Fill", "Center", "Return to Previous Size", "Move & Resize"]

    /// Whether the system added this item and answers to a key of its own: the full-screen item macOS puts in every View menu (Control-Command-F; Reel's
    /// own item uses plain F) and the window-tiling items, which use the Globe key (reported as the function modifier).
    static func isSystemAdded(_ item: NSMenuItem) -> Bool {
        let flags = item.keyEquivalentModifierMask
        if flags.contains(.function) { return true }
        if item.keyEquivalent.lowercased() == "f", flags.contains(.control), flags.contains(.command),
           item.title == "Enter Full Screen" || item.title == "Exit Full Screen" { return true }
        return false
    }

    /// Commands whose menu title is short because the submenu says the rest. Help ▸ Keyboard Shortcuts and the shortcut editor show them without
    /// the submenu, so they carry their whole name there. The ids (and so the viewer's keys) stay the menu's.
    static let fullNames: [String: String] = [
        "File ▸ Open Other ▸ From Clipboard": "Open from Clipboard",
        "File ▸ Open Other ▸ Playlist File…": "Open Playlist File…",
        "File ▸ Open Other ▸ Podcast Feed…": "Open Podcast Feed…",
        "File ▸ Open Other ▸ Capture Device…": "Open Capture Device…",
        "File ▸ Export ▸ Animated GIF…": "Export Animated GIF…",
        "Edit ▸ Find ▸ Find Next": "Find Next in Transcript",
        "Edit ▸ Find ▸ Find Previous": "Find Previous in Transcript",
        "Playback ▸ Playlist ▸ Clear": "Clear Playlist",
        "Window ▸ Conversions": "Show Conversions",
        "Subtitles ▸ Larger": "Larger Subtitles",
        "Subtitles ▸ Smaller": "Smaller Subtitles",
        "Subtitles ▸ Default Size": "Default Subtitle Size",
    ]

    /// Menu items with a key, read from `menu` (the main menu of the running app) in menu order.
    static func menuRows(from menu: NSMenu?) -> [ShortcutRow] {
        var rows: [ShortcutRow] = []
        for leaf in ShortcutMenuWalker.leaves(of: menu) {
            let item = leaf.item
            guard !item.isHidden, !item.isAlternate else { continue }
            guard !item.keyEquivalent.isEmpty, !systemOwnedTitles.contains(item.title), !isSystemAdded(item) else { continue }
            var row = ShortcutRow(kind: .menu, group: leaf.group, action: fullNames[leaf.id] ?? leaf.stableName,
                                  caps: ShortcutKeys.caps(key: item.keyEquivalent, flags: item.keyEquivalentModifierMask),
                                  spoken: ShortcutKeys.spoken(key: item.keyEquivalent, flags: item.keyEquivalentModifierMask),
                                  dump: ShortcutKeys.dump(key: item.keyEquivalent, flags: item.keyEquivalentModifierMask))
            row.commandID = leaf.id
            rows.append(row)
        }
        return rows
    }

    /// The player's own keys, as the owner has them now (a key can be changed in the Keyboard Shortcuts window).
    static func keyRows(store: ShortcutOverrides = .shared) -> [ShortcutRow] {
        PlayerKeyAction.allCases.map { action in
            let binding = action.binding(in: store)
            var row = ShortcutRow(kind: .key, group: NonMenuShortcuts.keyGroup, action: action.action, caps: binding.caps, spoken: binding.spoken, dump: binding.isNone ? "-" : binding.dump)
            row.commandID = action.id
            return row
        }
    }

    @MainActor
    static func gestureRows(prefs: Preferences) -> [ShortcutRow] {
        var rows = NonMenuShortcuts.Gesture.allCases.map { gesture in
            ShortcutRow(kind: .gesture, group: NonMenuShortcuts.gestureGroup, action: gesture.action, caps: [gesture.how], spoken: gesture.how, dump: "",
                        note: gesture.isOn(prefs) ? "" : "Off in Settings")
        }
        rows += NonMenuShortcuts.mouse.map { ShortcutRow(kind: .gesture, group: NonMenuShortcuts.gestureGroup, action: $0.action, caps: [$0.how], spoken: $0.how, dump: "") }
        return rows
    }

    /// The whole list: the menu bar's keys in menu order, then the other keys, then the gestures.
    @MainActor
    static func rows(menu: NSMenu?, prefs: Preferences) -> [ShortcutRow] {
        menuRows(from: menu) + keyRows() + gestureRows(prefs: prefs)
    }

    /// The list for the running app: its main menu and its settings.
    @MainActor
    static func liveRows() -> [ShortcutRow] { rows(menu: NSApp?.mainMenu, prefs: .shared) }

    /// The groups in order, each with its rows.
    static func grouped(_ rows: [ShortcutRow]) -> [(group: String, rows: [ShortcutRow])] {
        var order: [String] = []
        var byGroup: [String: [ShortcutRow]] = [:]
        for row in rows {
            if byGroup[row.group] == nil { order.append(row.group) }
            byGroup[row.group, default: []].append(row)
        }
        return order.map { ($0, byGroup[$0] ?? []) }
    }

    /// The rows that match `query`: every word has to appear in the action, the group, the keys as drawn or the keys as spoken, ignoring case
    /// and accents ("cmd d" and "command d" both find Add Bookmark).
    static func filter(_ rows: [ShortcutRow], query: String) -> [ShortcutRow] {
        func fold(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        }
        let words = fold(query).split(whereSeparator: \.isWhitespace).map { word -> String in
            let w = String(word)
            return w == "cmd" ? "command" : (w == "opt" || w == "alt" ? "option" : (w == "ctrl" ? "control" : w))
        }
        guard !words.isEmpty else { return rows }
        return rows.filter { row in
            let haystack = fold([row.action, row.group, row.caps.joined(separator: " "), row.spoken, row.note].joined(separator: " "))
            let haystackWords = haystack.split(whereSeparator: \.isWhitespace).map(String.init)
            // A single letter is a key ("d"): it has to start a word, or it would match the "d" in "command" and "add".
            return words.allSatisfy { word in word.count == 1 ? haystackWords.contains { $0.hasPrefix(word) } : haystack.contains(word) }
        }
    }
}

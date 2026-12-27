import AppKit
import Foundation
import Observation

/// One command in the shortcut editor.
struct EditableShortcut: Identifiable, Equatable {
    let id: String
    let group: String
    let action: String
    let kind: ShortcutRow.Kind
    /// Two commands conflict only inside one scope: "menu", "transcript", "playlist", "panel".
    let scope: String
    var binding: ShortcutBinding
    let defaultBinding: ShortcutBinding
    /// Why this command cannot be changed, nil when it can.
    let lockedReason: String?
    /// The submenus it sits in ("Aspect Ratio"), empty at the first level of its menu.
    var context = ""

    /// The name the editor shows: a command in a submenu carries the submenu's name ("Aspect Ratio ▸ Default").
    var displayName: String { context.isEmpty ? action : "\(context) ▸ \(action)" }

    var isCustom: Bool { binding != defaultBinding }
    var isLocked: Bool { lockedReason != nil }

    /// What VoiceOver reads for the row: "Add Bookmark, Command D, changed" and the reason for a locked row.
    var accessibilityLabel: String {
        var parts = [displayName, binding.spoken]
        if isCustom { parts.append("changed from \(defaultBinding.spoken)") }
        if let lockedReason { parts.append("cannot be changed, \(lockedReason)") }
        return parts.joined(separator: ", ")
    }

    var accessibilityHint: String { isLocked ? "" : "Press to record a new shortcut" }
}

/// What happens when a shortcut is given to a command.
enum ShortcutEditOutcome: Equatable {
    case unchanged
    case assigned
    case cleared
    case refused(String)
    /// The shortcut belongs to another command: replacing takes it from there.
    case conflict(with: EditableShortcut)
}

enum ShortcutEditing {
    // MARK: The list

    /// The commands the editor shows: every command of the menu bar that can be changed, the locked ones that have a shortcut, and the player's own keys.
    @MainActor
    static func build(menu: NSMenu?, store: ShortcutOverrides = .shared, dynamicTitles: Set<String>? = nil) -> [EditableShortcut] {
        let dynamicTitles = dynamicTitles ?? dynamicMenuTitles()
        var result: [EditableShortcut] = []
        for leaf in ShortcutMenuWalker.leaves(of: menu) {
            let item = leaf.item
            guard !item.isHidden, !item.isAlternate else { continue }
            if ShortcutCatalog.systemOwnedTitles.contains(item.title) || ShortcutCatalog.isSystemAdded(item) { continue }
            if isInfoRow(leaf.title) || dynamicTitles.contains(leaf.title) { continue }
            if leaf.path.contains(where: { Self.listSubmenus.contains($0) }), !Self.commandsInListSubmenus.contains(leaf.id) { continue }
            let current = ShortcutBinding(item: item)
            let original = store.defaultBinding(for: leaf.id) ?? current
            let shown = current
            let locked = lockedReason(for: leaf)
            if locked != nil, shown.isNone { continue }
            let fullName = ShortcutCatalog.fullNames[leaf.id]
            result.append(EditableShortcut(id: leaf.id, group: leaf.group, action: fullName ?? leaf.stableName, kind: .menu, scope: "menu", binding: shown,
                                           defaultBinding: original, lockedReason: locked, context: fullName == nil ? leaf.path.joined(separator: " ▸ ") : ""))
        }
        for action in PlayerKeyAction.allCases {
            result.append(EditableShortcut(id: action.id, group: NonMenuShortcuts.keyGroup, action: action.action, kind: .key, scope: action.scope.rawValue,
                                           binding: action.binding(in: store), defaultBinding: action.defaultBinding, lockedReason: action.fixedReason))
        }
        return result
    }

    /// Submenus that list what the open file or disc has (recent items, chapters, the tracks of a CD, the programs of a broadcast, the pictures of a file,
    /// the qualities of a stream): their rows change with the file, so none of them is a command with a lasting shortcut.
    static let listSubmenus: Set<String> = ["Open Recent", "Recent Discs", "Chapters", "Disc Tracks", "Audio CD Tracks", "Video CD Tracks", "Super Video CD Tracks",
                                            "Program", "Video Track", "Quality"]

    /// The commands that sit beside a list in its submenu: they keep their keys.
    static let commandsInListSubmenus: Set<String> = ["Playback ▸ Chapters ▸ Previous Chapter", "Playback ▸ Chapters ▸ Next Chapter"]

    /// Reel's own items in the Edit menu; everything else there is a standard editing command.
    static let reelEditCommands: Set<String> = ["Edit ▸ Copy Current Frame", "Edit ▸ Find ▸ Find in Transcript…", "Edit ▸ Find ▸ Find Next", "Edit ▸ Find ▸ Find Previous"]

    /// "16:9" and the like read as a value and are commands (View ▸ Aspect Ratio, Video ▸ Crop).
    static let ratioTitles = Set(Framing.Aspect.allCases.map(\.title) + CropChoice.Preset.allCases.map(\.title))

    /// A line that shows a value ("Audio Delay: 0.00 s") and is no command.
    static func isInfoRow(_ title: String) -> Bool {
        if ratioTitles.contains(title) { return false }
        return title.hasPrefix(AirPlayText.statusPrefix) || title.range(of: #":\s*[-+]?\d"#, options: .regularExpression) != nil
    }

    /// The titles of the items that come from the open video (audio and subtitle tracks, bookmarks, chapters): their names change with the file, so
    /// they cannot be given a shortcut that lasts.
    @MainActor
    static func dynamicMenuTitles() -> Set<String> {
        guard let model = WindowManager.shared.current else { return [] }
        var titles = Set(model.audioTracks.map(\.title) + model.subtitleTracks.map(\.title) + model.bookmarks.map(\.title))
        titles.formUnion(model.chapters.enumerated().map { $0.element.displayTitle(index: $0.offset) })
        return titles
    }

    @MainActor
    private static func lockedReason(for leaf: ShortcutMenuLeaf) -> String? {
        if leaf.group == "Edit", !reelEditCommands.contains(leaf.id) { return "a standard editing command" }
        if leaf.group == "Window" {
            // The system's window commands are locked; Reel's own items in this menu (Library) can be changed like any other command.
            let system: [Selector] = [#selector(NSWindow.performMiniaturize(_:)), #selector(NSWindow.performZoom(_:)), #selector(NSApplication.arrangeInFront(_:)),
                                      #selector(NSWindow.toggleFullScreen(_:)), #selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.performClose(_:))]
            if leaf.item.action == nil || system.contains(leaf.item.action!) || leaf.item.keyEquivalent.isEmpty && leaf.item.action.map({ NSStringFromSelector($0).hasPrefix("_") }) == true {
                return "a standard window command"
            }
            return nil
        }
        let standard: [Selector] = [#selector(NSApplication.terminate(_:)), #selector(NSApplication.hide(_:)), #selector(NSApplication.hideOtherApplications(_:)),
                                    #selector(NSApplication.unhideAllApplications(_:)), #selector(NSApplication.orderFrontStandardAboutPanel(_:))]
        if let action = leaf.item.action, standard.contains(action) { return "a standard macOS command" }
        return nil
    }

    /// `Reel --shortcuts --shortcut-editor-check`: one line per command of the live menu bar as the editor sees it, what the editor would answer to a free
    /// shortcut, to a reserved one and to one another command holds, then a count of default shortcuts that collide inside one scope.
    ///   editor<TAB>group<TAB>name<TAB>default<TAB>locked reason or "-"<TAB>free=…<TAB>reserved=…<TAB>taken=…
    ///   editor-summary<TAB>commands=N<TAB>locked=N<TAB>collisions=N
    @MainActor
    static func editorCheckLines(menu: NSMenu?) -> [String] {
        let all = build(menu: menu, store: ShortcutOverrides.shared)
        let free = ShortcutBinding(key: "9", flags: [.control, .option, .shift, .command])
        let reserved = ShortcutBinding(key: "q", flags: [.command])
        func word(_ outcome: ShortcutEditOutcome) -> String {
            switch outcome {
            case .unchanged: "unchanged"
            case .assigned: "assigned"
            case .cleared: "cleared"
            case .refused: "refused"
            case .conflict(let other): "conflict:\(other.displayName)"
            }
        }
        var lines: [String] = []
        for entry in all where entry.kind == .menu {
            // A shortcut another command in the menu bar holds (never the target's own).
            let taken = all.first { $0.scope == "menu" && $0.id != entry.id && !$0.binding.isNone && ShortcutReserved.reason(for: $0.binding) == nil && !$0.binding.isPlainKey }
            lines.append(["editor", entry.group, entry.displayName, entry.defaultBinding.isNone ? "-" : entry.defaultBinding.dump, entry.lockedReason ?? "-",
                          "free=" + word(evaluate(free, for: entry, among: all)), "reserved=" + word(evaluate(reserved, for: entry, among: all)),
                          "taken=" + (taken.map { word(evaluate($0.binding, for: entry, among: all)) } ?? "none")].joined(separator: "\t"))
        }
        var seen: [String: String] = [:]
        var collisions = 0
        for entry in all where !entry.defaultBinding.isNone {
            let key = "\(entry.scope)|\(entry.defaultBinding.dump)"
            if seen[key] != nil, !(entry.scope == "menu" && listOwnedMenuCommands.contains(entry.id)) { collisions += 1 } else { seen[key] = entry.id }
        }
        lines.append("editor-summary\tcommands=\(all.filter { $0.kind == .menu }.count)\tlocked=\(all.filter { $0.kind == .menu && $0.isLocked }.count)\tcollisions=\(collisions)")
        return lines
    }

    // MARK: Giving a shortcut to a command

    /// Menu commands whose bare Up and Down step aside while a list has the keyboard (the menu items are switched off then), so a list key may share them.
    static let listOwnedMenuCommands: Set<String> = ["Audio ▸ Volume Up", "Audio ▸ Volume Down"]

    /// What would happen if `binding` were given to `target`, among `all`. Nothing is changed.
    static func evaluate(_ binding: ShortcutBinding, for target: EditableShortcut, among all: [EditableShortcut]) -> ShortcutEditOutcome {
        if let reason = target.lockedReason { return .refused("\(target.action) cannot be changed: \(reason)") }
        if binding == target.binding { return .unchanged }
        if binding.isNone { return .cleared }
        if let reason = ShortcutReserved.reason(for: binding) { return .refused(reason) }
        if target.scope == "menu", binding.key == ShortcutKeys.return || binding.key == ShortcutKeys.tab, binding.isPlainKey {
            return .refused("\(binding.dump) is used to confirm and move between controls")
        }
        guard let other = all.first(where: { collides(target, $0, binding) }) else { return .assigned }
        if let reason = other.lockedReason { return .refused("\(binding.dump) is used by \(other.action) (\(reason)) and cannot be taken") }
        return .conflict(with: other)
    }

    /// Whether `other` would answer to `binding` in a place where `target` would too: the same scope, or a bare key shared by the menu bar and a list
    /// (the menu bar is asked first, so the list would never get the key).
    static func collides(_ target: EditableShortcut, _ other: EditableShortcut, _ binding: ShortcutBinding) -> Bool {
        guard other.id != target.id, other.binding == binding, !binding.isNone else { return false }
        if other.scope == target.scope { return true }
        guard binding.isPlainKey else { return false }
        let lists: Set<String> = ["transcript", "playlist"]
        let menu: EditableShortcut
        switch (target.scope == "menu", other.scope == "menu") {
        case (true, false) where lists.contains(other.scope): menu = target
        case (false, true) where lists.contains(target.scope): menu = other
        default: return false
        }
        return !listOwnedMenuCommands.contains(menu.id)
    }

    /// Writes `binding` for `target` into the store (nothing else).
    static func store(_ binding: ShortcutBinding, for target: EditableShortcut, in store: ShortcutOverrides) {
        store.set(binding, for: target.id, default: target.defaultBinding)
    }

    /// The whole set `all` would be after applying `imported`: collisions inside one scope drop the later imported entry.
    static func resolveImport(_ imported: [String: ShortcutBinding], among all: [EditableShortcut]) -> (accepted: [String: ShortcutBinding], dropped: [String]) {
        guard !all.isEmpty else { return (imported, []) }
        let known = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var accepted: [String: ShortcutBinding] = [:]
        var dropped: [String] = []
        // Commands this app does not have (another build, a removed item) are kept untouched in the file's order, they collide with nothing.
        let order = imported.keys.sorted()
        for id in order {
            guard let binding = imported[id] else { continue }
            if known[id]?.isLocked == true { dropped.append(id) } else { accepted[id] = binding }
        }
        var settled = false
        while !settled {
            settled = true
            // Who holds each shortcut when every changed command has its new one and every other command its own.
            var holders: [String: [ShortcutBinding: String]] = [:]
            // (A command that came later than the file gives its key up: see `ShortcutOverrides.newDefaults`.)
            for entry in all where accepted[entry.id] == nil && !entry.defaultBinding.isNone && !ShortcutOverrides.yields(entry.id, entry.defaultBinding) { holders[entry.scope, default: [:]][entry.defaultBinding] = entry.id }
            for id in order {
                guard let binding = accepted[id], let entry = known[id], !binding.isNone else { continue }
                var owner = holders[entry.scope]?[binding]
                if owner == nil, binding.isPlainKey {
                    // A bare key shared between the menu bar and a list (see `collides`).
                    let others = entry.scope == "menu" ? ["transcript", "playlist"] : ["menu"]
                    owner = others.compactMap { holders[$0]?[binding] }.first { held in
                        let menuID = entry.scope == "menu" ? id : held
                        return !listOwnedMenuCommands.contains(menuID)
                    }
                }
                if let owner, owner != id {
                    accepted.removeValue(forKey: id)
                    dropped.append(id)
                    settled = false
                    break
                }
                holders[entry.scope, default: [:]][binding] = id
            }
        }
        return (accepted, dropped)
    }
}

/// The state of the editor: the list, which row is recording, a conflict waiting for a choice, and the last message.
@MainActor
@Observable
final class ShortcutEditor {
    struct Pending: Equatable {
        let binding: ShortcutBinding
        let target: EditableShortcut
        let other: EditableShortcut

        var message: String { "\(binding.dump) is already used by \(other.action)." }
    }

    private(set) var shortcuts: [EditableShortcut] = []
    var recordingID: String?
    var pending: Pending?
    var message = ""
    private(set) var version = 0

    @ObservationIgnored let store: ShortcutOverrides
    @ObservationIgnored private let menu: () -> NSMenu?
    @ObservationIgnored private let applier: ShortcutApplier?

    /// `applier` and `menu` default to the running app's own.
    init(store: ShortcutOverrides = .shared, applier: ShortcutApplier? = nil, menu: (() -> NSMenu?)? = nil, usesApp: Bool = true) {
        self.store = store
        self.menu = menu ?? { NSApp?.mainMenu }
        self.applier = applier ?? (usesApp ? ShortcutApplier.shared : nil)
        reload()
    }

    var customCount: Int { shortcuts.filter(\.isCustom).count }

    func reload() {
        applier?.applyNow()
        shortcuts = ShortcutEditing.build(menu: menu(), store: store)
        version += 1
    }

    func shortcut(_ id: String) -> EditableShortcut? { shortcuts.first { $0.id == id } }

    // MARK: Recording

    func beginRecording(_ id: String) {
        guard let row = shortcut(id), !row.isLocked else {
            if let row = shortcut(id), let reason = row.lockedReason { message = "\(row.action) cannot be changed: \(reason)." }
            return
        }
        pending = nil
        message = ""
        recordingID = id
    }

    func cancelRecording() { recordingID = nil }

    /// A key was pressed while a row was recording.
    func record(_ binding: ShortcutBinding) {
        guard let id = recordingID, let target = shortcut(id) else { return }
        switch ShortcutEditing.evaluate(binding, for: target, among: shortcuts) {
        case .unchanged:
            recordingID = nil
        case .refused(let reason):
            // The row keeps recording: another key can be tried.
            message = reason + "."
        case .assigned, .cleared:
            recordingID = nil
            commit(binding, for: target)
        case .conflict(let other):
            recordingID = nil
            pending = Pending(binding: binding, target: target, other: other)
            message = ""
        }
    }

    /// Removes the shortcut of the recording row (the Delete key while recording).
    func clearRecording() { record(.none) }

    /// The choice after a conflict: Replace takes the shortcut from the other command (which then has none), Cancel changes nothing.
    func resolve(replace: Bool) {
        guard let pending else { return }
        self.pending = nil
        guard replace else { message = ""; return }
        store.set(.none, for: pending.other.id, default: pending.other.defaultBinding)
        commit(pending.binding, for: pending.target, announceReplaced: pending.other)
    }

    private func commit(_ binding: ShortcutBinding, for target: EditableShortcut, announceReplaced other: EditableShortcut? = nil) {
        ShortcutEditing.store(binding, for: target, in: store)
        reload()
        if binding.isNone { message = "\(target.action) has no shortcut now." }
        else if let other { message = "\(target.action) is \(binding.dump). \(other.action) has no shortcut now." }
        else { message = "\(target.action) is \(binding.dump)." }
    }

    // MARK: Restoring

    func restoreDefault(_ id: String) {
        guard let row = shortcut(id), row.isCustom, !row.isLocked else { return }
        pending = nil
        recordingID = nil
        // Another command may hold the default key by now. (Not `evaluate`: it refuses reserved keys, and ⌘, is Settings' own.)
        if let other = shortcuts.first(where: { ShortcutEditing.collides(row, $0, row.defaultBinding) }) {
            pending = Pending(binding: row.defaultBinding, target: row, other: other)
            message = ""
            return
        }
        store.remove(id)
        reload()
        message = "\(row.action) is \(row.defaultBinding.isNone ? "without a shortcut" : row.defaultBinding.dump) again."
    }

    func restoreAllDefaults() {
        guard !store.isEmpty else { return }
        store.removeAll()
        pending = nil
        recordingID = nil
        reload()
        message = "All shortcuts are back to their defaults."
    }

    // MARK: Files

    /// `--shortcut-overrides`: loads a file before any menu exists (no conflict check against the menu, which is not built yet).
    func importDataWithoutMenu(_ data: Data) {
        if let parsed = try? ShortcutOverrides.parse(data) { store.replaceAll(with: parsed.accepted, defaults: [:]) }
    }

    func exportData() throws -> Data { try store.exportData() }

    /// The changed-shortcut table a file stands for, and how many of its entries cannot be used.
    func replacement(for data: Data) throws -> (table: [String: ShortcutBinding], skipped: Int) {
        let parsed = try ShortcutOverrides.parse(data)
        let resolved = ShortcutEditing.resolveImport(parsed.accepted, among: shortcuts)
        // A file that sets a command to the shortcut it already has changes nothing.
        let defaults = Dictionary(shortcuts.map { ($0.id, $0.defaultBinding) }, uniquingKeysWith: { first, _ in first })
        var table = resolved.accepted
        for (id, binding) in table where defaults[id] == binding { table.removeValue(forKey: id) }
        return (table, parsed.skipped.count + resolved.dropped.count)
    }

    /// Replaces the changed shortcuts with the file's. Returns the line shown to the owner.
    @discardableResult
    func importData(_ data: Data) -> String {
        do {
            let (table, skipped) = try replacement(for: data)
            var defaults: [String: ShortcutBinding] = [:]
            for entry in shortcuts { defaults[entry.id] = entry.defaultBinding }
            store.replaceAll(with: table, defaults: defaults)
            pending = nil
            recordingID = nil
            reload()
            message = skipped == 0 ? "Imported \(table.count) shortcuts." : "Imported \(table.count) shortcuts. \(skipped) could not be used: a reserved key, a repeated key or a command this version does not have."
        } catch {
            message = error.localizedDescription
        }
        return message
    }
}

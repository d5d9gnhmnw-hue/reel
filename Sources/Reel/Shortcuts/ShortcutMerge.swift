import AppKit
import Foundation

/// Importing a shortcut file as a merge: the file's shortcuts are compared with the ones in use, every difference is listed, and the owner
/// chooses per conflict whether the file's key or their own stays. Nothing is changed until `ShortcutEditor.applyImport` runs.
struct ShortcutImportPlan {
    enum Kind: Equatable {
        /// The command has no changed shortcut yet; the file gives it one. No conflict.
        case addition
        /// The command already has a different changed shortcut of its own.
        case differsFromMine(mine: ShortcutBinding)
        /// The file's key is held by another command that the file does not change.
        case keyHeldBy(commandID: String, name: String)
    }

    struct Change: Identifiable, Equatable {
        let id: String
        let name: String
        let incoming: ShortcutBinding
        let kind: Kind
        var isConflict: Bool { kind != .addition }
    }

    /// What the file would change, sorted by command.
    var changes: [Change]
    /// Entries the file holds that cannot be used (reserved keys, repeats, commands this version lacks, locked commands).
    var skipped: [String]
    /// Entries that already match what is in use.
    var unchanged: Int

    var conflicts: [Change] { changes.filter(\.isConflict) }
    var additions: [Change] { changes.filter { !$0.isConflict } }

    /// One line for the sheet.
    var summary: String {
        var parts = ["\(changes.count) \(changes.count == 1 ? "change" : "changes")"]
        if !conflicts.isEmpty { parts.append("\(conflicts.count) \(conflicts.count == 1 ? "conflict" : "conflicts")") }
        if unchanged > 0 { parts.append("\(unchanged) already the same") }
        if !skipped.isEmpty { parts.append("\(skipped.count) not usable") }
        return parts.joined(separator: ", ") + "."
    }
}

/// What replacing the owner's shortcuts with a file's would do.
struct ShortcutReplacementPlan {
    struct Restored: Identifiable, Equatable {
        let id: String
        let name: String
        let mine: ShortcutBinding
        let after: ShortcutBinding
    }

    /// Changed shortcuts there will be.
    var count: Int
    /// The owner's changed shortcuts that the file does not hold: they go back to the app's own.
    var restored: [Restored]
    var skipped: Int

    var summary: String {
        var parts = ["\(count) \(count == 1 ? "shortcut" : "shortcuts") from the file"]
        if !restored.isEmpty { parts.append("\(restored.count) of yours \(restored.count == 1 ? "goes" : "go") back to default") }
        if skipped > 0 { parts.append("\(skipped) not usable") }
        return parts.joined(separator: ", ") + "."
    }
}

/// Merge the file into the shortcuts in use, or put the file's set in their place.
enum ShortcutImportMode: Equatable { case merge, replace }

/// Which side keeps a conflict.
enum ShortcutImportChoice: Equatable { case useFile, keepMine }

/// Finding the command behind a key: "which command uses ⌥⌘E?".
enum ShortcutKeyLookup {
    /// Reads a typed chord: "⌥⌘E", "cmd+opt+e", "option command e", "shift ,". Nil when the text is not a chord with exactly one key.
    static func parse(_ text: String) -> ShortcutBinding? {
        var flags: NSEvent.ModifierFlags = []
        var key: String?
        func addKey(_ k: String) -> Bool { if key != nil { return false }; key = k; return true }
        let symbols: [Character: NSEvent.ModifierFlags] = ["⌘": .command, "⌥": .option, "⌃": .control, "⇧": .shift]
        let words: [String: NSEvent.ModifierFlags] = ["cmd": .command, "command": .command, "opt": .option, "option": .option, "alt": .option,
                                                      "ctrl": .control, "control": .control, "shift": .shift]
        let named: [String: String] = Dictionary(uniqueKeysWithValues: ShortcutBinding.namedKeys.map { ($0.name.lowercased(), $0.key) })
            .merging(["space": " ", "esc": ShortcutKeys.escape, "enter": ShortcutKeys.return, "backspace": ShortcutKeys.delete, "pgup": ShortcutKeys.pageUp, "pgdn": ShortcutKeys.pageDown]) { a, _ in a }
        var pending = ""
        func flush() -> Bool {
            guard !pending.isEmpty else { return true }
            defer { pending = "" }
            let lower = pending.lowercased()
            if let flag = words[lower] { flags.insert(flag); return true }
            if let k = named[lower] { return addKey(k) }
            guard pending.count == 1 else { return false }
            return addKey(lower)
        }
        for ch in text {
            if let flag = symbols[ch] { guard flush() else { return nil }; flags.insert(flag); continue }
            if ch == " " || ch == "+" && !pending.isEmpty { guard flush() else { return nil }; continue }
            pending.append(ch)
        }
        guard flush(), let key, ShortcutBinding.isValidKey(key) else { return nil }
        // A symbol that Shift makes carries the Shift in its own character (see ShortcutBinding.from).
        if flags.contains(.shift), key.first?.isLetter == false, !ShortcutBinding.namedKeys.contains(where: { $0.key == key }) { flags.remove(.shift) }
        return ShortcutBinding(key: key, flags: flags)
    }

    /// The commands whose shortcut in use is `binding`.
    static func commands(using binding: ShortcutBinding, in shortcuts: [EditableShortcut]) -> [EditableShortcut] {
        guard !binding.isNone else { return [] }
        return shortcuts.filter { $0.binding == binding }
    }

    /// The answer in one sentence.
    static func answer(for binding: ShortcutBinding, in shortcuts: [EditableShortcut]) -> String {
        let found = commands(using: binding, in: shortcuts)
        switch found.count {
        case 0: return "\(binding.dump) is not used by any command."
        case 1: return "\(binding.dump) is used by \(found[0].displayName)."
        default: return "\(binding.dump) is used by " + found.map(\.displayName).joined(separator: " and ") + " (in different places)."
        }
    }
}

/// What the gestures and mouse buttons do, read only (they are not rebindable; the Window and Gestures tabs of Settings switch them on and off).
enum ShortcutPointerList {
    struct Row: Equatable { let group: String; let action: String; let how: String }

    static let rows: [Row] = [
        Row(group: "Mouse", action: "Show or hide the controls", how: "Move the mouse"),
        Row(group: "Mouse", action: "Play or pause", how: "Click the picture"),
        Row(group: "Mouse", action: "Full screen", how: "Double-click the picture"),
        Row(group: "Mouse", action: "Context menu", how: "Right-click or Control-click the picture"),
        Row(group: "Mouse", action: "Volume", how: "Scroll wheel over the picture"),
        Row(group: "Mouse", action: "Seek", how: "Click or drag the timeline"),
        Row(group: "Trackpad", action: "Seek", how: "Two-finger swipe left or right"),
        Row(group: "Trackpad", action: "Volume", how: "Two-finger swipe up or down"),
        Row(group: "Trackpad", action: "Zoom the picture", how: "Pinch"),
        Row(group: "Trackpad", action: "Fit or fill", how: "Double-tap with two fingers (smart zoom)"),
        Row(group: "Trackpad", action: "Previous or next in the playlist", how: "Three-finger swipe left or right"),
    ]
}

extension ShortcutEditor {
    /// Reads `data` and lists what importing it would change. Changes nothing.
    func planImport(_ data: Data) throws -> ShortcutImportPlan {
        let parsed = try ShortcutOverrides.parse(data)
        let known = Dictionary(shortcuts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var skipped = parsed.skipped
        var changes: [ShortcutImportPlan.Change] = []
        var unchanged = 0
        // A fixed command (Paste, Copy, Quit) never gives its key away.
        func isFixed(_ key: ShortcutBinding, for entry: EditableShortcut) -> Bool { shortcuts.contains { $0.isLocked && ShortcutEditing.collides(entry, $0, key) } }
        // What the file really changes: a command that stays as it is still holds its key.
        let usable = parsed.accepted.filter { id, key in known[id].map { !$0.isLocked && !isFixed(key, for: $0) } ?? false }
        for id in parsed.accepted.keys.sorted() {
            guard let incoming = parsed.accepted[id] else { continue }
            guard let entry = known[id], !entry.isLocked else { skipped.append(id); continue }
            if entry.binding == incoming { unchanged += 1; continue }
            if usable[id] == nil { skipped.append(id); continue }
            // Held by another command (in use now) that the file does not itself move away? That is a conflict whether or not this command
            // already has a key of the owner's own.
            let holder = incoming.isNone ? nil : shortcuts.first { ShortcutEditing.collides(entry, $0, incoming) && (usable[$0.id] ?? $0.binding) == incoming }
            if let holder, usable[holder.id] == nil {
                changes.append(.init(id: id, name: entry.displayName, incoming: incoming, kind: .keyHeldBy(commandID: holder.id, name: holder.displayName)))
            } else if entry.isCustom {
                changes.append(.init(id: id, name: entry.displayName, incoming: incoming, kind: .differsFromMine(mine: entry.binding)))
            } else {
                changes.append(.init(id: id, name: entry.displayName, incoming: incoming, kind: .addition))
            }
        }
        return ShortcutImportPlan(changes: changes, skipped: skipped, unchanged: unchanged)
    }

    /// Applies the plan. Additions are always taken; for each conflict `choices[id]` decides (missing means keep mine). Using the file's key
    /// where another command holds it takes the key from that command (it then has none). Returns the line shown to the owner.
    @discardableResult
    func applyImport(_ plan: ShortcutImportPlan, choices: [String: ShortcutImportChoice]) -> String {
        var taken = 0, kept = 0, moved = 0
        let known = Dictionary(shortcuts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var chosen = plan.changes.filter { change in
            guard known[change.id] != nil else { return false }
            if change.isConflict, choices[change.id] != .useFile { kept += 1; return false }
            return true
        }
        let dropped = Self.settle(&chosen, among: shortcuts)
        for change in chosen {
            guard let target = known[change.id] else { continue }
            if case .keyHeldBy(let holderID, _) = change.kind, let holder = known[holderID], !chosen.contains(where: { $0.id == holderID }) {
                store.set(.none, for: holder.id, default: holder.defaultBinding)
                moved += 1
            }
            ShortcutEditing.store(change.incoming, for: target, in: store)
            taken += 1
        }
        pending = nil
        recordingID = nil
        reload()
        var text = "Imported \(taken) \(taken == 1 ? "shortcut" : "shortcuts")."
        if kept > 0 { text += " Kept \(kept) of your own." }
        if moved > 0 { text += " \(moved) \(moved == 1 ? "command lost its key" : "commands lost their keys") to the file's." }
        if !plan.skipped.isEmpty || dropped > 0 { text += " \(plan.skipped.count + dropped) could not be used." }
        message = text
        return text
    }

    /// What "Replace" would do: the file's set in place of the owner's, under the rule importData applies. Changes nothing.
    func planReplacement(_ data: Data) throws -> ShortcutReplacementPlan {
        let replacement = try replacement(for: data)
        var restored: [ShortcutReplacementPlan.Restored] = []
        for entry in shortcuts where entry.isCustom && replacement.table[entry.id] == nil {
            restored.append(.init(id: entry.id, name: entry.displayName, mine: entry.binding, after: entry.defaultBinding))
        }
        return ShortcutReplacementPlan(count: replacement.table.count, restored: restored, skipped: replacement.skipped)
    }

    /// Takes out of `chosen` every change that would leave two commands on one key (the other one keeps its key, or comes first in the file).
    /// Returns how many were taken out.
    private static func settle(_ chosen: inout [ShortcutImportPlan.Change], among all: [EditableShortcut]) -> Int {
        var dropped = 0
        while true {
            var order: [String: Int] = [:]
            for (n, change) in chosen.enumerated() { order[change.id] = n }
            // The commands that are to lose their key to a chosen change.
            let emptied = Set(chosen.compactMap { change -> String? in if case .keyHeldBy(let holder, _) = change.kind { holder } else { nil } })
            let bad = chosen.enumerated().first { n, change in
                guard let target = all.first(where: { $0.id == change.id }) else { return false }
                return all.contains { other in
                    var after = other
                    if let m = order[other.id] {
                        if m >= n { return false }
                        after.binding = chosen[m].incoming
                    } else if emptied.contains(other.id) {
                        return false
                    }
                    return ShortcutEditing.collides(target, after, change.incoming)
                }
            }
            guard let bad else { return dropped }
            chosen.remove(at: bad.offset)
            dropped += 1
        }
    }

    /// The shortcut file with only the changed keys (what Export… writes); `exportedCount` says how many.
    var exportedCount: Int { shortcuts.filter(\.isCustom).count }
}

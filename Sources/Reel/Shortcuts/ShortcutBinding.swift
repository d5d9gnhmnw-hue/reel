import AppKit
import SwiftUI

/// One key with its modifiers, the way a menu item and the shortcut editor both write it. An empty key means "no shortcut".
/// Letters are lowercase with Shift kept as a modifier; a symbol that needs Shift (+, ?) is the symbol itself, like Reel's own defaults.
struct ShortcutBinding: Hashable, Sendable {
    /// The modifiers a shortcut can use.
    static let relevant: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    var key: String
    private(set) var modifierBits: UInt

    static let none = ShortcutBinding(key: "", flags: [])

    init(key: String, flags: NSEvent.ModifierFlags) {
        self.key = key
        modifierBits = key.isEmpty ? 0 : flags.intersection(Self.relevant).rawValue
    }

    /// What a menu item answers to now.
    init(item: NSMenuItem) { self.init(key: item.keyEquivalent, flags: item.keyEquivalentModifierMask) }

    /// What a SwiftUI key press is.
    init(press: KeyPress) {
        var flags: NSEvent.ModifierFlags = []
        if press.modifiers.contains(.command) { flags.insert(.command) }
        if press.modifiers.contains(.option) { flags.insert(.option) }
        if press.modifiers.contains(.control) { flags.insert(.control) }
        if press.modifiers.contains(.shift) { flags.insert(.shift) }
        self.init(key: String(press.key.character).lowercased(), flags: flags)
    }

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifierBits) }
    var isNone: Bool { key.isEmpty }
    /// Whether the shortcut works without Command, Control or Option: a bare key or Shift and a key.
    var isPlainKey: Bool { !isNone && flags.isDisjoint(with: [.command, .control, .option]) }

    var dump: String { ShortcutKeys.dump(key: key, flags: flags) }
    var caps: [String] { isNone ? ["None"] : ShortcutKeys.caps(key: key, flags: flags) }
    var spoken: String { isNone ? "no shortcut" : ShortcutKeys.spoken(key: key, flags: flags) }

    /// Sets a menu item to this shortcut (or to none).
    @MainActor
    func apply(to item: NSMenuItem) {
        if item.keyEquivalent != key { item.keyEquivalent = key }
        if item.keyEquivalentModifierMask != flags { item.keyEquivalentModifierMask = flags }
    }

    // MARK: Recording

    /// The keys a recording can use besides one printable character.
    static let namedKeys: [(name: String, key: String)] = [
        ("space", " "), ("return", ShortcutKeys.return), ("tab", ShortcutKeys.tab), ("escape", ShortcutKeys.escape), ("delete", ShortcutKeys.delete),
        ("forwardDelete", ShortcutKeys.forwardDelete), ("up", ShortcutKeys.up), ("down", ShortcutKeys.down), ("left", ShortcutKeys.left),
        ("right", ShortcutKeys.right), ("home", ShortcutKeys.home), ("end", ShortcutKeys.end), ("pageUp", ShortcutKeys.pageUp), ("pageDown", ShortcutKeys.pageDown),
    ]

    static func isValidKey(_ key: String) -> Bool {
        if namedKeys.contains(where: { $0.key == key }) { return true }
        guard key.count == 1, let scalar = key.unicodeScalars.first, key.unicodeScalars.count == 1 else { return false }
        // Printable characters only: no controls and no private-use keys (function keys, media keys).
        return scalar.value >= 0x21 && scalar.value != 0x7F && !(0xE000...0xF8FF).contains(scalar.value) && !(0x80...0x9F).contains(scalar.value)
    }

    /// The shortcut a key-down event is, nil for an event that is no usable key (a bare modifier, a function key).
    static func from(event: NSEvent) -> ShortcutBinding? {
        guard event.type == .keyDown, var chars = event.charactersIgnoringModifiers, !chars.isEmpty else { return nil }
        var flags = event.modifierFlags.intersection(relevant)
        switch chars {
        case "\u{7F}": chars = ShortcutKeys.delete              // the Delete key on the keyboard
        case "\u{F728}": chars = ShortcutKeys.forwardDelete     // the Forward Delete key
        case "\u{3}": chars = ShortcutKeys.return               // Enter on the keypad
        case "\u{19}": chars = ShortcutKeys.tab                 // Shift-Tab
        default: break
        }
        guard chars.unicodeScalars.count == 1 else { return nil }
        if namedKeys.contains(where: { $0.key == chars }) { return ShortcutBinding(key: chars, flags: flags) }
        guard isValidKey(chars) else { return nil }
        chars = chars.lowercased()
        // A symbol that Shift makes (+ from =) carries the Shift in its own character, as the menu's own defaults write it.
        if flags.contains(.shift), chars.first?.isLetter == false { flags.remove(.shift) }
        return ShortcutBinding(key: chars, flags: flags)
    }

    // MARK: File form

    static let modifierNames: [(NSEvent.ModifierFlags, String)] = [(.control, "control"), (.option, "option"), (.shift, "shift"), (.command, "command")]

    var fileKey: String { Self.namedKeys.first { $0.key == key }?.name ?? key }
    var fileModifiers: [String] { Self.modifierNames.filter { flags.contains($0.0) }.map(\.1) }

    /// Reads the file form; nil when the key or a modifier is not one this app knows.
    static func fromFile(key: String, modifiers: [String]) -> ShortcutBinding? {
        var flags: NSEvent.ModifierFlags = []
        for name in modifiers {
            guard let found = modifierNames.first(where: { $0.1 == name }) else { return nil }
            flags.insert(found.0)
        }
        if key.isEmpty { return modifiers.isEmpty ? ShortcutBinding.none : nil }
        if let named = namedKeys.first(where: { $0.name == key }) { return ShortcutBinding(key: named.key, flags: flags) }
        guard isValidKey(key), key == key.lowercased() || key.first?.isLetter == false else { return nil }
        // A symbol that Shift makes carries the Shift in its own character (see `from(event:)`), so a file that also lists Shift means the same key.
        if flags.contains(.shift), let first = key.first, !first.isLetter, !first.isNumber { flags.remove(.shift) }
        return ShortcutBinding(key: key, flags: flags)
    }
}

extension ShortcutBinding: CustomStringConvertible {
    var description: String { isNone ? "none" : dump }
}

/// Key combinations that belong to macOS (or are Reel's own quit/hide), refused with a reason.
enum ShortcutReserved {
    /// The reason `binding` cannot be given to a command, nil when it is free to use.
    static func reason(for binding: ShortcutBinding) -> String? {
        guard !binding.isNone else { return nil }
        let f = binding.flags, key = binding.key
        let cmd = f.contains(.command), ctrl = f.contains(.control), opt = f.contains(.option), shift = f.contains(.shift)
        if f.contains(.function) { return "Globe-key shortcuts belong to macOS" }
        if key == ShortcutKeys.escape { return "Escape always backs out of a panel" }
        if key == ShortcutKeys.tab, cmd || ctrl { return "\(binding.dump) switches apps or tabs" }
        if key == ShortcutKeys.tab { return "Tab moves between controls" }
        if cmd, !ctrl, !opt, !shift {
            switch key {
            case "q": return "⌘Q quits Reel"
            case "h": return "⌘H hides Reel"
            case " ": return "⌘Space belongs to Spotlight"
            case "`": return "⌘` switches between windows"
            case ",": return "⌘, opens Settings"
            case "m": return "⌘M minimizes the window"
            default: break
            }
        }
        if cmd, opt, !ctrl, !shift {
            if key == "h" { return "⌥⌘H hides the other apps" }
            if key == " " { return "⌥⌘Space belongs to Spotlight" }
            if key == ShortcutKeys.escape { return "⌥⌘Esc is Force Quit" }
            if key == "d" { return "⌥⌘D shows or hides the Dock" }
        }
        if cmd, shift, !ctrl, !opt {
            if ["3", "4", "5", "6"].contains(key) { return "\(binding.dump) takes a screenshot" }
            if key == "q" { return "⇧⌘Q logs out" }
            if key == "`" { return "⇧⌘` switches between windows" }
            if key == "?" { return "⇧⌘? belongs to Help" }
        }
        if cmd, ctrl, !opt, !shift {
            if key == "q" { return "⌃⌘Q locks the screen" }
            if key == " " { return "⌃⌘Space opens Emoji & Symbols" }
            if key == "f" { return "⌃⌘F is the system's full-screen key" }
        }
        // Control with an arrow or a number moves between Spaces and opens Mission Control.
        if ctrl, !cmd, !opt, [ShortcutKeys.up, ShortcutKeys.down, ShortcutKeys.left, ShortcutKeys.right].contains(key) { return "\(binding.dump) is used by Mission Control and Spaces" }
        if ctrl, !cmd, !opt, ["1", "2", "3", "4", "5", "6", "7", "8", "9"].contains(key) { return "\(binding.dump) switches Spaces" }
        return nil
    }
}

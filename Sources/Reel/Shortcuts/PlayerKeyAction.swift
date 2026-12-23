import AppKit
import SwiftUI

/// The keys the player handles outside the menu bar (the transcript list's and the playlist's), each one rebindable through the same
/// `ShortcutOverrides` store as the menu commands. The names and default keys are the ones `NonMenuShortcuts.keys` lists.
/// A key here only works where its view has the keyboard, and never while a text field is being typed in.
enum PlayerKeyAction: String, CaseIterable {
    case closePanel, transcriptPrevious, transcriptNext, transcriptPageUp, transcriptPageDown, transcriptFirst, transcriptLast, transcriptGo
    case transcriptExtend, transcriptSelectAll, playlistPlay, playlistRemove

    /// Where the key works. Two commands conflict only inside one scope.
    enum Scope: String { case panel, transcript, playlist }

    var action: String {
        switch self {
        case .closePanel: "Close the Playlist or Transcript Panel"
        case .transcriptPrevious: "Transcript: Previous Line"
        case .transcriptNext: "Transcript: Next Line"
        case .transcriptPageUp: "Transcript: Page Up"
        case .transcriptPageDown: "Transcript: Page Down"
        case .transcriptFirst: "Transcript: First Line"
        case .transcriptLast: "Transcript: Last Line"
        case .transcriptGo: "Transcript: Go to the Selected Line"
        case .transcriptExtend: "Transcript: Extend the Selection by a Line"
        case .transcriptSelectAll: "Transcript: Select All Lines"
        case .playlistPlay: "Playlist: Play the Selected File"
        case .playlistRemove: "Playlist: Remove the Selected Files"
        }
    }

    var defaultBinding: ShortcutBinding {
        switch self {
        case .closePanel: ShortcutBinding(key: ShortcutKeys.escape, flags: [])
        case .transcriptPrevious: ShortcutBinding(key: ShortcutKeys.up, flags: [])
        case .transcriptNext: ShortcutBinding(key: ShortcutKeys.down, flags: [])
        case .transcriptPageUp: ShortcutBinding(key: ShortcutKeys.pageUp, flags: [])
        case .transcriptPageDown: ShortcutBinding(key: ShortcutKeys.pageDown, flags: [])
        case .transcriptFirst: ShortcutBinding(key: ShortcutKeys.home, flags: [])
        case .transcriptLast: ShortcutBinding(key: ShortcutKeys.end, flags: [])
        case .transcriptGo: ShortcutBinding(key: ShortcutKeys.return, flags: [])
        case .transcriptExtend: ShortcutBinding(key: ShortcutKeys.down, flags: [.shift])
        case .transcriptSelectAll: ShortcutBinding(key: "a", flags: [.command])
        case .playlistPlay: ShortcutBinding(key: ShortcutKeys.return, flags: [])
        case .playlistRemove: ShortcutBinding(key: ShortcutKeys.delete, flags: [])
        }
    }

    var scope: Scope {
        switch self {
        case .closePanel: .panel
        case .playlistPlay, .playlistRemove: .playlist
        default: .transcript
        }
    }

    /// Why the key cannot be changed, nil when it can.
    var fixedReason: String? {
        switch self {
        case .closePanel: "Escape always backs out of a panel"
        case .transcriptExtend: "Hold Shift with any of the line keys"
        case .playlistPlay: "macOS plays the selected row when Return is pressed in a list"
        default: nil
        }
    }

    /// The identity in the store and in files: the group and the action, like a menu command's path.
    var id: String { "\(NonMenuShortcuts.keyGroup) ▸ \(action)" }

    static func action(forID id: String) -> PlayerKeyAction? { allCases.first { $0.id == id } }

    /// The key as the owner has it now.
    func binding(in store: ShortcutOverrides = .shared) -> ShortcutBinding {
        fixedReason != nil ? defaultBinding : (store.override(for: id) ?? defaultBinding)
    }

    // MARK: The transcript list

    /// Keys that move the selection and so extend it when Shift is added.
    private static let extendable: Set<PlayerKeyAction> = [.transcriptPrevious, .transcriptNext, .transcriptPageUp, .transcriptPageDown, .transcriptFirst, .transcriptLast]

    /// What a key press means in the transcript list: the action, and whether Shift turns a move into extending the selection.
    static func transcriptHit(for binding: ShortcutBinding, in store: ShortcutOverrides = .shared) -> (action: PlayerKeyAction, extending: Bool)? {
        let candidates = allCases.filter { $0.scope == .transcript && $0.fixedReason == nil }
        if let exact = candidates.first(where: { $0.binding(in: store) == binding }) { return (exact, false) }
        guard binding.flags.contains(.shift) else { return nil }
        var plain = binding.flags
        plain.remove(.shift)
        let unshifted = ShortcutBinding(key: binding.key, flags: plain)
        if let moved = candidates.first(where: { $0.binding(in: store) == unshifted && (extendable.contains($0) || $0 == .transcriptGo) }) {
            return (moved, extendable.contains(moved))
        }
        return nil
    }

    /// Whether `binding` is the key that removes the selected playlist files.
    static func removesPlaylistFiles(_ binding: ShortcutBinding, in store: ShortcutOverrides = .shared) -> Bool {
        let current = playlistRemove.binding(in: store)
        return !current.isNone && current == binding
    }

    /// Whether the delete-key command of the playlist list should still act: only while the key is the default (the system sends Delete and
    /// Forward Delete as one command).
    static func playlistRemoveIsDefault(in store: ShortcutOverrides = .shared) -> Bool { playlistRemove.binding(in: store) == playlistRemove.defaultBinding }
}

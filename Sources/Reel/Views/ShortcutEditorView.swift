import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The edit mode of Help ▸ Keyboard Shortcuts: the same list, every row a button that records a new shortcut. Rows keep their height and their key
/// cell keeps its width while recording, so nothing moves.
struct ShortcutEditorList: View {
    let editor: ShortcutEditor
    let query: String

    static let keyCellWidth: CGFloat = 168

    private var rows: [ShortcutRow] { editor.shortcuts.map(Self.row(for:)) }

    /// The editor's row as a list row, so the search and the grouping are the ones of the plain list.
    static func row(for entry: EditableShortcut) -> ShortcutRow {
        var row = ShortcutRow(kind: entry.kind, group: entry.group, action: entry.displayName, caps: entry.binding.caps, spoken: entry.binding.spoken,
                              dump: entry.binding.isNone ? "-" : entry.binding.dump)
        row.commandID = entry.id
        return row
    }

    private var shown: [EditableShortcut] {
        // A typed chord ("⌥⌘E", "cmd+d") lists the commands that use exactly that key; any other text is the usual search.
        if let chord = ShortcutKeyLookup.parse(query), query.count > 1 || chord.flags.rawValue != 0 {
            let exact = ShortcutKeyLookup.commands(using: chord, in: editor.shortcuts)
            if !exact.isEmpty || query.contains(where: { "⌘⌥⌃⇧".contains($0) }) { return exact }
        }
        let ids = Set(ShortcutCatalog.filter(rows, query: query).map(\.commandID))
        return editor.shortcuts.filter { ids.contains($0.id) }
    }

    private var pointerRows: [ShortcutPointerList.Row] { ShortcutPointerSection.rows(matching: query) }

    private var sections: [(group: String, rows: [EditableShortcut])] {
        var order: [String] = []
        var by: [String: [EditableShortcut]] = [:]
        for entry in shown {
            if by[entry.group] == nil { order.append(entry.group) }
            by[entry.group, default: []].append(entry)
        }
        return order.map { ($0, by[$0] ?? []) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(sections, id: \.group) { section in
                    Text(section.group)
                        .font(.headline)
                        .foregroundStyle(.hdrPrimary)
                        .frame(height: KeyboardShortcutsView.headerHeight, alignment: .bottom)
                        .padding(.horizontal, 16)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(section.rows) { entry in
                        ShortcutEditorRow(editor: editor, entry: entry)
                            .frame(height: KeyboardShortcutsView.rowHeight)
                    }
                }
            }
            .padding(.bottom, 8)
            ShortcutPointerSection(query: query)
        }
        .overlay {
            if shown.isEmpty, pointerRows.isEmpty {
                Text("No shortcuts match “\(query)”")
                    .foregroundStyle(.hdrSecondary)
                    .accessibilityLabel("No shortcuts match \(query)")
            }
        }
        .background(
            ShortcutRecorder(active: editor.recordingID != nil,
                             onBinding: { editor.record($0) }, onCancel: { editor.cancelRecording() }, onClear: { editor.clearRecording() })
                .frame(width: 1, height: 1)
                .accessibilityHidden(true)
        )
        .accessibilityLabel("Editable keyboard shortcuts")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One editable line: the action, the key cell (a button that records), and Restore Default in a slot that is always there.
struct ShortcutEditorRow: View {
    let editor: ShortcutEditor
    let entry: EditableShortcut

    private var isRecording: Bool { editor.recordingID == entry.id }

    var body: some View {
        HStack(spacing: 8) {
            Button { editor.beginRecording(entry.id) } label: {
                HStack(spacing: 8) {
                    Text(entry.displayName)
                        .foregroundStyle(entry.isLocked ? .hdrTertiary : .hdrPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 12)
                    keyCell
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isRecording ? "\(entry.displayName), recording, press the new keys" : entry.accessibilityLabel)
            .accessibilityHint(entry.accessibilityHint)
            .accessibilityAddTraits(.isButton)

            Button { editor.restoreDefault(entry.id) } label: {
                Image(systemName: "arrow.uturn.backward").hdrSymbol()
                    .foregroundStyle(.hdrSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .opacity(entry.isCustom ? 1 : 0)
            .disabled(!entry.isCustom)
            .accessibilityHidden(!entry.isCustom)
            .accessibilityLabel("Restore default for \(entry.displayName)")
            .help("Restore Default")
        }
        .padding(.horizontal, 16)
    }

    private var keyCell: some View {
        ZStack(alignment: .trailing) {
            if isRecording {
                Text("Press the new keys")
                    .font(.callout)
                    .foregroundStyle(.hdr(Color.accentColor))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            } else if entry.binding.isNone {
                Text(entry.isLocked ? "" : "Not set")
                    .font(.callout)
                    .foregroundStyle(.hdrTertiary)
            } else {
                HStack(spacing: 4) {
                    if entry.isLocked { Image(systemName: "lock.fill").hdrSymbol().font(.caption).foregroundStyle(.hdrTertiary).accessibilityHidden(true) }
                    ForEach(Array(entry.binding.caps.enumerated()), id: \.offset) { _, cap in KeyCap(text: cap) }
                }
            }
        }
        .frame(width: ShortcutEditorList.keyCellWidth, height: 26, alignment: .trailing)
        .overlay(alignment: .trailing) {
            if isRecording {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(.hdr(Color.accentColor), lineWidth: 1.5)
                    .frame(height: 26)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// The strip above the footer in edit mode: a conflict with its two choices, or the last message. One fixed height either way.
struct ShortcutEditorStrip: View {
    let editor: ShortcutEditor
    static let height: CGFloat = 40

    var body: some View {
        HStack(spacing: 8) {
            if let pending = editor.pending {
                Text(pending.message)
                    .font(.footnote)
                    .foregroundStyle(.hdrPrimary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Button("Replace") { editor.resolve(replace: true) }
                    .controlSize(.small)
                    .frame(width: 70)
                    .accessibilityHint("Takes the shortcut from \(pending.other.action)")
                Button("Cancel") { editor.resolve(replace: false) }
                    .controlSize(.small)
                    .frame(width: 70)
            } else {
                Text(editor.message.isEmpty ? "Click a shortcut, then press the new keys. Delete removes it, Esc cancels." : editor.message)
                    .font(.footnote)
                    .foregroundStyle(editor.message.isEmpty ? .hdrTertiary : .hdrSecondary)
                    .lineLimit(2)
                    .accessibilityLabel(editor.message.isEmpty ? "Click a shortcut, then press the new keys. Delete removes it, Escape cancels." : editor.message)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: Self.height)
    }
}

/// The footer buttons of edit mode. Each has one fixed width.
struct ShortcutEditorButtons: View {
    let editor: ShortcutEditor
    var onDone: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button("Restore All Defaults") { editor.restoreAllDefaults() }
                .frame(width: 150)
                .disabled(editor.customCount == 0)
            Button("Export…") { exportFile() }
                .frame(width: 80)
            Button("Import…") { importFile() }
                .frame(width: 80)
            Spacer(minLength: 0)
            Button("Done") { onDone() }
                .frame(width: 70)
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .frame(height: KeyboardShortcutsView.footerHeight)
    }

    private func exportFile() {
        do {
            let data = try editor.exportData()
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "Reel Shortcuts.json"
            panel.canCreateDirectories = true
            let write: (NSApplication.ModalResponse) -> Void = { response in
                guard response == .OK, let url = panel.url else { return }
                do { try data.write(to: url, options: .atomic) } catch { ReelAlert.tell(error) }
            }
            if let window = KeyboardShortcutsWindow.current { panel.beginSheetModal(for: window, completionHandler: write) } else { write(panel.runModal()) }
        } catch {
            ReelAlert.tell(error)
        }
    }

    static func shortcutFile(at url: URL) throws -> Data {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if size > ShortcutOverrides.maxFileBytes { return Data(count: ShortcutOverrides.maxFileBytes + 1) }   // `parse` says it is too large
        return try Data(contentsOf: url)
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        let read: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                ShortcutImportFlow.run(data: try Self.shortcutFile(at: url), editor: editor)
            } catch {
                editor.pending = nil   // a waiting question would be shown instead of the message
                editor.message = error.localizedDescription
            }
        }
        if let window = KeyboardShortcutsWindow.current { panel.beginSheetModal(for: window, completionHandler: read) } else { read(panel.runModal()) }
    }
}

// MARK: - Recording keys

/// A view of no size that takes the keyboard while a row records, and hands every key (Command combinations too) to the editor.
struct ShortcutRecorder: NSViewRepresentable {
    let active: Bool
    let onBinding: (ShortcutBinding) -> Void
    let onCancel: () -> Void
    let onClear: () -> Void

    func makeNSView(context: Context) -> RecorderView { RecorderView() }

    func updateNSView(_ view: RecorderView, context: Context) {
        view.onBinding = onBinding
        view.onCancel = onCancel
        view.onClear = onClear
        let wasActive = view.active
        view.active = active
        if active, !wasActive { DispatchQueue.main.async { view.window?.makeFirstResponder(view) } }
        if !active, wasActive, view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
    }

    final class RecorderView: NSView {
        var active = false
        var onBinding: (ShortcutBinding) -> Void = { _ in }
        var onCancel: () -> Void = {}
        var onClear: () -> Void = {}

        override var acceptsFirstResponder: Bool { active }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard active, window?.firstResponder === self else { return false }
            handle(event)
            return true
        }

        override func keyDown(with event: NSEvent) {
            guard active else { super.keyDown(with: event); return }
            handle(event)
        }

        private func handle(_ event: NSEvent) {
            let bare = event.modifierFlags.intersection(ShortcutBinding.relevant).isEmpty
            if bare, event.keyCode == 53 { onCancel(); return }
            if bare, event.keyCode == 51 { onClear(); return }
            if let binding = ShortcutBinding.from(event: event) { onBinding(binding) } else { NSSound.beep() }
        }
    }
}

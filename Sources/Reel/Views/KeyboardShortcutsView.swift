import AppKit
import SwiftUI

/// Help ▸ Keyboard Shortcuts: every key and gesture, by menu, with a search field. The rows come from the live menu bar and
/// `NonMenuShortcuts` (see `ShortcutCatalog`), so the list can never be out of date. The window has one fixed size: filtering only changes
/// what the list shows, never how big anything is.
struct KeyboardShortcutsView: View {
    let rows: [ShortcutRow]
    var onClose: () -> Void
    /// Edit mode (see `ShortcutEditorList`): a row records a new shortcut. nil while the list is only read.
    @State private var editor: ShortcutEditor?

    static let size = CGSize(width: 560, height: 640)
    static let rowHeight: CGFloat = 32
    static let headerHeight: CGFloat = 34
    static let footerHeight: CGFloat = 36

    @State private var query: String
    @FocusState private var searchFocused: Bool

    init(rows: [ShortcutRow], initialQuery: String = "", editing: Bool = false, editor: ShortcutEditor? = nil, onClose: @escaping () -> Void = {}) {
        self.rows = rows
        self.onClose = onClose
        _query = State(initialValue: initialQuery)
        _editor = State(initialValue: editor ?? (editing ? ShortcutEditor() : nil))
    }

    /// The list as read last: the rows given, refreshed after an editing session.
    @State private var liveRows: [ShortcutRow]?
    private var current: [ShortcutRow] { liveRows ?? rows }
    private var shown: [ShortcutRow] { ShortcutCatalog.filter(current, query: query) }

    var body: some View {
        VStack(spacing: 0) {
            searchField
            HDRDivider()
            if let editor {
                ShortcutEditorList(editor: editor, query: query)
                HDRDivider()
                ShortcutEditorStrip(editor: editor)
                HDRDivider()
                ShortcutEditorButtons(editor: editor) { self.editor = nil; liveRows = ShortcutCatalog.liveRows() }
            } else {
                list
                HDRDivider()
                footer
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
        .reelA11yEnvironment()
        .reelHDREnvironment()
        .onExitCommand { if editor != nil { editor?.cancelRecording() } else if query.isEmpty { onClose() } else { query = "" } }
        .onChange(of: rows) { _, _ in liveRows = nil }
        .onAppear { searchFocused = true }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").hdrSymbol().foregroundStyle(.hdrSecondary).accessibilityHidden(true)
            TextField("Search shortcuts", text: $query)
                .hdrControl()
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .accessibilityLabel("Search shortcuts")
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").hdrSymbol().foregroundStyle(.hdrSecondary) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: []) {
                ForEach(ShortcutCatalog.grouped(shown), id: \.group) { section in
                    Text(section.group)
                        .font(.headline)
                        .foregroundStyle(.hdrPrimary)
                        .frame(height: Self.headerHeight, alignment: .bottom)
                        .padding(.horizontal, 16)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(section.rows) { row in
                        ShortcutRowView(row: row)
                            .frame(height: Self.rowHeight)
                    }
                }
            }
            .padding(.bottom, 8)
        }
        .overlay {
            if shown.isEmpty {
                Text("No shortcuts match “\(query)”")
                    .foregroundStyle(.hdrSecondary)
                    .accessibilityLabel("No shortcuts match \(query)")
            }
        }
        .accessibilityLabel("Keyboard shortcuts")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack {
            Text(shown.count == current.count ? "\(current.count) shortcuts" : "\(shown.count) of \(current.count) shortcuts")
                .font(.footnote)
                .foregroundStyle(.hdrSecondary)
                .monospacedDigit()
            Spacer()
            Text("Gestures can be switched off in Settings ▸ Gestures")
                .font(.footnote)
                .foregroundStyle(.hdrTertiary)
            Button("Edit Shortcuts") { editor = ShortcutEditor() }
                .controlSize(.small)
                .frame(width: 110)
                .accessibilityHint("Change the keys of the commands")
        }
        .padding(.horizontal, 16)
        .frame(height: Self.footerHeight)
    }
}

/// One line: the action on the left, the keys on the right. Read by VoiceOver as one item: "Add Bookmark, Command D".
struct ShortcutRowView: View {
    let row: ShortcutRow

    var body: some View {
        HStack(spacing: 8) {
            Text(row.action)
                .foregroundStyle(.hdrPrimary)
                .lineLimit(1)
            if !row.note.isEmpty {
                Text(row.note).font(.footnote).foregroundStyle(.hdrTertiary).lineLimit(1)
            }
            Spacer(minLength: 12)
            if row.kind == .gesture {
                Text(row.caps.joined(separator: " "))
                    .font(.callout)
                    .foregroundStyle(.hdrSecondary)
                    .lineLimit(1)
            } else {
                HStack(spacing: 4) {
                    ForEach(Array(row.caps.enumerated()), id: \.offset) { _, cap in KeyCap(text: cap) }
                }
            }
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accessibilityLabel)
    }
}

/// A key drawn as a key: a rounded cap with a thin edge. Foreground and edge follow the interface's HDR setting.
struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(.callout, design: .rounded).weight(.medium))
            .foregroundStyle(.hdrWhite(0.92))
            .padding(.horizontal, 6)
            .frame(minWidth: 24, minHeight: 22)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.hdrWhite(0.1)))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.hdrWhite(0.22), lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// Owns the one Keyboard Shortcuts window. Opening it again brings the same window forward with a fresh list.
@MainActor
enum KeyboardShortcutsWindow {
    private static var window: NSWindow?
    private static var controller: NSHostingController<KeyboardShortcutsView>?

    static var isOpen: Bool { window != nil }

    /// The window itself (captures and tests).
    static var current: NSWindow? { window }

    static func show(initialQuery: String = "", editing: Bool = false, editor: ShortcutEditor? = nil) {
        let rows = ShortcutCatalog.liveRows()
        if let window, let controller {
            controller.rootView = view(rows, query: initialQuery, editing: editing, editor: editor)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let hosting = NSHostingController(rootView: view(rows, query: initialQuery, editing: editing, editor: editor))
        // The window's size is the view's fixed size: the controller must not resize it to whatever the content asks for.
        hosting.sizingOptions = []
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: KeyboardShortcutsView.size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Keyboard Shortcuts"
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentViewController = hosting
        panel.setContentSize(KeyboardShortcutsView.size)
        panel.contentMinSize = KeyboardShortcutsView.size
        panel.contentMaxSize = KeyboardShortcutsView.size
        panel.center()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated { window = nil; controller = nil }
        }
        window = panel
        controller = hosting
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    static func close() { window?.close() }

    private static func view(_ rows: [ShortcutRow], query: String = "", editing: Bool = false, editor: ShortcutEditor? = nil) -> KeyboardShortcutsView {
        KeyboardShortcutsView(rows: rows, initialQuery: query, editing: editing, editor: editor) { window?.close() }
    }
}

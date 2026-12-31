import AppKit
import SwiftUI

/// The column headers of the list view: one button per column. The current sort shows an arrow in a slot that is always there (so a click moves
/// nothing); the arrow and the title change by color, not by weight.
struct LibraryListHeader: View {
    @Bindable var model: LibraryModel

    var body: some View {
        let nameWidth = LibraryColumnChoice.nameWidth(total: model.viewportWidth, columns: model.columns)
        HStack(spacing: 0) {
            ForEach(model.columns) { column in
                Button { choose(column) } label: {
                    HStack(spacing: 3) {
                        if column.isRightAligned { Spacer(minLength: 0) }
                        Text(column.title).lineLimit(1)
                        Image(systemName: model.sortReversed == model.sort.firstDirectionAscending ? "chevron.down" : "chevron.up").hdrSymbol()
                            .font(.system(size: 8))
                            .opacity(column.sort != nil && column.sort == model.sort ? 1 : 0)
                            .accessibilityHidden(true)
                        if !column.isRightAligned { Spacer(minLength: 0) }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(column.sort != nil && column.sort == model.sort ? .hdrPrimary : .hdrSecondary)
                    .padding(.trailing, column == .name ? 8 : 6)
                    .frame(width: column == .name ? nameWidth : column.width, height: LibraryLayout.listHeaderHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(column.sort == nil)
                .accessibilityLabel(column.sort == nil ? column.title : "Sort by \(column.title)")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, LibraryLayout.horizontalPadding)
        .frame(height: LibraryLayout.listHeaderHeight)
    }

    private func choose(_ column: LibraryColumn) {
        guard let sort = column.sort else { return }
        if sort == model.sort { model.sortReversed.toggle() } else { model.sort = sort }
    }
}

/// One file as a line: the cells of the chosen columns, each with its fixed width. Selection and hover draw as a fill inside the same box.
struct LibraryListRow: View {
    let item: LibraryEntry
    let model: LibraryModel
    @State private var hovered = false

    private var isSelected: Bool { model.selection.contains(item.id) }

    var body: some View {
        let nameWidth = LibraryColumnChoice.nameWidth(total: model.viewportWidth, columns: model.columns)
        // The cells are drawn into one Canvas: a SwiftUI Text per cell made a row of twelve columns cost about as much as twelve grid cells.
        let columns = model.columns
        let cells = columns.map { $0.text(for: item) }
        let missing = item.isMissing
        ZStack {
            Canvas { context, size in
                Self.draw(&context, size: size, columns: columns, cells: cells, nameWidth: nameWidth, missing: missing)
            }
            .hdrControl()      // a Canvas ends at normal white: the finished drawing is raised
            .padding(.horizontal, LibraryLayout.horizontalPadding)
            .frame(height: LibraryLayout.listRowHeight)
            .overlay(alignment: .leading) { stateMark.padding(.leading, LibraryLayout.horizontalPadding) }
            .background(rowFill)
            .overlay(alignment: .leading) { selectionBar }
        }
        .frame(height: LibraryLayout.listRowHeight)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture(count: 2) { model.select(item.id, extend: false, toggle: false); model.play(selectedOrSelf) }
        .onTapGesture {
            let flags = NSEvent.modifierFlags
            model.select(item.id, extend: flags.contains(.shift), toggle: flags.contains(.command))
        }
        .draggable(item.file.url)
        .contextMenu { LibraryContextMenu(model: model, id: item.id) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.accessibilityLabel)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Play") { model.play([item.id]) }
    }

    private var rowFill: some View {
        let opacity: Double = isSelected ? 0.18 : (hovered ? 0.07 : 0)
        return RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.hdrWhite(opacity)).padding(.horizontal, 10)
    }

    @ViewBuilder private var selectionBar: some View {
        if isSelected {
            Capsule().fill(.hdrWhite(1)).frame(width: 3, height: LibraryLayout.listRowHeight - 10).padding(.leading, 12)
        }
    }

    private static func draw(_ context: inout GraphicsContext, size: CGSize, columns: [LibraryColumn], cells: [String], nameWidth: CGFloat, missing: Bool) {
        var x: CGFloat = 0
        for (index, column) in columns.enumerated() {
            let width: CGFloat = column == .name ? nameWidth : column.width
            let inset: CGFloat = column == .name ? 19 : 0      // the state mark's slot (14 pt + 5 pt)
            let trailing: CGFloat = column == .name ? 8 : 6
            let available = max(0, width - inset - trailing)
            let base = Text(cells[index]).font(.system(size: 12)).monospacedDigit()
            let level: HDRForeground.Base = missing ? .tertiary : (column == .name ? .primary : .secondary)
            let resolved = context.resolve(base.foregroundStyle(HDRForeground(level: level)))
            let measured = resolved.measure(in: CGSize(width: available, height: size.height))
            let drawn = min(measured.width, available)
            let originX = column.isRightAligned ? x + inset + available - drawn : x + inset
            context.draw(resolved, in: CGRect(x: originX, y: (size.height - measured.height) / 2, width: drawn + 0.5, height: measured.height))
            x += width
        }
    }

    /// A slot of one width before the name: a check for watched, a dot for part way, a warning for missing, nothing otherwise.
    private var stateMark: some View {
        ZStack {
            if item.isMissing {
                Image(systemName: "exclamationmark.triangle.fill").hdrSymbol().foregroundStyle(.hdr(Color(red: 1, green: 0.8, blue: 0.35)))
            } else if item.progress == .watched {
                Image(systemName: "checkmark.circle.fill").hdrSymbol().foregroundStyle(.hdr(Color(red: 0.4, green: 0.85, blue: 0.55)))
            } else if case .partway = item.progress {
                Image(systemName: "circle.lefthalf.filled").hdrSymbol().foregroundStyle(.hdr(Color(red: 0.35, green: 0.7, blue: 1)))
            }
        }
        .font(.system(size: 11))
        .frame(width: 14, height: 14)
        .accessibilityHidden(true)
    }

    private var selectedOrSelf: [String] {
        model.selection.contains(item.id) ? model.flatIDs.filter { model.selection.contains($0) } : [item.id]
    }
}

/// The right-click menu of a file or of a selection, the same in the grid and the list.
struct LibraryContextMenu: View {
    let model: LibraryModel
    /// The file it was opened on. The selection is gone through when the menu opens, not for every cell that comes into view.
    let id: String
    private var chosen: [String] { model.selection.contains(id) ? model.flatIDs.filter { model.selection.contains($0) } : [id] }

    var body: some View {
        let ids = chosen
        Button(ids.count > 1 ? "Play \(ids.count) Files" : "Play") { model.play(ids) }
        Button("Add to Playlist") { model.addToPlaylist(ids) }
        Divider()
        Button("Mark as Watched") { model.markWatched(ids) }
        Button("Mark as Unwatched") { model.markUnwatched(ids) }
        Divider()
        Button("Edit Details…") { model.batchRequest = ids }
            .disabled(ids.count < 2)
            .help(ids.count < 2 ? "Select several files to edit them together. For one file use Media Info." : "")
        Button("Show in Finder") { model.showInFinder(ids) }
        Divider()
        Button("Remove from Library") { model.removeFromLibrary(ids) }
    }
}

/// The scan's state in the footer: a count while it looks, with Pause, Resume and Stop. One fixed width for the buttons.
struct LibraryScanBar: View {
    @Bindable var model: LibraryModel

    var body: some View {
        HStack(spacing: 6) {
            if model.isScanning {
                ProgressView().controlSize(.small).opacity(model.isScanPaused ? 0.35 : 1).accessibilityHidden(true)
                Text(model.isScanPaused ? "Paused · \(model.scanFound) found" : "Looking · \(model.scanFound) found")
                    .font(.footnote).foregroundStyle(.hdrSecondary).monospacedDigit()
                    .accessibilityLabel(model.isScanPaused ? "Scan paused, \(model.scanFound) files found" : "Scanning, \(model.scanFound) files found")
                Button(model.isScanPaused ? "Resume" : "Pause") { if model.isScanPaused { model.resumeScan() } else { model.pauseScan() } }
                    .controlSize(.small).frame(width: 64)
                    .accessibilityLabel(model.isScanPaused ? "Resume the scan" : "Pause the scan")
                Button("Stop") { model.stopScan() }.controlSize(.small).frame(width: 50).accessibilityLabel("Stop the scan")
            } else if model.scanWasStopped {
                Text("Scan stopped").font(.footnote).foregroundStyle(.hdrSecondary)
                Button("Scan Again") { model.rescan() }.controlSize(.small).accessibilityLabel("Scan the folders again")
            }
        }
    }
}

/// The rule editor of a smart folder: a name, "all" or "any", and a list of rules, each a kind and its value. Everything has one fixed height.
struct SmartFolderEditorSheet: View {
    @State var folder: SmartFolder
    var save: (SmartFolder) -> Void
    var cancel: () -> Void

    static let size = CGSize(width: 520, height: 430)
    static let rowHeight: CGFloat = 32

    enum Kind: String, CaseIterable, Identifiable {
        case watch, added, played, kind, resolution, hdr, codec, folder
        var id: String { rawValue }
        var label: String {
            switch self {
            case .watch: "Watching"
            case .added: "Date added"
            case .played: "Last played"
            case .kind: "Kind"
            case .resolution: "Picture size"
            case .hdr: "HDR"
            case .codec: "Codec"
            case .folder: "Folder"
            }
        }
    }

    static func kind(of rule: SmartRule) -> Kind {
        switch rule {
        case .watch: .watch
        case .addedWithin: .added
        case .playedWithin: .played
        case .kind: .kind
        case .resolution: .resolution
        case .hdr: .hdr
        case .codec: .codec
        case .folder: .folder
        }
    }

    static func defaultRule(for kind: Kind) -> SmartRule {
        switch kind {
        case .watch: .watch(.unwatched)
        case .added: .addedWithin(days: 30)
        case .played: .playedWithin(days: 30)
        case .kind: .kind(.video)
        case .resolution: .resolution(.hd1080)
        case .hdr: .hdr
        case .codec: .codec("HEVC")
        case .folder: .folder("")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(folder.name.isEmpty ? "New Smart Folder" : "Smart Folder").foregroundStyle(.hdrPrimary).font(.title3.weight(.semibold)).padding([.horizontal, .top]).accessibilityAddTraits(.isHeader)
            HStack {
                TextField("Name", text: $folder.name).hdrControl().textFieldStyle(.roundedBorder).accessibilityLabel("Smart folder name")
                Picker("Match", selection: $folder.matchAll) {
                    Text("All of the rules").tag(true)
                    Text("Any of the rules").tag(false)
                }
                .hdrControl()
                .labelsHidden()
                .frame(width: 160)
                .accessibilityLabel("Match all or any rule")
            }
            .padding()
            Divider().hdrControl()
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(folder.rules.enumerated()), id: \.offset) { index, rule in
                        ruleRow(index: index, rule: rule).frame(height: Self.rowHeight)
                    }
                    if folder.activeRules.isEmpty { Text(folder.rules.isEmpty ? "No rules: every file matches" : "Only empty rules: every file matches").font(.callout).foregroundStyle(.hdrSecondary) }
                }
                .padding()
            }
            Divider().hdrControl()
            HStack {
                Button("Add Rule") { if folder.rules.count < SmartFolderStore.maximumRules { folder.rules.append(.watch(.unwatched)) } }
                    .disabled(folder.rules.count >= SmartFolderStore.maximumRules)
                    .accessibilityLabel("Add a rule")
                Spacer()
                Button("Cancel") { cancel() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(folder) }.keyboardShortcut(.defaultAction)
                    .disabled(folder.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding()
        }
        .frame(width: Self.size.width, height: Self.size.height)
    }

    private func ruleRow(index: Int, rule: SmartRule) -> some View {
        HStack(spacing: 8) {
            Picker("Rule", selection: Binding(get: { Self.kind(of: rule) }, set: { new in if new != Self.kind(of: rule) { folder.rules[index] = Self.defaultRule(for: new) } })) {
                ForEach(Kind.allCases) { Text($0.label).tag($0) }
            }
            .hdrControl()
            .labelsHidden()
            .frame(width: 130)
            .accessibilityLabel("Rule \(index + 1) kind")
            valueControl(index: index, rule: rule)
            if rule.isIgnored { Text("Empty: ignored").font(.callout).foregroundStyle(.hdrSecondary).fixedSize().accessibilityLabel("Rule \(index + 1) is empty and is ignored") }
            Spacer(minLength: 0)
            Button { folder.rules.remove(at: index) } label: { Image(systemName: "minus.circle").hdrSymbol().foregroundStyle(.hdrPrimary) }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove rule \(index + 1)")
        }
    }

    @ViewBuilder
    private func valueControl(index: Int, rule: SmartRule) -> some View {
        switch rule {
        case .watch(let state):
            Picker("State", selection: Binding(get: { state }, set: { folder.rules[index] = .watch($0) })) {
                ForEach(SmartRule.Watch.allCases, id: \.self) { Text($0.label).tag($0) }
            }.hdrControl().labelsHidden().frame(width: 150).accessibilityLabel("Watching state")
        case .addedWithin(let days):
            Stepper("In the last \(days) days", value: Binding(get: { days }, set: { folder.rules[index] = .addedWithin(days: $0) }), in: 1...3650).hdrControl()
        case .playedWithin(let days):
            Stepper("In the last \(days) days", value: Binding(get: { days }, set: { folder.rules[index] = .playedWithin(days: $0) }), in: 1...3650).hdrControl()
        case .kind(let kind):
            Picker("Kind", selection: Binding(get: { kind }, set: { folder.rules[index] = .kind($0) })) {
                ForEach(SmartRule.Kind.allCases, id: \.self) { Text($0.label).tag($0) }
            }.hdrControl().labelsHidden().frame(width: 150).accessibilityLabel("Kind of file")
        case .resolution(let size):
            Picker("Size", selection: Binding(get: { size }, set: { folder.rules[index] = .resolution($0) })) {
                ForEach(SmartRule.Resolution.allCases, id: \.self) { Text($0.label).tag($0) }
            }.hdrControl().labelsHidden().frame(width: 160).accessibilityLabel("Picture size")
        case .hdr:
            Text("The picture is HDR").foregroundStyle(.hdrSecondary)
        case .codec(let name):
            TextField("Codec", text: Binding(get: { name }, set: { folder.rules[index] = .codec($0) })).hdrControl().textFieldStyle(.roundedBorder).frame(width: 150).accessibilityLabel("Codec contains")
        case .folder(let text):
            TextField("Folder name", text: Binding(get: { text }, set: { folder.rules[index] = .folder($0) })).hdrControl().textFieldStyle(.roundedBorder).frame(width: 190).accessibilityLabel("Folder name contains")
        }
    }
}

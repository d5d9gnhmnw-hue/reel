import AppKit
import SwiftUI

/// Window ▸ Library: the videos in the folders the owner added, as a grid of pictures grouped by folder.
struct LibraryView: View {
    @Bindable var model: LibraryModel

    static let minimumSize = CGSize(width: 720, height: 480)
    static let defaultSize = CGSize(width: 980, height: 680)

    @State private var scrollWindow: Range<Int> = 0..<0
    @State private var metrics = LibraryScrollMetrics(offset: 0, height: 600)
    @State private var position = ScrollPosition(y: 0)
    @FocusState private var gridFocused: Bool
    @State private var editingSmartFolder: SmartFolder?
    @State private var batchModel: BatchEditModel?

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            HDRDivider()
            if model.folders.isEmpty { emptyState } else { content }
        }
        .frame(minWidth: Self.minimumSize.width, minHeight: Self.minimumSize.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
        .reelA11yEnvironment()
        .reelHDREnvironment()
        .onAppear { model.open() }
        .onDisappear { model.close() }
        .hdrSheet(item: $editingSmartFolder) { folder in
            SmartFolderEditorSheet(folder: folder, save: { model.saveSmartFolder($0); editingSmartFolder = nil }, cancel: { editingSmartFolder = nil })
        }
        .hdrSheet(item: $batchModel) { editing in
            BatchEditSheet(model: editing) { batchModel = nil }
        }
        .onChange(of: model.batchRequest) { _, ids in
            guard let ids else { return }
            model.batchRequest = nil
            let editing = model.batchEditModel(for: ids)
            editing.onFinished = { model.rescan() }
            batchModel = editing
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button { addFolder() } label: { Label("Add Folder…", systemImage: "folder.badge.plus") }
                .accessibilityLabel("Add a folder to the library")
            Menu {
                ForEach(model.folders) { folder in
                    Button("Remove \(folder.name)") { model.removeFolder(folder.id) }
                }
                if model.removedCount > 0 {
                    Divider()
                    Button("Restore \(model.removedCount) Removed Files") { model.restoreRemovedFiles() }
                }
            } label: { Text("Folders") }
                .hdrControl()
                .menuStyle(.button)
                .fixedSize()
                .disabled(model.folders.isEmpty)
                .accessibilityLabel("Remove a folder from the library")
            smartFolderMenu
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").hdrSymbol().foregroundStyle(.hdrSecondary).accessibilityHidden(true)
                TextField("Search", text: $model.query)
                    .hdrControl()
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Search the library")
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").hdrSymbol().foregroundStyle(.hdrSecondary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .frame(width: 200, height: 24)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.hdrWhite(0.08)))
            Picker("View", selection: $model.viewMode) {
                Image(systemName: "square.grid.2x2").tag(LibraryViewMode.grid).accessibilityLabel("Grid")   // HDR-exempt: raised with the picker
                Image(systemName: "list.bullet").tag(LibraryViewMode.list).accessibilityLabel("List")   // HDR-exempt: raised with the picker
            }
            .hdrControl()
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 72)
            .accessibilityLabel("Grid or list view")
            if model.viewMode == .grid {
                Picker("Sort", selection: $model.sort) {
                    ForEach(LibrarySort.menuCases) { Text($0.label).tag($0) }
                }
                .hdrControl()
                .frame(width: 170)
                .accessibilityLabel("Sort the library")
            } else {
                columnsMenu
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    private var smartFolderMenu: some View {
        Menu {
            Button { model.activeSmartFolderID = nil } label: { Text(model.activeSmartFolderID == nil ? "✓ All Files" : "All Files") }
            Divider()
            ForEach(model.smartFolders) { folder in
                Button { model.activeSmartFolderID = folder.id } label: { Text(model.activeSmartFolderID == folder.id ? "✓ \(folder.name)" : folder.name) }
            }
            Divider()
            Button("New Smart Folder…") { editingSmartFolder = SmartFolder(name: "", rules: [.watch(.unwatched)]) }
            if let active = model.activeSmartFolder {
                Button(active.isBuiltIn ? "Copy “\(active.name)”…" : "Edit “\(active.name)”…") {
                    editingSmartFolder = active.isBuiltIn ? SmartFolder(name: active.name + " Copy", matchAll: active.matchAll, rules: active.rules) : active
                }
                if !active.isBuiltIn { Button("Delete “\(active.name)”") { model.deleteSmartFolder(active.id) } }
            }
        } label: { Text(model.activeSmartFolder?.name ?? "All Files").lineLimit(1).frame(minWidth: 70) }
            .hdrControl()
            .menuStyle(.button)
            .fixedSize()
            .accessibilityLabel("Smart folders")
            .accessibilityValue(model.activeSmartFolder?.name ?? "All Files")
    }

    private var columnsMenu: some View {
        Menu {
            ForEach(LibraryColumn.allCases.filter { $0 != .name }) { column in
                Button { toggle(column) } label: { Text(model.columns.contains(column) ? "✓ \(column.title)" : column.title) }
            }
            Divider()
            Button("Video Columns") { model.columns = LibraryColumn.video }
            Button("Music Columns") { model.columns = LibraryColumn.musicSet; model.grouping = .album }
            Divider()
            Button(model.grouping == .album ? "✓ Group by Album" : "Group by Album") { model.grouping = model.grouping == .album ? .folder : .album }
        } label: { Text("Columns") }
            .hdrControl()
            .menuStyle(.button)
            .fixedSize()
            .accessibilityLabel("Choose the columns of the list")
    }

    private func toggle(_ column: LibraryColumn) {
        if let index = model.columns.firstIndex(of: column) { model.columns.remove(at: index) } else { model.columns.append(column) }
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose folders with videos or music. Reel reads a folder only after you add it."
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { model.addFolder(url) }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "rectangle.stack.badge.plus").hdrSymbol().font(.system(size: 40)).foregroundStyle(.hdrSecondary).accessibilityHidden(true)
            Text("Your library is empty").font(.title3).foregroundStyle(.hdrPrimary)
            Text("Add a folder to see its videos and music here.\nReel reads a folder only after you add it, and never looks anything up on the internet.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.hdrSecondary)
            Button("Add Folder…") { addFolder() }.keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Grid

    private var content: some View {
        VStack(spacing: 0) {
            if model.viewMode == .list { LibraryListHeader(model: model); HDRDivider() }
            GeometryReader { proxy in
                let layout = model.layout
                let rows = visibleRows(layout)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows, id: \.self) { index in
                            rowView(layout.rows[index], layout: layout)
                                .frame(height: layout.offsets[index + 1] - layout.offsets[index], alignment: .top)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, rows.isEmpty ? 0 : layout.offsets[rows.lowerBound])
                    .padding(.bottom, rows.isEmpty ? 0 : max(0, layout.contentHeight - layout.offsets[rows.upperBound]))
                }
                .scrollPosition($position)
                .onScrollGeometryChange(for: LibraryScrollMetrics.self) { g in LibraryScrollMetrics(offset: g.contentOffset.y, height: g.containerSize.height) } action: { _, new in
                    metrics = new
                    let wanted = model.layout.window(offset: new.offset, viewport: new.height)
                    if wanted != scrollWindow { scrollWindow = wanted }
                }
                .focusable()
                .focused($gridFocused)
                .focusEffectDisabled()
                .onKeyPress(phases: [.down, .repeat]) { keyPress($0) }
                .onAppear { model.viewportWidth = proxy.size.width }
                .onChange(of: proxy.size.width) { _, width in model.viewportWidth = width }
                .overlay {
                    if model.shownFiles == 0 {
                        Text(model.isScanning ? "Looking for videos…" : (!model.query.isEmpty ? "Nothing matches “\(model.query)”" : (model.activeSmartFolder != nil ? "Nothing in “\(model.activeSmartFolder?.name ?? "")” yet" : "No videos or music in these folders")))
                            .foregroundStyle(.hdrSecondary)
                    }
                }
                .accessibilityLabel("Library")
            }
            HDRDivider()
            footer
        }
    }

    private func visibleRows(_ layout: LibraryLayout) -> Range<Int> {
        let wanted = layout.window(offset: metrics.offset, viewport: metrics.height)
        // The window follows the layout (a new sort or search changes the rows under the same offset).
        return wanted.isEmpty ? (scrollWindow.upperBound <= layout.rows.count ? scrollWindow : 0..<0) : wanted
    }

    @ViewBuilder
    private func rowView(_ row: LibraryLayout.Row, layout: LibraryLayout) -> some View {
        switch row {
        case .header(let group):
            if model.groups.indices.contains(group) { groupHeader(model.groups[group], compact: layout.isList) }
        case .file(let group, let index):
            if model.groups.indices.contains(group), model.groups[group].items.indices.contains(index) {
                LibraryListRow(item: model.groups[group].items[index], model: model)
            }
        case .posters(let group, let range):
            if model.groups.indices.contains(group), range.upperBound <= model.groups[group].items.count {
                HStack(alignment: .top, spacing: LibraryLayout.cellSpacing) {
                    ForEach(model.groups[group].items[range]) { item in
                        LibraryCell(item: item, model: model)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, LibraryLayout.horizontalPadding)
            }
        }
    }

    private func groupHeader(_ group: LibraryGroup, compact: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(group.title).font(.headline).foregroundStyle(.hdrPrimary).lineLimit(1)
            Text("\(group.items.count)").font(.callout).foregroundStyle(.hdrSecondary).monospacedDigit()
            Spacer()
            Button { NSWorkspace.shared.open(URL(fileURLWithPath: group.path)) } label: { Image(systemName: "folder").hdrSymbol() }
                .buttonStyle(.plain)
                .foregroundStyle(.hdrSecondary)
                .help("Show this folder in Finder")
                .accessibilityLabel("Show \(group.title) in Finder")
        }
        .padding(.horizontal, LibraryLayout.horizontalPadding)
        .frame(height: compact ? LibraryLayout.listHeaderHeight - 6 : LibraryLayout.headerHeight, alignment: .bottom)
        .padding(.bottom, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text(summary).font(.footnote).foregroundStyle(.hdrSecondary).monospacedDigit()
            LibraryScanBar(model: model)
            if model.factsWanted > 0, model.factsKnown < model.factsWanted {
                Text("Reading details \(model.factsKnown) of \(model.factsWanted)").font(.footnote).foregroundStyle(.hdrSecondary).monospacedDigit()
            }
            Spacer()
            if !model.statusMessage.isEmpty {
                Text(model.statusMessage).font(.footnote).foregroundStyle(.hdrSecondary).lineLimit(1).accessibilityLabel(model.statusMessage)
            } else if model.unreadableFolders > 0 {
                Text("\(model.unreadableFolders) \(model.unreadableFolders == 1 ? "folder" : "folders") could not be read")
                    .font(.footnote).foregroundStyle(.hdr(Color(red: 1, green: 0.8, blue: 0.35)))
            } else if !model.offlineFolderIDs.isEmpty {
                Text("\(model.offlineFolderIDs.count == 1 ? "A folder is" : "\(model.offlineFolderIDs.count) folders are") not reachable").font(.footnote)
                    .foregroundStyle(.hdr(Color(red: 1, green: 0.8, blue: 0.35)))
            } else {
                Text("Double-click plays · drag to the playlist · nothing is looked up online")
                    .font(.footnote).foregroundStyle(.hdrTertiary)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 28)
    }

    private var summary: String {
        var text = model.shownFiles == model.totalFiles ? "\(model.totalFiles) files" : "\(model.shownFiles) of \(model.totalFiles) files"
        text += " in \(model.folders.count) \(model.folders.count == 1 ? "folder" : "folders")"
        if model.isScanning { text += " · looking…" }
        if model.selection.count > 1 { text += " · \(model.selection.count) selected" }
        return text
    }

    // MARK: Keys

    private func keyPress(_ press: KeyPress) -> KeyPress.Result {
        let extend = press.modifiers.contains(.shift)
        switch press.key {
        case .leftArrow: model.move(by: -1, extend: extend)
        case .rightArrow: model.move(by: 1, extend: extend)
        case .upArrow: model.move(by: -model.layout.columns, extend: extend)
        case .downArrow: model.move(by: model.layout.columns, extend: extend)
        case .return:
            model.play(model.flatIDs.filter { model.selection.contains($0) })
            return .handled
        default:
            if press.characters == "a", press.modifiers.contains(.command) { model.selection = Set(model.flatIDs); return .handled }
            return .ignored
        }
        if let place = model.selectionEnd ?? model.cursor { reveal(place) }
        return .handled
    }

    /// Scrolls the row of a file into view when it is outside the visible part.
    private func reveal(_ id: String) {
        guard let place = model.position(of: id), let y = model.layout.offset(ofGroup: place.group, index: place.index) else { return }
        let top = metrics.offset, bottom = metrics.offset + metrics.height
        if y < top { position.scrollTo(y: max(0, y - LibraryLayout.headerHeight)) }
        else if y + LibraryLayout.posterRowHeight > bottom { position.scrollTo(y: y + LibraryLayout.posterRowHeight - metrics.height + 8) }
    }
}

struct LibraryScrollMetrics: Equatable {
    var offset: CGFloat
    var height: CGFloat
}

/// One file: its picture, name and length, with marks for watched and part-way. Every cell has one fixed size; selection and hover draw as
/// an outline inside the same box.
struct LibraryCell: View {
    let item: LibraryEntry
    let model: LibraryModel
    @State private var image: CGImage?
    @State private var hovered = false

    private var isSelected: Bool { model.selection.contains(item.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            poster
            Text(item.file.title)
                .font(.system(size: 12))
                .foregroundStyle(.hdrPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: LibraryLayout.cellWidth, height: 16, alignment: .topLeading)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.hdrSecondary)
                .lineLimit(1)
                .frame(width: LibraryLayout.cellWidth, height: 14, alignment: .leading)
        }
        .frame(width: LibraryLayout.cellWidth, height: LibraryLayout.posterRowHeight - 10, alignment: .top)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture(count: 2) { model.select(item.id, extend: false, toggle: false); model.play(selectedOrSelf) }
        .onTapGesture {
            let flags = NSEvent.modifierFlags
            model.select(item.id, extend: flags.contains(.shift), toggle: flags.contains(.command))
        }
        .draggable(item.file.url)
        .contextMenu { LibraryContextMenu(model: model, ids: selectedOrSelf) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.accessibilityLabel)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Play") { model.play([item.id]) }
        .task(id: Self.pictureID(item.file, missing: item.isMissing)) { await loadPoster() }
    }

    /// What the picture was made from: when it changes, the picture is asked for again.
    static func pictureID(_ file: LibraryFile, missing: Bool = false) -> String { "\(file.path)|\(file.size)|\(file.modified.timeIntervalSince1970)\(missing ? "|missing" : "")" }

    private var selectedOrSelf: [String] {
        model.selection.contains(item.id) ? model.flatIDs.filter { model.selection.contains($0) } : [item.id]
    }

    private var subtitle: String {
        var parts: [String] = []
        if let duration = item.duration { parts.append(LibraryText.duration(duration)) }
        switch item.progress {
        case .unwatched: break
        case .partway: parts.append("In progress")
        case .watched: parts.append("Watched")
        }
        if item.isMissing { parts.append("Missing") }
        return parts.joined(separator: " · ")
    }

    private var poster: some View {
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.hdrWhite(0.08))
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: item.file.isAudio ? "music.note" : "film").hdrSymbol().font(.title2).foregroundStyle(.hdrWhite(0.35)).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if case .partway(let fraction) = item.progress {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(.black.opacity(0.5))
                        Rectangle().fill(.hdr(Color(red: 0.35, green: 0.7, blue: 1))).frame(width: proxy.size.width * fraction)
                    }
                }
                .frame(height: 3)
            }
        }
        .frame(width: LibraryLayout.cellWidth, height: 94)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(alignment: .topTrailing) {
            if item.isMissing {
                Image(systemName: "exclamationmark.triangle.fill").hdrSymbol()
                    .font(.system(size: 14))
                    .foregroundStyle(.hdr(Color(red: 1, green: 0.8, blue: 0.35)))
                    .shadow(color: .black.opacity(0.6), radius: 2)
                    .padding(5)
                    .accessibilityHidden(true)
            } else if item.progress == .watched {
                Image(systemName: "checkmark.circle.fill").hdrSymbol()
                    .font(.system(size: 15))
                    .foregroundStyle(.hdr(Color(red: 0.4, green: 0.85, blue: 0.55)))
                    .shadow(color: .black.opacity(0.6), radius: 2)
                    .padding(5)
                    .accessibilityHidden(true)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(isSelected ? .hdrWhite(0.95) : .hdrWhite(hovered ? 0.4 : 0.12), lineWidth: isSelected ? 2 : 1)
        }
    }

    private func loadPoster() async {
        if let hit = model.posters.remembered(item.file) { image = hit; return }
        image = nil
        // A file that is not there is not looked at; a picture kept from before is still shown.
        if item.isMissing {
            let kept = await model.posters.saved(for: item.file)
            if !Task.isCancelled { image = kept }
            return
        }
        // A short pause first: a quick scroll passes rows without making pictures for them.
        try? await Task.sleep(for: .milliseconds(120))
        if Task.isCancelled { return }
        let result = await model.posters.poster(for: item.file)
        if Task.isCancelled { return }
        image = result.image
        model.noteDuration(result.duration, for: item.file)
    }
}

extension LibraryFile {
    var isAudio: Bool { MediaTypes.audio.contains((name as NSString).pathExtension.lowercased()) }
}

/// Window ▸ Library: one window, brought forward when it is open.
@MainActor
enum LibraryWindow {
    private static var window: NSWindow?
    private static var model: LibraryModel?

    static var isOpen: Bool { window != nil }
    static var current: NSWindow? { window }
    static var viewModel: LibraryModel? { model }

    static func show(with injected: LibraryModel? = nil) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let viewModel = injected ?? LibraryModel()
        let hosting = NSHostingController(rootView: LibraryView(model: viewModel))
        hosting.sizingOptions = []
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: LibraryView.defaultSize), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        panel.title = "Library"
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentViewController = hosting
        panel.setContentSize(LibraryView.defaultSize)
        panel.contentMinSize = LibraryView.minimumSize
        panel.setFrameAutosaveName("ReelLibraryWindow")
        panel.center()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated {
                model?.close()
                window = nil
                model = nil
            }
        }
        window = panel
        model = viewModel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

/// Window ▸ Library.
struct LibraryMenuItem: View {
    var body: some View {
        Button("Library") { LibraryWindow.show() }
            .keyboardShortcut("l", modifiers: [.command, .control])
    }
}

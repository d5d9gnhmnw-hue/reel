import AppKit
import SwiftUI

/// The playlist panel at the trailing edge of the player window: a glass card over the video (the window never
/// resizes), with Shuffle and Repeat, the rows, and a footer with the count and total time.
struct PlaylistPanel: View {
    @Bindable var model: PlayerModel
    /// The HDR whole-interface report draws the search text as plain text (a live system text field is not part of that comparison).
    var drawsSearchAsText = false
    var metadata = PlaylistMetadata.shared

    static let width: CGFloat = 330
    static let headerHeight: CGFloat = 44
    static let footerHeight: CGFloat = 32
    static let searchHeight: CGFloat = 36

    /// The panel's own height: in a very short window the search field steps aside so the two full rows the layout promises stay.
    @State private var panelHeight: CGFloat = 10_000
    private var showsSearch: Bool { panelHeight >= PlayerLayout.panelMinimumHeight + Self.searchHeight + 1 }

    /// The panel itself reads nothing that changes while the list is used: the header, the search field, the rows and the footer are views of their
    /// own, each looking at the little it shows. (When the panel read the playing track, the selection and the picture cache, every one of those
    /// changes built it and all its rows again.)
    var body: some View {
        ListDiagnostics.panelBodies += 1
        return VStack(spacing: 0) {
            PlaylistHeader(model: model)
            HDRDivider()
            if showsSearch {
                PlaylistSearchBar(model: model, drawsSearchAsText: drawsSearchAsText)
                HDRDivider()
            }
            PlaylistContent(model: model, metadata: metadata)
            HDRDivider()
            PlaylistFooter(model: model, metadata: metadata)
        }
        .foregroundStyle(.hdrPrimary)
        .clipShape(RoundedRectangle(cornerRadius: Radius.surface, style: .continuous))
        .reelGlass(cornerRadius: Radius.surface, tint: Color.black.opacity(SolidSurface.scrim))
        .focusSection()
        .dropDestination(for: URL.self) { urls, _ in
            model.addToPlaylist(PlaylistImport.inDragOrder(urls))
            return true
        }
        .onHover { hovering in
            model.panelHoverChanged(hovering)
            if hovering { model.noteActivity() } else { model.scheduleHide() }
        }
        .onExitCommand { if !model.listPanel.filter.isEmpty { model.listPanel.filter = "" } else { model.showsPlaylist = false } }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = $0 }
        .onChange(of: showsSearch) { _, shown in if !shown { model.listPanel.filter = "" } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playlist")
    }
}

// MARK: Header

private struct PlaylistHeader: View {
    let model: PlayerModel

    var body: some View {
        HStack(spacing: 2) {
            Text("Playlist")
                .font(.headline)
                .padding(.leading, 6)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            BarButton(symbol: "shuffle", help: model.playlist.isShuffled ? "Shuffle: on" : "Shuffle: off", size: 30, iconSize: 14,
                      isActive: model.playlist.isShuffled, name: "Shuffle", value: model.playlist.isShuffled ? "on" : "off", isToggle: true) { model.toggleShuffle() }
            BarButton(symbol: model.playlist.repeatMode == .one ? "repeat.1" : "repeat", help: "Repeat: \(model.playlist.repeatMode.rawValue)",
                      size: 30, iconSize: 14, isActive: model.playlist.repeatMode != .off,
                      name: "Repeat", value: model.playlist.repeatMode.rawValue, hint: "Cycles between off, all and one") { model.cycleRepeat() }
            BarButton(symbol: "xmark", help: "Hide playlist", size: 30, iconSize: 12) { model.showsPlaylist = false }
        }
        .padding(.horizontal, 10)
        .frame(height: PlaylistPanel.headerHeight)
    }
}

// MARK: Search

private struct PlaylistSearchBar: View {
    @Bindable var model: PlayerModel
    let drawsSearchAsText: Bool
    @FocusState private var searchFocused: Bool

    private var isFiltering: Bool { !model.listPanel.filter.isEmpty }

    var body: some View {
        ListDiagnostics.searchBodies += 1
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").hdrSymbol()
                .font(.system(size: 12))
                .foregroundStyle(.hdrSecondary)
                .accessibilityHidden(true)
            Group {
                if drawsSearchAsText {
                    Text(model.listPanel.filter.isEmpty ? "Search playlist" : model.listPanel.filter)
                        .foregroundStyle(model.listPanel.filter.isEmpty ? .hdrSecondary : .hdrWhite)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField("Search playlist", text: $model.listPanel.filter)
                        .hdrControl()
                        .textFieldStyle(.plain)
                        .foregroundStyle(.hdrWhite)
                        .focused($searchFocused)
                        .onExitCommand { if isFiltering { model.listPanel.filter = "" } else { searchFocused = false } }
                }
            }
            .font(.system(size: 13))
            .accessibilityLabel("Search playlist")
            // The slot is always there, so the row never changes size.
            BarButton(symbol: "xmark.circle.fill", help: "Clear search", size: 24, iconSize: 12, name: "Clear search") { model.listPanel.filter = "" }
                .opacity(isFiltering ? 1 : 0)
                .allowsHitTesting(isFiltering)
                .accessibilityHidden(!isFiltering)
        }
        .padding(.horizontal, 12)
        .frame(height: PlaylistPanel.searchHeight)
    }
}

// MARK: Rows

private struct PlaylistContent: View {
    let model: PlayerModel
    let metadata: PlaylistMetadata
    @Environment(\.reelA11y) private var a11y

    var body: some View {
        let rows = model.panelRows
        if rows.rows.isEmpty && rows.isSearching {
            ContentUnavailableView {
                Label("No Matches", systemImage: "magnifyingglass")
                    .foregroundStyle(.hdrWhite(0.9))
            } description: {
                Text("No video in the playlist matches \u{201C}\(model.listPanel.filter)\u{201D}.")
                    .foregroundStyle(.hdrWhite(a11y.increaseContrast ? 0.95 : 0.78))
            }
            .frame(maxHeight: .infinity)
        } else if rows.rows.isEmpty {
            ContentUnavailableView {
                Label("Playlist Is Empty", systemImage: "list.bullet")
                    .foregroundStyle(.hdrWhite(0.9))
            } description: {
                Text("Drop files or folders here, or open several files at once.")
                    .foregroundStyle(.hdrWhite(a11y.increaseContrast ? 0.95 : 0.78))
            }
            .frame(maxHeight: .infinity)
        } else {
            PlaylistList(model: model, rows: rows, metadata: metadata)
        }
    }
}

/// The scrolling list. It reads the rows and nothing else that moves: which row plays and which are selected are read by the rows themselves.
private struct PlaylistList: View {
    @Bindable var model: PlayerModel
    let rows: PlaylistPanelRows
    let metadata: PlaylistMetadata
    @FocusState private var listFocused: Bool

    var body: some View {
        ListDiagnostics.listBodies += 1
        let items = rows.rows
        return ScrollViewReader { proxy in
            List(selection: $model.listPanel.selection) {
                // A row is known by its place, and the file it shows is its selection tag: when the list changes (a sort, a search, rows taken out)
                // the rows on screen show other files, instead of SwiftUI hashing and comparing the address of every one of 20,000 files.
                ForEach(items.indices, id: \.self) { index in
                    PlaylistLiveRow(url: items[index], index: index, model: model)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                        .tag(items[index])
                }
                .onMove(perform: { if !rows.isSearching, rows.takeDragIsCurrent() { model.movePlaylistItems(from: $0, to: $1) } })
                .dropDestination(for: URL.self) { urls, offset in
                    model.addToPlaylist(PlaylistImport.inDragOrder(urls), at: rows.playlistPosition(beforeRow: offset))
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, PlaylistRow.height)
            .focused($listFocused)
            .accessibilityLabel("Playlist items")
            .onChange(of: listFocused) { _, focused in model.listPanel.listHasFocus = focused }
            .contextMenu(forSelectionType: URL.self) { selection in
                PlaylistRowMenu(model: model, selection: selection)
            } primaryAction: { selection in
                if let first = rows.rows.first(where: selection.contains) { model.playPlaylistItem(first) }
            }
            .onDeleteCommand {
                // One press, one Delete: the next row is selected afterward, and a held key would empty the list.
                if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
                if PlayerKeyAction.playlistRemoveIsDefault() { model.removeRowsFromPanel(model.visibleSelection) }
            }
            .onKeyPress(phases: .down) { press in
                // A key the owner chose in Help > Keyboard Shortcuts; the Delete keys themselves go through the command above.
                guard !PlayerKeyAction.playlistRemoveIsDefault(), PlayerKeyAction.removesPlaylistFiles(ShortcutBinding(press: press)) else { return .ignored }
                model.removeRowsFromPanel(model.visibleSelection)
                return .handled
            }
            .background { PlaylistFollower(model: model, rows: rows, proxy: proxy, metadata: metadata) }
            .background { PlaylistIdleRestartWatcher(rows: rows, version: rows.version, selection: { model.listPanel.selection }, regainFocus: { listFocused = true }) }
        }
        .id(rows.epoch)
    }
}

/// Keeps the playing row in view and tells the metadata what the player learned about the playing file. It is the only view here that reads the
/// playing track and its length, so a track change builds this empty view and not the list.
private struct PlaylistFollower: View {
    let model: PlayerModel
    let rows: PlaylistPanelRows
    let proxy: ScrollViewProxy
    let metadata: PlaylistMetadata
    @Environment(\.reelA11y) private var a11y

    var body: some View {
        let url = model.url
        let duration = model.duration
        return Color.clear
            .frame(width: 0, height: 0)
            .onAppear { if !rows.isRestoringPlace { reveal(url, animated: false) } }
            .onChange(of: url) { _, new in reveal(new, animated: true) }
            .onChange(of: duration) { _, d in
                if let current = model.url { metadata.note(url: current, duration: d, isAudioOnly: model.isAudioOnly) }
            }
    }

    private func reveal(_ url: URL?, animated: Bool) {
        guard let url, let place = rows.index(of: url, playlist: model.playlist) else { return }
        if animated, !a11y.reduceMotion { withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(place, anchor: .center) } } else { proxy.scrollTo(place, anchor: .center) }
    }
}

private struct PlaylistRowMenu: View {
    let model: PlayerModel
    let selection: Set<URL>

    var body: some View {
        // Rows a search has hidden can still be in the selection; the menu acts on what can be seen.
        let selection = model.panelRows.visible(selection)
        if !selection.isEmpty {
            Button("Play") { if let first = model.panelRows.rows.first(where: selection.contains) { model.playPlaylistItem(first) } }
            Button("Play Next") { model.playNextInPlaylist(selection) }
                .disabled(selection.subtracting(model.url.map { [$0] } ?? []).isEmpty)
            Button("Add to Queue") { model.listPanel.selection = selection; model.addSelectionToQueue() }
                .disabled(selection.subtracting(model.url.map { [$0] } ?? []).isEmpty)
            if selection.contains(where: \.isFileURL) {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(selection.filter(\.isFileURL).sorted { $0.path < $1.path }) }
            }
            Divider()
            Button("Remove from Playlist") { model.removeRowsFromPanel(selection) }
        }
        Button("Clear Playlist") { model.clearPlaylist() }
            .disabled(model.playlist.items.isEmpty || (model.playlist.count == 1 && model.hasMedia))
    }
}

// MARK: Footer

/// The count and the total time. The total is added up in the background (a long list has tens of thousands of lookups) and follows the rows,
/// the known lengths and the playing file's length, a moment after they change.
private struct PlaylistFooter: View {
    let model: PlayerModel
    let metadata: PlaylistMetadata
    @State private var total: Double?

    private struct Key: Equatable { var rowsVersion: Int; var durations: Int; var playing: URL?; var length: Double }

    var body: some View {
        ListDiagnostics.footerBodies += 1
        let rows = model.panelRows
        let count = rows.rows.count
        let isFiltering = rows.isSearching
        let key = Key(rowsVersion: rows.version, durations: metadata.durationsVersion, playing: model.url, length: model.duration)
        let totalDuration = total ?? 0
        return HStack {
            Text(isFiltering ? "\(count) of \(model.playlist.count)" : (count == 1 ? "1 item" : "\(count) items"))
            Spacer()
            Text(count == 0 || totalDuration == 0 ? "" : TimeFormatting.clock(totalDuration))
                .monospacedDigit()
        }
        .font(.system(size: 11))
        .foregroundStyle(.hdrSecondary)
        .padding(.horizontal, 16)
        .frame(height: PlaylistPanel.footerHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((count == 1 ? "1 item" : "\(count) items") + (totalDuration > 0 ? ", total \(TimeFormatting.spoken(totalDuration))" : ""))
        .task(id: key) {
            // Several arrivals in a row (a list being read) are added up once, a moment after the last.
            if total != nil { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            let snapshot = metadata.durationSnapshot()
            let rowsNow = rows.rows
            let playing = key.playing, length = key.length
            let sum = await Task.detached(priority: .utility) {
                rowsNow.reduce(0.0) { sum, url in
                    if url == playing, length > 0 { return sum + length }
                    return sum + (snapshot.entries[url]?.duration ?? snapshot.declared[url]?.duration ?? 0)
                }
            }.value
            guard !Task.isCancelled else { return }
            total = sum
        }
    }
}

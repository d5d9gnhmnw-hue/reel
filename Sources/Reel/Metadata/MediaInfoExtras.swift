import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Rows for the Media Info window in the window's own style: a label on the left, a selectable value on the right.
struct InfoRows: View {
    let rows: [MediaDetails.Row]
    var labelPrefix = ""

    var body: some View {
        ForEach(rows) { row in
            HStack(alignment: .firstTextBaseline) {
                Text(labelPrefix + row.label).foregroundStyle(.hdrSecondary).frame(width: 110, alignment: .trailing)
                Text(row.value).foregroundStyle(.hdrPrimary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.callout)
            .accessibilityElement(children: .combine)
        }
    }
}

/// The cover picture and the container's tags, shown between "File" and the streams.
struct MediaInfoTagsSection: View {
    let details: MediaDetails

    /// Files spell tag names every way (ENCODER, title, Artist): the sheet shows them all alike. Short all-capital names (BPS, ISRC) stay as they are.
    static func displayName(_ raw: String) -> String {
        guard let first = raw.first else { return raw }
        let isShout = raw == raw.uppercased() && raw.count > 4
        let isLower = first.isLowercase
        guard isShout || isLower else { return raw }
        return raw.prefix(1).uppercased() + (isShout ? raw.dropFirst().lowercased() : String(raw.dropFirst()))
    }

    var body: some View {
        if !details.containerTags.isEmpty || details.coverArt != nil {
            VStack(alignment: .leading, spacing: 6) {
                Text("Tags").foregroundStyle(.hdrPrimary).font(.headline).accessibilityAddTraits(.isHeader)
                HStack(alignment: .top, spacing: 12) {
                    if let art = details.coverArt, let image = NSImage(data: art) {
                        VStack(spacing: 4) {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).frame(width: 96, height: 96)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .accessibilityLabel("Cover picture")
                            if let text = details.coverDescription { Text(text).font(.caption2).foregroundStyle(.hdrSecondary) }
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) { InfoRows(rows: details.containerTags.map { MediaDetails.Row(label: Self.displayName($0.label), value: $0.value) }) }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }
}

/// ReplayGain, CUE sheet and lyrics of a song (nothing for other files).
struct MediaInfoMusicSection: View {
    let details: MediaDetails

    var body: some View {
        if !details.musicRows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Music").foregroundStyle(.hdrPrimary).font(.headline).accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 4) { InfoRows(rows: details.musicRows) }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }
}

/// A stream's extra facts and tags, appended to its section.
struct MediaInfoStreamExtras: View {
    let track: MediaDetails.Track?

    var body: some View {
        if let track {
            InfoRows(rows: track.rows)
            InfoRows(rows: track.tags, labelPrefix: "")
        }
    }
}

/// The buttons beside "Done" in the Media Info window, and the editor sheet they open.
struct MediaInfoActions: View {
    let model: PlayerModel
    let details: MediaDetails?
    @Binding var showsEditor: Bool

    var blocked: String? { model.editDetailsBlockedReason }

    var body: some View {
        Menu("Copy") {
            Button("Copy as Text") { copyAll() }
            Button("Export as JSON…") { exportJSON() }
        }
        .hdrControl()
        .menuStyle(.button)
        .fixedSize()
        .disabled(model.info == nil)
        .accessibilityLabel("Copy or export the media information")
        Button("Edit Details…") { showsEditor = true }
            .disabled(blocked != nil)
            .help(blocked ?? "")
            .accessibilityLabel("Edit the file's details")
    }

    func exportJSON() {
        guard let info = model.info,
              let data = try? MediaInfoReport.json(info: info, details: details, engine: model.engineKind?.label, decoding: model.decoderDescription.isEmpty ? nil : model.decoderDescription,
                                                   hardware: model.usesHardwareDecoding, speed: PlayerModel.rateLabel(model.rate)) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = info.url.fileStem + " Info.json"
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try data.write(to: url, options: .atomic) } catch { ReelAlert.tell(error) }
        }
    }

    func copyAll() {
        guard let info = model.info else { return }
        let text = MediaInfoText.make(info: info, details: details, engine: model.engineKind?.label, decoding: model.decoderDescription.isEmpty ? nil : model.decoderDescription,
                                      hardware: model.usesHardwareDecoding, speed: PlayerModel.rateLabel(model.rate))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

extension View {
    /// Loads the extra details of the playing file once, off the main thread, and hosts the Edit Details sheet.
    func mediaInfoDetails(model: PlayerModel, details: Binding<MediaDetails?>, showsEditor: Binding<Bool>) -> some View {
        self
            .task(id: model.url) {
                guard let url = model.url, url.isFileURL else { details.wrappedValue = nil; return }
                details.wrappedValue = await Task.detached(priority: .userInitiated) { MediaDetails.load(url, captions: true) }.value
            }
            .onAppear {
                if model.editsDetailsOnOpen { model.editsDetailsOnOpen = false; showsEditor.wrappedValue = true }
            }
            .hdrSheet(isPresented: showsEditor) {
                if let url = model.url {
                    let editor = EditDetailsModel(url: url, container: model.info?.container)
                    EditDetailsHost(editor: editor, model: model, details: details, close: { showsEditor.wrappedValue = false })
                }
            }
    }
}

struct EditDetailsHost: View {
    @State var editor: EditDetailsModel
    let model: PlayerModel
    @Binding var details: MediaDetails?
    let close: () -> Void

    init(editor: EditDetailsModel, model: PlayerModel, details: Binding<MediaDetails?>, close: @escaping () -> Void) {
        _editor = State(initialValue: editor)
        self.model = model
        _details = details
        self.close = close
    }

    var body: some View {
        EditDetailsSheet(model: editor, onClose: close)
            .onAppear {
                model.detailsEditingURL = editor.url
                model.detailsEditor = editor
                editor.onSaved = {
                    close()
                    model.reopenAfterEditing(of: editor.url)
                }
            }
            .onDisappear {
                editor.cancel()
                model.detailsEditingURL = nil
            }
    }
}

/// File ▸ Edit Details…: opens Media Info with the editor showing.
struct EditDetailsMenuItem: View {
    let model: PlayerModel?

    var blocked: String? { model.map { $0.editDetailsBlockedReason } ?? MetadataEditSupport.blockedReason(for: nil, container: nil) }

    var body: some View {
        Button("Edit Details…") {
            model?.editsDetailsOnOpen = true
            model?.showsMediaInfo = true
        }
        .disabled(blocked != nil || !(model?.hasMedia ?? false) || model?.isFailed == true)
        .help(model?.isFailed == true ? MenuReasons.failed : blocked ?? "")
    }
}

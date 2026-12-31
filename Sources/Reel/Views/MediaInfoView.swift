import SwiftUI

/// Container, streams, and how this file is being decoded.
struct MediaInfoView: View {
    let model: PlayerModel
    @Environment(\.dismiss) private var dismiss
    @State private var details: MediaDetails?
    @State private var showsEditor = false
    @State private var sizeText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(model.title).foregroundStyle(.hdrPrimary).font(.title3.weight(.semibold)).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer()
                MediaInfoActions(model: model, details: details, showsEditor: $showsEditor)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
            Divider().hdrControl()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let info = model.info {
                        section("File") {
                            row("Location", info.url.isFileURL ? info.url.deletingLastPathComponent().path : info.url.isSourceItem ? "Your server" : NetworkSource.redacted(info.url))
                            if let why = model.folderRefusal { row("Folder", why.words) }
                            row("Container", info.containerLongName.isEmpty ? info.container : "\(info.containerLongName) (\(info.container))")
                            row("Duration", TimeFormatting.duration(info.duration))
                            row("Bit rate", TimeFormatting.bitRate(info.bitRate))
                            if let sizeText { row("Size", sizeText) }
                        }
                        if let details { MediaInfoTagsSection(details: details); MediaInfoMusicSection(details: details) }
                        section("Playback") {
                            row("Engine", model.engineKind?.label ?? "—")
                            row("Decoding", model.decoderDescription.isEmpty ? "—" : model.decoderDescription)
                            if let hw = model.usesHardwareDecoding { row("Hardware", hw ? "VideoToolbox" : "Software") }
                            row("Speed", PlayerModel.rateLabel(model.rate))
                        }
                        if info.programs.count > 1 {
                            section("Programs") {
                                ForEach(info.programs) { program in
                                    row(program.title + (program.number == info.selectedProgram ? " (playing)" : ""),
                                        ["program \(program.number)", program.provider, "streams " + program.streamIndexes.map(String.init).joined(separator: ", ")].compactMap { $0 }.joined(separator: " · "))
                                }
                            }
                        }
                        ForEach(info.videoStreams) { stream in
                            section("Video · Stream \(stream.index)") {
                                row("Codec", [stream.codecLongName ?? stream.codecDisplayName, stream.profile].compactMap { $0 }.joined(separator: " · "))
                                row("Resolution", "\(stream.width)×\(stream.height)" + (stream.sampleAspectRatio != 1 ? String(format: " (SAR %.3f)", stream.sampleAspectRatio) : ""))
                                row("Frame rate", stream.frameRate > 0 ? String(format: "%.3f fps", stream.frameRate) : "—")
                                row("Pixel format", [stream.pixelFormat, "\(stream.bitDepth)-bit"].compactMap { $0 }.joined(separator: " · "))
                                row("Color", [stream.colorPrimaries, stream.colorTransfer, stream.colorSpace].compactMap { $0 }.joined(separator: " / "))
                                if stream.isHDR {
                                    row("HDR", stream.hdr.formatLabel)
                                    row("HDR metadata", stream.hdr.details)
                                } else if let dolbyVision = stream.hdr.dolbyVisionLabel {
                                    row("Dolby Vision", dolbyVision)
                                }
                                if let rate = MediaInfoReport.bitRateText(of: stream, details: details) { row("Bit rate", rate) }
                                ForEach(MediaInfoReport.hdrRows(stream.hdr), id: \.0) { row($0.0, $0.1) }
                                if let line = MediaInfoReport.compareLine(video: stream, engine: model.engineKind?.label, decoding: model.decoderDescription, hardware: model.usesHardwareDecoding) {
                                    row("Compare with playback", line)
                                }
                                MediaInfoStreamExtras(track: details?.track(stream.index))
                            }
                        }
                        ForEach(info.audioStreams) { stream in
                            section("Audio · Stream \(stream.index)") {
                                row("Codec", [stream.codecLongName ?? stream.codecDisplayName, stream.profile].compactMap { $0 }.joined(separator: " · "))
                                row("Channels", stream.channelLayout ?? "\(stream.channels)")
                                row("Sample rate", stream.sampleRate > 0 ? "\(stream.sampleRate) Hz" : "—")
                                if let language = stream.language { row("Language", language) }
                                if let title = stream.title { row("Title", title) }
                                if let rate = MediaInfoReport.bitRateText(of: stream, details: details) { row("Bit rate", rate) }
                                MediaInfoStreamExtras(track: details?.track(stream.index))
                            }
                        }
                        ForEach(info.subtitleStreams) { stream in
                            section("Subtitles · Stream \(stream.index)") {
                                row("Format", stream.codecLongName ?? stream.codecDisplayName)
                                if let language = stream.language { row("Language", language) }
                                if let title = stream.title { row("Title", title) }
                                row("Flags", [stream.isDefault ? "default" : nil, stream.isForced ? "forced" : nil, stream.isHearingImpaired ? "SDH" : nil].compactMap { $0 }.joined(separator: ", ").ifEmpty("—"))
                                row("Subtitles menu", stream.subtitleMenuTitle)
                                if let reason = stream.subtitleUnavailableReason { row("Unavailable", reason) }
                                MediaInfoStreamExtras(track: details?.track(stream.index))
                            }
                        }
                        if let video = info.primaryVideo, !(details?.projectionRows.isEmpty ?? true) {
                            section("360° and 3D · Stream \(video.index)") {
                                ForEach(details?.projectionRows ?? [], id: \.label) { row($0.label, $0.value) }
                            }
                        }
                        ForEach(details?.captionTitles ?? [], id: \.self) { title in
                            section("Subtitles · \(title)") {
                                row("Format", MediaInfoReport.captionFormat(title: title))
                                row("Carried in", "the picture data of the video (stream \(info.primaryVideo?.index ?? 0))")
                                row("Subtitles menu", title)
                            }
                        }
                        if !info.chapters.isEmpty {
                            section("Chapters") {
                                // Lazy: 500 chapters made the sheet stand still for half a second when it opened.
                                LazyVStack(alignment: .leading, spacing: 4) {
                                    ForEach(Array(info.chapters.enumerated()), id: \.offset) { index, chapter in
                                        row(TimeFormatting.clock(chapter.start, forceHours: info.duration >= 3600), chapter.displayTitle(index: index))
                                    }
                                }
                            }
                        }
                    } else {
                        Text("No media loaded").foregroundStyle(.hdrSecondary)
                    }
                }
                .padding()
            }
        }
        .frame(width: 560, height: 520)
        .mediaInfoDetails(model: model, details: $details, showsEditor: $showsEditor)
        .task(id: model.info?.url) {
            guard let url = model.info?.url else { return }
            sizeText = await FileFacts.sizeText(url)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).foregroundStyle(.hdrPrimary).font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 4) { content() }
                .padding(10)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    @ViewBuilder
    private func row(_ label: String, _ value: String) -> some View {
        if value.isEmpty || value == "—" {
            EmptyView()
        } else {
            rowContent(label, value)
        }
    }

    private func rowContent(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.hdrSecondary).frame(width: 110, alignment: .trailing)
            Text(value).foregroundStyle(.hdrPrimary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}

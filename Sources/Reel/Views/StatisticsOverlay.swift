import SwiftUI

/// Live pipeline and hardware readout, top-left of the picture. Labels are
/// fixed-width and values monospaced so nothing jumps as numbers change.
struct StatisticsOverlay: View {
    let model: PlayerModel
    /// The most height the panel may take. Over it the panel drops its machine group, then everything but the essential
    /// rows, then hides, so it never reaches down onto the subtitle (PlayerLayout.statisticsAvoidance).
    var maxHeight: CGFloat? = nil
    /// The most width the panel may take (the window's width less the margins). A value that would run past it is cut in the middle ("…") instead of
    /// pushing the panel out of the window; nil draws every value in full.
    var maxWidth: CGFloat? = nil

    /// How much of the panel is drawn.
    enum Tier { case full, withoutMachine, essentials, minimal }

    var body: some View {
        if let maxHeight {
            HeightCap(cap: maxHeight) {
                ViewThatFits(in: .vertical) {
                    StatisticsPanel(model: model, tier: .full, valueCap: valueCap)
                    StatisticsPanel(model: model, tier: .withoutMachine, valueCap: valueCap)
                    StatisticsPanel(model: model, tier: .essentials, valueCap: valueCap)
                    StatisticsPanel(model: model, tier: .minimal, valueCap: valueCap)
                    Color.clear.frame(width: 0, height: 0)
                }
            }
        } else {
            StatisticsPanel(model: model, tier: .full, valueCap: valueCap)
        }
    }

    /// The widest a value may be: the panel's padding, the label column and the gap beside it come off `maxWidth`.
    private var valueCap: CGFloat? { maxWidth.map { max(80, $0 - 28 - StatisticsPanel.labelWidth - 8) } }

    static func framesSummary(_ st: PlaybackStatistics) -> String? {
        var parts: [String] = []
        let grouped = st.lateFrames != nil || st.countsFromLayer   // both engines count in thousands: separators
        func n(_ v: Int) -> String { grouped ? v.formatted(.number.grouping(.automatic)) : "\(v)" }
        if let r = st.deliveryRate { parts.append(PlaybackStatistics.fps(r)) }
        if let f = st.framesDelivered { parts.append("\(n(f)) delivered") }
        if let d = st.droppedFrames { parts.append("\(n(d)) dropped") }
        if let u = st.uncheckedFrames { parts.append("\(n(u)) not checked") }
        if let l = st.lateFrames { parts.append("\(n(l)) late") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func pixelFormatName(_ fourCC: String) -> String {
        switch fourCC {
        case "420v": "NV12 8-bit"
        case "420f": "NV12 8-bit full range"
        case "x420": "P010 10-bit"
        case "xf20": "P010 10-bit full range"
        case "422v": "NV16 8-bit 4:2:2"
        case "422f": "NV16 8-bit 4:2:2 full range"
        case "444v": "NV24 8-bit 4:4:4"
        case "444f": "NV24 8-bit 4:4:4 full range"
        case "x422": "P210 10-bit 4:2:2"
        case "xf22": "P210 10-bit 4:2:2 full range"
        case "x444": "P410 10-bit 4:4:4"
        case "xf44": "P410 10-bit 4:4:4 full range"
        case "sv22": "P216 16-bit 4:2:2"
        case "sv44": "P416 16-bit 4:4:4"
        case "y416": "16-bit 4:4:4 with transparency"
        case "y420": "I420 8-bit"
        case "2vuy": "UYVY 8-bit"
        case "BGRA": "BGRA 8-bit"
        default: "CVPixelBuffer"
        }
    }
}

/// Offers its one child at most `cap` points of height and takes the size the child answers with (a `.frame(maxHeight:)`
/// would grow to the cap, because ViewThatFits is flexible).
private struct HeightCap: Layout {
    var cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        return child.sizeThatFits(ProposedViewSize(width: proposal.width, height: min(cap, proposal.height ?? .infinity)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let size = child.sizeThatFits(ProposedViewSize(width: bounds.width, height: min(cap, bounds.height)))
        child.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(size))
    }
}

/// One drawing of the statistics panel at a given `tier`.
struct StatisticsPanel: View {
    let model: PlayerModel
    let tier: StatisticsOverlay.Tier
    /// The widest one value may be (see `StatisticsOverlay.maxWidth`); nil for no limit.
    var valueCap: CGFloat? = nil
    @Environment(\.reelA11y) private var a11y
    @Environment(\.hdrInterface) private var hdr
    @Environment(\.hdrDisplay) private var display

    var body: some View {
        let detail = tier == .full || tier == .withoutMachine
        let small = tier == .minimal
        // Four groups with a clear gap between them: picture pipeline, delivery, sound, then the machine.
        VStack(alignment: .leading, spacing: 10) {
            if let st = model.statistics {
              group {
                if detail, let chapter = model.chapterStatisticsText { row("Chapter", chapter) }
                if detail, let marks = model.bookmarkStatisticsText { row("Bookmarks", marks) }
                row("Engine", st.live != nil ? "Live source · AVFoundation" : (st.engine == .native ? "Native · AVFoundation" : "Extended · FFmpeg + AVFoundation"))
                if let live = st.live { row("Device", live.deviceText); row("Format", live.format) }
                if let disc = model.discStatisticsText { row("Disc", disc) }
                ForEach(Array(model.sourceRows.enumerated()), id: \.offset) { row($0.element.0, $0.element.1) }
                if let v = st.videoCodec { row("Video", v) }
                if detail, model.canChangeFraming { row("Framing", model.framingStatisticsText) }
                if detail, model.canChangeVideo, !model.videoProcessingStatisticsText.isEmpty { row("Video processing", model.videoProcessingStatisticsText) }
                if detail { ForEach(Array(model.projection.statisticsRows.enumerated()), id: \.offset) { _, line in row(line.label, line.value) } }
                if let d = st.decoder {
                    HStack(spacing: 6) {
                        row("Decoder", d)
                        if let hw = st.hardwareDecoding {
                            Text(hw ? "HW" : "SW")
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(.hdr(hw ? Color.green.opacity(0.85) : Color.orange.opacity(0.85)), in: Capsule())
                                .foregroundStyle(.black)
                                .accessibilityLabel(hw ? "Hardware decoding" : "Software decoding")
                        }
                    }
                }
                if detail, let p = st.pixelFormat { row("Output", "\(p) · \(StatisticsOverlay.pixelFormatName(p))") }
                if detail, let d = st.deinterlacing { row("Deinterlacing", d) }
                if let d = st.damageSkipped { row("Damaged data", d) }
                if let c = st.softwareConversion { row("Software path", c) }
                if detail, let c = st.softwareConversionWhy { row("Path reason", c) }
                if detail, st.hdr.format.isHDR {
                    HStack(spacing: 6) {
                        row("Dynamic range", st.hdr.summary)
                        Text(st.hdr.isDeliveringHDR ? "HDR" : "SDR")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(st.hdr.isDeliveringHDR ? AnyShapeStyle(hdr.color(.hdrBadge, sdr: Color.purple.opacity(0.85), opacity: 0.85)) : AnyShapeStyle(.hdr(Color.gray.opacity(0.85))), in: Capsule())
                            .foregroundStyle(st.hdr.isDeliveringHDR ? AnyShapeStyle(hdr.color(.hdrBadgeText)) : AnyShapeStyle(.hdrWhite))
                            .accessibilityLabel(st.hdr.isDeliveringHDR ? "Delivering HDR" : "Delivering SDR")
                    }
                    row("Display", st.hdr.displaySummary)
                }
                if detail, st.hdr.format.isHDR, !st.hdr.details.isEmpty { row("HDR metadata", st.hdr.details) }
                // Which way Dolby Vision and HDR10+ reach the screen (extended engine): plain words, same facts as `--decode-test`.
                if detail, st.engine == .extended, st.hdr.format.isHDR, st.hdr.dynamic.path != .notStarted {
                    row("Video path", st.hdr.dynamic.pathSummary)
                    if let dv = st.hdr.dynamic.dolbyVisionSummary { row("Dolby Vision", dv) }
                    if let plus = st.hdr.dynamic.hdr10PlusSummary { row("HDR10+", plus) }
                }
              }
              if !small { group {
                if let frames = StatisticsOverlay.framesSummary(st) { row("Frames", frames) }
                if let live = st.live { row("Dropped", live.droppedText) }
                if detail, let out = st.live?.outputText { row("Frames out", out) }
                if let stream = model.streamState.report {
                    row("Streaming", "\(stream.viewers) · \(stream.requests) requests")
                    row("Stream mode", stream.modeText)
                    if !stream.encoderText.isEmpty { row("Stream encoder", stream.encoderText) }
                    if let target = model.streamState.dlna.statisticsText { row("Sent to", target) }
                    if detail { row("Stream out", stream.outputText) }
                }
                if let conversion = ConversionActivity.shared.statisticsText { row("Conversion", conversion) }
                if let encoder = ConversionActivity.shared.encoderText { row("Encoder", encoder) }
                if let v = st.videoVariant { row("Quality", v) }
                ForEach(st.sourceRows) { row($0.label, $0.value) }
                if detail, let automation = ExternalControl.shared.statisticsText { row("Automation", automation) }
                if detail, let b = st.buffers { row("Buffers", b) }
                if let w = st.sourceWaitText { row("Waited for data", w) }
                if detail, let b = st.bitRate { row("Bit rate", b) }
                if detail { ForEach(Array(model.networkStatisticsRows.enumerated()), id: \.offset) { row($0.element.0, $0.element.1) } }
              }
              group {
                if let a = st.audioCodec { row("Audio", a) }
                if let a = st.audioInfo { row("Audio info", a) }
                if let a = st.audioHandling { row("Audio handling", a) }
                if let a = st.audioDownmix { row("Downmix", a) }
                if let a = st.audioDelayLine { row("Audio delay", a) }
                if let a = st.audioUnderrunText { row("Audio underruns", a) }
                if detail, let a = st.audioPath { row("Audio path", a) }
                if detail, let a = st.audioOutput { row("Audio out", a) }
                if detail, let a = st.audioDevice { row("Audio device", a) }
                if detail, let a = st.airPlay { row("AirPlay", a) }
                if detail, let a = st.audioSpatial { row("Spatial audio", a) }
                if detail, let a = st.audioNightMode { row("Night mode", a) }
                if detail, let a = st.audioDialogueBoost { row("Dialogue boost", a) }
                if detail, let a = st.audioVolumeBoost { row("Volume boost", a) }
                if detail { ForEach(st.audioStageRows) { row($0.label, $0.value) } }
                if detail { ForEach(model.musicStatisticsRows, id: \.label) { row($0.label, $0.value) } }
                if detail, let a = st.captions { row("Captions", a) }
                if detail, let a = model.subtitleGenerationStatisticsText { row("Subtitles", a) }
                if detail, let a = model.subtitleTranslationStatisticsText { row("Translation", a) }
                if detail, let a = model.subtitleSyncStatisticsText { row("Subtitle sync", a) }
                if detail, let a = model.subtitleLaneStatisticsText { row("Subtitle lanes", a) }
              } }
            }
            if tier == .full, let sys = model.system {
                Divider().overlay(.hdrWhite(0.3)).accessibilityHidden(true)
                group {
                    row("Reel CPU", String(format: "%.0f%% of one core", sys.processCPU))
                    row("System CPU", String(format: "%.0f%% of %d cores", sys.systemCPU, sys.coreCount))
                    row("GPU", sys.gpuUtilization.map { String(format: "%.0f%%", $0) } ?? "not reported")
                    row("Memory", ByteCountFormatter.string(fromByteCount: Int64(sys.memoryFootprint), countStyle: .memory))
                    row("Thermal", sys.thermalState.label)
                    row("Interface HDR", display.summary)
                }
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(.hdrWhite)
        .fixedSize()   // hug the text; a greedy Divider would otherwise stretch the panel across the window
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .reelGlass(cornerRadius: Radius.card, tint: Color.black.opacity(SolidSurface.scrim))
        .allowsHitTesting(false)
        .transition(a11y.reduceMotion ? .identity : .opacity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback statistics")
    }

    /// The label column's width: wide enough for the longest row name ("Video processing") in capitals at 10 points.
    static let labelWidth: CGFloat = 112
    /// The label font as AppKit measures it (tests use it to prove no row name is cut off).
    static let labelFont = NSFont.systemFont(ofSize: 10, weight: .semibold)

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) { content() }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .textCase(.uppercase)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(.hdrWhite(a11y.increaseContrast ? 0.95 : 0.78))
                .lineLimit(1)
                .frame(width: Self.labelWidth, alignment: .trailing)
            Text(value)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: valueCap, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

import Foundation

/// An HLS master playlist offers the same picture at several qualities. The extended engine plays one of them: the best by default (Automatic),
/// or the one chosen in Video ▸ Quality. Reel does not switch by itself while playing; the statistics row says which one is in use.
extension PlayerModel {
    var videoVariants: [StreamInfo] { info?.videoVariants ?? [] }

    var variantUnavailableReason: String? {
        if videoVariants.isEmpty { return "This stream offers one picture quality" }
        if !(engine is HybridEngine) { return "AVPlayer chooses the quality of this stream itself; use the Extended engine (Settings)" }
        return nil
    }

    func selectVideoVariant(_ index: Int?) {
        if let reason = variantUnavailableReason {
            flash(symbol: "dial.medium", text: reason)
            return
        }
        guard index == nil || videoVariants.contains(where: { $0.index == index }) else { return }
        guard index != videoVariantChoice else { return }
        videoVariantChoice = index
        (engine as? HybridEngine)?.selectVideoVariant(index)
        let shown = index.flatMap { i in videoVariants.first { $0.index == i } }.map(Self.variantTitle) ?? "Automatic"
        flash(symbol: "dial.medium", text: "Quality: \(shown)")
    }

    /// "640×360 · 0.6 Mb/s"
    static func variantTitle(_ stream: StreamInfo) -> String {
        var parts: [String] = []
        if stream.width > 0 { parts.append("\(stream.width)×\(stream.height)") }
        if stream.variantBitrate > 0 { parts.append(String(format: "%.1f Mb/s", Double(stream.variantBitrate) / 1_000_000)) }
        return parts.joined(separator: " · ")
    }

    /// The statistics row: the variant in use and whether it was chosen or is the automatic one ("640×360 · 0.6 Mb/s · Automatic, the best of 2").
    var variantStatistics: String? {
        let variants = videoVariants
        guard variants.count > 1, let hybrid = engine as? HybridEngine, let playing = hybrid.currentVideoStreamIndex,
              let stream = variants.first(where: { $0.index == playing }) else { return nil }
        let how = videoVariantChoice == nil ? "Automatic, the best of \(variants.count)" : "chosen, \(variants.count) offered"
        return Self.variantTitle(stream) + " · " + how
    }
}

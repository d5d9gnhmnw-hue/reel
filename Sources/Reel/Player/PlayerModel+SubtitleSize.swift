import Foundation

/// Subtitles ▸ Larger, Smaller and Default Size: the same setting as Settings ▸ Subtitle Style, in the steps of its slider.
extension PlayerModel {
    static let subtitleScaleRange: ClosedRange<Double> = 0.6...1.8

    /// Why the size of what is showing cannot be changed, nil when it can.
    var subtitleSizeUnavailableReason: String? {
        if isFailed { return MenuReasons.failed }
        guard hasMedia else { return "Open a video first" }
        if let id = activeExternalSubtitleID, let external = externalSubtitles.first(where: { $0.id == id }) {
            // (A picture file beside the video is listed before it is read.)
            if external.pendingStream != nil || external.track.all.first(where: { !$0.isClear })?.isBitmap == true { return Self.pictureSizeReason }
            return nil
        }
        guard let id = selectedEmbeddedSubtitleID else { return nil }
        if embeddedSubtitleTracks.first(where: { $0.id == id })?.isBitmapSubtitle == true
            || engine?.embeddedSubtitles?.all.first(where: { !$0.isClear })?.isBitmap == true { return Self.pictureSizeReason }
        if engineKind == .native, engine?.embeddedSubtitles == nil { return "Built-in subtitles are drawn by AVFoundation here; load the file instead" }
        return nil
    }

    private static let pictureSizeReason = "Picture subtitles keep their own size"

    func stepSubtitleSize(by steps: Int) {
        // In tenths, so that steps back and forth land on the same numbers as the slider's.
        setSubtitleScale(((preferences.subtitleScale * 10).rounded() + Double(steps)) / 10)
    }

    func resetSubtitleSize() { setSubtitleScale(1) }

    private func setSubtitleScale(_ scale: Double) {
        if let reason = subtitleSizeUnavailableReason {
            flash(symbol: "captions.bubble", text: reason)
            return
        }
        preferences.subtitleScale = min(max(scale, Self.subtitleScaleRange.lowerBound), Self.subtitleScaleRange.upperBound)
        flash(symbol: "captions.bubble", text: "Subtitles \(Int((preferences.subtitleScale * 100).rounded()))%")
    }
}

import Foundation

/// View ▸ Fit, Fill, Zoom In / Out and Aspect Ratio for the window's video, remembered per video.
///
/// The choice lives in the model, not in an engine, so it survives the native → extended handover; the layer host applies it
/// (VideoSurface) and the subtitle overlay lays text out against the visible part of the picture.
extension PlayerModel {
    /// Framing applies to a picture; audio files have none.
    var canChangeFraming: Bool { hasMedia && !isFailed && !isAudioOnly && !projection.looksAround }

    // MARK: Changing

    func setFramingMode(_ mode: Framing.Mode) {
        guard canChangeFraming else { return }
        var next = framing
        next.mode = mode
        // Switching between Fit and Fill starts from that mode's own size; a zoom left over would be a surprise.
        next.zoomSteps = 0
        apply(next, announce: mode == .fit ? "Fit" : "Fill", symbol: mode == .fit ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
    }

    func zoomFramingIn() { stepZoom(1) }
    func zoomFramingOut() { stepZoom(-1) }

    private func stepZoom(_ direction: Int) {
        guard canChangeFraming else { return }
        var next = framing
        next.zoomSteps = Framing.clamped(next.zoomSteps + direction)
        guard next != framing else {
            flash(symbol: direction > 0 ? "plus.magnifyingglass" : "minus.magnifyingglass", text: "Zoom \(framing.zoomPercent)%")
            return
        }
        apply(next, announce: "Zoom \(next.zoomPercent)%", symbol: direction > 0 ? "plus.magnifyingglass" : "minus.magnifyingglass")
    }

    func resetZoom() {
        guard canChangeFraming else { return }
        var next = framing
        next.zoomSteps = 0
        apply(next, announce: "Zoom 100%", symbol: "magnifyingglass")
    }

    func setAspectOverride(_ aspect: Framing.Aspect) {
        guard canChangeFraming else { return }
        var next = framing
        next.aspect = aspect
        apply(next, announce: aspect == .original ? "Aspect ratio: default" : "Aspect ratio \(aspect.title)", symbol: "aspectratio")
    }

    /// Back to Fit at 100 % with the file's own aspect ratio.
    func resetFraming() {
        guard canChangeFraming else { return }
        apply(Framing(), announce: "Fit", symbol: "arrow.down.right.and.arrow.up.left")
    }

    /// The picture's size with the aspect-ratio override applied (the height stays): what the window's shape follows.
    var displayNaturalSize: CGSize {
        let framed = framedNaturalSize
        guard let ratio = framing.aspect.ratio, framed.height > 0 else { return framed }
        return CGSize(width: (framed.height * ratio).rounded(), height: framed.height)
    }

    func apply(_ next: Framing, announce: String, symbol: String) {
        let aspectChanged = next.aspect != framing.aspect
        if next != framing { framing = next }
        // The window keeps the picture's shape, so a new aspect ratio reshapes it (width kept, like opening another video).
        if aspectChanged, displayNaturalSize.width > 0 { windowController?.fit(to: displayNaturalSize, allowGrow: false) }
        flash(symbol: symbol, text: announce)
        rememberFraming()
    }

    // MARK: Memory

    /// A new video starts from what was remembered for it, or from Fit.
    func loadRememberedFraming(_ remembered: RememberedTracks?) {
        let carried = SeriesCarry.value(own: remembered?.framing, field: "framing", remembered: remembered, series: seriesCarry?.framing)
        framing = remembered?.framing ?? carried ?? Framing()
        if remembered?.framing == nil, !framing.isDefault { seriesCarried.settings = true }
    }

    func rememberFraming() {
        guard preferences.rememberTracks, let url else { return }
        recordSeries { $0.framing = framing }
        // Nothing to store for a video that is framed the default way and never was otherwise (with the series memory on, going back is a choice to keep).
        if framing.isDefault, preferences.rememberedTracks(for: url) == nil, !seriesActive { return }
        preferences.updateRememberedTracks(for: url) { entry in
            entry.framing = framing.isDefault ? nil : framing
            entry.setReset("framing", framing.isDefault)
        }
        rememberedForFile = preferences.rememberedTracks(for: url)
    }

    // MARK: Readout

    /// The size of the picture area in the window, for the statistics line.
    private var framingContainer: CGSize? {
        guard let size = windowController?.window?.contentView?.bounds.size, size.width > 0, size.height > 0 else { return nil }
        return size
    }

    var framingStatisticsText: String { framing.statisticsText(natural: framedNaturalSize, container: framingContainer) }
}

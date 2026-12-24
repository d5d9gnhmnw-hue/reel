import AppKit
import SwiftUI
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

/// An A–B loop: playback jumps from B back to A. Pure value logic, so it can be tested without an engine.
struct ABLoop: Equatable {
    /// Shortest range worth looping; anything tighter is ignored.
    static let minimumLength = 0.5
    /// Passing B by more than this (a deliberate seek past the loop) does not pull playback back.
    static let catchWindow = 1.0

    var a: Double?
    var b: Double?
    /// When the last wrap happened, so one overshoot is not counted twice while the seek is in flight.
    var lastJump = -Double.infinity

    var isActive: Bool { a != nil && b != nil }
    var isEmpty: Bool { a == nil && b == nil }

    enum Outcome: Equatable { case startSet, endSet, swapped, tooShort }

    /// A at `time`. If that leaves B too close behind it, B is dropped and must be set again.
    mutating func setStart(_ time: Double, duration: Double) -> Outcome {
        let t = Self.clamp(time, duration)
        a = t
        if let end = b, end - t < Self.minimumLength { b = nil }
        return .startSet
    }

    /// B at `time`. Without an A the loop starts at the beginning of the file. B before A swaps the two.
    mutating func setEnd(_ time: Double, duration: Double) -> Outcome {
        let t = Self.clamp(time, duration)
        let start = a ?? 0
        if abs(t - start) < Self.minimumLength { return .tooShort }
        if t < start {
            b = start
            a = t
            return .swapped
        }
        a = start
        b = t
        return .endSet
    }

    mutating func clear() { self = ABLoop() }

    /// Where to jump when playback at `time` has reached B; nil while it should keep playing.
    func wrapTarget(at time: Double) -> Double? {
        guard let a, let b, time >= b, time < b + Self.catchWindow else { return nil }
        return a
    }

    private static func clamp(_ time: Double, _ duration: Double) -> Double {
        let t = time.isFinite ? max(0, time) : 0
        return duration > 0 ? min(t, duration) : t
    }
}

extension PlayerModel {
    // MARK: - A–B loop

    func setLoopStart() {
        guard hasMedia else { return }
        _ = abLoop.setStart(displayTime, duration: duration)
        flash(symbol: "arrow.left.to.line", text: abLoop.b == nil ? "Loop start \(TimeFormatting.clock(abLoop.a ?? 0))" : "Loop \(loopSummary)")
    }

    func setLoopEnd() {
        guard hasMedia else { return }
        switch abLoop.setEnd(displayTime, duration: duration) {
        case .tooShort: flash(symbol: "exclamationmark.triangle", text: "Loop is too short")
        case .endSet, .swapped, .startSet: flash(symbol: "arrow.right.to.line", text: "Loop \(loopSummary)")
        }
    }

    func clearLoop() {
        guard !abLoop.isEmpty else { return }
        abLoop.clear()
        flash(symbol: "repeat", text: "Loop cleared")
    }

    var loopSummary: String {
        guard let a = abLoop.a, let b = abLoop.b else { return abLoop.a.map { TimeFormatting.clock($0) } ?? "" }
        return "\(TimeFormatting.clock(a))–\(TimeFormatting.clock(b))"
    }

    /// Engine clock tick: jumps back to A once B is reached. True when it jumped.
    func handleLoopTick(_ time: Double) -> Bool {
        guard isPlaying, !isScrubbing, let target = abLoop.wrapTarget(at: time),
              ProcessInfo.processInfo.systemUptime - abLoop.lastJump > 0.25 else { return false }
        // End of Current Video: with a loop, the video "ends" where the loop would start over, otherwise it would never stop.
        if SleepTimer.shared.videoDidEnd(in: self) { abLoop.lastJump = ProcessInfo.processInfo.systemUptime; return true }
        abLoop.lastJump = ProcessInfo.processInfo.systemUptime
        seek(to: target)
        return true
    }

    /// The file ended while B sits at (or within a second of) its end: wrap instead of stopping.
    func handleLoopAtEnd() -> Bool {
        guard let a = abLoop.a, let b = abLoop.b, duration > 0, b >= duration - ABLoop.catchWindow, let engine else { return false }
        abLoop.lastJump = ProcessInfo.processInfo.systemUptime
        // Play first: at the end of the file the native engine's play() rewinds to zero, which must not undo the jump to A.
        engine.play()
        seek(to: a)
        return true
    }

    // MARK: - Hover thumbnails

    func prepareThumbnails() {
        thumbnailProvider?.shutdown()
        hoverThumbnail = nil
        guard let url, let kind = engineKind, !isAudioOnly else { thumbnailProvider = nil; return }
        thumbnailProvider = ThumbnailProvider(url: url, info: info, engine: kind, duration: engine?.duration ?? duration)
    }

    func releaseThumbnails() {
        thumbnailProvider?.shutdown()
        thumbnailProvider = nil
        hoverThumbnail = nil
    }

    /// The pointer is over the timeline at `seconds`.
    func hoverTimeline(at seconds: Double) {
        if thumbnailProvider == nil, status == .ready, duration > 0 { prepareThumbnails() }
        thumbnailProvider?.request(at: seconds) { [weak self] image in self?.hoverThumbnail = self.map { $0.look.geometry.applied(to: image) } ?? image }
    }

    func endHoverTimeline() {
        thumbnailProvider?.cancel()
        hoverThumbnail = nil
    }

    // MARK: - Frame export

    /// A frame as Save Frame, Copy Frame and the snapshot command write it: turned, flipped and cropped like the window shows it. A captured
    /// projected view (360 or 3D) is written as it is. A flat frame of the file gets the turn and crop even when the projection is on by the time it
    /// is written (the projection had no view to capture, or was switched on during the render).
    func shownFrame(_ frame: RenderedFrame) -> CGImage { frame.isProjectedView ? frame.image : look.geometry.applied(to: frame.image) }

    /// The bytes of a saved frame, in the format the name says. The HDR body of a flat frame is the file's own picture; a captured projected view
    /// of an HDR video has its own, and any other view's picture is written as HEIC.
    func frameData(_ frame: RenderedFrame, heic: Bool) -> Data? {
        if heic, let hdr = frame.hdrHEIC { return hdr }
        return heic ? FrameExporter.heicData(shownFrame(frame)) : FrameExporter.pngData(shownFrame(frame))
    }

    /// Says why no frame can be written, before a panel is shown for it. A captured 360 or 3D view is the screen's picture and is fine.
    private func refusesFrameExport() -> Bool {
        guard !projection.isActive, FrameExporter.source(info: info, engine: engineKind) == .unavailable else { return false }
        flash(symbol: "exclamationmark.triangle", text: FrameExporter.dolbyVisionFiveReason, duration: 3.5)
        return true
    }

    /// Local video files only.
    var canExportFrame: Bool { status == .ready && ((url?.isFileURL == true && !isAudioOnly) || liveFrameAvailable) }

    func copyCurrentFrame() {
        if live != nil { copyLiveFrame(); return }
        guard canExportFrame, let url else { return }
        if refusesFrameExport() { return }
        let time = displayTime, info = info, kind = engineKind
        Task { @MainActor in
            do {
                let frame = try await self.frameForExport(url: url, info: info, engine: kind, seconds: time, wantsHDRData: false)
                // The copy shows what the window shows: turned, flipped and cropped (color adjustments are not part of the file's picture).
                let image = shownFrame(frame)
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                if let png = FrameExporter.pngData(image) { pasteboard.setData(png, forType: .png) }
                pasteboard.writeObjects([NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))])
                flash(symbol: "doc.on.doc", text: "Frame copied")
            } catch {
                flash(symbol: "exclamationmark.triangle", text: "Could not copy the frame")
            }
        }
    }

    func saveCurrentFrame() {
        if live != nil { saveLiveFrame(); return }
        guard canExportFrame, let url, let window = windowController?.window else { return }
        if refusesFrameExport() { return }
        let time = displayTime, info = info, kind = engineKind
        // No 10-bit HEIC for profile 5: its frame comes from the system as a standard-range picture.
        let isHDR = info?.primaryVideo?.hdr.format.isHDR == true && info?.primaryVideo?.hdr.needsDolbyVisionProcessing != true
        let panel = NSSavePanel()
        panel.title = "Save Current Frame"
        panel.directoryURL = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = FrameExporter.fileName(title: title, seconds: time, ext: "png")
        panel.canCreateDirectories = true
        let chooser = isHDR ? FrameFormatChooser(panel: panel) : nil
        panel.accessoryView = chooser?.makeView()
        isPresentingSheet = true
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isPresentingSheet = false
                guard response == .OK, let destination = panel.url else { return }
                let heic = chooser?.wantsHEIC ?? false
                Task { @MainActor in
                    do {
                        let frame = try await self.frameForExport(url: url, info: info, engine: kind, seconds: time, wantsHDRData: heic)
                        // A 10-bit HEIC is the file's own picture, or the HDR view in 360 or 3D; a PNG is turned, flipped and cropped like the window.
                        let data = self.frameData(frame, heic: heic)
                        guard let data else { throw FrameError("Could not encode the frame") }
                        try data.write(to: destination, options: .atomic)
                        self.flash(symbol: "photo", text: "Saved \(destination.lastPathComponent)")
                    } catch {
                        self.flash(symbol: "exclamationmark.triangle", text: "Could not save: \(error.localizedDescription)", duration: 4)
                    }
                }
            }
        }
    }
}

/// The format popup in the save panel for HDR sources: tone-mapped PNG (default) or 10-bit HDR HEIC.
@MainActor
@Observable
final class FrameFormatChooser {
    @ObservationIgnored private weak var panel: NSSavePanel?
    var wantsHEIC = false { didSet { if wantsHEIC != oldValue { changed() } } }

    init(panel: NSSavePanel) { self.panel = panel }

    func makeView() -> NSView {
        let host = NSHostingView(rootView: FrameFormatMenu(chooser: self).reelHDREnvironment())
        host.frame = NSRect(origin: .zero, size: FrameFormatMenu.size)
        return host
    }

    private func changed() {
        guard let panel else { return }
        let ext = wantsHEIC ? "heic" : "png"
        panel.allowedContentTypes = [wantsHEIC ? .heic : .png]
        panel.nameFieldStringValue = (panel.nameFieldStringValue as NSString).deletingPathExtension + "." + ext
    }
}

struct FrameFormatMenu: View {
    @Bindable var chooser: FrameFormatChooser

    static let size = CGSize(width: 320, height: 44)

    var body: some View {
        HStack(spacing: 8) {
            Text("Format:").foregroundStyle(.hdrPrimary)
            Picker("Format", selection: $chooser.wantsHEIC) {
                Text("PNG (tone-mapped to SDR)").tag(false)
                Text("HEIC (10-bit HDR)").tag(true)
            }
            .hdrControl()
            .labelsHidden()
            .fixedSize()
        }
        .frame(width: Self.size.width, height: Self.size.height)
    }
}

import AppKit
import Foundation
import Observation

/// What a viewer chose for one video (the projection, the 3D layout and view, where they were looking), remembered per file.
struct RememberedProjection: Codable, Equatable {
    var setup: ProjectionSetup?
    var yaw: Double?
    var pitch: Double?
    var fov: Double?
    var saved = Date()
}

/// Per-video memory of the projection choice. Its own small store (the track memory's entries are for tracks and timing); it follows the same
/// "Remember audio and subtitle choices" switch as the rest of the per-video memory and keeps the 300 newest files.
enum ProjectionMemory {
    static let key = "projectionMemory"
    static let limit = 300
    nonisolated(unsafe) static var defaults: UserDefaults = StateIsolation.defaults

    /// A file by its path; a stream by its redacted address (host and path, secret values hidden), so a live stream's choice is neither shared with the
    /// same path on another server nor stored with a token in its key.
    static func entryKey(for url: URL) -> String { url.isFileURL ? url.standardizedFileURL.path : NetworkSource.redacted(url) }

    static func load(for url: URL) -> RememberedProjection? {
        guard let all = defaults.dictionary(forKey: key), let data = all[entryKey(for: url)] as? Data else { return nil }
        return try? JSONDecoder().decode(RememberedProjection.self, from: data)
    }

    static func save(_ entry: RememberedProjection?, for url: URL) {
        var all = defaults.dictionary(forKey: key) ?? [:]
        if let entry, let data = try? JSONEncoder().encode(entry) { all[entryKey(for: url)] = data } else { all.removeValue(forKey: entryKey(for: url)) }
        if all.count > limit {
            let dated = all.compactMap { k, v -> (String, Date)? in
                (v as? Data).flatMap { try? JSONDecoder().decode(RememberedProjection.self, from: $0) }.map { (k, $0.saved) }
            }.sorted { $0.1 < $1.1 }
            for (k, _) in dated.prefix(all.count - limit) { all.removeValue(forKey: k) }
        }
        defaults.set(all, forKey: key)
    }

    static func forgetEntries(prefix: String) {
        guard let all = defaults.dictionary(forKey: key), all.keys.contains(where: { $0.hasPrefix(prefix) }) else { return }
        defaults.set(all.filter { !$0.key.hasPrefix(prefix) }, forKey: key)
    }
}

/// Numbers the layer view keeps for the statistics panel and the benchmark.
final class ProjectionRuntime: @unchecked Sendable {
    private let lock = NSLock()
    private var drawn = 0
    private var skippedBusy = 0
    private var skippedPictures = 0
    private var stamps: [Double] = []
    private var lastSerial: Int?
    private var format: ProjectionFrameFormat?
    private var copied = 0
    private var gpu: [Double] = []
    private var gpuWorst = 0.0

    func reset() {
        lock.lock(); defer { lock.unlock() }
        drawn = 0; skippedBusy = 0; skippedPictures = 0; stamps = []; lastSerial = nil; format = nil; copied = 0; gpu = []; gpuWorst = 0
    }

    func noteDraw(serial: Int, format: ProjectionFrameFormat, copied wasCopied: Bool) {
        lock.lock(); defer { lock.unlock() }
        drawn += 1
        if wasCopied { copied += 1 }
        self.format = format
        let now = ProcessInfo.processInfo.systemUptime
        stamps.append(now)
        stamps.removeAll { now - $0 > 2 }
        // A picture number that jumps over others: pictures that were decoded but never drawn.
        if let last = lastSerial, serial > last + 1 { skippedPictures += serial - last - 1 }
        lastSerial = serial
    }

    func noteBusy() { lock.lock(); skippedBusy += 1; lock.unlock() }

    func noteGPU(_ ms: Double) {
        lock.lock(); defer { lock.unlock() }
        gpu.append(ms)
        if gpu.count > 240 { gpu.removeFirst(gpu.count - 240) }
        gpuWorst = max(gpuWorst, ms)
    }

    struct Snapshot {
        var drawn = 0, busy = 0, skippedPictures = 0, copied = 0
        var perSecond = 0.0
        var gpuAverage: Double?
        var gpuWorst = 0.0
        var format: ProjectionFrameFormat?
    }

    var snapshot: Snapshot {
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        let recent = stamps.filter { now - $0 <= 1 }.count
        return Snapshot(drawn: drawn, busy: skippedBusy, skippedPictures: skippedPictures, copied: copied, perSecond: Double(recent),
                        gpuAverage: gpu.isEmpty ? nil : gpu.reduce(0, +) / Double(gpu.count), gpuWorst: gpuWorst, format: format)
    }
}

/// One window's 360 / 3D state: what the file says, what the viewer chose, where they look. The layer view draws from it and the menus, keys and
/// gestures change it. Nothing here runs for a flat 2D video beyond one small detection when it opens.
@MainActor
@Observable
final class ProjectionController {
    // Observed by the views.
    private(set) var detection = ProjectionDetection.none
    private(set) var manual: ProjectionSetup?
    private(set) var look = ProjectionLook.home
    /// Bumped whenever the setup changes, so the video surface knows to rebuild.
    private(set) var revision = 0
    /// Why projection cannot be shown right now (no GPU, a picture format the shader does not read), shown in the menu and the statistics.
    private(set) var failureReason: String?
    private(set) var frameSize = CGSize.zero

    @ObservationIgnored weak var engine: (any PlaybackEngine)?
    @ObservationIgnored private(set) var url: URL?
    @ObservationIgnored private var generation = 0
    /// The setup (or the shape it implies) changed: the window refits and the framing updates.
    @ObservationIgnored var onSetupChange: (() -> Void)?
    /// The change comes from what the file says (part of opening it), not from the viewer.
    @ObservationIgnored private(set) var isApplyingDetection = false
    /// The view moved: the layer view draws again.
    @ObservationIgnored var onLookChange: (() -> Void)?
    /// Set by the layer view: playback or the picture may have changed, so its display link must tick again.
    @ObservationIgnored var onWake: (() -> Void)?
    func wake() { onWake?() }
    @ObservationIgnored let runtime = ProjectionRuntime()
    /// Where the pointer was when the last drag event came (window coordinates); nil while no drag that started on the picture is going on.
    @ObservationIgnored var pointerLast: CGPoint?
    /// Draws the current view into an image (set by the layer view while it exists): Save Frame and Copy Frame use it.
    @ObservationIgnored var viewSnapshot: ((_ wantsHDRData: Bool) -> RenderedFrame?)?
    @ObservationIgnored private var velocity = SIMD2<Double>(0, 0)
    @ObservationIgnored private var dragSamples: [(time: Double, dyaw: Double, dpitch: Double)] = []
    @ObservationIgnored var rememberChoices: () -> Bool = { Preferences.shared.rememberTracks }
    @ObservationIgnored var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// Tests: detection runs inline instead of on a background task.
    @ObservationIgnored var detectsSynchronously = false
    /// Events only steer the view of the key window. The headless capture run (no active app) turns this off to drive the real event path.
    @ObservationIgnored var eventsNeedKeyWindow = true

    // MARK: Setup

    /// What is drawn: the viewer's choice, else what the file says, else a plain flat picture.
    /// A song, or a file with no picture, is never projected: its setup is always flat, whatever was chosen.
    var setup: ProjectionSetup { hasPicture ? (manual ?? detection.setup) : .flat }
    private var hasPicture: Bool { engine.map { $0.info?.primaryVideo != nil && !($0.info?.isAudioOnly ?? false) } ?? false }
    var isActive: Bool { engine != nil && failureReason == nil && setup.rendersThroughProjection }
    var looksAround: Bool { isActive && setup.looksAround }
    /// The viewer overrode the file (or the file said nothing and they chose).
    var isManual: Bool { manual != nil }
    /// The file holds two separate views (MV-HEVC), whatever is chosen now.
    var hasTwoViews: Bool { detection.setup.layout == .multiView }

    private var homeLook: ProjectionLook {
        var l = ProjectionLook.home
        l.turn(yaw: detection.initialYawDegrees * .pi / 180, pitch: detection.initialPitchDegrees * .pi / 180)
        return l
    }

    func engineStarted(_ engine: any PlaybackEngine, url: URL?) {
        closeCurrent(save: true)
        self.engine = engine
        self.url = url
        generation += 1
        let mine = generation
        detection = .none
        manual = nil
        look = .home
        failureReason = nil
        runtime.reset()
        guard let video = engine.info?.primaryVideo, !(engine.info?.isAudioOnly ?? false), let url else { revision += 1; return }
        frameSize = CGSize(width: video.width, height: video.height)
        if rememberChoices(), let memory = ProjectionMemory.load(for: url) {
            manual = memory.setup
            if let y = memory.yaw, let p = memory.pitch, let f = memory.fov { look = ProjectionLook(yaw: y, pitch: p, fov: min(max(f, ProjectionLook.minFOV), ProjectionLook.maxFOV)) }
        }
        let width = video.width, height = video.height
        if detectsSynchronously {
            applyDetection(ProjectionDetector.detect(url: url, width: width, height: height), generation: mine, restoreLook: manual == nil && look.isHome)
        } else if url.isFileURL {
            let restore = manual == nil && look.isHome
            Task.detached(priority: .userInitiated) { [weak self] in
                let found = ProjectionDetector.detect(url: url, width: width, height: height)
                await self?.applyDetection(found, generation: mine, restoreLook: restore)
            }
        } else if manual != nil {
            // A stream: nothing is detected, so the remembered choice is put into effect here (the engine must be asked for its pictures).
            setupDidChange()
        }
        revision += 1
    }

    private func applyDetection(_ found: ProjectionDetection, generation mine: Int, restoreLook: Bool) {
        guard mine == generation else { return }
        detection = found
        if restoreLook, found.initialYawDegrees != 0 || found.initialPitchDegrees != 0 { look = homeLook }
        isApplyingDetection = true
        setupDidChange()
        isApplyingDetection = false
    }

    func engineClosing() {
        closeCurrent(save: true)
        engine = nil
        url = nil
        generation += 1
        detection = .none
        manual = nil
        look = .home
        failureReason = nil
        frameSize = .zero
        velocity = .zero
        revision += 1
    }

    private func closeCurrent(save: Bool) {
        engine?.projectionSource?.setProjectionCapture(false)
        engine?.projectionSource?.setProjectionTwoViews(false)
        if save { remember() }
    }

    private func setupDidChange() {
        revision += 1
        engine?.projectionSource?.setProjectionTwoViews(isActive && setup.needsSecondView)
        engine?.projectionSource?.setProjectionCapture(isActive)
        // A paused picture must be drawn again in the new mode (the layer view only draws when something is new or dirty).
        onLookChange?()
        onSetupChange?()
    }

    // MARK: Menu commands

    func choose(kind: ProjectionKind) {
        var s = setup
        s.kind = kind
        if kind != .flat, s.layout == .mono { s.view = .leftEye }
        commit(s)
        if kind.looksAround { look = homeLook }
    }

    func choose(layout: StereoLayout) {
        var s = setup
        s.layout = layout
        if layout == .mono { s.swapEyes = false; s.view = .leftEye }
        commit(s)
    }

    func choose(view: StereoView) {
        var s = setup
        guard s.layout != .mono else { return }
        s.view = view
        commit(s)
    }

    func toggleSwapEyes() {
        var s = setup
        guard s.layout != .mono else { return }
        s.swapEyes.toggle()
        commit(s)
    }

    /// Back to what the file says.
    func useDetected() {
        guard manual != nil else { return }
        manual = nil
        look = homeLook
        setupDidChange()
        remember()
    }

    private func commit(_ s: ProjectionSetup) {
        guard hasPicture else { return }
        // A choice that equals what the file says is not an override.
        manual = s == detection.setup ? nil : s
        setupDidChange()
        remember()
    }

    func resetView() {
        look = homeLook
        velocity = .zero
        onLookChange?()
        remember()
    }

    // MARK: Looking around

    /// A drag of the pointer: the picture follows it (dragging right shows what was to the left). `dy` is positive upward (AppKit).
    func drag(dx: Double, dy: Double, viewHeight: Double, at time: Double = ProcessInfo.processInfo.systemUptime) {
        guard looksAround else { return }
        let k = look.radiansPerPixel(viewHeight: viewHeight)
        let dyaw = -dx * k, dpitch = -dy * k
        look.turn(yaw: dyaw, pitch: dpitch)
        velocity = .zero
        dragSamples.append((time, dyaw, dpitch))
        dragSamples.removeAll { time - $0.time > 0.12 }
        onLookChange?()
    }

    /// The pointer was let go: the view keeps turning for a moment, unless Reduce Motion is on.
    func endDrag(at time: Double = ProcessInfo.processInfo.systemUptime) {
        defer { dragSamples.removeAll(); remember() }
        guard looksAround, !reduceMotion(), let first = dragSamples.first, time - first.time < 0.2 else { return }
        let span = max(dragSamples.last!.time - first.time, 0.016)
        let sum = dragSamples.reduce(SIMD2<Double>(0, 0)) { $0 + SIMD2($1.dyaw, $1.dpitch) }
        velocity = sum / span
        if (velocity * velocity).sum().squareRoot() < 0.05 { velocity = .zero }
    }

    /// Advances the glide of a released drag; true while it is still moving.
    @discardableResult
    func glide(by dt: Double) -> Bool {
        guard velocity != .zero else { return false }
        look.turn(yaw: velocity.x * dt, pitch: velocity.y * dt)
        velocity *= exp(-dt * 4.5)
        if (velocity * velocity).sum().squareRoot() < 0.02 { velocity = .zero; remember() }
        onLookChange?()
        return velocity != .zero
    }

    var isGliding: Bool { velocity != .zero }

    /// Trackpad or wheel scrolling zooms: up (away from the viewer) narrows the view.
    func scroll(deltaY: Double, precise: Bool) {
        guard looksAround, deltaY != 0 else { return }
        look.zoom(by: exp(-deltaY * (precise ? 0.004 : 0.03)))
        velocity = .zero
        onLookChange?()
        rememberSoon()
    }

    /// A pinch: spreading the fingers (positive) narrows the view.
    func magnify(_ amount: Double) {
        guard looksAround, amount > -1 else { return }
        look.zoom(by: 1 / (1 + amount))
        onLookChange?()
        rememberSoon()
    }

    enum Arrow { case left, right, up, down }

    /// An arrow key turns the view by a tenth of its width.
    func key(_ arrow: Arrow) {
        guard looksAround else { return }
        let step = look.fov * 0.12
        switch arrow {
        case .left: look.turn(yaw: -step, pitch: 0)
        case .right: look.turn(yaw: step, pitch: 0)
        case .up: look.turn(yaw: 0, pitch: step)
        case .down: look.turn(yaw: 0, pitch: -step)
        }
        velocity = .zero
        onLookChange?()
        rememberSoon()
    }

    @ObservationIgnored private var rememberTask: Task<Void, Never>?
    private func rememberSoon() {
        rememberTask?.cancel()
        rememberTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.remember()
        }
    }

    // MARK: Memory

    func remember() {
        rememberTask?.cancel()
        guard let url, rememberChoices() else { return }
        let looked = !look.isHome && !(look == homeLook)
        guard manual != nil || looked else {
            // Nothing chosen: forget an older entry (a viewer who went back to the file's own settings).
            if ProjectionMemory.load(for: url) != nil { ProjectionMemory.save(nil, for: url) }
            return
        }
        ProjectionMemory.save(RememberedProjection(setup: manual, yaw: looked ? look.yaw : nil, pitch: looked ? look.pitch : nil, fov: looked ? look.fov : nil), for: url)
    }

    // MARK: Frame handed back by the view

    func rendererFailed(_ reason: String) {
        guard failureReason == nil else { return }
        failureReason = reason
        engine?.projectionSource?.setProjectionCapture(false)
        engine?.projectionSource?.setProjectionTwoViews(false)
        revision += 1
        onSetupChange?()
    }

    // MARK: Window shape

    /// The picture's shape in the window. A 360 or 180 picture is shown in a 16:9 window whatever the frame's shape; a flat 3D picture in the
    /// shape of one eye; anything else keeps the frame's own shape.
    func shownSize(for natural: CGSize) -> CGSize {
        guard isActive else { return natural }
        let s = setup
        if s.looksAround { return CGSize(width: 1280, height: 720) }
        return s.displaySize(frameWidth: Double(natural.width), frameHeight: Double(natural.height)) ?? natural
    }

    // MARK: Statistics

    /// "360° · Spherical Video V2 (sv3d)" and friends: label and value pairs for the statistics panel; empty while the video is flat.
    var statisticsRows: [(label: String, value: String)] {
        guard engine != nil, setup.rendersThroughProjection || setup.layout == .multiView || failureReason != nil else { return [] }
        let s = setup
        var title = s.kind == .flat ? "Flat" : s.kind.title
        if s.layout != .mono {
            let half = s.isHalfResolution(frameWidth: Double(frameSize.width), frameHeight: Double(frameSize.height))
            title += " · 3D \(s.layout.title.lowercased())\(half ? " (half resolution)" : "")"
            title += " · " + s.view.title.lowercased() + (s.swapEyes ? " · eyes swapped" : "")
            if s.view == .anaglyphRedCyan || s.view == .anaglyphGreenMagenta { title += " (not color-accurate)" }
        }
        let origin = manual != nil ? "chosen in the menu" : (detection.source ?? "no tag")
        var rows: [(String, String)] = [("Projection", "\(title) · \(origin)")]
        if let failureReason { rows.append(("Projection", "off: \(failureReason)")); return rows }
        if let reason = engine?.projectionSource?.projectionUnavailableReason { rows.append(("Projection", reason)); return rows }
        if s.layout == .multiView {
            let source = engine?.projectionSource
            if !s.rendersThroughProjection {
                rows.append(("Spatial video", "left view only, decoded as an ordinary picture; the right view is not decoded (Video ▸ Projection ▸ 3D View)"))
            } else if source?.providesTwoViews == false {
                rows.append(("Spatial video", "this engine decodes only the left view, so the right eye shows the same picture"))
            } else {
                rows.append(("Spatial video", source?.twoViewStatus ?? "waiting for the first pair of pictures"))
            }
        }
        if s.looksAround { rows.append(("View", look.summary)) }
        let r = runtime.snapshot
        if r.drawn > 0 {
            var parts: [String] = []
            if let f = r.format { parts.append("\(f.width)×\(f.height) \(f.transferName)") }
            if let g = r.gpuAverage { parts.append(String(format: "GPU %.1f ms", g)) }
            parts.append(String(format: "%.0f drawn/s", r.perSecond))
            if r.skippedPictures > 0 { parts.append("\(r.skippedPictures) pictures skipped") }
            if r.copied > 0 { parts.append("\(r.copied) copied by the CPU") }
            rows.append(("Projection GPU", parts.joined(separator: " · ")))
        } else if isActive {
            rows.append(("Projection GPU", "waiting for the first picture"))
        }
        return rows
    }
}

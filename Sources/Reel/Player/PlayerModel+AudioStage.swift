import AVFoundation
import Foundation

/// What an engine offers the audio stage's coordinator: both engines conform (AudioStageEngine+Hybrid / +Native below).
@MainActor
protocol AudioStageEngine: AnyObject {
    var enhancementBox: AudioEnhancementBox { get }
    /// The stage's settings changed: the sound already queued must be replaced (the extended engine decodes ahead; the native tap reads them live).
    func audioStageDidChange()
    /// Sends the sound to this CoreAudio device (nil = the system default).
    func setAudioOutputDevice(uid: String?)
    /// Picks the time-stretch algorithm for the current playback speed.
    func updatePitchAlgorithm()
}

/// Time-stretch choice at a changed playback speed. Pitch is always kept (Varispeed is never used): the voice-suited time-domain
/// algorithm everywhere, and the higher-quality spectral one for audio-only files (music) at small changes (about two thirds to one and a half times).
enum AudioPitchPolicy {
    static func algorithm(rate: Float, audioOnly: Bool) -> AVAudioTimePitchAlgorithm {
        audioOnly && rate >= 0.66 && rate <= 1.5 ? .spectral : .timeDomain
    }

    static func describe(rate: Float, audioOnly: Bool) -> String? {
        guard abs(rate - 1) > 0.001 else { return nil }
        let name = algorithm(rate: rate, audioOnly: audioOnly) == .spectral ? "spectral (music)" : "time domain (speech)"
        return "pitch kept · \(name) · \(PlayerModel.rateLabel(rate))"
    }
}

/// Everything the audio stage needs from one player window: pushes the shared settings to the engine, runs Normalize Volume's
/// measurement, watches the list of output devices, and says what it does for the statistics panel.
@MainActor
final class AudioStageCoordinator {
    private weak var model: PlayerModel?
    private var observers: [NSObjectProtocol] = []
    private var deviceToken: UUID?
    private var lastResolution = AudioOutputChoice.Resolution(effectiveUID: nil, missing: false)
    /// The output devices that exist now: CoreAudio's list, or a fixed one in tests.
    var deviceList: () -> [AudioOutputDevice] = { AudioOutputDevices.shared.devices }
    private var headphones = HeadphoneWatch()
    /// The clock of `headphones`; tests set their own.
    var now: () -> Date = { Date() }

    // Normalize Volume
    enum ScanState: Equatable { case idle, scanning, done(seconds: Double, elapsed: Double), unavailable(String) }
    private(set) var evidence = LoudnessEvidence()
    private(set) var estimate: LoudnessEstimate?
    private(set) var scanState = ScanState.idle
    private var analysedStream: Int?
    private var analysedMode: ReplayGainInfo.Mode?
    private var generation = 0
    private var interrupt: IOInterruptToken?
    private var timer: Timer?
    private var lastEstimateAt = Date.distantPast
    private var lastSavedAt = Date.distantPast
    private(set) var passStatus = AudioPassThrough.Status.off
    private var wasEngaged = false

    init(model: PlayerModel) {
        self.model = model
        observers.append(NotificationCenter.default.addObserver(forName: AudioSettings.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.apply() }
        })
        deviceToken = AudioOutputDevices.shared.observe { [weak self] in
            self?.apply()
            (self?.model?.engine as? HybridEngine)?.handleAudioDevicesChanged()
        }
    }

    isolated deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        if let deviceToken { AudioOutputDevices.shared.remove(deviceToken) }
        timer?.invalidate()
        interrupt?.cancel()
    }

    // MARK: Lifecycle (called from PlayerModel)

    /// A new engine exists for the window's file: it gets the current settings before it loads.
    func engineStarting() {
        generation += 1
        resetMeasurement()
        ahead = nil
        apply()
        // A song whose level is known (the file's tag, or measured the last time) has it from the first sound.
        if let model, let url = model.url, let info = model.info, info.isAudioOnly, let engine = model.engine, let level = levelQuestion(for: url)?.known(for: info) {
            know(level, in: engine)
        }
    }

    /// The engine is ready: Normalize Volume starts measuring.
    func engineReady() { apply() }

    func engineStopped() {
        // The next engine starts with its own volume; pass-through has to be put on it again.
        wasEngaged = false
        generation += 1
        interrupt?.cancel()
        interrupt = nil
        timer?.invalidate()
        timer = nil
        resetMeasurement()
    }

    private func resetMeasurement() {
        evidence = LoudnessEvidence()
        estimate = nil
        scanState = .idle
        analysedStream = nil
        timer?.invalidate()
        timer = nil
    }

    // MARK: Settings to the engine

    /// The device the sound goes to now: the chosen one when it is connected, else the system default's entry.
    func effectiveDevice(_ resolution: AudioOutputChoice.Resolution, in devices: [AudioOutputDevice]) -> AudioOutputDevice? {
        if let uid = resolution.effectiveUID { return devices.first { $0.uid == uid } }
        return devices.first(where: \.isDefault)
    }

    func apply() {
        guard let model else { return }
        let audio = model.preferences.audio
        let devices = deviceList()
        let resolution = AudioOutputChoice.resolve(remembered: audio.outputDeviceUID, available: devices)
        if model.hasMedia, let message = AudioOutputChoice.message(from: lastResolution, to: resolution, remembered: audio.outputDeviceUID, available: devices) {
            model.flash(symbol: resolution.missing ? "speaker.slash" : "hifispeaker", text: message, duration: 2.2)
        }
        lastResolution = resolution
        currentDevice = effectiveDevice(resolution, in: devices)
        // Before the engine is sent elsewhere, so that nothing is heard from the speakers.
        if headphones.heard(currentDevice, devices: devices, chosen: resolution.effectiveUID != nil, now: now()) { model.headphonesLost() }
        model.adoptOutputDeviceDelay(for: currentDevice)
        let wanted = LevelSettings(normalize: audio.normalizeVolume, target: audio.normalizeTarget, mode: MusicPreferences.shared.replayGainMode)
        // The next song was given its level (or none) for the old settings: it is prepared again.
        if let levelSettings, levelSettings != wanted, model.music.gapless.prepared != nil || model.music.gapless.preparing != nil { model.cancelPreparedTrack() }
        levelSettings = wanted
        passStatus = AudioPassThrough.status(switchOn: audio.passThrough, device: effectiveDevice(resolution, in: devices),
                                             codec: model.selectedAudioStream?.codecName, downmixToStereo: model.preferences.downmixToStereo)
        // The song prepared for a gapless or crossfade hand-over plays next, so it follows every change (the output device above all) before it makes a sound.
        if let prepared = model.music.gapless.prepared {
            carry(to: prepared.engine)
            // The output device's own sound delay belongs to the song that plays next too (the hand-over would set it only a moment after the first sound).
            if let hybrid = prepared.engine as? HybridEngine { hybrid.audioDelay = model.gaplessAudioDelay(for: prepared.url) }
        }
        guard let engine = model.engine as? any AudioStageEngine else { return }
        let engaged = passStatus.isEngaged
        let controls = engine.enhancementBox.stage
        let effectsChanged = controls.effects.apply(audio.effects, passThrough: engaged)
        let changed = controls.apply(stereoMode: audio.stereoMode, equalizer: audio.equalizer, normalize: audio.normalizeVolume && !engaged, passThrough: engaged) || effectsChanged
        if resolution.effectiveUID != controls.outputDeviceUID { engine.setAudioOutputDevice(uid: resolution.effectiveUID) }
        // A compressed stream sent as it is cannot be scaled by the app: the receiver owns the volume (the engines hold their volume at 100 % meanwhile).
        if engaged != wasEngaged { wasEngaged = engaged; if let playing = model.engine { playing.volume = playing.volume } }
        if changed { engine.audioStageDidChange() }
        startAnalysisIfNeeded()
        updateNormalization()
    }

    /// The device the sound goes to now (nil while none is known).
    private(set) var currentDevice: AudioOutputDevice?

    var passThroughEngaged: Bool { passStatus.isEngaged }

    /// The next song's engine (gapless / crossfade) gets the same stage settings and output device before it makes a sound, so equalizer,
    /// normalization, stereo mode and the chosen device carry over the hand-over instead of arriving a moment later.
    func carry(to next: any PlaybackEngine) {
        guard let model, let engine = next as? any AudioStageEngine else { return }
        let audio = model.preferences.audio
        let resolution = AudioOutputChoice.resolve(remembered: audio.outputDeviceUID, available: deviceList())
        let engaged = passStatus.isEngaged
        _ = engine.enhancementBox.stage.apply(stereoMode: audio.stereoMode, equalizer: audio.equalizer, normalize: audio.normalizeVolume && !engaged, passThrough: engaged)
        // Audio Effects (compressor, widener, crossfeed, karaoke) too: the next song must not start without them and gain them a moment later.
        engine.enhancementBox.stage.effects.apply(audio.effects, passThrough: engaged)
        if resolution.effectiveUID != engine.enhancementBox.stage.outputDeviceUID { engine.setAudioOutputDevice(uid: resolution.effectiveUID) }
    }

    // MARK: Normalize Volume

    /// What is known of a song's level before it plays.
    struct Level: Sendable {
        var url: URL
        var mode: ReplayGainInfo.Mode
        var evidence: LoudnessEvidence
    }

    struct LevelQuestion: Sendable {
        var url: URL
        var mode: ReplayGainInfo.Mode
        var remembered: Double?
        /// Tests only: seconds that a measurement takes on a slow drive.
        nonisolated(unsafe) static var slowScanForTests = 0.0

        func known(for info: MediaInfo) -> Level? {
            if let tag = LoudnessTags.parse(info.tags, mode: mode) { return Level(url: url, mode: mode, evidence: LoudnessEvidence(tag: tag)) }
            return remembered.map { Level(url: url, mode: mode, evidence: LoudnessEvidence(remembered: $0)) }
        }

        /// What is known, else the measurement the player would make anyway, given `seconds` to finish. A half-done one is not used,
        /// and a drive that does not answer is not waited for.
        func answer(for info: MediaInfo, within seconds: Double, interrupt: IOInterruptToken) async -> Level? {
            if let level = known(for: info) { return level }
            guard seconds > 0, !interrupt.isCancelled else { return nil }
            return await withCheckedContinuation { continuation in
                let first = FirstAnswer(continuation)
                let slow = Self.slowScanForTests
                DispatchQueue.global(qos: .utility).async {
                    if slow > 0 { Thread.sleep(forTimeInterval: slow) }
                    let found = (try? LoudnessScanner(url: url, streamIndex: nil, interrupt: interrupt, tagMode: mode))?.run()
                    guard let found, !interrupt.isCancelled else { return first.give(nil) }
                    first.give(Level(url: url, mode: mode, evidence: LoudnessEvidence(tag: found.tag, scan: found.blocks)))
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) { interrupt.cancel(); first.give(nil) }
            }
        }
    }

    private final class FirstAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Level?, Never>?
        init(_ continuation: CheckedContinuation<Level?, Never>) { self.continuation = continuation }
        func give(_ level: Level?) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: level)
        }
    }

    private struct LevelSettings: Equatable { var normalize: Bool; var target: Double; var mode: ReplayGainInfo.Mode }
    private var levelSettings: LevelSettings?
    /// The level put on an engine before its measurement starts.
    private var ahead: Level?

    /// Nil while Normalize Volume is off.
    func levelQuestion(for url: URL) -> LevelQuestion? {
        guard let model, model.preferences.audio.normalizeVolume, !passThroughEngaged, url.isFileURL else { return nil }
        return LevelQuestion(url: url, mode: MusicPreferences.shared.replayGainMode,
                             remembered: model.preferences.rememberTracks ? model.preferences.rememberedTracks(for: url)?.loudness : nil)
    }

    /// Puts the level on an engine that has not made a sound yet: it starts there instead of gliding to it. (The limiter is on whenever
    /// the gain is above 0 dB, from the first buffer.)
    func know(_ level: Level, in engine: any PlaybackEngine) {
        guard let model, let stage = (engine as? any AudioStageEngine)?.enhancementBox.stage, let lufs = level.evidence.estimate?.lufs else { return }
        if engine === model.engine { ahead = level } else { waiting = (level.url, level) }
        let gain = Loudness.gain(target: model.preferences.audio.normalizeTarget, measured: lufs)
        stage.noteReached(.init(gainDB: gain, started: true, first: false))
        stage.setNormalization(gainDB: gain)
    }
    /// The level of the song that is prepared, until it takes the window.
    private var waiting: (url: URL, level: Level)?

    private var normalizing: Bool {
        guard let model else { return false }
        return model.preferences.audio.normalizeVolume && !passThroughEngaged && model.engine != nil
    }

    /// Opens the analysis once per file and track: the tag, else a bounded scan of sampled stretches on a second demuxer.
    private func startAnalysisIfNeeded() {
        guard let model, normalizing, model.status == .ready, let url = model.url else { return }
        let stream = model.selectedAudioStream?.index
        let tagMode = MusicPreferences.shared.replayGainMode
        if analysedStream == stream, analysedMode == tagMode, scanState != .idle { return }
        resetMeasurement()
        analysedStream = stream
        analysedMode = tagMode
        // A tagged file is read again: the remembered value may come from the other ReplayGain tag (track or album).
        if model.preferences.rememberTracks, model.info.flatMap({ LoudnessTags.parse($0.tags) }) == nil { evidence.remembered = model.preferences.rememberedTracks(for: url)?.loudness }
        _ = model.engine.flatMap { ($0 as? any AudioStageEngine)?.enhancementBox.stage.loudnessBlocks.drain() }
        startTimer()
        refreshEstimate()
        // Looked up before it played (the next song of a list, or a file whose level was known): nothing left to do.
        if let level = [ahead, waiting?.level].compactMap({ $0 }).first(where: { $0.url == url && $0.mode == tagMode }) {
            ahead = nil
            waiting = nil
            evidence = level.evidence
            scanState = .done(seconds: Double(level.evidence.scan.count) / 10, elapsed: 0)
            refreshEstimate()
            return
        }
        guard url.isFileURL else { scanState = .unavailable("Measured as it plays (a stream cannot be scanned ahead)"); return }
        if evidence.remembered != nil {
            scanState = .done(seconds: 0, elapsed: 0)
            return
        }
        scanState = .scanning
        let token = IOInterruptToken()
        interrupt = token
        let mine = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { token.cancel() }
        Task.detached(priority: .utility) {
            let result = (try? LoudnessScanner(url: url, streamIndex: stream, interrupt: token, tagMode: tagMode))?.run()
            await MainActor.run { [weak self] in
                guard let self, self.generation == mine, self.analysedStream == stream else { return }
                guard let result else {
                    self.scanState = .unavailable("This file could not be scanned; it is measured as it plays")
                    return
                }
                self.evidence.tag = result.tag
                self.evidence.scan = result.blocks
                self.scanState = .done(seconds: result.scannedSeconds, elapsed: result.elapsed)
                self.refreshEstimate()
            }
        }
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// Once a second: what the stage heard since the last tick joins the evidence (a stream or a switched track starts over).
    private func tick() {
        guard let model, normalizing else { timer?.invalidate(); timer = nil; return }
        if model.selectedAudioStream?.index != analysedStream { analysedStream = nil; apply(); return }
        guard let engine = model.engine as? any AudioStageEngine else { return }
        let fresh = engine.enhancementBox.stage.loudnessBlocks.drain()
        guard !fresh.isEmpty else { return }
        evidence.played.append(contentsOf: fresh)
        if evidence.played.count > 20_000 { evidence.played.removeFirst(evidence.played.count - 20_000) }
        if Date().timeIntervalSince(lastEstimateAt) >= 2 { refreshEstimate() }
    }

    private func refreshEstimate() {
        lastEstimateAt = Date()
        let fresh = evidence.estimate
        if fresh != estimate {
            estimate = fresh
            updateNormalization()
            remember(fresh)
        }
    }

    /// Moves the stage's target gain to match the estimate and the chosen target.
    func updateNormalization() {
        guard let model, let engine = model.engine as? any AudioStageEngine else { return }
        let controls = engine.enhancementBox.stage
        // (Until the file is ready its measurement has not started: a level looked up before stays.)
        let early = ahead.flatMap { $0.url == model.url ? $0.evidence.estimate : nil }
        guard normalizing, let estimate = estimate ?? early else { controls.setNormalization(gainDB: nil); return }
        controls.setNormalization(gainDB: Loudness.gain(target: model.preferences.audio.normalizeTarget, measured: estimate.lufs))
    }

    /// The measured value joins the file's remembered choices (at most every ten seconds, and only when it moved).
    private func remember(_ estimate: LoudnessEstimate?) {
        guard let model, let estimate, estimate.source != .remembered, model.preferences.rememberTracks, let url = model.url else { return }
        guard Date().timeIntervalSince(lastSavedAt) >= 10 || model.preferences.rememberedTracks(for: url)?.loudness == nil else { return }
        if let old = model.preferences.rememberedTracks(for: url)?.loudness, abs(old - estimate.lufs) < 0.3 { return }
        lastSavedAt = Date()
        model.preferences.updateRememberedTracks(for: url) { $0.loudness = estimate.lufs }
        model.rememberedForFile = model.preferences.rememberedTracks(for: url)
    }

    // MARK: Statistics

    /// Rows for the statistics panel (and `--decode-test`): empty when nothing of the stage is on.
    func statisticsRows() -> [PlaybackStatistics.Row] {
        guard let model else { return [] }
        let audio = model.preferences.audio
        var rows: [PlaybackStatistics.Row] = []
        let engaged = passThroughEngaged
        if audio.equalizer.enabled {
            if engaged { rows.append(.init(label: "Equalizer", value: "Off while passing through")) }
            else if audio.equalizer.isFlat { rows.append(.init(label: "Equalizer", value: "On · flat")) }
            else {
                let pre = audio.equalizer.preampDB == 0 ? "" : " · preamp \(AudioEnhancementText.minus(audio.equalizer.preampDB))"
                rows.append(.init(label: "Equalizer", value: "On · \(audio.presetTitle)\(pre)"))
            }
        }
        if audio.stereoMode != .stereo {
            rows.append(.init(label: "Stereo mode", value: engaged ? "Off while passing through" : audio.stereoMode.title))
        }
        rows += AudioEffectsStatistics.rows(audio.effects, passingThrough: engaged, live: (model.engine as? any AudioStageEngine)?.enhancementBox.stage.effects.liveReadout)
        if audio.normalizeVolume { rows.append(.init(label: "Loudness", value: normalizationText(audio: audio))) }
        if audio.passThrough {
            switch passStatus {
            case .engaged(let format): rows.append(.init(label: "Pass-through", value: "\(format.title) goes to the output untouched"))
            case .notThisTrack(let why), .unavailable(let why): rows.append(.init(label: "Pass-through", value: why))
            case .off: break
            }
        }
        if let rate = model.engine?.rate, let text = AudioPitchPolicy.describe(rate: rate, audioOnly: model.isAudioOnly) {
            rows.append(.init(label: "Speed audio", value: text))
        }
        if let uid = audio.outputDeviceUID {
            let devices = deviceList()
            if let device = devices.first(where: { $0.uid == uid }) { rows.append(.init(label: "Output device", value: "\(device.summary) (chosen)")) }
            else { rows.append(.init(label: "Output device", value: "System Default (the chosen device is not connected)")) }
        }
        return rows
    }

    func normalizationText(audio: AudioSettings) -> String {
        if passThroughEngaged { return "Off while passing through" }
        guard let estimate else {
            switch scanState {
            case .scanning: return "Measuring the file…"
            case .unavailable(let why): return why
            default: return "Waiting for sound to measure"
            }
        }
        let measured = String(format: "%.1f LUFS", estimate.lufs).replacingOccurrences(of: "-", with: "−")
        let gain = Loudness.gain(target: audio.normalizeTarget, measured: estimate.lufs)
        var text = "\(measured) (\(estimate.source.rawValue)) → \(AudioSettings.targetTitle(audio.normalizeTarget)) · gain \(AudioEnhancementText.minus(gain))"
        if let engine = model?.engine as? any AudioStageEngine, let applied = engine.enhancementBox.stage.liveReadout.normalizeAppliedDB, abs(Double(applied) - gain) > 0.05 {
            text += " · now \(AudioEnhancementText.minus(Double(applied)))"
        }
        return text
    }

    /// `--decode-test` line.
    var report: String {
        let rows = statisticsRows()
        return "audio stage: " + (rows.isEmpty ? "nothing on" : rows.map { "\($0.label): \($0.value)" }.joined(separator: " · "))
    }
}

extension PlaybackStatistics {
    /// One labeled line of the statistics panel.
    struct Row: Equatable, Identifiable {
        var label: String
        var value: String
        var id: String { label }
    }
}

extension PlayerModel {
    /// Menu and Settings: why the stage items cannot change anything right now, nil when they can.
    var passThroughNote: String? {
        switch audioStage.passStatus {
        case .engaged(let format): return "\(format.title) goes to the output untouched"
        case .notThisTrack(let why): return why
        case .unavailable, .off: return nil
        }
    }

    /// Volume, equalizer, stereo mode, Night Mode and the rest are the receiver's job while a track passes through untouched.
    var passingThrough: Bool { audioStage.passThroughEngaged }

    static let passThroughReason = "Not while passing through to a receiver"
}

import Foundation

/// Statistics rows for the audio effects, and the generated-signal measurements and cost entries that `--audio-stage-report` prints for them.
enum AudioEffectsStatistics {
    /// One short line for the Settings row: what is on, or "All off".
    static func summary(_ e: AudioEffectsSettings) -> String {
        var on: [String] = []
        if e.compressor.enabled { on.append("Compressor") }
        if e.widener != .off { on.append("Widener") }
        if e.crossfeed != .off { on.append("Crossfeed") }
        if e.karaoke != .off { on.append("Karaoke") }
        return on.isEmpty ? "All off" : on.joined(separator: ", ")
    }

    static func rows(_ fx: AudioEffectsSettings, passingThrough: Bool, live: AudioEffectsControls.Live?) -> [PlaybackStatistics.Row] {
        guard fx.anyOn else { return [] }
        if passingThrough { return [.init(label: "Audio effects", value: "Off while passing through")] }
        var rows: [PlaybackStatistics.Row] = []
        let c = fx.compressor
        if c.enabled {
            var text = "On · \(CompressorPreset.matching(c)?.title ?? "Custom") · \(AudioEnhancementText.minus(c.thresholdDB)), \(String(format: "%.1f", c.ratio)) to 1, make-up +\(Int(c.makeupDB)) dB"
            if let r = live?.reductionDB { text += " · now \(AudioEnhancementText.minus(-Double(r)))" }
            rows.append(.init(label: "Compressor", value: text))
        }
        if fx.widener != .off { rows.append(.init(label: "Stereo widener", value: String(format: "%@ · side ×%.1f", fx.widener.title, Double(fx.widener.factor)))) }
        if fx.crossfeed != .off { rows.append(.init(label: "Crossfeed", value: "\(fx.crossfeed.title) · other side at \(AudioEnhancementText.minus(Double(fx.crossfeed.feedDB))) below 700 Hz")) }
        if fx.karaoke != .off { rows.append(.init(label: "Karaoke", value: "\(fx.karaoke.title) · center cut, bass below 150 Hz kept")) }
        return rows
    }
}

enum AudioEffectsReport {
    static let features: [(String, AudioEffectsSettings)] = [
        ("compressor (Dialogue)", AudioEffectsSettings(compressor: CompressorPreset.dialogue.settings)),
        ("stereo widener (Wide)", AudioEffectsSettings(widener: .wide)),
        ("headphone crossfeed (Natural)", AudioEffectsSettings(crossfeed: .natural)),
        ("karaoke (Full)", AudioEffectsSettings(karaoke: .full)),
        ("all four effects", AudioEffectsSettings(compressor: CompressorPreset.dialogue.settings, widener: .wide, crossfeed: .natural, karaoke: .full)),
    ]

    /// Extra CPU-cost rows for `--audio-stage-report`.
    static var costFeatures: [(String, (AudioStageControls, AudioStage) -> Void)] {
        features.map { label, settings in (label, { c, _ in c.effects.apply(settings, passThrough: false) }) }
    }

    /// Same entries for the allocation audit.
    static var allocationFeatures: [(String, (AudioEnhancementBox) -> Void)] {
        features.map { label, settings in (label, { box in box.stage.effects.apply(settings, passThrough: false) }) }
    }

    // MARK: Measurements on generated signals

    static let rate = 48_000.0

    static func tone(_ hz: Double, amplitude: Double = 0.25, seconds: Double = 1, phase: Double = 0) -> [Double] {
        (0..<Int(seconds * rate)).map { amplitude * sin(2 * Double.pi * hz * Double($0) / rate + phase) }
    }

    /// Processes an interleaved buffer in 1024-frame blocks.
    static func process(_ left: [Double], _ right: [Double], settings: AudioEffectsSettings, roles: AudioChannelRoles = .stereo()) -> (l: [Float], r: [Float]) {
        let controls = AudioStageControls()
        controls.effects.apply(settings, passThrough: false)
        let stage = AudioStage(sampleRate: rate, roles: roles, controls: controls)
        var x = [Float](repeating: 0, count: left.count * 2)
        for i in 0..<left.count { x[2 * i] = Float(left[i]); x[2 * i + 1] = Float(right[i]) }
        x.withUnsafeMutableBufferPointer { b in
            var at = 0
            while at < left.count { let n = min(1024, left.count - at); stage.process(interleaved: b.baseAddress! + at * 2, frames: n); at += n }
        }
        return ((0..<left.count).map { x[2 * $0] }, (0..<left.count).map { x[2 * $0 + 1] })
    }

    /// RMS in dB full scale of the second half (after settling).
    static func db(_ x: [Float]) -> Double {
        let h = x.count / 2
        let sum = x[h...].reduce(0.0) { $0 + Double($1) * Double($1) }
        return 10 * log10(max(sum / Double(x.count - h), 1e-20))
    }

    static func correlation(_ a: [Float], _ b: [Float]) -> Double {
        let h = a.count / 2
        var ab = 0.0, aa = 0.0, bb = 0.0
        for i in h..<a.count { let x = Double(a[i]), y = Double(b[i]); ab += x * y; aa += x * x; bb += y * y }
        return ab / max((aa * bb).squareRoot(), 1e-20)
    }

    static func measurementLines() -> [String] {
        var lines: [String] = []
        let t1k = tone(1000), t60 = tone(60), t200 = tone(200), t5k = tone(5000)
        let silence = [Double](repeating: 0, count: t1k.count)
        // Karaoke
        let kar = AudioEffectsSettings(karaoke: .full)
        let center = process(t1k, t1k, settings: kar)
        let panned = process(t1k, silence, settings: kar)
        let bass = process(t60, t60, settings: kar)
        lines.append(String(format: "  karaoke (Full): a centered 1 kHz tone %+.1f dB, a hard-left 1 kHz tone %+.1f dB, a centered 60 Hz tone %+.1f dB",
                            db(center.l) - db(t1k.map(Float.init)), db(panned.l) - db(t1k.map(Float.init)), db(bass.l) - db(t60.map(Float.init))))
        // Widener: side-to-mid ratio of a signal with equal parts
        let sideIn = zip(t1k, tone(1000, phase: 1.0)).map { $0 }
        let wide = process(sideIn.map(\.0), sideIn.map(\.1), settings: AudioEffectsSettings(widener: .wide))
        let flat = process(sideIn.map(\.0), sideIn.map(\.1), settings: AudioEffectsSettings())
        func sideMid(_ r: (l: [Float], r: [Float])) -> Double {
            db(zip(r.l, r.r).map { ($0 - $1) * 0.5 }) - db(zip(r.l, r.r).map { ($0 + $1) * 0.5 })
        }
        lines.append(String(format: "  stereo widener (Wide): side-to-mid level %+.1f dB → %+.1f dB (gain %+.1f dB); a mono signal changes by %+.1f dB",
                            sideMid(flat), sideMid(wide), sideMid(wide) - sideMid(flat),
                            db(process(t1k, t1k, settings: AudioEffectsSettings(widener: .wide)).l) - db(t1k.map(Float.init))))
        // Crossfeed
        let feed = AudioEffectsSettings(crossfeed: .natural)
        let low = process(t200, silence, settings: feed), high = process(t5k, silence, settings: feed)
        lines.append(String(format: "  crossfeed (Natural): a left-only 200 Hz tone reaches the right ear at %+.1f dB relative to the left, a 5 kHz tone at %+.1f dB",
                            db(low.r) - db(low.l), db(high.r) - db(high.l)))
        // Compressor
        let comp = CompressorPreset.dialogue.settings
        let loud = tone(1000, amplitude: pow(10, -6.0 / 20) * 1.41421356, seconds: 2), quiet = tone(1000, amplitude: pow(10, -40.0 / 20) * 1.41421356, seconds: 2)
        let cl = process(loud, loud, settings: AudioEffectsSettings(compressor: comp)), cq = process(quiet, quiet, settings: AudioEffectsSettings(compressor: comp))
        lines.append(String(format: "  compressor (Dialogue, −24 dB, 3 to 1, +6 dB): a −6 dB (RMS) signal comes out at %.1f dB (expected %.1f), a −40 dB (RMS) signal at %.1f dB (expected %.1f)",
                            db(cl.l), -6 + 6 - (-6 + 3.0103 + 24) * (1 - 1.0 / 3), db(cq.l), -40.0 + 6))
        return lines
    }

    static func measurementText() -> String {
        (["", "Audio effects, measured on generated signals (levels of the output relative to the input; not heard):"] + measurementLines()).joined(separator: "\n")
    }
}

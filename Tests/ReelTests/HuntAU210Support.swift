import Accelerate
import AVFoundation
import AudioToolbox
import ObjectiveC
import XCTest
@testable import Reel

/// Lane AU210: what is heard, by numbers from the samples that go to the output. Every sound here is made in memory, so the original of each sample is known.
enum AU210 {
    static let folder: URL = {
        let url = Fixtures.dir.appendingPathComponent("au210")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private static let lock = NSLock()

    static func say(_ text: String) { print("AU210 " + text) }
    static func db(_ x: Double) -> Double { 20 * log10(max(x, 1e-9)) }

    // MARK: sounds

    struct Sound {
        var rate = 48_000.0
        var channels = 2
        /// FFmpeg's channel mask (0: stereo or mono without one).
        var mask: UInt32 = 3
        /// Interleaved.
        var samples: [Float] = []
        var frames: Int { samples.count / max(channels, 1) }
        func channel(_ c: Int) -> [Float] { stride(from: c, to: samples.count, by: channels).map { samples[$0] } }
    }

    /// The same noise every time.
    struct Noise {
        var state: UInt64
        init(_ seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
        mutating func next() -> Double {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Double(Int64(bitPattern: state)) / Double(Int64.max)
        }
    }

    static func tone(_ frequency: Double, _ amplitude: Double, seconds: Double, channels: Int = 2, mask: UInt32 = 3, rate: Double = 48_000) -> Sound {
        var s = Sound(rate: rate, channels: channels, mask: mask)
        s.samples.reserveCapacity(Int(seconds * rate) * channels)
        for f in 0..<Int(seconds * rate) { let x = Float(amplitude * sin(2 * .pi * frequency * Double(f) / rate)); for _ in 0..<channels { s.samples.append(x) } }
        return s
    }

    /// A film's sound in small: speech (noise with the band and the pauses of a voice) at `speech` dB RMS for the first half, a loud scene in the second whose peaks reach `peak` dB.
    /// Every channel is noise of its own (an explosion and music are not the same on both sides); the speech is alike on all.
    static func film(seconds: Double = 12, speech: Double = -33, peak: Double = -1, channels: Int = 2, mask: UInt32 = 3, rate: Double = 48_000) -> Sound {
        var s = Sound(rate: rate, channels: channels, mask: mask)
        let n = Int(seconds * rate), half = n / 2
        var out = [Float](repeating: 0, count: n * channels)
        var voice = Noise(7), low = 0.0, high = 0.0
        for f in 0..<half {
            let x = voice.next()
            low += 0.25 * (x - low); high += 0.03 * (low - high)
            let syllable = max(0, sin(2 * .pi * 3 * Double(f) / rate))
            for c in 0..<channels { out[f * channels + c] = Float((low - high) * syllable) }
        }
        scale(&out, 0..<half * channels, rms: speech)
        for c in 0..<channels {
            var noise = Noise(UInt64(100 + c)), a = 0.0, b = 0.0
            for f in half..<n {
                let x = noise.next()
                a += 0.12 * (x - a); b += 0.5 * (x - b)
                out[f * channels + c] = Float(a + 0.15 * b)
            }
        }
        var top: Float = 0
        for i in half * channels..<n * channels { top = max(top, abs(out[i])) }
        let gain = Float(pow(10, peak / 20)) / top
        for i in half * channels..<n * channels { out[i] *= gain }
        s.samples = out
        return s
    }
    private static func scale(_ x: inout [Float], _ range: Range<Int>, rms: Double) {
        var e = 0.0
        for i in range { e += Double(x[i]) * Double(x[i]) }
        let gain = Float(pow(10, rms / 20) / max(1e-9, (e / Double(range.count)).squareRoot()))
        for i in range { x[i] *= gain }
    }

    // MARK: files

    static func path(_ name: String) -> URL { folder.appendingPathComponent(name) }

    /// The sound as a WAV of 32 bit float (a layout in the header when there is one).
    static func wav(_ name: String, _ make: () -> Sound) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        let url = path(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let s = make()
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = s.samples.count * 4
        d.append(contentsOf: "RIFF".utf8); put(UInt32(4 + 48 + 8 + bytes)); d.append(contentsOf: "WAVEfmt ".utf8); put(UInt32(40))
        put(UInt16(0xFFFE)); put(UInt16(s.channels)); put(UInt32(s.rate)); put(UInt32(Int(s.rate) * s.channels * 4)); put(UInt16(s.channels * 4)); put(UInt16(32))
        put(UInt16(22)); put(UInt16(32)); put(s.mask)
        d.append(contentsOf: [3, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71])
        d.append(contentsOf: "data".utf8); put(UInt32(bytes))
        s.samples.withUnsafeBytes { d.append(contentsOf: $0) }
        try d.write(to: url)
        return url
    }

    /// `source` once more in another form; the picture is a small test pattern when `picture` says how often it has a key picture (seconds).
    static func file(_ name: String, from source: URL, _ codec: [String], picture: Double? = nil, size: String = "640x360", rate: Int = 24) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        let url = path(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var args = ["-i", source.path]
        if let picture {
            args += ["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=\(rate)", "-map", "1:v", "-map", "0:a", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                     "-x264-params", "keyint=\(Int(picture * Double(rate))):min-keyint=\(Int(picture * Double(rate))):scenecut=0:bframes=2", "-shortest"]
        }
        try X5.ffmpeg(args + codec + ["-y", url.path])
        // A finished file is an old one: a date from a moment ago looks like a recording in progress.
        try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }
    static func remove(_ names: String...) { for n in names { try? FileManager.default.removeItem(at: path(n)) } }

    // MARK: numbers

    static func level(_ x: ArraySlice<Float>) -> Double {
        guard !x.isEmpty else { return -120 }
        var e: Float = 0
        x.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress!, 1, &e, vDSP_Length($0.count)) }
        return db(Double(e))
    }
    static func level(_ x: [Float]) -> Double { level(x[...]) }
    static func peak(_ x: [Float]) -> Double { Double(x.reduce(Float(0)) { max($0, abs($1)) }) }
    static func channel(_ x: [Float], _ c: Int, of channels: Int, from: Double = 0, to: Double = .infinity, rate: Double = 48_000) -> [Float] {
        let n = x.count / channels, a = min(n, Int(from * rate)), b = to.isFinite ? min(n, Int(to * rate)) : n
        return (a..<max(a, b)).map { x[$0 * channels + c] }
    }

    /// How much of `out` is not `in` made louder or quieter, in dB below the sound (−40 dB = 1 %, −20 dB = 10 %): in stretches of `window` samples, each with the one gain that fits it best,
    /// so that a volume that rides up and down slowly counts as none and a bent wave counts.
    static func distortion(_ out: [Float], of original: [Float], window: Int = 256) -> Double {
        let n = min(out.count, original.count)
        var bent = 0.0, whole = 0.0, at = 0
        while at + window <= n {
            var xy = 0.0, xx = 0.0, yy = 0.0
            for i in at..<at + window { let x = Double(original[i]), y = Double(out[i]); xy += x * y; xx += x * x; yy += y * y }
            if xx > 1e-9 { bent += max(0, yy - xy * xy / xx) }
            whole += yy
            at += window
        }
        return 10 * log10(max(bent, 1e-12) / max(whole, 1e-12))
    }
    static func percent(_ distortion: Double) -> Double { 100 * pow(10, distortion / 20) }

    // MARK: ways through

    static func box(_ change: (AudioEnhancementBox) -> Void) -> AudioEnhancementBox { let b = AudioEnhancementBox(); change(b); return b }

    /// The system player's way: its decoder, Reel's tap, `channels` at the end.
    static func tap(_ url: URL, _ box: AudioEnhancementBox?, channels: Int = 2, tag: AudioChannelLayoutTag? = nil) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .audio).first!
        let reader = try AVAssetReader(asset: asset)
        var settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                                       AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: channels]
        if let tag {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = tag
            settings[AVChannelLayoutKey] = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        }
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: settings)
        if let box { output.audioMix = await AudioDynamicsTap.makeMix(for: asset, box: box) }
        return try await ReaderSupport.floatSamples(from: output, reader: reader)
    }
}

/// Everything Reel's own engine hands to the sound renderer, every channel, with its time in the film.
final class AU210Ear: @unchecked Sendable {
    struct Piece { var at: Double; var rate: Double; var channels: Int; var samples: [Float] }
    nonisolated(unsafe) static var current: AU210Ear?
    private let lock = NSLock()
    private var _pieces: [Piece] = []
    private var kept: (Method, IMP)?
    var pieces: [Piece] { lock.withLock { _pieces } }
    func forget() { lock.withLock { _pieces.removeAll() } }

    init() {
        Self.current = self
        let method = class_getInstanceMethod(AVSampleBufferAudioRenderer.self, NSSelectorFromString("enqueueSampleBuffer:"))!
        let old = method_getImplementation(method)
        kept = (method, old)
        let call = unsafeBitCast(old, to: (@convention(c) (AnyObject, Selector, CMSampleBuffer) -> Void).self)
        let block: @convention(block) (AnyObject, CMSampleBuffer) -> Void = { me, buffer in
            AU210Ear.current?.heard(buffer)
            call(me, NSSelectorFromString("enqueueSampleBuffer:"), buffer)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
    func end() {
        if let kept { method_setImplementation(kept.0, kept.1) }
        kept = nil
        Self.current = nil
    }
    private func heard(_ buffer: CMSampleBuffer) {
        guard let format = buffer.formatDescription, let a = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              a.mFormatID == kAudioFormatLinearPCM, a.mFormatFlags & kAudioFormatFlagIsFloat != 0, let block = CMSampleBufferGetDataBuffer(buffer) else { return }
        var data = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
        _ = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        let piece = Piece(at: buffer.presentationTimeStamp.seconds, rate: a.mSampleRate, channels: Int(a.mChannelsPerFrame), samples: data)
        lock.withLock { _pieces.append(piece) }
    }
    /// One channel from one time of the film to another; what was handed over later counts.
    func samples(_ c: Int, _ from: Double, _ to: Double) -> [Float] {
        let all = pieces
        guard let rate = all.last?.rate else { return [] }
        var out = [Float](repeating: 0, count: max(0, Int((to - from) * rate)))
        for p in all where c < p.channels {
            let start = Int(((p.at - from) * rate).rounded()), n = p.samples.count / p.channels
            if start >= out.count || start + n <= 0 { continue }
            for i in max(0, -start)..<min(n, out.count - start) { out[start + i] = p.samples[i * p.channels + c] }
        }
        return out
    }
}

/// A player without a window on the screen, silent, and its engine's clock looked at every millisecond.
@MainActor
final class AU210Player {
    let prefs = Preferences(defaults: MemoryDefaults())
    let model: PlayerModel
    private let window: NSWindow
    private let host = LayerHostView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
    init(_ mode: EngineSelector.Mode = .automatic, _ change: (Preferences) -> Void = { _ in }) {
        prefs.engineMode = mode
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = false
        change(prefs)
        model = PlayerModel(preferences: prefs)
        model.volume = 1
        model.isMuted = true
        window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
    }
    @discardableResult
    func watch(_ limit: Double, until: () -> Bool = { false }) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + limit
        while ProcessInfo.processInfo.systemUptime < end {
            if host.hostedLayer !== model.engine?.layer { host.hostedLayer = model.engine?.layer }
            if until() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }
        return until()
    }
    func play(_ url: URL, at start: Double = 0) -> Bool {
        model.open(url, autoplay: true)
        guard watch(20, until: { model.status == .ready && model.isPlaying && model.currentTime > 0.3 }) else { return false }
        if start > 0 { model.seek(to: start); guard watch(15, until: { model.isPlaying && (model.engine?.currentTime ?? 0) > start + 0.2 }) else { return false } }
        watch(1)
        return true
    }
    func close() { host.hostedLayer = nil; model.close(); model.shutdown(); window.orderOut(nil); window.close(); watch(0.2) }

    /// How long the sound (and the picture) stood while `change` was made and for `after` seconds from then on.
    func stood(_ after: Double = 2.5, _ change: () -> Void) -> (stood: Double, text: String) {
        let clock = W206.Clock(model.engine!)
        watch(0.15)
        change()
        watch(after)
        clock.stop()
        let seams = clock.seams().filter { $0.stood > 0.008 || abs($0.to - $0.from) > 0.02 }
        return (seams.reduce(0) { $0 + $1.stood }, W206.Clock.text(seams))
    }
}

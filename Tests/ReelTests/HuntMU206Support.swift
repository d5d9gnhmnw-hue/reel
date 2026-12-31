import Accelerate
import AVFoundation
import AppKit
import MediaPlayer
import MediaToolbox
import ObjectiveC
import XCTest
@testable import Reel

/// Lane MU206: what is handed to the speakers from one song to the next, and what the window says meanwhile. The songs are made by media-mu/make.sh beside a lane's copy, else (the
/// five folders the tests need) by the tests themselves:
/// one piece of noise cut at exact samples into four songs, so that every sample's place in the whole is known.
@MainActor
enum MU206 {
    nonisolated static let media: URL = {
        let beside = X5.root.deletingLastPathComponent().appendingPathComponent("media-mu")
        return FileManager.default.fileExists(atPath: beside.appendingPathComponent("whole.wav").path) ? beside : Fixtures.dir.appendingPathComponent("mu206-songs")
    }()
    nonisolated static let rate = 44_100.0
    /// Where each song begins in the whole piece.
    nonisolated static let cuts = [0, 352_811, 701_002, 1_060_007, 1_411_200]

    nonisolated static func songs(_ folder: String) throws -> [URL] {
        try make(folder)
        let at = media.appendingPathComponent(folder)
        let all = ((try? FileManager.default.contentsOfDirectory(at: at, includingPropertiesForKeys: nil)) ?? []).filter { MediaTypes.audio.contains($0.pathExtension.lowercased()) }
            .map { URL(fileURLWithPath: at.path).appendingPathComponent($0.lastPathComponent) }.sorted { $0.path < $1.path }
        try reelSkipUnless(all.count >= 4, "run media-mu/make.sh first")
        return all
    }
    /// The four songs of a folder, once (the same commands as in make.sh).
    nonisolated private static func make(_ folder: String) throws {
        let at = media.appendingPathComponent(folder), files = FileManager.default
        guard !files.fileExists(atPath: at.path) else { return }
        try files.createDirectory(at: media, withIntermediateDirectories: true)
        let whole = media.appendingPathComponent("whole.wav").path
        if !files.fileExists(atPath: whole) {
            try X5.ffmpeg(["-f", "lavfi", "-i", "anoisesrc=color=pink:seed=7:sample_rate=44100:duration=33:amplitude=0.35", "-ac", "2", "-c:a", "pcm_s16le", "-y", whole])
        }
        // A folder that is only half full is never left behind: it gets its name when all four songs are in it.
        let making = media.appendingPathComponent(folder + "-making")
        try? files.removeItem(at: making)
        try files.createDirectory(at: making, withIntermediateDirectories: true)
        for k in 0..<4 {
            let trim = "atrim=start_sample=\(cuts[k]):end_sample=\(cuts[k + 1]),asetpts=N/SR/TB", loud = trim + ",volume=17dB,alimiter=limit=0.95:level=0"
            func song(_ ending: String) -> String { making.appendingPathComponent("0\(k)-song.\(ending)").path }
            let tags = ["-metadata", "title=Song \(k)", "-metadata", "artist=Band \(k)", "-metadata", "album=Album", "-metadata", "track=\(k + 1)"]
            switch folder {
            case "flac": try X5.ffmpeg(["-i", whole, "-af", trim, "-c:a", "flac"] + tags + ["-y", song("flac")])
            case "opus": try X5.ffmpeg(["-i", whole, "-af", trim, "-c:a", "libopus", "-b:a", "160k"] + tags + ["-y", song("opus")])
            case "loud": try X5.ffmpeg(["-i", whole, "-af", loud, "-c:a", "flac", "-metadata", "title=Loud \(k)", "-y", song("flac")])
            case "loudtag": try X5.ffmpeg(["-i", whole, "-af", loud, "-c:a", "flac", "-metadata", "REPLAYGAIN_TRACK_GAIN=-9.00 dB", "-metadata", "REPLAYGAIN_ALBUM_GAIN=-9.00 dB",
                                           "-metadata", "REPLAYGAIN_TRACK_PEAK=0.95", "-metadata", "title=Loud \(k)", "-y", song("flac")])
            case "m4aa":   // Apple's encoder, as Music makes them
                let part = making.appendingPathComponent("part.wav")
                try X5.ffmpeg(["-i", whole, "-af", trim, "-c:a", "pcm_s16le", "-y", part.path])
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
                p.arguments = ["-f", "m4af", "-d", "aac", "-b", "256000", part.path, song("m4a")]
                try p.run()
                p.waitUntilExit()
                XCTAssertEqual(p.terminationStatus, 0, "afconvert")
                try files.removeItem(at: part)
            default: return try files.removeItem(at: making)
            }
        }
        try files.moveItem(at: making, to: at)
    }
    nonisolated(unsafe) static var wholeCache: [Float]?
    /// The left channel of the whole piece.
    nonisolated static func whole(_ name: String = "whole.wav") throws -> [Float] {
        if name == "whole.wav", let wholeCache { return wholeCache }
        let data = try Data(contentsOf: media.appendingPathComponent(name))
        let at = data.range(of: Data("data".utf8))!.upperBound + 4
        let n = (data.count - at) / 4
        var out = [Float](repeating: 0, count: n)
        data.withUnsafeBytes { raw in for i in 0..<n { out[i] = Float(raw.loadUnaligned(fromByteOffset: at + i * 4, as: Int16.self)) / 32768 } }
        if name == "whole.wav" { wholeCache = out }
        return out
    }
    static func say(_ text: String) { print("MU206 " + text) }
    static var host: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
}

/// Everything that is handed to the system for one player: samples of the left channel with their time in the song, and where that time lies on the Mac's clock.
final class MU206Track: @unchecked Sendable {
    let lock = NSLock()
    var rate = 0.0
    private var chunks: [(at: Double, samples: [Float])] = []
    private(set) var map: [(host: Double, item: Double, rate: Double)] = []
    var name = ""
    var clock: (() -> (item: Double, rate: Double, host: Double)?)?

    func take(_ at: Double, _ samples: [Float], _ sr: Double) { lock.withLock { rate = sr; chunks.append((at, samples)) } }
    func forget() { lock.withLock { chunks.removeAll() } }
    func look() { if let c = clock?(), c.rate > 0 { lock.withLock { map.append((c.host, c.item, c.rate)) } } }
    /// The first and the last moment with a sound (the system player hands over silence before and after).
    var first: Double? { lock.withLock { chunks.compactMap { c in c.samples.firstIndex { abs($0) > 0.0004 }.map { c.at + Double($0) / rate } }.min() } }
    var last: Double? { lock.withLock { chunks.compactMap { c in c.samples.lastIndex { abs($0) > 0.0004 }.map { c.at + Double($0 + 1) / rate } }.max() } }
    /// The last and the first moment on the Mac's clock at which this player ran.
    var ranUntil: Double? { lock.withLock { map.last?.host } }
    var ranFrom: Double? { lock.withLock { map.first.map { $0.host - $0.item / $0.rate } } }
    /// Where this player's clock stood at a moment.
    func place(at host: Double) -> Double? { lock.withLock { map.min { abs($0.host - host) < abs($1.host - host) } }.map { $0.item + (host - $0.host) * $0.rate } }
    /// Every moment at which this clock did not go on evenly: when (seconds of the song), and by how much it jumped (- back) or stood.
    var jumps: String {
        let m = lock.withLock { map }
        return zip(m, m.dropFirst()).compactMap { a, b in
            let off = b.item - (a.item + (b.host - a.host) * a.rate)
            return abs(off) > 0.004 ? String(format: "at %.3f by %+.1f ms (x%.2f to x%.2f, looks %.0f ms apart)", a.item, off * 1000, a.rate, b.rate, (b.host - a.host) * 1000) : nil
        }.joined(separator: "; ")
    }
    var rates: String { lock.withLock { map }.reduce(into: [(Double, Double, Double)]()) { if $0.last?.2 != $1.rate { $0.append(($1.host, $1.item, $1.rate)) } }.map { String(format: "%.3f@%.3f x%.2f", $0.0.truncatingRemainder(dividingBy: 1000), $0.1, $0.2) }.joined(separator: " ") }
    func text() -> String {
        lock.withLock { chunks }.map { c in
            var e: Float = 0; vDSP_rmsqv(c.samples, 1, &e, vDSP_Length(c.samples.count))
            return String(format: "%.4f+%d(%.3f)", c.at, c.samples.count, e)
        }.joined(separator: " ")
    }
    var isEmpty: Bool { lock.withLock { chunks.isEmpty } }
    /// The samples from one time of the song to another; what was handed over later counts.
    func samples(_ from: Double, _ to: Double) -> [Float] {
        lock.withLock {
            guard rate > 0 else { return [] }
            var out = [Float](repeating: 0, count: max(0, Int((to - from) * rate)))
            for c in chunks {
                let start = Int(((c.at - from) * rate).rounded())
                if start >= out.count || start + c.samples.count <= 0 { continue }
                for i in max(0, -start)..<min(c.samples.count, out.count - start) { out[start + i] = c.samples[i] }
            }
            return out
        }
    }
    /// The moment on the Mac's clock at which this time of the song is heard, by the looks taken nearest to it.
    func hostTime(of item: Double) -> Double? {
        let near = lock.withLock { map }.sorted { abs($0.item - item) < abs($1.item - item) }.prefix(9).map { $0.host + (item - $0.item) / $0.rate }.sorted()
        return near.isEmpty ? nil : near[near.count / 2]
    }
}

/// Listens to every player of the process: the queue of Reel's own engine, and a tap in the system player (before its volume, so a muted one is heard).
final class MU206Ear: @unchecked Sendable {
    nonisolated(unsafe) static var current: MU206Ear?
    private let lock = NSLock()
    private var renderers: [ObjectIdentifier: MU206Track] = [:]
    private var items: [ObjectIdentifier: MU206Track] = [:]
    private var mixes: [ObjectIdentifier: AVAudioMix] = [:]
    private var kept: [(Method, IMP)] = []
    private var keepAlive: [AnyObject] = []
    /// The system player is left as the app sets it up (for tests of the app's own tap).
    let tapsSystemPlayer: Bool

    @MainActor init(tapsSystemPlayer: Bool = true) {
        self.tapsSystemPlayer = tapsSystemPlayer
        Self.current = self
        swap(AVSampleBufferAudioRenderer.self, "enqueueSampleBuffer:") { old in
            let call = unsafeBitCast(old, to: (@convention(c) (AnyObject, Selector, CMSampleBuffer) -> Void).self)
            let block: @convention(block) (AnyObject, CMSampleBuffer) -> Void = { me, buffer in
                MU206Ear.current?.heard(buffer, by: me)
                call(me, NSSelectorFromString("enqueueSampleBuffer:"), buffer)
            }
            return block
        }
        if tapsSystemPlayer {
            swap(AVPlayer.self, "replaceCurrentItemWithPlayerItem:") { old in
                let call = unsafeBitCast(old, to: (@convention(c) (AnyObject, Selector, AVPlayerItem?) -> Void).self)
                let block: @convention(block) (AnyObject, AVPlayerItem?) -> Void = { me, item in
                    if let item { MU206Ear.current?.attach(to: item) }
                    call(me, NSSelectorFromString("replaceCurrentItemWithPlayerItem:"), item)
                }
                return block
            }
            swap(AVPlayerItem.self, "setAudioMix:") { old in
                let call = unsafeBitCast(old, to: (@convention(c) (AnyObject, Selector, AVAudioMix?) -> Void).self)
                let block: @convention(block) (AnyObject, AVAudioMix?) -> Void = { me, mix in
                    // The app takes its own mix off when nothing needs it: this one stays.
                    if mix == nil, let mine = MU206Ear.current?.mix(of: me) { call(me, NSSelectorFromString("setAudioMix:"), mine); return }
                    call(me, NSSelectorFromString("setAudioMix:"), mix)
                }
                return block
            }
        }
    }
    private func swap(_ type: AnyClass, _ name: String, _ make: (IMP) -> Any) {
        guard let method = class_getInstanceMethod(type, NSSelectorFromString(name)) else { XCTFail("no \(name)"); return }
        let old = method_getImplementation(method)
        kept.append((method, old))
        method_setImplementation(method, imp_implementationWithBlock(make(old)))
    }
    func end() {
        for (m, i) in kept.reversed() { method_setImplementation(m, i) }
        kept = []
        Self.current = nil
    }
    private func mix(of item: AnyObject) -> AVAudioMix? { lock.withLock { mixes[ObjectIdentifier(item)] } }

    /// The track of an engine.
    @MainActor func track(_ engine: any PlaybackEngine) -> MU206Track {
        if let h = engine as? HybridEngine {
            let id = ObjectIdentifier(h.audioRenderer)
            let t = lock.withLock { () -> MU206Track in let t = renderers[id] ?? MU206Track(); renderers[id] = t; return t }
            if t.clock == nil {
                let sync = Mirror(reflecting: h).children.first { $0.label == "synchronizer" }!.value as! AVSampleBufferRenderSynchronizer
                lock.withLock { keepAlive.append(h.audioRenderer) }
                t.clock = { [weak sync] in
                    guard let sync else { return nil }
                    let host = MU206.hostNow, base = sync.timebase
                    return (CMTimebaseGetTime(base).seconds, CMTimebaseGetRate(base), host)
                }
            }
            return t
        }
        guard let item = (engine as! NativeEngine).item else { return MU206Track() }
        let id = ObjectIdentifier(item)
        let t = lock.withLock { () -> MU206Track in let t = items[id] ?? MU206Track(); items[id] = t; return t }
        if t.clock == nil {
            lock.withLock { keepAlive.append(item) }
            t.clock = { [weak item] in
                guard let base = item?.timebase else { return nil }
                let host = MU206.hostNow
                return (CMTimebaseGetTime(base).seconds, CMTimebaseGetRate(base), host)
            }
        }
        return t
    }

    private func heard(_ buffer: CMSampleBuffer, by renderer: AnyObject) {
        guard let format = buffer.formatDescription, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee, asbd.mFormatID == kAudioFormatLinearPCM else { return }
        let n = buffer.numSamples, channels = Int(asbd.mChannelsPerFrame)
        var out = [Float](repeating: 0, count: n)
        try? buffer.withAudioBufferList { list, _ in
            guard let raw = list.first?.mData else { return }
            let step = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? 1 : channels
            if asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
                let p = raw.assumingMemoryBound(to: Float.self)
                for i in 0..<n { out[i] = p[i * step] }
            } else if asbd.mBitsPerChannel == 16 {
                let p = raw.assumingMemoryBound(to: Int16.self)
                for i in 0..<n { out[i] = Float(p[i * step]) / 32768 }
            }
        }
        let id = ObjectIdentifier(renderer)
        let t = lock.withLock { () -> MU206Track in let t = renderers[id] ?? MU206Track(); renderers[id] = t; return t }
        t.take(buffer.presentationTimeStamp.seconds, out, asbd.mSampleRate)
    }

    private final class TapBox { let track: MU206Track; var rate = 0.0, interleaved = false, channels = 0; init(_ t: MU206Track) { track = t } }
    private func attach(to item: AVPlayerItem) {
        let id = ObjectIdentifier(item)
        let track = lock.withLock { () -> MU206Track in let t = items[id] ?? MU206Track(); items[id] = t; return t }
        nonisolated(unsafe) var tracks: [AVAssetTrack] = []
        let wait = DispatchSemaphore(value: 0)
        nonisolated(unsafe) let asset = item.asset
        asset.loadTracks(withMediaType: .audio) { found, _ in nonisolated(unsafe) let f = found ?? []; tracks = f; wait.signal() }
        _ = wait.wait(timeout: .now() + 5)
        let parameters = tracks.compactMap { source -> AVAudioMixInputParameters? in
            var callbacks = MTAudioProcessingTapCallbacks(
                version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: Unmanaged.passRetained(TapBox(track)).toOpaque(),
                init: { _, info, out in out.pointee = info },
                finalize: { tap in Unmanaged<TapBox>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
                prepare: { tap, _, format in
                    let b = Unmanaged<TapBox>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    b.rate = format.pointee.mSampleRate; b.channels = Int(format.pointee.mChannelsPerFrame)
                    b.interleaved = format.pointee.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
                },
                unprepare: { _ in },
                process: { tap, frames, _, list, framesOut, flags in
                    var range = CMTimeRange()
                    guard MTAudioProcessingTapGetSourceAudio(tap, frames, list, flags, &range, framesOut) == noErr, framesOut.pointee > 0, range.start.isNumeric else { return }
                    let b = Unmanaged<TapBox>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    guard let p = UnsafeMutableAudioBufferListPointer(list)[0].mData?.assumingMemoryBound(to: Float.self) else { return }
                    let step = b.interleaved ? b.channels : 1
                    b.track.take(range.start.seconds, (0..<framesOut.pointee).map { p[$0 * step] }, b.rate)
                })
            var tap: MTAudioProcessingTap?
            guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) == noErr else { return nil }
            let input = AVMutableAudioMixInputParameters(track: source)
            input.audioTapProcessor = tap
            return input
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = parameters
        lock.withLock { mixes[id] = mix }
        item.audioMix = mix
    }
}

extension MU206 {
    nonisolated static var hostNow: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    /// How far `piece` lies from place `at` of the whole (in samples), and how alike they are.
    nonisolated static func place(_ piece: [Float], near at: Int, reach: Int = 9000, in whole: [Float]) -> (shift: Int, alike: Float) {
        let low = max(0, at - reach), high = min(whole.count, at + reach + piece.count)
        guard high - low > piece.count, !piece.isEmpty else { return (0, 0) }
        let n = high - low - piece.count + 1
        var out = [Float](repeating: 0, count: n)
        whole.withUnsafeBufferPointer { w in vDSP_conv(w.baseAddress! + low, 1, piece, 1, &out, 1, vDSP_Length(n), vDSP_Length(piece.count)) }
        var top: Float = 0, index: vDSP_Length = 0
        vDSP_maxvi(out, 1, &top, &index, vDSP_Length(n))
        var a: Float = 0, b: Float = 0
        vDSP_svesq(piece, 1, &a, vDSP_Length(piece.count))
        whole.withUnsafeBufferPointer { w in vDSP_svesq(w.baseAddress! + low + Int(index), 1, &b, vDSP_Length(piece.count)) }
        return (low + Int(index) - at, top / max(1e-9, (a * b).squareRoot()))
    }

    struct Seam: CustomStringConvertible {
        /// Seconds that are silent or doubled where one song goes into the other: + a hole, - both at once. By the content of both.
        var hole = 0.0
        /// What the old one plays after its real end, what the new one plays before its real beginning (- is missing).
        var tail = 0.0, lead = 0.0
        /// The longest silence within 0.3 s of the seam.
        var silence = 0.0
        var alike: (Float, Float) = (0, 0)
        var shifts = (0, 0)
        var description: String { String(format: "hole %+.1f ms, old one plays %+.1f ms past its end, new one begins %+.1f ms before its beginning, longest silence %.1f ms (alike %.2f %.2f)",
                                         hole * 1000, tail * 1000, lead * 1000, silence * 1000, alike.0, alike.1) }
    }

    /// The seam between song `k` (a) and song `k + 1` (b). `before`: how long before the end of `a` it is compared; all lengths come out as the ear gets them.
    nonisolated static func seam(_ a: MU206Track, _ b: MU206Track, after k: Int, before: Double = 0.7, into: Double = 0.3, speed: Double = 1) throws -> Seam {
        var whole = try whole(), rate = rate, cut = cuts.map(Double.init)
        var s = Seam()
        // Opus is always 48 kHz: compared with the whole piece at that rate.
        if abs(a.rate - 48_000) < 1, abs(b.rate - 48_000) < 1 { whole = try MU206.whole("whole48.wav"); rate = 48_000; cut = cuts.map { Double($0) * 48_000 / 44_100 } }
        guard abs(a.rate - rate) < 1, abs(b.rate - rate) < 1 else { throw NSError(domain: "songs at other rates than the whole piece: \(a.rate) \(b.rate)", code: 1) }
        let lengthA = (cut[k + 1] - cut[k]) / rate
        let fromA = lengthA - before, pieceA = a.samples(fromA, fromA + min(0.4, before - 0.05))
        let atA = Int((cut[k] + fromA * rate).rounded(.down)), foundA = place(pieceA, near: atA, in: whole)
        let fromB = into, pieceB = b.samples(fromB, fromB + 0.4)
        let atB = Int((cut[k + 1] + fromB * rate).rounded(.down)), foundB = place(pieceB, near: atB, in: whole)
        s.alike = (foundA.alike, foundB.alike)
        s.shifts = (foundA.shift, foundB.shift)
        guard let hostA = a.hostTime(of: fromA), let hostB = b.hostTime(of: fromB) else { return s }
        // The same place of the whole, on the Mac's clock, in both songs.
        let cutA = hostA + (cut[k + 1] - Double(atA + foundA.shift)) / rate / speed, cutB = hostB + (cut[k + 1] - Double(atB + foundB.shift)) / rate / speed
        s.hole = cutB - cutA
        let endA = a.last ?? 0, startB = b.first ?? 0
        s.tail = (hostA + (endA - fromA) / speed) - cutA
        s.lead = cutB - (hostB + (startB - fromB) / speed)
        // Both laid on one line, as the ear gets them (at normal speed only).
        guard speed == 1 else { return s }
        let from = cutA - 0.3, n = Int(0.6 * rate)
        var line = [Float](repeating: 0, count: n)
        let pa = a.samples(fromA + (from - hostA), fromA + (from - hostA) + 0.6), pb = b.samples(fromB + (from - hostB), fromB + (from - hostB) + 0.6)
        for i in 0..<min(n, pa.count) { line[i] += pa[i] }
        for i in 0..<min(n, pb.count) { line[i] += pb[i] }
        var run = 0, longest = 0
        for x in line { if abs(x) < 0.0004 { run += 1; longest = max(longest, run) } else { run = 0 } }
        s.silence = Double(longest) / rate
        return s
    }
    /// How loud a stretch is, in dB (RMS).
    nonisolated static func level(_ x: [Float]) -> Double {
        var e: Float = 0
        guard !x.isEmpty else { return -120 }
        vDSP_rmsqv(x, 1, &e, vDSP_Length(x.count))
        return 20 * log10(Double(max(e, 1e-6)))
    }
}

/// One player window's worth of model, without a window, and everything the window and the system's card would say, looked at every few milliseconds.
@MainActor
final class MU206Room {
    let prefs = Preferences(defaults: MemoryDefaults())
    let model: PlayerModel
    let ear: MU206Ear
    private(set) var engines: [(engine: any PlaybackEngine, track: MU206Track, url: URL?)] = []
    struct Says: Equatable {
        var file = "", status = "", page = "", plays = false, title = "", artist = "", cover = "", line = "", duration = 0.0, inList = "", card = ""
    }
    private(set) var log: [(at: Double, says: Says, time: Double)] = []
    private(set) var away: [(at: Double, long: Double)] = []
    /// The gain Normalize Volume has reached in each player, over time.
    private(set) var gains: [(at: Double, engine: ObjectIdentifier, gain: Double)] = []
    var onLook: (() -> Void)?

    init(_ mode: EngineSelector.Mode = .automatic, tapsSystemPlayer: Bool = true, _ change: (Preferences) -> Void = { _ in }) {
        prefs.engineMode = mode
        prefs.queueNextEpisodes = false
        prefs.autoAdvance = true
        change(prefs)
        ear = MU206Ear(tapsSystemPlayer: tapsSystemPlayer)
        model = PlayerModel(preferences: prefs)
        model.volume = 0   // (not muted: a muted system player hands over silence after 4 s)
        EngineCensus.watch = { [weak self] engine, closed in
            guard let self else { return }
            if closed { self.closed.insert(ObjectIdentifier(engine)); return }
            guard let e = engine as? any PlaybackEngine else { return }
            self.pending.append(e)
        }
    }
    private var pending: [any PlaybackEngine] = []
    /// Engines that were shut down (their clock may go on without a sound).
    private(set) var closed: Set<ObjectIdentifier> = []
    func isOpen(_ e: any PlaybackEngine) -> Bool { !closed.contains(ObjectIdentifier(e)) }
    func end() {
        model.close(); model.shutdown()
        EngineCensus.watch = nil
        ear.end()
        SleepTimer.shared.cancel()
        K6.spin(0.2)
    }

    func track(of url: URL) -> MU206Track? { engines.last { $0.url == url }?.track }

    func look() {
        for e in pending {
            if let n = e as? NativeEngine, n.item == nil { continue }
            let t = ear.track(e)
            engines.append((e, t, (e as? NativeEngine)?.asset.url ?? (e as? HybridEngine).flatMap { Mirror(reflecting: $0).children.first { $0.label == "demuxer" }?.value as? Demuxer }?.url))
            pending.removeAll { $0 === e }
        }
        for e in engines {
            e.track.look()
            if let g = (e.engine as? any AudioStageEngine)?.enhancementBox.stage.reachedNormalization { gains.append((MU206.host, ObjectIdentifier(e.engine), g.gainDB)) }
        }
        var s = Says()
        s.file = model.url?.lastPathComponent ?? "-"
        switch model.status { case .empty: s.status = "empty"; case .loading: s.status = "loading"; case .ready: s.status = "ready"; case .failed(let m): s.status = "FAILED " + m }
        s.page = model.hasMedia ? (model.isAudioOnly ? "song" : "film") : model.status == .empty ? "start page" : "black"
        s.plays = model.isPlaying
        s.title = model.musicTitle; s.artist = model.musicArtist ?? "-"
        s.cover = model.music.art.map { "\($0.source) \(Int($0.originalSize.width))" } ?? "none"
        s.line = model.lyricLine.flatMap { i in model.music.lyrics.map { $0.lines.indices.contains(i) ? $0.lines[i].text : "?" } } ?? "-"
        s.duration = (model.duration * 10).rounded() / 10
        s.inList = model.playlist.current?.lastPathComponent ?? "-"
        let card = NowPlayingController.info(for: model, artwork: nil)
        s.card = "\(card[MPMediaItemPropertyTitle] ?? "-")"
        if log.last?.says != s { log.append((MU206.host, s, model.currentTime)) }
        onLook?()
    }
    @discardableResult
    func watch(_ limit: Double, until: () -> Bool = { false }) -> Bool {
        let start = MU206.host
        while MU206.host - start < limit {
            look()
            if until() { return true }
            let before = MU206.host
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
            if MU206.host - before > 0.05 { away.append((before, MU206.host - before)) }
        }
        return until()
    }
    func story(from at: Double, for long: Double = 100) -> String {
        log.filter { $0.at >= at && $0.at < at + long }.map { e in
            String(format: "  %+8.1f ms  ", (e.at - at) * 1000) + "\(e.says.file) \(e.says.status) page=\(e.says.page) \(e.says.plays ? "plays" : "stands") title=\"\(e.says.title)\" artist=\"\(e.says.artist)\" cover=\(e.says.cover) line=\(e.says.line) length=\(e.says.duration) list=\(e.says.inList) at=\(String(format: "%.2f", e.time))"
        }.joined(separator: "\n")
    }
    /// Plays a list from its first song and waits until song `n` has played for a second.
    func play(_ songs: [URL], from start: Double? = nil, through n: Int, limit: Double = 60) -> Bool {
        model.open(songs[0], playlist: .explicit(songs), autoplay: true)
        guard watch(15, until: { model.isPlaying && model.currentTime > 0.1 }) else { return false }
        if let start { model.seek(to: start); watch(0.3) }
        return watch(limit) { model.url == songs[n] && model.isPlaying && model.currentTime > 1.1 }
    }
}

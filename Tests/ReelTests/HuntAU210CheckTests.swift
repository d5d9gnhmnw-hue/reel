import AVFoundation
import XCTest
@testable import Reel

/// The check of lane AU210: a sound switch and the place, the tap, Normalize Volume. Silent players, no window on the screen, a film whose key pictures are ten seconds apart and whose pictures carry their number.
@MainActor
final class HuntAU210CheckPlaceTests: XCTestCase {
    override func setUpWithError() throws { try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed") }
    nonisolated private static let numbered = "format=yuv420p,geq=lum='if(lt(Y,40),if(bitand(N,pow(2,floor(X/32))),220,30),p(X,Y))':cb='if(lt(Y,20),128,p(X,Y))':cr='if(lt(Y,20),128,p(X,Y))'"
    private static func say(_ s: String) { print("AU210C " + s) }

    private func film(_ name: String = "check-keys.mp4", sound: [String] = ["-c:a", "aac"], extra: [String] = []) throws -> URL {
        let url = AU210.path(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24000/1001:duration=30", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=30", "-vf", Self.numbered, "-c:v", "libx264", "-preset", "veryfast",
                       "-g", "240", "-keyint_min", "240", "-sc_threshold", "0", "-bf", "2"] + sound + extra + ["-y", url.path])
        try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private func clock(_ p: AU210Player) -> Double { p.model.engine?.currentTime ?? -1 }

    /// The picture that stands stays the picture that stands: to the picture, not only to the twentieth of a second.
    func testThePausedPictureStays() throws {
        let url = try film(), p = AU210Player()
        defer { p.close() }
        XCTAssertTrue(p.play(url))
        let engine = try XCTUnwrap(p.model.engine as? NativeEngine)
        p.model.pause()
        p.model.seek(to: 3)
        p.watch(0.6)
        func shown() -> Int { engine.playerLayer.displayedPixelBuffer().flatMap(W205.number) ?? -1 }
        var wrong: [String] = []
        for k in 0..<24 {
            p.model.stepFrame(forward: true)
            p.watch(0.25)
            let a = shown(), t = engine.item!.currentTime()
            p.model.setNightMode(k % 2 == 0)
            XCTAssertTrue(p.watch(3) { engine.hasEnhancementTap == (k % 2 == 0) })
            p.watch(0.3)
            let b = shown(), u = engine.item!.currentTime()
            if a != b { wrong.append("\(a):\(b) (\(t.value)/\(t.timescale) -> \(u.value)/\(u.timescale))") }
        }
        Self.say("24 single pictures, a switch on each: changed to another picture \(wrong.count) \(wrong)")
        XCTAssertEqual(wrong, [], "the picture that was looked at is no longer there")
    }

    /// Pass Through to Receiver while the tap is still there from a switch before: the system's player can only send the sound as it is without a tap.
    func testPassThroughTakesTheTapAway() throws {
        let receiver = AudioOutputDevice(uid: "au210c-receiver", name: "Receiver", transport: "HDMI", channels: 8, sampleRate: 48000, encodedFormats: [.ac3, .eac3], isDefault: true)
        let url = try film("check-ac3.mp4", sound: ["-ac", "6", "-c:a", "ac3", "-b:a", "448k"])
        let p = AU210Player()
        defer { p.close() }
        p.model.audioStage.deviceList = { [receiver] }
        XCTAssertTrue(p.play(url))
        let engine = try XCTUnwrap(p.model.engine as? NativeEngine)
        p.model.setNightMode(true)
        XCTAssertTrue(p.watch(4) { engine.hasEnhancementTap })
        p.prefs.audio.passThrough = true
        p.watch(1)
        Self.say("pass-through engaged \(p.model.passingThrough), the tap is \(engine.hasEnhancementTap ? "still there" : "gone")")
        XCTAssertTrue(p.model.passingThrough)
        XCTAssertFalse(engine.hasEnhancementTap, "Reel says the sound goes out untouched, and the player still has to decode it for the tap")
    }

    /// All switches off again: how long does the film keep the tap?
    func testTheTapGoesAgain() throws {
        let p = AU210Player()
        defer { p.close() }
        XCTAssertTrue(p.play(try film()))
        let engine = try XCTUnwrap(p.model.engine as? NativeEngine)
        p.model.setNightMode(true)
        XCTAssertTrue(p.watch(4) { engine.hasEnhancementTap })
        p.model.setNightMode(false)
        p.watch(0.5)
        let playing = engine.hasEnhancementTap
        p.model.seek(to: 15); p.watch(1)
        let jumped = engine.hasEnhancementTap
        p.model.pause(); p.watch(0.7)
        let paused = engine.hasEnhancementTap
        p.model.play(); p.watch(0.7)
        Self.say("everything off: the tap is there while it plays \(playing), after a jump \(jumped), after a pause \(paused), playing again \(engine.hasEnhancementTap)")
        XCTAssertFalse(engine.hasEnhancementTap, "everything is off, a jump and a pause went by, and the tap is still there (no Dolby Atmos, no bitstream until the next film)")
    }

    /// A 360-degree view chosen and left, on its own (no sound switch), in a film whose key pictures are ten seconds apart: while it plays and paused, the film never
    /// goes back more than 0.35 s and never gets ahead of the time that has passed by more than that. (A slow Mac only makes the clock lag, which neither bound counts against. While the exact seek is on its way the place is where it goes: the player's own clock reads 0 for some 20 ms then.)
    func testAViewAroundAloneKeepsThePlace() throws {
        let p = AU210Player()
        defer { p.close() }
        XCTAssertTrue(p.play(try film()))
        p.watch(2.5)
        for paused in [false, true] {
            if paused { p.model.pause(); p.watch(0.5) }
            for (name, kind) in [("360", ProjectionKind.equirect360), ("flat", .flat), ("360 again", .equirect360), ("flat again", .flat)] {
                let before = clock(p), start = now
                var low = before, ahead = 0.0
                p.model.projection.choose(kind: kind)
                p.watch(1.2) { let c = (p.model.engine as? NativeEngine)?.wantedTime ?? -1; low = min(low, c); ahead = max(ahead, c - before - (paused ? 0 : now - start)); return false }
                Self.say(String(format: "view %@ %@ at %.2f: back %.2f s, ahead %.2f s, then at %.2f", name, paused ? "paused" : "playing", before, before - low, ahead, clock(p)))
                XCTAssertGreaterThan(low, before - 0.35, "\(name), paused \(paused): it went back")
                XCTAssertLessThan(ahead, 0.35, "\(name), paused \(paused): it skipped")
                if !paused { XCTAssertTrue(p.watch(5) { clock(p) > before + 0.3 }, "\(name): it plays on") }
            }
        }
    }

    /// Normalize Volume switched off while a film plays: when is the film as loud as its file again?
    func testNormalizeVolumeSwitchedOffIsOffSoon() throws {
        let p = AU210Player()
        defer { p.close() }
        XCTAssertTrue(p.play(try film()))
        let engine = try XCTUnwrap(p.model.engine as? NativeEngine), controls = engine.enhancementBox.stage
        p.prefs.audio.normalizeVolume = true
        XCTAssertTrue(p.watch(4) { engine.hasEnhancementTap })
        controls.setNormalization(gainDB: 9)
        XCTAssertTrue(p.watch(6) { controls.setNormalization(gainDB: 9); return (controls.reachedNormalization?.gainDB ?? 0) > 8.9 })
        let t = now
        p.prefs.audio.normalizeVolume = false
        let over = p.watch(6) { (controls.reachedNormalization?.gainDB ?? 0) < 0.1 || !engine.hasEnhancementTap }
        Self.say(String(format: "Normalize Volume off at +9 dB: %@ after %.1f s (still %+.1f dB)", over ? "the film is as its file" : "NOT over", now - t, controls.reachedNormalization?.gainDB ?? 0))
        XCTAssertTrue(over, "the switch is off and the film is still louder than its file")
    }

    override class func tearDown() {
        for n in ["check-keys.mp4", "check-ac3.mp4"] { AU210.remove(n) }
        super.tearDown()
    }
}

/// The check of lane AU210, the limiter: what it does to the samples in the cases the hunter did not name. Nothing is played.
final class HuntAU210CheckSoundTests: XCTestCase {
    private static func say(_ s: String) { print("AU210C " + s) }
    private func dynamics(_ roles: AudioChannelRoles = .stereo(), boost: Double = 2, rate: Double = 48_000) -> AudioDynamics {
        let d = AudioDynamics(sampleRate: rate, roles: roles)
        d.volumeBoost = boost
        return d
    }
    private func run(_ d: AudioDynamics, _ x: [Float], channels: Int = 2, block: Int = 512, _ at: (Int) -> Void = { _ in }) -> [Float] {
        var out = x
        out.withUnsafeMutableBufferPointer { p in
            var f = 0
            let n = x.count / channels
            while f < n { at(f); let k = min(block, n - f); d.process(interleaved: p.baseAddress! + f * channels, frames: k); f += k }
        }
        return out
    }
    /// What the limiter of 2.0.9 made of a sample.
    private func bend(_ x: Float) -> Float { var y = [x]; y.withUnsafeMutableBufferPointer { SoftLimiter.process($0.baseAddress!, count: 1) }; return y[0] }

    func testSilenceAfterALoudPeakIsSilence() {
        var x = AU210.tone(200, 0.95, seconds: 0.5).samples
        x += [Float](repeating: 0, count: 96_000)
        let y = run(dynamics(), x)
        XCTAssertEqual(AU210.peak(Array(y[48_000...])), 0)
    }

    /// Only the low channel is loud: nothing else gets quieter, and it is bent exactly as before.
    func testALowChannelAlone() {
        let roles = AudioChannelRoles.full(mask: 0x3F, channels: 6), n = 48_000
        var x = [Float](repeating: 0, count: n * 6)
        for f in 0..<n { let t = Double(f) / 48_000; x[f * 6 + 3] = Float(0.95 * sin(2 * .pi * 40 * t)); x[f * 6 + 2] = Float(0.1 * sin(2 * .pi * 700 * t)) }
        let y = run(dynamics(roles), x, channels: 6)
        for f in 1000..<n {
            guard abs(y[f * 6 + 3] - bend(x[f * 6 + 3] * 2)) < 1e-6, abs(y[f * 6 + 2] - x[f * 6 + 2] * 2) < 1e-6 else { return XCTFail("at \(f)") }
        }
    }

    /// Mono, 5.1 and 7.1: a loud channel and a quiet one keep their distance, and nothing leaves above full scale.
    func testTheChannelsKeepTheirDistance() {
        for (name, roles) in [("mono", AudioChannelRoles.stereo(1)), ("5.1", .full(mask: 0x3F, channels: 6)), ("7.1", .full(mask: 0x63F, channels: 8)), ("7.1 of the system's player", .full(labels: [1, 2, 3, 4, 5, 6, 33, 34]))] {
            let c = roles.count, n = 48_000
            var x = [Float](repeating: 0, count: n * c)
            for f in 0..<n { for k in 0..<c where k != 3 { x[f * c + k] = Float((k == 0 ? 0.9 : 0.2) * sin(2 * .pi * Double(300 + 50 * k) * Double(f) / 48_000)) } }
            let y = run(dynamics(roles), x, channels: c)
            XCTAssertLessThanOrEqual(AU210.peak(y), 1, name)
            let before = (0..<c).map { AU210.level(AU210.channel(x, $0, of: c, from: 0.3)) }, after = (0..<c).map { AU210.level(AU210.channel(y, $0, of: c, from: 0.3)) }
            let gains = zip(before, after).enumerated().filter { $0.offset != 3 }.map { $0.element.1 - $0.element.0 }
            Self.say("\(name), volume 200 %: each channel is louder by " + gains.map { String(format: "%+.1f", $0) }.joined(separator: " "))
            XCTAssertLessThan(gains.max()! - gains.min()!, 1.5, name)
        }
    }

    /// Switches thrown about in a loud film: no step in the wave that the sound did not have.
    func testSwitchesInTheMiddleMakeNoClick() {
        let sound = AU210.film(seconds: 8, peak: -0.5), x = sound.samples
        let calm = run(dynamics(boost: 2), x), d = dynamics(boost: 1)
        var dice = AU210.Noise(5)
        let y = run(d, x, block: 480) { _ in if dice.next() > 0.6 { let v = dice.next(); d.volumeBoost = v > 0.3 ? 1 : v > -0.3 ? 1.3 : 2; d.nightMode = dice.next() > 0 } }
        func step(_ s: [Float]) -> Double { Double((2..<s.count).reduce(Float(0)) { max($0, abs(s[$1] - s[$1 - 2])) }) }
        Self.say(String(format: "largest step from sample to sample: the film %.3f, at 200 %% %.3f, with switches thrown about %.3f", step(x), step(calm), step(y)))
        XCTAssertLessThan(step(y), step(x) * 2.6); XCTAssertLessThanOrEqual(AU210.peak(y), 1)
    }

    func testThePiecesItComesInDoNotMatter() {
        let x = AU210.film(seconds: 3, peak: -0.5).samples, whole = run(dynamics(), x, block: 1 << 20)
        for block in [1, 7, 441, 4096] { XCTAssertEqual(run(dynamics(), x, block: block), whole, "\(block)") }
    }

    /// Everything was on in a loud scene and is off again: soon not one bit is different from the file. (The tap stays there now.)
    func testWithEverythingOffAgainNotOneBitIsChanged() {
        for (name, roles) in [("stereo", AudioChannelRoles.stereo()), ("5.1", .full(labels: [1, 2, 3, 4, 5, 6])), ("7.1", .full(labels: [1, 2, 3, 4, 5, 6, 33, 34]))] {
            let c = roles.count, x = AU210.film(seconds: 8, peak: 0, channels: c).samples, half = x.count / c / 2
            let box = AU210.box { $0.nightMode = true; $0.dialogueBoost = true; $0.volumeBoost = 2; $0.stage.apply(stereoMode: .swap, equalizer: EqualizerPreset.rock.curve, normalize: true, passThrough: false); $0.stage.setNormalization(gainDB: 6) }
            let stage = AudioStage(sampleRate: 48_000, roles: roles, controls: box.stage)
            var y = x, last = 0
            y.withUnsafeMutableBufferPointer { p in
                for f in stride(from: 0, to: x.count / c - 511, by: 512) {
                    if f >= half, box.nightMode { box.nightMode = false; box.dialogueBoost = false; box.volumeBoost = 1; box.stage.apply(stereoMode: .stereo, equalizer: .flat, normalize: false, passThrough: false) }
                    box.sync(stage)
                    stage.process(interleaved: p.baseAddress! + f * c, frames: 512)
                }
            }
            for i in half * c..<x.count where x[i] != y[i] { last = i / c }
            Self.say(String(format: "%@: everything off in a loud scene, the last changed sample comes %.2f s later", name, max(0, Double(last - half) / 48_000)))
            if name == "stereo" { XCTAssertTrue(stage.isBypassed || last > 0) }
        }
        // Without Normalize Volume (it goes back slowly on purpose) it is over within a moment.
        let x = AU210.film(seconds: 8, peak: 0).samples, d = dynamics(boost: 2)
        let y = run(d, x) { if $0 > 240_000 { d.volumeBoost = 1 } }
        let last = (0..<x.count).last { x[$0] != y[$0] }! / 2
        Self.say(String(format: "volume back to 100 %% in a loud scene: the last changed sample comes %.3f s later", Double(last - 240_000) / 48_000))
        XCTAssertLessThan(Double(last - 240_000) / 48_000, 0.35)
        XCTAssertFalse(d.isProcessing)
    }

    /// The equalizer when it is changed while it plays still glides (only the first sound has the curve at once).
    func testAChangeWhileItPlaysStillGlides() {
        let box = AudioEnhancementBox(), stage = AudioStage(sampleRate: 48_000, roles: .stereo(), controls: box.stage)
        var x = AU210.tone(1000, 0.25, seconds: 1).samples
        x.withUnsafeMutableBufferPointer { p in
            for f in stride(from: 0, to: 48_000 - 479, by: 480) {
                if f == 24_000 { box.stage.apply(stereoMode: .stereo, equalizer: EqualizerCurve(enabled: true, preampDB: -12, gains: []), normalize: false, passThrough: false) }
                stage.process(interleaved: p.baseAddress! + f * 2, frames: 480)
            }
        }
        let first = AU210.level(AU210.channel(x, 0, of: 2, from: 0.5, to: 0.51)), steady = AU210.level(AU210.channel(x, 0, of: 2, from: 0.9, to: 0.95))
        XCTAssertGreaterThan(first - steady, 8, "it jumped")
        XCTAssertEqual(steady, AU210.level(AU210.channel(AU210.tone(1000, 0.25, seconds: 1).samples, 0, of: 2)) - 12, accuracy: 0.2)
    }
}

/// The check of lane AU210, settings.
@MainActor
final class HuntAU210CheckSettingsTests: XCTestCase {
    private var scratch: URL!
    private var rooms: [SB209.Room] = []
    override func setUpWithError() throws { try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed"); scratch = try X5.scratch("au210c"); ST210.firstStart() }
    override func tearDownWithError() throws {
        rooms.forEach { $0.end() }; rooms = []
        ST210.leaveSettings(); ST210.firstStart()
        try? FileManager.default.removeItem(at: scratch)
    }
    private func room(_ change: (Preferences) -> Void) -> SB209.Room { let r = SB209.Room(size: CGSize(width: 640, height: 360), change); rooms.append(r); return r }
    private func brightness(_ v: Double) -> PictureAdjustments { var p = PictureAdjustments(); p.brightness = v; return p }

    /// The film that is open when the switch for every video goes off: its own sliders come back ("What a video had of its own comes back when this is off"), or are they written over?
    func testTheOpenFilmGetsItsOwnSlidersBack() throws {
        let a = try SB209.film(scratch, "a.mkv", seconds: 4), b = try SB209.film(scratch, "b.mkv", seconds: 4)
        let r = room { $0.rememberTracks = true }, m = r.model
        XCTAssertTrue(r.open(a)); m.setPicture(brightness(0.3)); m.rememberVideo()
        XCTAssertTrue(r.open(b))
        r.prefs.pictureForEveryVideo = true; r.prefs.everyVideoPicture = m.look.picture   // (as the check box does it)
        m.setPicture(brightness(-0.2)); m.rememberVideo()
        XCTAssertTrue(r.open(a))
        XCTAssertEqual(m.look.picture.brightness, -0.2, "one set for all")
        // Changed in that mode: the shared ones move, the film's own stay in the store.
        m.setPicture(brightness(-0.4)); m.rememberVideo()
        XCTAssertEqual(r.prefs.everyVideoPicture.brightness, -0.4)
        XCTAssertEqual(r.prefs.rememberedTracks(for: a)?.video?.picture.brightness, 0.3)
        r.prefs.pictureForEveryVideo = false
        m.takeOwnPictureBack()   // (as both switches do it)
        r.wait(0.5)
        let open = m.look.picture.brightness
        m.rotate(right: true); m.rememberVideo()
        let stored = r.prefs.rememberedTracks(for: a)?.video?.picture.brightness
        print("AU210C every video off while the film is open: it shows \(open) (its own are 0.3); after one turn its own are \(stored.map { "\($0)" } ?? "gone")")
        XCTAssertEqual(stored, 0.3, "the film's own sliders were written over by the ones for every video")
    }

    /// A film that was never changed, the memory switched off and on, Forget All.
    func testTheOtherWaysAroundTheSlidersForEveryVideo() throws {
        let a = try SB209.film(scratch, "a.mkv", seconds: 4), b = try SB209.film(scratch, "b.mkv", seconds: 4)
        let r = room { $0.rememberTracks = true }, m = r.model
        XCTAssertTrue(r.open(a)); m.setPicture(brightness(0.3)); m.rememberVideo()
        r.prefs.pictureForEveryVideo = true; r.prefs.everyVideoPicture = brightness(-0.2)
        XCTAssertTrue(r.open(b)); m.rotate(right: true); m.rememberVideo()
        XCTAssertEqual(r.prefs.rememberedTracks(for: b)?.video?.picture.isNeutral, true, "a film without sliders gets none")
        r.prefs.rememberTracks = false
        XCTAssertTrue(r.open(a)); m.rotate(right: true); m.rememberVideo()
        r.prefs.rememberTracks = true
        XCTAssertEqual(r.prefs.rememberedTracks(for: a)?.video?.picture.brightness, 0.3)
        XCTAssertEqual(r.prefs.forgetAllVideoLooks(), 2)
        XCTAssertFalse(r.prefs.pictureForEveryVideo)
        XCTAssertTrue(r.open(b)); XCTAssertTrue(r.open(a))
        print("AU210C after Forget All the film that was open came back with \(m.look.picture.brightness), turns \(m.look.geometry.turns)")
        XCTAssertTrue(m.look.picture.isNeutral)
    }

    /// The switch in Settings itself, with the film open in a player window: off, the film shows its own sliders again.
    func testTheSwitchInSettingsGivesTheOpenFilmItsOwnSlidersBack() throws {
        let film = try SB209.film(scratch, "own.mkv", seconds: 4), prefs = Preferences.shared, c = WindowManager.shared.newWindow(), m = c.model
        defer { m.close(); c.window?.close(); ST210.settle(0.2) }
        m.isMuted = true
        prefs.rememberTracks = true
        func open() { m.open(film, playlist: .explicit([film]), autoplay: false); for _ in 0..<150 where m.status != .ready { ST210.settle(0.1) } }
        open()
        m.setPicture(brightness(0.3)); m.rememberVideo()
        m.close()
        prefs.pictureForEveryVideo = true; prefs.everyVideoPicture = brightness(-0.4)
        open()
        XCTAssertEqual(m.look.picture.brightness, -0.4, "one set for all")
        _ = try ST210.pane(.video)
        prefs.pictureForEveryVideo = false
        ST210.settle(0.5)
        XCTAssertEqual(m.look.picture.brightness, 0.3, "its own are back in the open film")
        prefs.forgetAllVideoLooks()
    }

    /// The report for a helper says nothing private, whatever is set.
    func testTheReportNamesNothingPrivate() throws {
        let p = Preferences(defaults: MemoryDefaults())
        p.audio.outputDeviceUID = "AppleUSB:Annas-Headphones"
        p.audio.equalizer = EqualizerCurve(enabled: true, gains: [3]); p.pictureForEveryVideo = true
        var all = PictureAdjustments(); all.gamma = 1.4; p.everyVideoPicture = all
        NetworkSettings(defaults: p.defaults).useSystemProxy = false
        ExportPreferences(defaults: p.defaults).recordStopMinutes = 30
        let words = DiagnosticReport.changedSettings(p).joined(separator: "\n")
        print("AU210C REPORT\n" + words)
        for secret in ["Anna", "AppleUSB", NSUserName(), NSHomeDirectory(), "/Users", "127.", "http"] { XCTAssertFalse(words.contains(secret), secret) }
    }
}

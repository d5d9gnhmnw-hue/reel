import Darwin
import XCTest
@testable import Reel

/// Hunt X5, part 2: captions through the real extended engine (headless PlayerModel, generated 608/708/Teletext fixtures) under a seek storm,
/// speed changes, channel switches mid roll-up and back-seeks. The oracle for what must be on screen at time t is an independent read of the whole
/// file (`CaptionReader`, its own demuxer and decoder), never the engine's own store.
@MainActor
final class BugHuntX5CaptionEngineTests: CaptionCase {
    struct RNG: RandomNumberGenerator {
        var s: UInt64
        mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) }
    }

    static func residentMegabytes() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
        return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : -1
    }

    private func model(_ name: String) -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.engineMode = .extended
        prefs.queueNextEpisodes = false
        prefs.autoAdvance = false
        prefs.resumePlayback = false
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.isMuted = true
        m.open(fixture(name), autoplay: false)
        spin(10) { m.status == .ready }
        return m
    }

    /// The whole file's cues of one channel, read independently. A caption the stream never erases stays open, as on screen: `read`'s default
    /// ends it after four seconds, which is for saved files.
    private func oracle(_ name: String, _ channel: CaptionChannel) throws -> [SubtitleCue] {
        try CaptionReader.read(url: fixture(name), channel: channel, closeOpenCues: false).cues
    }

    private func shown(_ cues: [SubtitleCue], at t: Double, tolerance: Double = 0) -> Set<String> {
        Set(cues.filter { $0.start - tolerance <= t && t < $0.end + tolerance }.compactMap(\.text))
    }

    /// What may legitimately be on screen near `t`: the oracle at t, and at t ± tolerance (the engine's clock and the sample are not the same instant).
    private func acceptable(_ cues: [SubtitleCue], at t: Double, tolerance: Double) -> [Set<String>] {
        [t, t - tolerance, t + tolerance, t - tolerance / 2, t + tolerance / 2].map { shown(cues, at: $0) }
    }

    private func texts(_ m: PlayerModel) -> Set<String> { Set(m.activeCues.compactMap(\.text)) }

    /// Waits until the engine shows something the oracle allows for `t`. Returns the wait in seconds, nil when it never agreed.
    @discardableResult
    private func settle(_ m: PlayerModel, _ cues: [SubtitleCue], at t: Double, limit: Double = 3) -> Double? {
        let start = Date()
        let ok = { self.acceptable(cues, at: t, tolerance: 0.1).contains(self.texts(m)) }
        spin(limit, until: ok)
        return ok() ? Date().timeIntervalSince(start) : nil
    }

    private func checkStore(_ m: PlayerModel, oracle cues: [SubtitleCue], label: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let track = m.engine?.embeddedSubtitles else { return XCTFail("no store (\(label))", file: file, line: line) }
        let all = track.all
        let allowed = Set(cues.compactMap(\.text))
        for (i, cue) in all.enumerated() {
            XCTAssertTrue(cue.start.isFinite && cue.start >= 0, "\(label): cue \(i) start \(cue.start)", file: file, line: line)
            XCTAssertTrue(cue.end >= cue.start, "\(label): cue \(i) ends before it starts (\(cue.start) → \(cue.end))", file: file, line: line)
            if i > 0 { XCTAssertGreaterThanOrEqual(cue.start, all[i - 1].start, "\(label): store out of order at \(i)", file: file, line: line) }
            if let text = cue.text, !text.isEmpty { XCTAssertTrue(allowed.contains(text), "\(label): a cue from another channel or a stale one: \(text.debugDescription)", file: file, line: line) }
        }
        // The same caption read again after a seek must replace itself, not pile up.
        var seen = Set<String>()
        for cue in all where cue.text?.isEmpty == false {
            let key = String(format: "%.3f|", cue.start) + (cue.text ?? "")
            XCTAssertTrue(seen.insert(key).inserted, "\(label): duplicate cue \(key)", file: file, line: line)
        }
        XCTAssertLessThanOrEqual(all.count, max(40, cues.count * 3), "\(label): the store holds \(all.count) cues for a file of \(cues.count)", file: file, line: line)
    }

    // MARK: Seek storm

    private func storm(_ name: String, channel: CaptionChannel, seed: UInt64, seeks: Int = 200) throws {
        let cues = try oracle(name, channel)
        XCTAssertFalse(cues.isEmpty, "the oracle read nothing from \(name) \(channel.id)")
        let m = model(name)
        defer { m.shutdown() }
        spin(5) { m.subtitleTracks.contains { $0.id == channel.id } }
        m.selectSubtitleTrack(channel.id)
        XCTAssertEqual(m.selectedSubtitleTrackID, channel.id)
        let duration = m.duration
        XCTAssertGreaterThan(duration, 3)
        var g = RNG(s: seed)
        var disagreements: [String] = []
        var worst = 0.0
        var visibleChecks = 0
        let memoryBefore = Self.residentMegabytes()
        for n in 0..<seeks {
            // Every fifth round is a burst: several seeks with no wait, only the last one counts.
            var target = Double.random(in: 0...duration, using: &g)
            // A third of the targets sit on a caption edge, where an off-by-one in the preroll shows.
            if n % 3 == 0, let cue = cues.randomElement(using: &g) { target = max(0, min(duration, [cue.start, cue.end.isFinite ? cue.end : cue.start].randomElement(using: &g)! + Double.random(in: -0.15...0.15, using: &g))) }
            if n % 5 == 0 { for _ in 0..<Int.random(in: 2...5, using: &g) { m.seek(to: Double.random(in: 0...duration, using: &g)) } }
            if n % 17 == 0 { m.play(); spin(0.15); m.pause() }
            m.seek(to: target)
            if !shown(cues, at: m.currentTime).isEmpty { visibleChecks += 1 }
            if let waited = settle(m, cues, at: m.currentTime) { worst = max(worst, waited) } else {
                disagreements.append(String(format: "seek %d to %.3f: shown %@, oracle %@", n, m.currentTime, texts(m).sorted().description, shown(cues, at: m.currentTime).sorted().description))
            }
        }
        let memoryAfter = Self.residentMegabytes()
        print(String(format: "X5-STORM %@ %@: %d seeks (%d with a caption due), %d disagreements, worst settle %.3f s, resident %.0f → %.0f MB, store %d cues (oracle %d)", name, channel.id, seeks, visibleChecks, disagreements.count, worst, memoryBefore, memoryAfter, m.engine?.embeddedSubtitles?.count ?? -1, cues.count))
        XCTAssertGreaterThan(visibleChecks, seeks / 5, "too few seeks landed where a caption is due: the check proves little")
        XCTAssertTrue(disagreements.isEmpty, disagreements.prefix(8).joined(separator: "\n"))
        XCTAssertLessThan(memoryAfter - memoryBefore, 150, "memory grew by \(memoryAfter - memoryBefore) MB over \(seeks) seeks")
        checkStore(m, oracle: cues, label: "\(name) \(channel.id)")
    }

    func testSeekStormOn708Service1() throws { try storm("cc-708.ts", channel: .service(1), seed: 5101) }
    func testSeekStormOn708Service2() throws { try storm("cc-708.ts", channel: .service(2), seed: 5102, seeks: 100) }
    func testSeekStormOn608CC1RollUp() throws { try storm("cc-rollup.ts", channel: .cc(1), seed: 5103) }
    func testSeekStormOn608CC3() throws { try storm("cc-608-more.ts", channel: .cc(3), seed: 5104, seeks: 100) }
    func testSeekStormOn608CC2() throws { try storm("cc-608-more.ts", channel: .cc(2), seed: 5105, seeks: 100) }

    // MARK: Speed changes

    func testSpeedChangesBetweenQuarterAndQuadrupleKeepCaptionsOnTime() throws {
        let cues = try oracle("cc-708.ts", .service(1))
        let m = model("cc-708.ts")
        defer { m.shutdown() }
        spin(5) { m.subtitleTracks.contains { $0.id == "cc:s1" } }
        m.selectSubtitleTrack("cc:s1")
        var g = RNG(s: 5110)
        var bad: [String] = []
        var samples = 0
        var n0 = 0
        for rate in [Float(1), 0.25, 4, 0.5, 2, 4, 0.25, 1, 3, 0.75] {
            m.seek(to: Double.random(in: 0...(m.duration - 4), using: &g))
            m.rate = rate
            m.play()
            spin(1.0, until: { m.isPlaying })
            if n0 == 0 { print("X5-SPEED playing=\(m.isPlaying) status=\(m.status) t=\(m.currentTime)") }
            n0 += 1
            let until = Date().addingTimeInterval(rate <= 0.5 ? 1.2 : 1.8)
            while Date() < until {
                spin(0.05)
                guard m.isPlaying else { break }
                samples += 1
                let t = m.currentTime
                let tolerance = 0.35 + 0.25 * Double(rate)
                if !acceptable(cues, at: t, tolerance: tolerance).contains(texts(m)) {
                    bad.append(String(format: "rate %.2f at %.3f: shown %@, oracle %@", rate, t, texts(m).sorted().description, shown(cues, at: t).sorted().description))
                }
            }
            m.pause()
        }
        print("X5-SPEED samples \(samples), bad \(bad.count)")
        XCTAssertGreaterThan(samples, 100)
        XCTAssertTrue(bad.isEmpty, bad.prefix(8).joined(separator: "\n"))
        checkStore(m, oracle: cues, label: "speed")
    }

    // MARK: Switching channels

    /// 708 service 1 rolls up between 4.9 s and 6.9 s. Switching to another service and back, and to CC1, in the middle of it.
    func testChannelSwitchesMidRollUpShowOnlyTheNewChannel() throws {
        let channels: [CaptionChannel] = [.service(1), .service(2), .service(3), .cc(1)]
        var oracles: [CaptionChannel: [SubtitleCue]] = [:]
        for c in channels { oracles[c] = try oracle("cc-708.ts", c) }
        let m = model("cc-708.ts")
        defer { m.shutdown() }
        spin(5) { m.subtitleTracks.count >= 4 }
        var g = RNG(s: 5120)
        var bad: [String] = []
        m.selectSubtitleTrack("cc:s1")
        m.seek(to: 5.9)
        var current = CaptionChannel.service(1)
        for n in 0..<60 {
            var next = channels.randomElement(using: &g)!
            while next == current { next = channels.randomElement(using: &g)! }
            current = next
            m.selectSubtitleTrack(next.id)
            let playing = n % 3 == 0
            if n % 4 == 0 { m.seek(to: Double.random(in: 4.6...7.2, using: &g)) }
            if playing { m.play() }
            let t0 = m.currentTime
            let ok = settle(m, oracles[next]!, at: m.currentTime)
            if !playing { m.pause() }
            if ok == nil { bad.append(String(format: "switch %d to %@ near %.2f: shown %@", n, next.id, t0, texts(m).sorted().description)) }
            // Never a text that belongs only to another channel.
            let others = channels.filter { $0 != next }.flatMap { oracles[$0]!.compactMap(\.text) }
            let own = Set(oracles[next]!.compactMap(\.text))
            for text in texts(m) where !own.contains(text) && others.contains(text) { bad.append("switch \(n) to \(next.id): wrong-channel text \(text.debugDescription)") }
            if playing { m.pause() }
        }
        XCTAssertTrue(bad.isEmpty, bad.prefix(8).joined(separator: "\n"))
        checkStore(m, oracle: oracles[current]!, label: "switches")
    }

    // MARK: Back-seeks while playing

    func testBackSeeksWhilePlayingNeverLeaveAStaleCaption() throws {
        let cues = try oracle("cc-708.ts", .service(1))
        let m = model("cc-708.ts")
        defer { m.shutdown() }
        spin(5) { m.subtitleTracks.contains { $0.id == "cc:s1" } }
        m.selectSubtitleTrack("cc:s1")
        var g = RNG(s: 5130)
        var bad: [String] = []
        m.seek(to: 9)
        m.play()
        for n in 0..<60 {
            spin(0.1)
            m.seek(to: max(0, m.currentTime - Double.random(in: 0.3...6, using: &g)))
            spin(0.25)
            let t = m.currentTime
            if !acceptable(cues, at: t, tolerance: 0.5).contains(texts(m)) { bad.append(String(format: "back-seek %d at %.2f: shown %@, oracle %@", n, t, texts(m).sorted().description, shown(cues, at: t).sorted().description)) }
            if m.currentTime > m.duration - 1.5 { m.seek(to: 9) }
        }
        m.pause()
        XCTAssertTrue(bad.isEmpty, bad.prefix(8).joined(separator: "\n"))
        checkStore(m, oracle: cues, label: "back-seeks")
    }

    // MARK: Teletext (a subtitle stream, decoded by Reel's own Teletext decoder)

    func testSeekStormOnATeletextStream() throws {
        let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture("cc-teletext-pages-expected.json"))) as? [String: Any])
        let cues = (expected["cues"] as! [[String: Any]]).map { SubtitleCue(start: $0["start"] as! Double, end: $0["end"] as! Double, text: $0["text"] as? String) }
        let m = model("cc-teletext-pages.ts")
        defer { m.shutdown() }
        spin(5) { m.subtitleTracks.contains { $0.id.hasPrefix("s:") } }
        let track = try XCTUnwrap(m.subtitleTracks.first { $0.id.hasPrefix("s:") })
        m.selectSubtitleTrack(track.id)
        let duration = m.duration
        XCTAssertGreaterThan(duration, 8)
        var g = RNG(s: 5140)
        var bad: [String] = []
        var visible = 0
        for n in 0..<200 {
            var target = Double.random(in: 0...duration, using: &g)
            if n % 3 == 0, let cue = cues.randomElement(using: &g) { target = max(0, cue.start + Double.random(in: -0.3...0.3, using: &g)) }
            if n % 5 == 0 { for _ in 0..<3 { m.seek(to: Double.random(in: 0...duration, using: &g)) } }
            m.seek(to: target)
            if !shown(cues, at: m.currentTime, tolerance: 0.3).isEmpty { visible += 1 }
            // The teletext timing is the packet's time: accept the oracle within 0.3 s either side.
            let ok = { [self] in Set((0..<7).map { shown(cues, at: m.currentTime + Double($0 - 3) * 0.1) }.map { $0 }).contains(texts(m)) }
            spin(3, until: ok)
            if !ok() { bad.append(String(format: "seek %d at %.2f: shown %@", n, m.currentTime, texts(m).sorted().description)) }
        }
        print("X5-STORM teletext: 200 seeks (\(visible) near a page), \(bad.count) disagreements, store \(m.engine?.embeddedSubtitles?.count ?? -1) cues")
        XCTAssertTrue(bad.isEmpty, bad.prefix(8).joined(separator: "\n"))
        let all = m.engine?.embeddedSubtitles?.all ?? []
        XCTAssertLessThanOrEqual(all.count, 12)
        for pair in zip(all, all.dropFirst()) { XCTAssertLessThanOrEqual(pair.0.start, pair.1.start) }
    }

    // MARK: Embedded text subtitles, paused seek (found by the teletext storm)

    /// A forward seek into the middle of a long cue of a TEXT subtitle stream: the cue's packet lies before the key picture the session lands on, so
    /// nothing read it. Only bitmap subtitles got the second pass over the stretch before the target.
    func testPausedSeekIntoTheMiddleOfATextCueShowsIt() throws {
        let folder = try X5.scratch("srtseek")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("srt12.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=30:duration=12", "-i", fixture("pattern.srt").path, "-c:v", "libx264", "-g", "30", "-c:s", "srt", "-y", url.path])
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.engineMode = .extended; prefs.resumePlayback = false; prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.isMuted = true
        defer { m.shutdown() }
        m.open(url, autoplay: false)
        spin(10) { m.status == .ready }
        spin(5) { m.subtitleTracks.contains { $0.id.hasPrefix("s:") } }
        m.selectSubtitleTrack(try XCTUnwrap(m.subtitleTracks.first { $0.id.hasPrefix("s:") }).id)
        spin(1)
        m.seek(to: 4.0)
        spin(3, until: { !self.texts(m).isEmpty })
        XCTAssertEqual(texts(m), ["Second line\nacross two rows."], "the cue from 3.0 to 5.5 must be on screen at 4.0")
        m.seek(to: 1.0)
        spin(3, until: { self.texts(m).first?.hasPrefix("Reel plays") == true })
        XCTAssertEqual(texts(m).first?.hasPrefix("Reel plays"), true)
        m.seek(to: 7.0)
        spin(2)
        XCTAssertEqual(texts(m), [], "nothing at 7.0")
    }
}

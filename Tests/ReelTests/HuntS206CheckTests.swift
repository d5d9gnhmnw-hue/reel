import AVFoundation
import CFFmpeg
import XCTest
@testable import Reel

/// The check of lane S206: subtitles chosen while a film plays, by chance and in the moments that hurt. Every film is made here or is a fixture.
@MainActor
final class HuntS206CheckTests: XCTestCase {
    private var scratch: URL!
    private var stages: [W205.Stage] = []
    private var engines: [HybridEngine] = []
    override func setUpWithError() throws { scratch = try X5.scratch("s206check") }
    override func tearDownWithError() throws {
        Demuxer.beforeReadOf = nil
        HybridEngine.audioDecodeStall = nil
        engines.forEach { $0.shutdown() }; engines = []
        stages.forEach { $0.close() }; stages = []
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: Films

    private func t(_ s: Double) -> String { let ms = Int((s * 1000).rounded()); return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000) }
    private func srt(_ name: String, _ lines: [(Double, Double, String)]) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try lines.enumerated().map { "\($0.offset + 1)\n\(t($0.element.0)) --> \(t($0.element.1))\n\($0.element.2)\n" }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }
    private func lines(_ letter: String, _ count: Int) throws -> URL { try srt("\(letter).srt", (0..<count).map { (Double($0) + 0.05, Double($0) + 0.95, "\(letter)\($0)") }) }

    private enum Page { case new(width: Int), more(width: Int), none }
    /// A Blu-ray picture stream. `.more` changes only the place of the picture that the page before brought (it does not carry the picture again).
    private func sup(_ name: String, _ pages: [(Double, Page)]) throws -> URL {
        func be(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 255), UInt8(v & 255)] }
        func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
        var file: [UInt8] = []
        let height = 40
        for (number, page) in pages.enumerated() {
            let time = page.0
            func segment(_ type: UInt8, _ body: [UInt8]) { file += [0x50, 0x47] + be32(Int(time * 90_000)) + be32(0) + [type] + be(body.count) + body }
            func composition(_ state: UInt8, _ y: Int) { segment(0x16, be(1920) + be(1080) + [0x10] + be(number) + [state, 0x00, 0x00, 0x01] + be(0) + [0x00, 0x00] + be(560) + be(y)) }
            switch page.1 {
            case .new(let width):
                var rle: [UInt8] = []
                for _ in 0..<height { rle += [0x00, 0xC0 | UInt8(width >> 8), UInt8(width & 255), 0x01, 0x00, 0x00] }
                composition(0x80, 930)
                segment(0x17, [0x01, 0x00] + be(560) + be(930) + be(width) + be(height))
                segment(0x14, [0x00, 0x00, 0x01, 0xEB, 0x80, 0x80, 0xFF])
                let length = rle.count + 4
                segment(0x15, be(0) + [0x00, 0xC0, UInt8(length >> 16 & 255), UInt8(length >> 8 & 255), UInt8(length & 255)] + be(width) + be(height) + rle)
            case .more: composition(0x00, 800)
            case .none: segment(0x16, be(1920) + be(1080) + [0x10] + be(number) + [0x00, 0x00, 0x00, 0x00])
            }
            segment(0x80, [])
        }
        let url = scratch.appendingPathComponent(name)
        try Data(file).write(to: url)
        return url
    }
    private func video(_ seconds: Int, _ size: String = "320x180") -> [String] {
        ["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=25:duration=\(seconds)", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=\(seconds)"]
    }
    /// (The last one: on a busy Mac ffmpeg otherwise stores lines up to 19 s behind their pictures.)
    private let codec = ["-max_interleave_delta", "0", "-c:v", "libx264", "-preset", "veryfast", "-g", "150", "-pix_fmt", "yuv420p", "-c:a", "aac"]

    /// Two of text, one styled, and two of pictures: one whose pages are cleared, one whose pages follow each other.
    private func everyKind(_ seconds: Int) throws -> URL {
        let e = try lines("E", seconds), g = try lines("G", seconds), url = scratch.appendingPathComponent("kinds.mkv")
        let ass = scratch.appendingPathComponent("a.ass")
        try X5.ffmpeg(["-i", try lines("A", seconds).path, "-y", ass.path])
        let p = try sup("p.sup", (1..<seconds - 1).flatMap { [(Double($0), Page.new(width: 400 + $0 * 4)), (Double($0) + 0.6, .none)] })
        let q = try sup("q.sup", (1..<seconds / 3).map { (Double($0 * 3), Page.new(width: 402 + $0 * 4)) })
        try X5.ffmpeg(video(seconds) + ["-i", e.path, "-i", g.path, "-i", ass.path, "-i", p.path, "-i", q.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map", "3:s", "-map", "4:s", "-map", "5:s", "-map", "6:s",
                                        "-c:s:0", "srt", "-c:s:1", "srt", "-c:s:2", "ass", "-c:s:3", "copy", "-c:s:4", "copy"] + codec + ["-y", url.path])
        return url
    }

    // MARK: Looking

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !until() { RunLoop.current.run(until: Date().addingTimeInterval(0.004)) }
    }
    private func play(_ url: URL) throws -> HybridEngine {
        let e = try HybridEngine(url: url, options: EngineOptions())
        engines.append(e)
        e.volume = 0; e.load(); e.play()
        spin(5) { e.clockRate > 0 }
        return e
    }
    private func close(_ e: HybridEngine) { e.shutdown(); engines.removeAll { $0 === e } }
    private func reference(_ url: URL, _ stream: Int) -> SubtitleTrack {
        let track = SubtitleTrack()
        track.add(SubtitlePreread.cues(url: url, stream: stream, from: 0, to: 100_000))
        return track
    }
    private func keys(_ cues: [SubtitleCue]) -> [String] {
        cues.map { c in String(format: "%.2f ", c.start) + (c.text ?? "") + c.bitmaps.map { "[\(Int($0.rect.minX)),\(Int($0.rect.minY)) \($0.image.width)x\($0.image.height)]" }.joined() }.sorted()
    }
    /// The moments at which the list does not say what the file says, `ahead` seconds further on too. `doubled`: the same picture twice counts as well.
    private func wrong(_ e: HybridEngine, _ truth: SubtitleTrack?, for seconds: Double, ahead: Double = 0, _ what: String) -> [String] {
        var bad: [String] = []
        let edges = (truth?.all ?? []).flatMap { [$0.start, $0.end] }
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            spin(0.04)
            for now in ahead > 0 ? [e.currentTime, e.currentTime + ahead] : [e.currentTime] {
                guard !edges.contains(where: { abs($0 - now) < 0.08 }) else { continue }
                let want = keys(truth?.cues(at: now) ?? []), got = keys(e.embeddedSubtitles!.cues(at: now))
                if want != got { bad.append(String(format: "%@ at %.2f (clock %.2f): %@ instead of %@", what, now, e.currentTime, "\(got)", "\(want)")) }
            }
        }
        return bad
    }
    private func said(_ s: W205.Stage) -> String { s.model.activeCues.map { ($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "|") }

    private struct Chance { var x: UInt64; mutating func next(_ n: Int) -> Int { x = x &* 6364136223846793005 &+ 1442695040888963407; return Int((x >> 33) % UInt64(n)) } }

    // MARK: By chance

    /// Choices, jumps, pauses, speeds and a delay below 0 in a random order, also in the same moment: afterwards the list says what the file says.
    func testAnythingInAnyOrder() throws {
        let url = try everyKind(90)
        let info = try Demuxer(url: url).info
        let streams = info.subtitleStreams.map(\.index)
        XCTAssertEqual(streams.count, 5)
        var truth: [Int: SubtitleTrack] = [:]
        for s in streams { truth[s] = reference(url, s); XCTAssertGreaterThan(truth[s]!.count, 20) }
        let seeds = (ProcessInfo.processInfo.environment["S206SEEDS"] ?? "1,2,3").split(separator: ",").compactMap { UInt64($0) }
        let rounds = Int(ProcessInfo.processInfo.environment["S206ROUNDS"] ?? "12") ?? 12
        var bad: [String] = [], checks = 0, doubled = 0, besides = 0
        for seed in seeds {
            var chance = Chance(x: seed &* 7919)
            for _ in 0..<20 { _ = chance.next(2) }
            let e = try play(url)
            var chosen: Int? = e.subtitleStreamIndex, ahead = 0.0
            for round in 0..<rounds {
                var story = "seed \(seed) round \(round):"
                for _ in 0..<(1 + chance.next(5)) {
                    switch chance.next(11) {
                    case 0...4:
                        chosen = chance.next(4) == 0 ? nil : streams[chance.next(streams.count)]
                        let runs = e.runsStarted
                        e.selectSubtitleTrack(chosen.map { "s:\($0)" })
                        if e.runsStarted == runs { besides += 1 }
                        story += " choose \(chosen.map { "\($0)" } ?? "none") at \(String(format: "%.2f", e.currentTime))"
                    case 5, 6: let to = Double(2 + chance.next(70)) + 0.3; e.seek(to: to); story += " jump \(to)"
                    case 7: e.pause(); story += " pause"
                    case 8: e.play(); story += " play"
                    case 9: e.rate = e.rate == 1 ? 2 : 1; story += " rate \(e.rate)"
                    default: ahead = ahead == 0 ? 5 : 0; e.subtitleLookahead = ahead; story += " ahead \(ahead)"
                    }
                    let wait = [0, 0, 0.01, 0.05, 0.3][chance.next(5)]
                    if wait > 0 { spin(wait); story += " +\(wait)" }
                }
                e.rate = 1; e.play()
                spin(5) { e.clockRate > 0 }
                if e.currentTime > 78 { e.seek(to: 10.3); spin(5) { e.clockRate > 0 } }
                spin(0.5)
                let found = wrong(e, chosen.flatMap { truth[$0] }, for: 0.5, ahead: ahead, story)
                checks += 1
                if chosen == nil, e.embeddedSubtitles!.count > 0 { bad.append("\(story): \(e.embeddedSubtitles!.count) lines with none chosen") }
                // (With a delay below 0 two readers bring the same picture: as in the version before.)
                let isPicture = chosen.map { pick in info.subtitleStreams.first { $0.index == pick }!.isBitmapSubtitle } ?? false
                if ahead > 0, isPicture, !found.isEmpty {
                    doubled += 1
                    if ProcessInfo.processInfo.environment["S206SEEDS"] != nil { print("S206C ANY ORDER, BELOW 0: \(found[0]) (\(found.count) looks)") }
                } else if let first = found.first { bad.append("\(first) (\(found.count) looks)") }
            }
            close(e)
        }
        print("S206C ANY ORDER: \(checks) checks, \(besides) choices without a new run, \(bad.count) wrong, \(doubled) pictures twice or missing with a delay below 0")
        bad.prefix(12).forEach { print("S206C ANY ORDER WRONG \($0)") }
        XCTAssertGreaterThan(besides, 0)
        XCTAssertEqual(bad.count, 0)
    }

    /// A picture subtitle with a delay below 0: is the right picture there, and how often is it drawn over itself?
    func testPicturesWithADelayBelowZero() throws {
        let url = try everyKind(60)
        let streams = try Demuxer(url: url).info.subtitleStreams.map(\.index)
        for stream in [streams[3], streams[4]] { for jumps in [false, true] {
            let e = try play(url), truth = reference(url, stream)
            e.selectSubtitleTrack(nil); e.seek(to: 20.2); spin(5) { e.clockRate > 0 && e.currentTime > 20.3 }
            e.subtitleLookahead = 5; spin(0.3)
            e.selectSubtitleTrack("s:\(stream)"); spin(1)
            if jumps { e.seek(to: 30.2); spin(5) { e.clockRate > 0 && e.currentTime > 30.3 }; spin(1) }
            var most = 0, wrongs = 0, looks = 0
            for _ in 0..<60 {
                spin(0.03)
                let now = e.currentTime + 5
                guard !truth.all.contains(where: { abs($0.start - now) < 0.08 || abs($0.end - now) < 0.08 }) else { continue }
                let got = keys(e.embeddedSubtitles!.cues(at: now)), want = keys(truth.cues(at: now))
                looks += 1
                most = max(most, got.count)
                if Set(got) != Set(want) { wrongs += 1 }
            }
            print("S206C DELAY stream \(stream)\(jumps ? " after a jump" : ""): \(looks) looks, at most \(most) pictures at once, \(wrongs) wrong")
            XCTAssertEqual(wrongs, 0)
            close(e)
        } }
    }

    // MARK: Closing

    private func threads() -> Int {
        var list: thread_act_array_t?, count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return 0 }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.size))
        return Int(count)
    }
    private func footprint() -> Double {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return r == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// Open, choose and close in the same moment, many times, with second readers in the middle of a read: no thread, no open file, no list stays.
    func testClosedInTheMomentOfAChoice() throws {
        let url = try everyKind(40)
        final class Weak { weak var engine: HybridEngine?; weak var list: SubtitleTrack? }
        var kept: [Weak] = []
        func once(_ i: Int) throws {
            try autoreleasepool {
                let e = try HybridEngine(url: url, options: EngineOptions())
                e.volume = 0; e.load()
                e.seek(to: Double(5 + i % 20)); e.play()
                spin(5) { e.clockRate > 0 }
                let streams = e.info!.subtitleStreams.map(\.index)
                let main = e.demuxer
                Demuxer.beforeReadOf = i % 2 == 0 ? { if $0 !== main { usleep(3000) } } : nil
                let w = Weak()
                w.engine = e
                for k in 0..<(1 + i % 4) { e.selectSubtitleTrack("s:\(streams[(i + k) % streams.count])"); w.list = e.embeddedSubtitles; if i % 3 == 1 { spin(0.02) } }
                kept.append(w)
                e.shutdown()
            }
        }
        for i in 0..<8 { try once(i) }
        spin(2)
        let before = (threads(), X5.openDescriptors(), footprint())
        for i in 0..<60 { try once(i) }
        Demuxer.beforeReadOf = nil
        spin(3) { X5.openDescriptors() <= before.1 && kept.allSatisfy { $0.engine == nil && $0.list == nil } }
        let after = (threads(), X5.openDescriptors(), footprint())
        print("S206C CLOSE: threads \(before.0) -> \(after.0), open files \(before.1) -> \(after.1), memory \(Int(before.2)) -> \(Int(after.2)) MB; engines kept \(kept.filter { $0.engine != nil }.count), lists kept \(kept.filter { $0.list != nil }.count) of \(kept.count)")
        XCTAssertLessThanOrEqual(after.1, before.1)
        XCTAssertLessThanOrEqual(after.0, before.0 + 6)
        XCTAssertEqual(kept.filter { $0.engine != nil || $0.list != nil }.count, 0)
    }

    // MARK: Other files

    /// Turns each subtitle stream on while the film plays and compares with the file; how many new runs it took.
    private func goThrough(_ url: URL, at places: [Double], watch: Double = 1, _ name: String) throws -> [String] {
        let e = try play(url)
        defer { close(e) }
        var bad: [String] = []
        for stream in e.info?.subtitleStreams.filter({ $0.subtitleUnavailableReason == nil }).map(\.index) ?? [] {
            let truth = reference(url, stream)
            for place in places {
                e.selectSubtitleTrack(nil); e.seek(to: place); spin(5) { e.clockRate > 0 && e.currentTime > place }
                let runs = e.runsStarted
                e.selectSubtitleTrack("s:\(stream)"); spin(0.4)
                let found = wrong(e, truth, for: watch, "\(name) \(stream) from \(place)")
                print("S206C FILE \(name) stream \(stream) from \(place): \(e.runsStarted - runs) new runs, \(truth.count) lines in the file, \(found.count) wrong looks \(found.first ?? "")")
                bad += found
            }
        }
        return bad
    }

    func testOtherFiles() throws {
        var bad: [String] = []
        bad += try goThrough(X5.fixture("bitmap-xsub.avi"), at: [0], "xsub")
        bad += try goThrough(X5.fixture("cc-c608.mov"), at: [0, 2], watch: 3, "c608")
        // Sound and lines, no picture; a picture every ten seconds and no sound; a picture every ten seconds with sound.
        let e = try lines("E", 40)
        let sound = scratch.appendingPathComponent("sound.mka"), slides = scratch.appendingPathComponent("slides.mkv"), talk = scratch.appendingPathComponent("talk.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=f=440:r=48000:d=40", "-i", e.path, "-map", "0:a", "-map", "1:s", "-max_interleave_delta", "0", "-c:a", "aac", "-c:s", "srt", "-y", sound.path])
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=1/5:duration=40", "-i", e.path, "-map", "0:v", "-map", "1:s", "-max_interleave_delta", "0", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:s", "srt", "-y", slides.path])
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=1/5:duration=40", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=40", "-i", e.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-max_interleave_delta", "0", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "srt", "-y", talk.path])
        bad += try goThrough(sound, at: [6, 20], "sound only")
        bad += try goThrough(slides, at: [6, 20], "slides")
        bad += try goThrough(talk, at: [6, 20], "slides with sound")
        bad.prefix(8).forEach { print("S206C FILE WRONG \($0)") }
        XCTAssertEqual(bad.count, 0)
    }

    /// Two broadcasts in one file, the second with another clock.
    func testAJoinedRecording() throws {
        let source = X5.fixture("bitmap-dvbsub.ts"), later = scratch.appendingPathComponent("later.ts"), url = scratch.appendingPathComponent("joined.ts")
        try X5.ffmpeg(["-i", source.path, "-map", "0", "-c", "copy", "-output_ts_offset", "500", "-y", later.path])
        try (try Data(contentsOf: source) + Data(contentsOf: later)).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        let whole = try Demuxer(url: url)
        whole.joinTimeline(readingThrough: true)
        let length = try XCTUnwrap(whole.joinedDuration)
        let e = try play(url)
        spin(3) { e.hasJoinedTimeline }
        let stream = try XCTUnwrap(e.info?.subtitleStreams.first?.index), truth = reference(url, stream)
        e.selectSubtitleTrack(nil); e.seek(to: length / 2 - 1); spin(5) { e.clockRate > 0 && e.currentTime > length / 2 - 0.9 }
        let runs = e.runsStarted
        e.selectSubtitleTrack("s:\(stream)"); spin(0.3)
        let bad = wrong(e, truth, for: 3, "joined")
        print("S206C JOINED: \(length) s, \(e.runsStarted - runs) new runs, \(truth.count) lines, \(bad.count) wrong \(bad.first ?? "")")
        XCTAssertEqual(bad, [])
    }

    /// A share that gives the second reader less than twice what the film needs, or less than the film itself: a picture may come late, but none
    /// stands there that is long over. (Pages that are cleared after 2.2 s, and pages that follow each other without a clear.)
    func testNoPictureStaysTooLongOnASlowDrive() throws {
        let cleared = try sup("c.sup", (1..<19).flatMap { [(Double($0 * 3), Page.new(width: 400 + $0 * 4)), (Double($0 * 3) + 2.2, .none)] })
        let follow = try sup("f.sup", (1..<28).map { (Double($0 * 2), Page.new(width: 400 + $0 * 4)) })
        for (name, pages, pause) in [("cleared", cleared, 7_000), ("follow", follow, 18_000)] as [(String, URL, UInt32)] {
            let url = scratch.appendingPathComponent("\(name).mkv")
            try X5.ffmpeg(video(60) + ["-i", pages.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:s", "copy"] + codec + ["-y", url.path])
            let e = try play(url), stream = try XCTUnwrap(e.info?.subtitleStreams.first?.index), truth = reference(url, stream)
            let main = e.demuxer
            e.selectSubtitleTrack(nil); e.seek(to: 22.3); spin(5) { e.clockRate > 0 && e.currentTime > 22.4 }
            Demuxer.beforeReadOf = { if $0 !== main { usleep(pause) } }
            e.selectSubtitleTrack("s:\(stream)")
            let bad = wrong(e, truth, for: 14, name).filter { !$0.contains(": [] instead") }
            Demuxer.beforeReadOf = nil
            print("S206C SLOW DRIVE \(name): \(bad.count) looks with a picture that does not belong there \(bad.prefix(2))")
            XCTAssertEqual(bad.count, 0, name)
            close(e)
        }
    }

    /// Jumps to a moment just before a page that follows another without a clear: the page before is gone when the next one comes, on a fast drive too.
    func testAJumpJustBeforeTheNextPage() throws {
        let url = scratch.appendingPathComponent("next.mkv")
        try X5.ffmpeg(video(60) + ["-i", try sup("n.sup", (1..<20).map { (Double($0 * 3), Page.new(width: 400 + $0 * 4)) }).path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:s", "copy"] + codec + ["-y", url.path])
        let e = try play(url), stream = try XCTUnwrap(e.info?.subtitleStreams.first?.index), truth = reference(url, stream)
        e.selectSubtitleTrack("s:\(stream)"); spin(0.5)
        var bad: [String] = []
        for i in 0..<30 {
            let to = Double(3 + (i * 7) % 16) * 3 - [0.05, 0.3, 0.6][i % 3]
            e.seek(to: to); spin(5) { e.clockRate > 0 && e.currentTime > to }
            spin(0.9)
            if let first = wrong(e, truth, for: 0.3, "jump to \(to)").first { bad.append(first) }
        }
        print("S206C NEXT PAGE: \(bad.count) of 30 jumps wrong \(bad.prefix(2))")
        XCTAssertEqual(bad.count, 0)
    }

    /// Two readers of one file hand over their pages in any order: the list must not depend on it.
    func testTheListDoesNotDependOnTheOrder() throws {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        func page(_ at: Double, _ x: Int) -> SubtitleCue {
            canvas.fill(CGRect(x: 0, y: 0, width: 1, height: 1))   // a picture of its own each time, as from two decoders
            return SubtitleCue(start: at, end: .infinity, text: nil, bitmaps: [.init(image: canvas.makeImage()!, rect: CGRect(x: x, y: 0, width: 2, height: 2))])
        }
        // 48 to 50.2, 51 to 54 (no clear), 54 to 56.2 by the second reader; 57 to 59.2 and 60 on by the run's own.
        let second = [page(48, 1), .clear(at: 50.2), page(51, 2), page(54, 3), .clear(at: 56.2)], own = [page(57, 4), .clear(at: 59.2), page(60, 5)]
        func spans(_ t: SubtitleTrack) -> [String] { t.all.map { "\($0.start)-\($0.end)" } }
        var wrong: [String] = []
        for mask in 0..<256 where mask.nonzeroBitCount == own.count {
            let track = SubtitleTrack()
            var a = second[...], b = own[...]
            for bit in 0..<8 { track.add([mask >> bit & 1 == 1 ? b.removeFirst() : a.removeFirst()]) }
            if spans(track) != ["48.0-50.2", "51.0-54.0", "54.0-56.2", "57.0-59.2", "60.0-inf"] { wrong.append("\(mask): \(spans(track))") }
        }
        // The same page read by both of them is there once.
        let twice = SubtitleTrack()
        twice.add([page(48, 1), .clear(at: 50.2)]); twice.add([page(48, 1)]); twice.add([.clear(at: 50.2), page(51, 2)]); twice.add([page(51, 2)])
        XCTAssertEqual(spans(twice), ["48.0-50.2", "51.0-inf"])
        print("S206C ORDER: \(wrong.count) of 56 orders wrong \(wrong.first ?? "")")
        XCTAssertEqual(wrong.count, 0)
    }

    // MARK: The window

    /// After a choice no line of the old one, and after a jump while playing no line of the place left, is seen in the window for even a moment.
    func testNoStrangeLineFlashesUp() throws {
        let url = scratch.appendingPathComponent("window.mkv")
        try X5.ffmpeg(video(60) + ["-i", try lines("E", 60).path, "-i", try lines("G", 60).path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map", "3:s", "-c:s", "srt"] + codec + ["-y", url.path])
        let s = W205.Stage(); stages.append(s)
        s.open(url, autoplay: true)
        let m = s.model, own = m.subtitleTracks.map(\.id)
        var chance = Chance(x: 77), strange: [String] = [], looks = 0, late: [Double] = []
        m.selectSubtitleTrack(own[0]); s.watch(0.5)
        // Jumps, one alone or two in the same moment, some while the sound takes long to come.
        for i in 0..<40 {
            var target = Double(chance.next(50)) + [0.1, 0.5, 0.8][chance.next(3)]
            if i % 4 == 3 { m.seek(to: target); s.watch([0, 0.02, 0.08][chance.next(3)]); target = Double(chance.next(50)) + 0.5 }
            HybridEngine.audioDecodeStall = i % 3 == 2 ? (at: target, seconds: 0.25) : nil
            m.seek(to: target)
            let asked = Date()
            var first: Double?
            s.watch(0.35 + Double(chance.next(3)) * 0.15) {
                let line = said(s), gone = Date().timeIntervalSince(asked)
                looks += 1
                guard !line.isEmpty else { return false }
                if first == nil { first = gone }
                guard let n = Int(line.dropFirst()), Double(n) + 0.95 > target - 0.05, Double(n) < target + gone + 0.05, line.first == "E" else { strange.append("\"\(line)\" \(W206.ms(gone)) after the jump to \(target)"); return false }
                return false
            }
            if let first { late.append(first) }
        }
        HybridEngine.audioDecodeStall = nil
        // Choices.
        for i in 0..<30 {
            m.seek(to: Double(5 + i)); s.watch(2) { s.engine!.clockRate > 0 }; s.watch(0.2 + Double(chance.next(5)) * 0.1)
            let to = i % 3 == 2 ? nil : own[(i + 1) % 2], letter: Character? = to.map { $0 == own[0] ? "E" : "G" }
            m.selectSubtitleTrack(to)
            s.watch(0.3) { looks += 1; if let f = said(s).first, f != letter { strange.append("\"\(said(s))\" after choosing \(letter.map(String.init) ?? "none")") }; return false }
        }
        late.sort()
        print("S206C WINDOW: \(looks) looks, strange lines: \(strange.count) \(strange.prefix(5)); the first line after a jump: \(late.isEmpty ? "-" : W206.ms(late[late.count / 2])) in the middle, \(W206.ms(late.last ?? 0)) at most")
        XCTAssertEqual(strange, [])
    }

    /// A choice inside an A-B loop, with another sound track after it, and then the next film in the same window.
    func testALoopAnotherSoundAndTheNextFilm() throws {
        func film(_ name: String, _ first: String, _ second: String) throws -> URL {
            let url = scratch.appendingPathComponent(name)
            try X5.ffmpeg(video(40) + ["-f", "lavfi", "-i", "sine=f=880:r=48000:d=40", "-i", try lines(first, 40).path, "-i", try lines(second, 40).path,
                                       "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s", "-map", "4:s", "-c:s", "srt"] + codec + ["-y", url.path])
            return url
        }
        let one = try film("one.mkv", "E", "G"), two = try film("two.mkv", "H", "K")
        let s = W205.Stage(); stages.append(s)
        s.open(one, autoplay: true)
        let m = s.model
        var own = m.subtitleTracks.map(\.id)
        func look(_ letter: String, _ seconds: Double, _ what: String) {
            var bad: [String] = [], looks = 0
            s.watch(seconds) {
                let now = m.engine!.currentTime, n = Int(now)
                guard s.engine!.clockRate > 0, now - Double(n) > 0.35, now - Double(n) < 0.7 else { return false }
                looks += 1
                if said(s) != "\(letter)\(n)" { bad.append("\"\(said(s))\" at \(now)") }
                return false
            }
            print("S206C AFTER \(what): \(looks) looks, \(bad.count) wrong \(bad.prefix(2))")
            XCTAssertGreaterThan(looks, 20, what)
            XCTAssertEqual(bad.count, 0, what)
        }
        m.selectSubtitleTrack(own[0])
        m.seek(to: 12); s.watch(3) { s.engine!.clockRate > 0 && m.engine!.currentTime > 12 }; m.setLoopStart()
        s.watch(4) { m.engine!.currentTime > 14.6 }; m.setLoopEnd()
        s.watch(2) { m.engine!.currentTime < 13 }; s.watch(0.4)
        let runs = s.engine!.runsStarted
        m.selectSubtitleTrack(own[1]); s.watch(0.3)
        XCTAssertEqual(s.engine!.runsStarted, runs)
        look("G", 6, "a choice in an A-B loop")
        XCTAssertGreaterThan(s.engine!.runsStarted, runs + 1, "it looped")
        m.selectSubtitleTrack(own[0]); m.selectAudioTrack(m.audioTracks[1].id); s.watch(1.2)
        look("E", 5, "another sound track in the same moment")
        m.selectSubtitleTrack(own[1])
        s.open(two, autoplay: true)
        own = m.subtitleTracks.map(\.id)
        m.selectSubtitleTrack(own[1]); s.watch(0.4)
        look("K", 3, "the next film")
    }

    /// The panel beside the picture and the size setting look at the new list.
    func testThePanelAndTheSizeFollow() throws {
        let url = try everyKind(40)
        let s = W205.Stage(); stages.append(s)
        s.open(url, autoplay: true)
        let m = s.model, own = m.subtitleTracks.map(\.id)
        m.selectSubtitleTrack(own[0]); m.showsTranscript = true; s.watch(1)
        for (i, letter) in [(1, "G"), (3, "-"), (0, "E"), (2, "A"), (4, "-"), (1, "G")] {
            m.selectSubtitleTrack(own[i]); s.watch(0.6)
            m.tickTranscript()
            if letter == "-" {
                XCTAssertNotNil(m.subtitleSizeUnavailableReason, "pictures \(i)")
                XCTAssertEqual(m.transcript.reason, .pictures)
                XCTAssertTrue(m.transcript.transcript.isEmpty)
            } else {
                XCTAssertNil(m.subtitleSizeUnavailableReason, letter)
                XCTAssertGreaterThan(m.transcript.transcript.lines.count, 1)
                XCTAssertEqual(m.transcript.transcript.lines.filter { !$0.text.hasPrefix(letter) }.count, 0, letter)
            }
        }
        m.selectSubtitleTrack(nil); s.watch(0.4); m.tickTranscript()
        XCTAssertTrue(m.transcript.transcript.isEmpty)
        XCTAssertEqual(m.activeCues.count, 0)
    }
}

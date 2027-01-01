import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import Reel

/// The independent check of lane SU210: edit lists of every shape against the system player, ordinary lines to the pixel, files that were read rightly before,
/// two tracks burned in together, and the chosen track after a change of engine.
@MainActor
final class HuntSU210CheckTests: XCTestCase {
    private var scratch = URL(fileURLWithPath: "/")
    override func setUpWithError() throws { scratch = try X5.scratch("su210check") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func say(_ text: String) { print("CHECK " + text) }
    private func file(_ name: String, _ text: String) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    // MARK: Edit lists

    struct Edit { var length: Double; var from: Double?; var rate: UInt64 = 0x10000 }

    /// Writes other edit lists into an MP4 whose "moov" is at its end. `edits` gets "vide", "soun", "sbtl" or "text" and gives nil to leave the track as it is.
    private func rewrite(_ film: URL, as name: String, wide: Bool = false, empty: Bool = false, edits: (String) -> [Edit]?) throws -> URL {
        let d = [UInt8](try Data(contentsOf: film))
        func number(_ b: ArraySlice<UInt8>, _ at: Int, _ n: Int) -> UInt64 { b[(b.startIndex + at)..<(b.startIndex + at + n)].reduce(0) { $0 << 8 | UInt64($1) } }
        func be(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> UInt64(8 * (n - 1 - $0))) } }
        func boxes(_ b: ArraySlice<UInt8>) -> [(kind: String, whole: ArraySlice<UInt8>, body: ArraySlice<UInt8>)] {
            var out: [(String, ArraySlice<UInt8>, ArraySlice<UInt8>)] = [], at = b.startIndex
            while at + 8 <= b.endIndex {
                let size = Int(number(b[at...], 0, 4)), kind = String(decoding: b[(at + 4)..<(at + 8)], as: UTF8.self)
                guard size >= 8, at + size <= b.endIndex else { break }
                out.append((kind, b[at..<(at + size)], b[(at + 8)..<(at + size)])); at += size
            }
            return out
        }
        func box(_ kind: String, _ body: [UInt8]) -> [UInt8] { be(UInt64(body.count + 8), 4) + Array(kind.utf8) + body }
        let top = boxes(d[...])
        XCTAssertEqual(top.last?.kind, "moov")
        let moov = try XCTUnwrap(top.last), inside = boxes(moov.body)
        let movieScale = Double(number(try XCTUnwrap(inside.first { $0.kind == "mvhd" }).body, 12, 4))
        var longest = 0.0, tracks: [[UInt8]] = []
        for track in inside where track.kind == "trak" {
            let parts = boxes(track.body), media = boxes(try XCTUnwrap(parts.first { $0.kind == "mdia" }).body)
            let handler = String(decoding: try XCTUnwrap(media.first { $0.kind == "hdlr" }).body.dropFirst(8).prefix(4), as: UTF8.self)
            let scale = Double(number(try XCTUnwrap(media.first { $0.kind == "mdhd" }).body, 12, 4))
            guard let list = edits(handler) else {
                tracks.append(Array(track.whole))
                longest = max(longest, Double(number(try XCTUnwrap(parts.first { $0.kind == "tkhd" }).body, 20, 4)) / movieScale); continue
            }
            let total = list.reduce(0) { $0 + $1.length }
            longest = max(longest, total)
            var body: [UInt8] = []
            for part in parts where part.kind != "edts" {
                if part.kind == "tkhd" {
                    var head = Array(part.whole)
                    head.replaceSubrange(28..<32, with: be(UInt64((total * movieScale).rounded()), 4))
                    body += head
                    let n = wide ? 8 : 4
                    let entries = list.flatMap { e in be(UInt64((e.length * movieScale).rounded()), n) + be(e.from.map { UInt64(($0 * scale).rounded()) } ?? .max, n) + be(e.rate, 4) }
                    body += box("edts", box("elst", [wide ? 1 : 0, 0, 0, 0] + be(empty ? 0 : UInt64(list.count), 4) + (empty ? [] : entries)))
                } else { body += Array(part.whole) }
            }
            tracks.append(box("trak", body))
        }
        var body: [UInt8] = [], n = 0
        for part in inside {
            switch part.kind {
            case "mvhd": var head = Array(part.whole); head.replaceSubrange(24..<28, with: be(UInt64((longest * movieScale).rounded()), 4)); body += head
            case "trak": body += tracks[n]; n += 1
            default: body += Array(part.whole)
            }
        }
        let url = scratch.appendingPathComponent(name)
        try Data(Array(d[..<moov.whole.startIndex]) + box("moov", body)).write(to: url)
        return url
    }

    private final class Listener: NSObject, AVPlayerItemLegibleOutputPushDelegate, @unchecked Sendable {
        var heard: [(time: Double, text: String)] = []
        func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString], nativeSampleBuffers: [Any], forItemTime itemTime: CMTime) {
            heard.append((itemTime.seconds, strings.map(\.string).joined(separator: "|")))
        }
    }

    /// What the system player shows from when on, by a player of its own.
    private func system(_ film: URL) async throws -> (events: [(time: Double, text: String)], length: Double) {
        let asset = AVURLAsset(url: film), item = AVPlayerItem(asset: asset), player = AVPlayer(playerItem: item), listener = Listener()
        player.isMuted = true
        let output = AVPlayerItemLegibleOutput()
        output.setDelegate(listener, queue: .main)
        output.suppressesPlayerRendering = true
        item.add(output)
        let group = try await asset.loadMediaSelectionGroup(for: .legible)
        let end = Date().addingTimeInterval(30)
        while item.status != .readyToPlay, item.status != .failed, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(item.status, .readyToPlay, film.lastPathComponent)
        if let group { item.select(group.options.first, in: group) }
        player.rate = 2
        let length = item.duration.seconds
        while player.currentTime().seconds < length - 0.05, player.rate > 0, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        player.pause()
        player.replaceCurrentItem(with: nil)
        return (listener.heard, length)
    }

    /// The moments (every 50 ms, not within 25 ms of a change) at which `cues` show something else than the system player.
    private func differences(_ cues: [SubtitleCue], _ truth: (events: [(time: Double, text: String)], length: Double), shift: Double = 0) -> (looks: Int, wrong: [String]) {
        var looks = 0, wrong: [String] = []
        let edges = truth.events.map(\.time) + cues.flatMap { [$0.start + shift, $0.end + shift] }
        for t in stride(from: 0.4, to: max(0.4, truth.length - 0.3), by: 0.05) where !edges.contains(where: { abs($0 - t) < 0.025 }) {
            looks += 1
            let theirs = truth.events.last { $0.time <= t }?.text ?? "", ours = cues.filter { $0.contains(t - shift) }.compactMap(\.text).joined(separator: "|")
            if theirs != ours { wrong.append(String(format: "%.2f system \"%@\" Reel \"%@\"", t, theirs, ours)) }
        }
        return (looks, wrong)
    }

    private static let lines: [(Double, Double, String)] = [(1, 2.5, "a"), (3, 4.8, "b"), (5.2, 5.9, "c"), (6, 9, "d long"), (9.5, 11, "e")]

    private func filmWithLines(_ name: String, _ video: [String] = ["-c:v", "libx264", "-preset", "ultrafast", "-g", "25"]) throws -> URL {
        let words = try file("lines.srt", SB209.srt(Self.lines)), url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=12", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=12", "-i", words.path, "-map", "0:v", "-map", "1:a", "-map", "2:s"]
                      + video + ["-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "mov_text", "-metadata:s:s:0", "language=eng", "-max_interleave_delta", "0", "-y", url.path])
        return url
    }

    /// Edit lists as films have them, and some that are rare: what Reel reads for a second track (both engines) and draws itself, against the system player.
    func testEditListsOfEveryShape() async throws {
        let plain = try filmWithLines("plain.mp4"), b = try filmWithLines("b.mp4", ["-c:v", "libx264", "-bf", "3", "-g", "50"])
        func text(_ list: [Edit]) -> (String) -> [Edit]? { { ["sbtl", "text", "subt"].contains($0) ? list : nil } }
        func all(_ list: [Edit]) -> (String) -> [Edit]? { { _ in list } }
        var films: [(String, URL)] = [("plain", plain), ("B pictures", b)]
        films.append(("text: 1.5 s of nothing first", try rewrite(plain, as: "t1.mp4", edits: text([.init(length: 1.5, from: nil), .init(length: 10, from: 0)]))))
        films.append(("text: from 3.5 (inside a line)", try rewrite(plain, as: "t2.mp4", edits: text([.init(length: 8, from: 3.5)]))))
        films.append(("text: nothing, a part, nothing, an earlier part", try rewrite(plain, as: "t3.mp4", edits: text([.init(length: 2, from: nil), .init(length: 3, from: 5.5), .init(length: 1, from: nil), .init(length: 4, from: 0.5)]))))
        films.append(("text: the same part twice", try rewrite(plain, as: "t4.mp4", edits: text([.init(length: 4, from: 1), .init(length: 4, from: 1)]))))
        films.append(("text: ends inside a line", try rewrite(plain, as: "t5.mp4", edits: text([.init(length: 7.5, from: 0)]))))
        films.append(("text: version 1", try rewrite(plain, as: "t6.mp4", wide: true, edits: text([.init(length: 1, from: nil), .init(length: 8, from: 2.2)]))))
        films.append(("text: other speed", try rewrite(plain, as: "t7.mp4", edits: text([.init(length: 5, from: 0, rate: 0x20000)]))))
        films.append(("text: a list without entries", try rewrite(plain, as: "t8.mp4", empty: true, edits: text([.init(length: 12, from: 0)]))))
        films.append(("all: a piece taken out of a long line", try rewrite(plain, as: "a1.mp4", edits: all([.init(length: 7, from: 0), .init(length: 3, from: 8)]))))
        films.append(("all: two parts", try rewrite(plain, as: "a2.mp4", edits: all([.init(length: 4, from: 0), .init(length: 5, from: 7)]))))
        films.append(("all: from 2", try rewrite(b, as: "a3.mp4", edits: all([.init(length: 9, from: 2)]))))
        func made(_ what: String, _ args: [String]) throws {
            let url = scratch.appendingPathComponent("m\(films.count).\(what.contains("MOV") ? "mov" : "mp4")")
            try X5.ffmpeg(args + ["-y", url.path]); films.append((what, url))
        }
        try made("cut with B pictures, copied", ["-ss", "2.35", "-i", b.path, "-map", "0", "-c", "copy"])
        try made("cut MOV, copied", ["-ss", "3.6", "-i", b.path, "-map", "0", "-c", "copy"])
        try made("cut, fragments", ["-ss", "2.35", "-i", b.path, "-map", "0", "-c", "copy", "-movflags", "frag_keyframe+delay_moov"])
        try made("cut, fragments, empty start", ["-ss", "2.35", "-i", b.path, "-map", "0", "-c", "copy", "-movflags", "frag_keyframe+empty_moov+default_base_moof"])
        try made("later and cut", ["-ss", "2.35", "-i", b.path, "-map", "0", "-c", "copy", "-output_ts_offset", "2"])
        // (Apple's own cut, nothing is encoded.)
        for (name, type) in [("apple.mp4", AVFileType.mp4), ("apple.mov", .mov)] {
            let export = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: b), presetName: AVAssetExportPresetPassthrough))
            export.timeRange = CMTimeRange(start: CMTime(seconds: 2.2, preferredTimescale: 600), end: CMTime(seconds: 9.4, preferredTimescale: 600))
            let url = scratch.appendingPathComponent(name)
            do { try await export.export(to: url, as: type) } catch { say("no \(name): \(error.localizedDescription)"); continue }
            films.append(("cut by Apple, \(name)", url))
        }
        for (what, film) in films {
            let truth = try await system(film)
            let demuxer = try Demuxer(url: film)
            guard let stream = demuxer.info.subtitleStreams.first?.index else { say("\(what): no text track"); continue }
            let canPlace = SubtitleFile.canPlaceLines(film, streamIndex: stream, interrupt: IOInterruptToken())
            let native = try SubtitleFile.$systemClock.withValue(true) { try SubtitleFile.loadEmbedded(of: film, streamIndex: stream) }
            let extended = try SubtitleFile.loadEmbedded(of: film, streamIndex: stream)
            let one = differences(native, truth), two = differences(extended, truth, shift: demuxer.startOffsetSeconds)
            say(String(format: "%@: drawn by %@, %.1f s, clock %.3f, second track native %d of %d wrong, extended %d of %d wrong  %@", what, canPlace ? "Reel" : "the system", truth.length, demuxer.startOffsetSeconds,
                       one.wrong.count, one.looks, two.wrong.count, two.looks, one.wrong.first ?? two.wrong.first ?? ""))
            XCTAssertGreaterThan(one.looks, 30, what)
            guard canPlace else { continue }
            // (One part from the start: FFmpeg's times are right, and only the last line stands until its own end.)
            guard what != "text: ends inside a line" else { continue }
            XCTAssertEqual(one.wrong.count, 0, "\(what), native: \(one.wrong.prefix(3))")
            XCTAssertEqual(two.wrong.count, 0, "\(what), extended: \(two.wrong.prefix(3))")
        }
    }

    /// The film's own text in the extended engine, and burned in, of a cut film (the system player is right in both versions).
    func testTheFirstTrackOfACutFilmInTheExtendedEngine() throws {
        let b = try filmWithLines("b.mp4", ["-c:v", "libx264", "-bf", "3", "-g", "50"]), cut = scratch.appendingPathComponent("cut.mp4")
        try X5.ffmpeg(["-ss", "2.9", "-i", b.path, "-map", "0", "-c", "copy", "-y", cut.path])
        let demuxer = try Demuxer(url: cut), stream = try XCTUnwrap(demuxer.info.subtitleStreams.first).index
        let room = SB209.Room(.extended)
        defer { room.end() }
        var heard: (events: [(time: Double, text: String)], length: Double)?
        Task { heard = try? await system(cut) }
        XCTAssertTrue(room.wait(30) { heard != nil })
        let truth = try XCTUnwrap(heard)
        room.open(cut)
        say("extended: \(room.model.status), engine \(room.model.engineKind), tracks \(room.model.embeddedSubtitleTracks.map(\.title))")
        room.model.selectSubtitleTrack(room.model.embeddedSubtitleTracks.first?.id)
        var wrong = 0, looks = 0, example = ""
        for t in stride(from: 0.5, to: 7.5, by: 0.5) {
            room.model.seek(to: t)
            _ = room.wait(1.2) { false }
            let at = (room.model.engine?.currentTime ?? 0) + demuxer.startOffsetSeconds
            let theirs = truth.events.last { $0.time <= at }?.text ?? "", ours = room.model.activeCues.compactMap(\.text).joined(separator: "|")
            looks += 1
            say(String(format: "  asked %.1f, at %.2f: system \"%@\" Reel \"%@\"", t, at, theirs, ours))
            if theirs != ours { wrong += 1; example = String(format: "%.2f system \"%@\" Reel \"%@\"", at, theirs, ours) }
        }
        say("first track in the extended engine, cut film: \(wrong) of \(looks) looks wrong \(example)")
        let burner = try SubtitleBurner.load(url: cut, streamIndex: stream, style: ConvertSubtitleStyle(), interrupt: IOInterruptToken())
        var burned = 0, all = 0
        for t in stride(from: 0.5, to: 7.5, by: 0.1) {
            all += 1
            if (burner.overlay(at: t, size: CGSize(width: 320, height: 180)) != nil) != !(truth.events.last { $0.time <= t }?.text ?? "").isEmpty { burned += 1 }
        }
        say("burned in, cut film: \(burned) of \(all) moments with a line where there is none or the other way round")
        XCTAssertLessThanOrEqual(burned, 2, "burned in")
    }

    /// How long the lines of a long film take, without and with the look at the edit list.
    func testTheTimeTheLinesTake() throws {
        let words = try file("many.srt", SB209.srt((0..<6000).map { (Double($0) * 1.2, Double($0) * 1.2 + 1, "line \($0)") })), film = scratch.appendingPathComponent("long.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "color=size=64x36:rate=25:duration=7200", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=7200", "-i", words.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "libx264", "-preset", "ultrafast", "-g", "50", "-c:a", "aac", "-b:a", "32k", "-c:s", "mov_text", "-y", film.path])
        let stream = try XCTUnwrap(Demuxer(url: film).info.subtitleStreams.first).index
        for round in 0..<3 {
            let a = Date(); _ = SubtitleFile.canPlaceLines(film, streamIndex: stream, interrupt: IOInterruptToken())
            let b = Date(); let cues = try SubtitleFile.loadEmbedded(of: film, streamIndex: stream, onlyFromZero: true)
            let c = Date()
            say(String(format: "two hours, %d lines, round %d: look %.3f s, read %.3f s", cues.count, round, b.timeIntervalSince(a), c.timeIntervalSince(b)))
        }
    }

    // MARK: Files that were read rightly before

    private let usual = "1\n00:00:01,000 --> 00:00:02,000\nHello.\n\n2\n00:00:03,000 --> 00:00:04,000\nIt was\n1984.\n\n3\n00:00:05,000 --> 00:00:06,000\nGood night.\n"

    /// FFmpeg takes a number with something behind it for the number of a line ("1." or "1:").
    func testNumbersWithSomethingBehindThemDoNotReachThePicture() throws {
        let right = try SubtitleFile.load(file("right.srt", usual)).map(\.text)
        for mark in [".", ":", ")", " #"] {
            let text = usual.replacingOccurrences(of: "(?m)^([1-3])$", with: "$1\(mark)", options: .regularExpression)
            XCTAssertEqual(try SubtitleFile.load(file("marked.srt", text)).map(\.text), right, "numbers like \"1\(mark)\"")
        }
    }

    func testANumberThatIsSaidStaysInAFileWithoutNumbers() throws {
        let bare = "00:00:01,000 --> 00:00:02,000\nTen.\n\n00:00:03,000 --> 00:00:04,000\n9\n\n00:00:05,000 --> 00:00:06,000\nIn the year\n1984\n\n00:00:07,000 --> 00:00:08,000\nlast\n"
        XCTAssertEqual(try SubtitleFile.load(file("bare.srt", bare)).map(\.text), ["Ten.", "9", "In the year\n1984", "last"])
        // With text before the first number, and numbers.
        XCTAssertEqual(try SubtitleFile.load(file("head.srt", "By somebody\n\n1\n00:00:01,000 --> 00:00:02,000\n9\n\n2\n00:00:03,000 --> 00:00:04,000\n8\n")).map(\.text), ["9", "8"])
    }

    func testMPL2FromPoland() throws {
        let text = "[10][20]Zażółć gęślą jaźń, proszę pana|Dziękuję\n[30][45]/To już wszystko, niestety.\n[50][60]Chodźmy stąd, już późno\n"
        for (name, encoding) in [("cp1250", String.Encoding.windowsCP1250), ("utf8", .utf8), ("utf16", .utf16)] {
            for ext in ["sub", "txt"] {
                let url = scratch.appendingPathComponent("pl-\(name).\(ext)")
                try XCTUnwrap(text.data(using: encoding)).write(to: url)
                let cues = (try? SubtitleFile.loadDetailed(url, languages: ["pl"]).cues) ?? []
                say("MPL2 \(name) .\(ext): \(cues.map { $0.text ?? "-" })")
                XCTAssertEqual(cues.first?.text, "Zażółć gęślą jaźń, proszę pana\nDziękuję", "\(name) \(ext)")
                XCTAssertTrue(MediaTypes.isSubtitle(url), "\(name) \(ext)")
            }
        }
    }

    /// The panel takes every text file now: what does one that holds no subtitles say?
    func testATextFileWithoutSubtitlesSaysSo() throws {
        let film = try SB209.film(scratch, "a.mp4", seconds: 4), room = SB209.Room()
        defer { room.end() }
        XCTAssertTrue(room.open(film))
        for (name, text) in [("notes.txt", "Notes about the film.\nNothing else.\n"), ("list.txt", "1\n2\n3\n"), ("srt.txt", usual)] {
            room.model.loadSubtitleFile(try file(name, text))
            var said = ""
            _ = room.wait(4) { if let t = room.model.hud?.text { said = t }; return !said.isEmpty }
            say("\(name): \(said); tracks \(room.model.externalSubtitles.map(\.name)), lines \(room.model.externalSubtitles.last?.track.count ?? -1)")
            _ = room.wait(1.5)
        }
    }

    func testSAMIInKorean() throws {
        let sami = "<SAMI>\n<HEAD>\n<STYLE TYPE=\"text/css\">\n<!--\nP { margin-left: 8pt; }\n.KRCC { Name: 한국어; lang: ko-KR; SAMIType: CC; }\n.ENCC { Name: English; lang: en-US; SAMIType: CC; }\n-->\n</STYLE>\n</HEAD>\n<BODY>\n<SYNC Start=1000><P Class=KRCC>안녕하세요 여러분 반갑습니다\n<SYNC Start=1000><P Class=ENCC>Hello everybody\n<SYNC Start=2000><P Class=KRCC>&nbsp;\n<SYNC Start=2000><P Class=ENCC>&nbsp;\n<SYNC Start=3000><P Class=KRCC>오늘은 날씨가 좋습니다<br>그렇죠\n<SYNC Start=3000><P Class=ENCC>Nice weather<br>is it not\n<SYNC Start=4000><P Class=KRCC>&nbsp;\n<SYNC Start=4000><P Class=ENCC>&nbsp;\n</BODY>\n</SAMI>\n"
        let korean = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosKorean.rawValue)))
        let film = try SB209.film(scratch, "Film.mp4", seconds: 6), url = scratch.appendingPathComponent("Film.smi")
        try XCTUnwrap(sami.data(using: korean)).write(to: url)
        for (wanted, first) in [("en", "Hello everybody"), ("ko", "안녕하세요 여러분 반갑습니다"), ("fr", "안녕하세요 여러분 반갑습니다"), ("off", "")] {
            let room = SB209.Room { $0.preferredSubtitleLanguage = wanted }
            defer { room.end() }
            XCTAssertTrue(room.open(film))
            XCTAssertTrue(room.wait(6) { room.model.externalSubtitles.count == 2 }, wanted)
            _ = room.wait(0.5)
            room.model.seek(to: 1.5); _ = room.wait(0.6)
            say("SAMI beside the film, \(wanted): \(room.model.externalSubtitles.map(\.name)), shown \(room.model.activeCues.map { $0.text ?? "-" })")
            XCTAssertEqual(room.model.activeCues.compactMap(\.text).joined(), first, wanted)
            guard wanted == "en" else { continue }
            // Another encoding and back: still English.
            room.model.setTextEncoding(.utf8); _ = room.wait(1)
            room.model.setTextEncoding(nil); _ = room.wait(1)
            say("after the encoding menu: \(room.model.activeCues.map { $0.text ?? "-" })")
            XCTAssertEqual(room.model.activeCues.compactMap(\.text).joined(), first, "after the encoding menu")
            // The other one as the second track.
            if let other = room.model.externalSubtitles.first(where: { $0.id != room.model.activeExternalSubtitleID }) {
                room.model.selectSecondSubtitleTrack("ext:" + other.id)
                XCTAssertTrue(room.wait(4) { !room.model.secondCues.isEmpty })
                XCTAssertEqual(room.model.secondCues.compactMap(\.text).joined(), "안녕하세요 여러분 반갑습니다")
            }
        }
    }

    // MARK: Places

    private func line(_ text: String, _ place: SubtitlePlace = .bottom) -> SubtitleCue {
        var cue = SubtitleCue(start: 0, end: 9, text: text)
        cue.place = place
        return cue
    }

    private func bitmap(_ overlay: SubtitleOverlay, _ size: CGSize) throws -> NSBitmapImageRep {
        let view = NSHostingView(rootView: overlay.frame(width: size.width, height: size.height).background(Color.black))
        view.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// Rows (top to bottom) in which the two pictures differ.
    private func different(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> [Int] {
        guard let p = a.bitmapData, let q = b.bitmapData, a.bytesPerRow == b.bytesPerRow, a.pixelsHigh == b.pixelsHigh else { return [-1] }
        return (0..<a.pixelsHigh).filter { memcmp(p + $0 * a.bytesPerRow, q + $0 * b.bytesPerRow, a.bytesPerRow) != 0 }
    }

    private func edges(_ rep: NSBitmapImageRep, _ rows: ClosedRange<Int>) -> (Int, Int) {
        var x0 = Int.max, x1 = -1
        for y in rows { for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.brightnessComponent ?? 0) > 0.02 { x0 = min(x0, x); x1 = max(x1, x) } }
        return (x0, x1)
    }

    /// With a line at the top or in the middle beside it, the ordinary line and the second track stand where they stand without it, to the pixel.
    func testALineElsewhereMovesNobody() throws {
        var style = SubtitleStyle(); style.background = .box
        let long = "A rather long line of dialogue that has to be wrapped into two rows because it is wider than the picture allows"
        for (size, rect) in [(CGSize(width: 960, height: 540), CGRect(x: 0, y: 0, width: 960, height: 540)), (CGSize(width: 1280, height: 720), CGRect(x: 0, y: 92.2, width: 1280, height: 535.6)),
                             (CGSize(width: 853, height: 481), CGRect(x: 0, y: 0.6, width: 853, height: 479.8)), (CGSize(width: 1000, height: 540), CGRect(x: 140, y: 0, width: 720, height: 540)),
                             (CGSize(width: 481, height: 271), CGRect(x: 0, y: 0, width: 481, height: 271))] {
            for (bar, trailing, leading) in [(CGFloat(0), CGFloat(0), CGFloat(0)), (100, 0, 0), (0, 181, 0), (100, 0, 163)] { for words in ["Short", long] { for upper in [SubtitlePlace.top, .middle] {
                let second = SecondSubtitleLayout.Placement(mode: .top, topPadding: 44, leadingInset: leading, trailingInset: trailing)
                func overlay(_ cues: [SubtitleCue], _ second2: [SubtitleCue] = []) -> SubtitleOverlay {
                    SubtitleOverlay(cues: cues, videoRect: rect, scale: 1, bottomInset: bar, trailingInset: trailing, leadingInset: leading, style: style, secondaryCues: second2,
                                    secondaryPlacement: second2.isEmpty ? .init(mode: .hidden) : second, secondaryStyle: style, secondaryFontSize: 15)
                }
                let what = "\(size) bar \(bar) insets \(leading) \(trailing) \(upper) \(words.prefix(5))"
                let none = try bitmap(overlay([]), size), alone = try bitmap(overlay([line(words)]), size), up = try bitmap(overlay([line("UP", upper)]), size)
                let both = try bitmap(overlay([line("UP", upper), line(words)]), size)
                let own = different(none, alone)
                guard let first = own.first, let last = own.last else { XCTFail("nothing drawn \(what)"); continue }
                let moved = different(alone, both).filter { $0 >= first && $0 <= last }
                if !moved.isEmpty { say("moved: \(what), rows \(moved.count) of \(last - first + 1), own \(first)-\(last), up \(different(none, up).first ?? -1)-\(different(none, up).last ?? -1)") }
                XCTAssertTrue(moved.isEmpty || size.height < 300, what)
                let two = try bitmap(overlay([line(words)], [line("Zweite Spur")]), size), three = try bitmap(overlay([line("UP", upper), line(words)], [line("Zweite Spur")]), size)
                let secondRows = different(alone, two)
                if let a = secondRows.first, let z = secondRows.last {
                    let shifted = different(two, three).filter { $0 >= a && $0 <= z }
                    if !shifted.isEmpty { say("second track moved: \(what), rows \(shifted.count) of \(z - a + 1), \(size.width / CGFloat(two.pixelsWide)) points a pixel, left and right edge \(edges(two, a...z)) then \(edges(three, a...z))") }
                    let was = edges(two, a...z), now = edges(three, a...z)
                    XCTAssertTrue(shifted.isEmpty || size.height < 300 || (abs(was.0 - now.0) <= 1 && abs(was.1 - now.1) <= 1), "second track, \(what)")
                }
            } } }
        }
    }

    /// A line at the top beside the statistics panel: readable and inside the window at every width.
    func testALineAtTheTopWithStatisticsOpen() throws {
        let film = try SB209.film(scratch, "a.mp4", seconds: 6, size: "640x360")
        _ = try file("a.srt", "1\n00:00:00,000 --> 00:00:05,000\n{\\an8}The name of this street is written below here\n")
        let old = Preferences.shared.subtitleTextColor
        Preferences.shared.subtitleTextColor = .green
        defer { Preferences.shared.subtitleTextColor = old }
        let room = SB209.Room(size: CGSize(width: 640, height: 392))
        defer { room.end() }
        XCTAssertTrue(room.open(film))
        room.model.seek(to: 2)
        XCTAssertTrue(room.wait(8) { room.model.activeCues.count == 1 })
        for statistics in [false, true] { for width in [480.0, 560, 640, 800, 960] {
            room.model.showsStatistics = statistics
            room.resize(CGSize(width: width, height: (width * 9 / 16).rounded() + 32))
            _ = room.wait(0.8)
            guard let drawn = room.drawn() else { XCTFail("no picture"); continue }
            let green = drawn.area { r, g, b, a in g > 200 && r < 180 && b < 180 && a > 200 }
            say("statistics \(statistics ? "open" : "closed"), window \(Int(width)) wide (\(SB209.text(CGRect(origin: .zero, size: drawn.points)))): letters \(SB209.text(green))")
            drawn.save("check-statistics-\(statistics)-\(Int(width))")
            XCTAssertNotNil(green)
            XCTAssertLessThan(green?.maxX ?? 9999, CGFloat(width) - 2, "cut off at the right, \(statistics) \(width)")
            XCTAssertLessThan(green?.height ?? 9999, CGFloat(width) * 9 / 16 * 0.45, "a column instead of a line, \(statistics) \(width)")
        } }
    }

    /// The list at the right in a window that has no room for lines beside it: a line for the top must not lie on the list.
    func testALineAtTheTopWithTheListOpen() throws {
        let film = try SB209.film(scratch, "a.mp4", seconds: 6, size: "640x360")
        _ = try file("a.srt", "1\n00:00:00,000 --> 00:00:05,000\n{\\an8}The name of this street is written below here\n")
        let old = Preferences.shared.subtitleTextColor
        Preferences.shared.subtitleTextColor = .green
        defer { Preferences.shared.subtitleTextColor = old }
        let room = SB209.Room(size: CGSize(width: 640, height: 392))
        defer { room.end() }
        XCTAssertTrue(room.open(film))
        room.model.seek(to: 2)
        XCTAssertTrue(room.wait(8) { room.model.activeCues.count == 1 })
        room.model.listPanel.isShown = true
        for (width, height) in [(480.0, 302.0), (480, 640), (560, 700), (640, 392), (640, 800), (960, 572)] {
            room.resize(CGSize(width: width, height: height))
            _ = room.wait(0.8)
            guard let drawn = room.drawn() else { XCTFail("no picture"); continue }
            let green = drawn.area { r, g, b, a in g > 200 && r < 180 && b < 180 && a > 200 }
            let panel = PlayerLayout.panelFrame(in: CGSize(width: width, height: height), bottomPadding: 138, panel: room.model.panelSpec)
            say("list open, window \(Int(width)) x \(Int(height)): letters \(SB209.text(green)), list \(SB209.text(panel))")
            drawn.save("check-list-\(Int(width))-\(Int(height))")
            XCTAssertNotNil(green)
            if let green { XCTAssertFalse(green.minY < panel.maxY && green.minY > panel.minY - 20 && green.maxX > panel.minX + 2, "on the list, \(width) x \(height)") }
        }
    }

    private func rows(_ burner: BurnInSource, _ size: CGSize) throws -> ClosedRange<Int>? {
        guard let image = burner.overlay(at: 1, size: size) else { return nil }
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(CIContext().createCGImage(image, from: CGRect(origin: .zero, size: size))))
        let inked = (0..<rep.pixelsHigh).filter { y in stride(from: 0, to: rep.pixelsWide, by: 2).contains { (rep.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.2 } }
        guard let a = inked.first, let z = inked.last else { return nil }
        return a...z
    }

    /// A GIF and a stream draw the chosen track and the second one (0.84 of the height): a line at the top must not lie on the second track's.
    func testAGIFWithTwoTracksHasThemUnderEachOther() throws {
        let one = try file("one.srt", "1\n00:00:00,500 --> 00:00:01,500\n{\\an8}up here\n\n2\n00:00:02,500 --> 00:00:03,500\n{\\an8}up here\n")
        let two = try file("two.srt", "1\n00:00:00,500 --> 00:00:01,500\nzweite Spur\n\n2\n00:00:04,500 --> 00:00:05,500\nzweite Spur\n")
        let film = scratch.appendingPathComponent("two.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "color=c=black:size=640x360:rate=25:duration=6", "-i", one.path, "-i", two.path, "-map", "0:v", "-map", "1:s", "-map", "2:s", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:s", "srt", "-y", film.path])
        var options = GifExporter.Options()
        options.width = 640; options.frameRate = 10; options.start = 0; options.end = 6
        options.burnStreams = try Demuxer(url: film).info.subtitleStreams.map(\.index)
        options.subtitleStyle.background = .none
        let gif = try GifExporter(source: film, destination: scratch.appendingPathComponent("two.gif"), options: options).run().url
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(gif as CFURL, nil))
        func rows(_ seconds: Double) throws -> [Int] {
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, Int(seconds * 10), nil)))
            return (0..<rep.pixelsHigh).filter { y in (0..<rep.pixelsWide).contains { (rep.colorAt(x: $0, y: y)?.brightnessComponent ?? 0) > 0.5 } }
        }
        let first = try rows(3), second = try rows(5), both = try rows(1)
        say("GIF: first track's line \(first.first ?? -1)-\(first.last ?? -1), second track's \(second.first ?? -1)-\(second.last ?? -1), both \(both.count) rows of \(first.count) + \(second.count)")
        XCTAssertFalse(first.isEmpty || second.isEmpty)
        XCTAssertTrue(Set(first).isDisjoint(with: second), "they lie on each other")
    }

    /// The ordinary lines set as high as Settings allows, and a line in the middle: the player pushes the middle one up, and the burner?
    func testBurnedInTheMiddleAndTheOrdinaryLineDoNotCoverEachOther() throws {
        let size = CGSize(width: 1280, height: 720)
        for margin in [0.08, 0.3, 0.4] { for words in ["down here", "down here\nin two rows"] {
            var style = ConvertSubtitleStyle(); style.bottomMargin = margin
            let middle = try XCTUnwrap(rows(SubtitleBurner(cues: [line("in the middle", .middle)], style: style, startOffset: 0), size))
            let low = try XCTUnwrap(rows(SubtitleBurner(cues: [line(words)], style: style, startOffset: 0), size))
            let both = try XCTUnwrap(rows(SubtitleBurner(cues: [line("in the middle", .middle), line(words)], style: style, startOffset: 0), size))
            say("burned, margin \(margin): middle \(middle), ordinary \(low), both \(both)")
            XCTAssertGreaterThanOrEqual(both.count, middle.count + low.count, "they cover each other at \(margin)")
        } }
    }

    /// A GIF of a film that was cut without converting has its lines where the film has them.
    func testAGIFOfACutFilmHasItsLinesAtTheRightTimes() throws {
        let words = try file("lines.srt", SB209.srt(Self.lines)), whole = scratch.appendingPathComponent("whole.mp4"), cut = scratch.appendingPathComponent("cut.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "color=c=black:size=320x180:rate=25:duration=12", "-i", words.path, "-map", "0:v", "-map", "1:s", "-c:v", "libx264", "-bf", "3", "-g", "50", "-pix_fmt", "yuv420p", "-c:s", "mov_text", "-y", whole.path])
        try X5.ffmpeg(["-ss", "2.9", "-i", whole.path, "-map", "0", "-c", "copy", "-y", cut.path])
        var heard: (events: [(time: Double, text: String)], length: Double)?
        Task { heard = try? await system(cut) }
        let end = Date().addingTimeInterval(30)
        while heard == nil, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        let truth = try XCTUnwrap(heard)
        var options = GifExporter.Options()
        options.width = 320; options.frameRate = 10; options.start = 0; options.end = 8
        options.burnStreams = try Demuxer(url: cut).info.subtitleStreams.map(\.index)
        let gif = try GifExporter(source: cut, destination: scratch.appendingPathComponent("cut.gif"), options: options).run().url
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(gif as CFURL, nil))
        var wrong: [Double] = [], looks = 0, lit = 0
        for n in 4..<min(78, CGImageSourceGetCount(source)) {
            let t = Double(n) / 10
            guard !truth.events.contains(where: { abs($0.time - t) < 0.15 }) else { continue }
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, n, nil)))
            let isThere = (90..<rep.pixelsHigh).contains { y in (0..<rep.pixelsWide).contains { (rep.colorAt(x: $0, y: y)?.brightnessComponent ?? 0) > 0.5 } }
            looks += 1; lit += isThere ? 1 : 0
            if isThere != !(truth.events.last { $0.time <= t }?.text ?? "").isEmpty { wrong.append(t) }
        }
        say("GIF of a cut film: \(wrong.count) of \(looks) pictures wrong \(wrong.prefix(4)), \(lit) with a line")
        XCTAssertGreaterThan(looks, 40)
        XCTAssertGreaterThan(lit, 10)
        XCTAssertTrue(wrong.isEmpty, "\(wrong)")
    }

    // MARK: The same track after a change of engine

    /// A film whose first picture comes later than its clock, with a second track on, when the engine changes.
    func testTheSecondTrackAfterAChangeOfEngine() throws {
        let plain = try SB209.film(scratch, "two.mp4", seconds: 12, subtitles: [.init("one", "eng"), .init("two", "ger")]), late = scratch.appendingPathComponent("late.mp4")
        try X5.ffmpeg(["-i", plain.path, "-map", "0", "-c", "copy", "-output_ts_offset", "1.5", "-y", late.path])
        let clock = try Demuxer(url: late).startOffsetSeconds, room = SB209.Room()
        defer { room.end() }
        XCTAssertTrue(room.open(late))
        XCTAssertTrue(room.wait(8) { room.model.embeddedSubtitleTracks.count >= 2 })
        room.model.selectSubtitleTrack(room.model.embeddedSubtitleTracks[0].id); room.model.selectSecondSubtitleTrack(room.model.embeddedSubtitleTracks[1].id)
        _ = room.wait(1)
        func look(_ t: Double) -> String { room.model.seek(to: t); _ = room.wait(1.2); return String(format: "%.2f: first %@, second %@", room.model.engine?.currentTime ?? -1, "\(room.model.activeCues.compactMap(\.text))", "\(room.model.secondCues.compactMap(\.text))") }
        say("clock \(clock), system player: \(look(6.9)), \(look(8.9))")
        room.model.switchToExtendedEngineForPicture()
        XCTAssertTrue(room.wait(10) { room.model.engineKind == .extended && room.model.status == .ready })
        _ = room.wait(1)
        let after = look(5.4)
        say("extended engine: \(after), \(look(7.4)), second track \(room.model.second.menuID ?? "none")")
        XCTAssertTrue(after.contains("one 5") && after.contains("two 5"), after)
    }

    func testEveryTrackStaysItselfAfterAChangeOfEngine() throws {
        struct Kind { var name: String; var text: [SB209.Inside]; var sound: [(language: String, title: String)] }
        let kinds = [
            Kind(name: "twins", text: [.init("x0", "eng"), .init("x1", "eng"), .init("x2", "eng")], sound: [("eng", ""), ("eng", ""), ("eng", "")]),
            Kind(name: "unnamed", text: [.init("x0", "und"), .init("x1", "und")], sound: [("und", ""), ("und", "")]),
            Kind(name: "titles", text: [.init("x0", "eng", "Signs"), .init("x1", "eng", "Dialogue"), .init("x2", "ger", "Dialog")], sound: [("eng", "Film"), ("eng", "Commentary"), ("ger", "Deutsch")]),
            Kind(name: "mixed", text: [.init("x0", "chi", "Traditional"), .init("x1", "chi", "Simplified"), .init("x2", "por")], sound: [("chi", ""), ("und", ""), ("chi", "")]),
        ]
        for kind in kinds {
            let film = try SB209.film(scratch, "\(kind.name).mp4", seconds: 12, subtitles: kind.text, audio: kind.sound)
            for pick in kind.text.indices {
                let room = SB209.Room()
                defer { room.end() }
                XCTAssertTrue(room.open(film))
                XCTAssertEqual(room.model.engineKind, .native)
                XCTAssertTrue(room.wait(8) { room.model.embeddedSubtitleTracks.count >= kind.text.count && room.model.audioTracks.count == kind.sound.count }, "\(kind.name) \(room.model.embeddedSubtitleTracks.map(\.title)) \(room.model.audioTracks.map(\.title))")
                room.model.selectSubtitleTrack(room.model.embeddedSubtitleTracks[pick].id)
                room.model.selectAudioTrack(room.model.audioTracks[pick].id)
                _ = room.wait(0.3)
                let before = (room.model.embeddedSubtitleTracks[pick].title, room.model.audioTracks[pick].title)
                room.model.switchToExtendedEngineForPicture()
                XCTAssertTrue(room.wait(10) { room.model.engineKind == .extended && room.model.status == .ready && room.model.audioTracks.count == kind.sound.count })
                _ = room.wait(0.5)
                let text = room.model.embeddedSubtitleTracks.firstIndex { $0.id == room.model.selectedEmbeddedSubtitleID }, sound = room.model.audioTracks.firstIndex { $0.id == room.model.selectedAudioTrackID }
                say("\(kind.name) \(pick): \(before) -> text \(text ?? -1), sound \(sound ?? -1) \(text == nil ? "" : room.model.embeddedSubtitleTracks[text!].title)")
                XCTAssertEqual(text, pick, "\(kind.name): subtitle")
                XCTAssertEqual(sound, pick, "\(kind.name): sound")
            }
        }
    }
}

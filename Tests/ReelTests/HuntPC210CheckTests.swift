import AppKit
import CFFmpeg
import XCTest
@testable import Reel

/// The check of PC210: what the cures must not do to other films.
@MainActor
final class HuntPC210CheckTests: XCTestCase {
    private static let x264 = ["-c:v", "libx264", "-preset", "veryfast", "-crf", "12", "-pix_fmt", "yuv420p"]
    private static let fields = x264 + ["-flags", "+ildct+ilme", "-x264-params", "tff=1"]

    private func settled(_ room: U206Room, _ seconds: Double = 0.4) {
        room.watch(seconds)
        room.watch(5) { !(room.hybrid?.isSeekWaitingForItsPicture ?? false) }
        room.watch(0.1)
    }

    private func film(_ name: String, _ args: [String]) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = PC210.folder.appendingPathComponent("check-" + name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try X5.ffmpeg(args + ["-y", url.path])
        return PC210.aged(url)
    }

    private func moving(_ rate: String, _ then: String = "format=yuv420p", size: String = "1280x720", seconds: Int = 4) -> [String] {
        ["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=\(rate):duration=\(seconds)", "-vf", "scroll=horizontal=0.006:vertical=0.004," + then]
    }

    /// A camera or a broadcaster writes 25 whole pictures a second as fields: taken apart they come out softer and 50 a second. Only real fields go to Reel's own player.
    func testWholePicturesMarkedAsFieldsStayWhole() throws {
        let prores = ["-c:v", "prores_ks", "-profile:v", "1", "-flags", "+ildct+ilme", "-field_order", "tt"]
        let films: [(String, URL, EngineKind)] = [
            ("25 pictures a second in fields", try film("whole.mp4", moving("25") + Self.fields), .native),
            ("29.97 in fields, 12 s", try film("whole-long.mp4", moving("30000/1001", seconds: 12) + Self.fields), .native),
            ("marked by the encoder only", try film("marked.mp4", moving("25") + Self.x264 + ["-x264-params", "fake-interlaced=1:tff=1:pic-struct=1"]), .native),
            ("ProRes", try film("whole.mov", moving("25", "setfield=tff") + prores), .native),
            ("nothing moves", try film("still.mp4", ["-f", "lavfi", "-i", "smptebars=size=1280x720:rate=25:duration=3", "-vf", "format=yuv420p"] + Self.fields), .native),
            ("real fields", try film("real.mp4", moving("50", "format=yuv420p,tinterlace=interleave_top") + Self.fields), .extended),
            ("real fields after 4 s of a still", try film("real-late.mp4", ["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=50:duration=16", "-vf", "loop=loop=200:size=1:start=0,scroll=horizontal=0.006,loop=loop=200:size=1:start=0,format=yuv420p,tinterlace=interleave_top"] + Self.fields), .extended),
            ("real fields, bottom first", try film("real-bff.mp4", moving("60000/1001", "format=yuv420p,tinterlace=interleave_bottom") + Self.x264 + ["-flags", "+ildct+ilme", "-x264-params", "bff=1"]), .extended),
            ("real fields, ProRes", try film("real.mov", moving("50", "tinterlace=interleave_top,setfield=tff") + prores), .extended),
        ]
        for (name, url, wanted) in films {
            let hint = try MediaProbe.probe(url).primaryVideo?.fieldOrderHint
            XCTAssertNotNil(hint, name); XCTAssertNotEqual(hint, "progressive", "\(name): the film must be marked for this test to say anything")
            let room = U206Room(.automatic), began = CACurrentMediaTime()
            PC210.open(url, room)
            let took = CACurrentMediaTime() - began
            XCTAssertEqual(room.model.engineKind, wanted, name)
            PC210.say("CHECK \(name): \(room.model.engineKind.map { "\($0)" } ?? "-"), open after \(String(format: "%.2f", took)) s")
            room.end()
        }
    }

    /// A film of a server that the system's player reads stays with it: Reel's own player would load it in another way, with other waits.
    func testAMarkedFilmFromAServerStaysWithTheSystem() throws {
        let data = try Data(contentsOf: try film("real.mp4", moving("50", "format=yuv420p,tinterlace=interleave_top") + Self.fields))
        let server = try StubServer()
        server.route("/film.mp4") { request, conn in
            let parts = (request.headers["range"] ?? "bytes=0-").dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
            let from = min(parts.first.flatMap { $0 } ?? 0, data.count - 1), to = min(parts.count > 1 ? (parts[1] ?? data.count - 1) : data.count - 1, data.count - 1)
            let head = "Content-Type: video/mp4\r\nAccept-Ranges: bytes\r\nContent-Length: \(to - from + 1)\r\nConnection: close\r\n"
            conn.send((request.headers["range"] == nil ? "HTTP/1.1 200 OK\r\n" : "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(from)-\(to)/\(data.count)\r\n") + head + "\r\n")
            if request.method != "HEAD" { conn.send(data.subdata(in: from..<(to + 1))) }
            conn.close()
        }
        let address = server.base("/film.mp4"), room = U206Room(.automatic)
        defer { room.end() }
        room.model.open(address, playlist: .explicit([address]), autoplay: false)
        room.watch(20) { room.model.status == .ready }
        XCTAssertEqual(room.model.status, .ready)
        XCTAssertEqual(room.model.engineKind, .native)
    }

    /// 4:3, 16:9 and 4:3 again, filled: after a jump back inside the last part its pictures are not drawn in the shape of the part before.
    func testAJumpBackInsideAPartKeepsItsShape() throws {
        let url = try PC210.joined("check-joined", [("720x576", "4/3"), ("720x576", "16/9"), ("720x576", "4/3")], Self.x264, seconds: 8)
        let room = U206Room(.automatic)
        defer { room.end() }
        PC210.open(url, room, at: 1)
        settled(room)
        room.model.setFramingMode(.fill)
        for t in [12.0, 20, 18] { room.model.seek(to: t); settled(room, 0.5) }
        let p = try XCTUnwrap(PC210.place(room)).whole
        XCTAssertEqual(p.width / p.height, 4.0 / 3, accuracy: 0.01, "at 18 s, in the last part")
    }

    /// The ten whole pictures of a 4K film are counted beside the main thread: the window goes on answering.
    func testTheWindowAnswersWhileTheBarsAreSought() throws {
        let url = try film("bars4k.mkv", ["-f", "lavfi", "-i", "testsrc2=size=3840x1608:rate=5:duration=8", "-vf", "pad=3840:2160:0:276:black", "-c:v", "libx264", "-preset", "ultrafast", "-crf", "16", "-pix_fmt", "yuv420p"])
        let room = U206Room(.automatic)
        defer { room.end() }
        PC210.open(url, room)
        settled(room, 1)
        var gaps: [Double] = [], last = CACurrentMediaTime()
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in let now = CACurrentMediaTime(); gaps.append(now - last); last = now }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        room.model.setCrop(.blackBars)
        room.watch(60) { room.model.barDetection != .working && room.model.barDetection != .idle }
        let r = try XCTUnwrap(room.model.look.geometry.crop.detected, "\(room.model.barDetection)")
        XCTAssertEqual(r.y * 2160, 276, accuracy: 1.01); XCTAssertEqual(r.height * 2160, 1608, accuracy: 2.01)
        let long = gaps.sorted(by: >).prefix(10)
        PC210.say("CHECK main thread gaps: \(long.map { String(format: "%.0f", $0 * 1000) }.joined(separator: " ")) ms")
        XCTAssertLessThan(gaps.filter { $0 > 0.3 }.count, 4, "long waits of the main thread, one for each picture it counts by itself: \(Array(long))")
    }

    /// Dark first rows, letters in the bar, a logo over the edge: never more than the one row into the picture, and never a bar left where there is a clear edge.
    func testTheBarsNeverTakeMoreThanARow() throws {
        func scope(_ before: String, _ after: String) -> [String] {
            ["-f", "lavfi", "-i", "testsrc2=size=1280x536:rate=5:duration=12", "-vf", before + "pad=1280:720:0:92:black" + after, "-c:v", "libx264", "-preset", "ultrafast", "-crf", "16", "-pix_fmt", "yuv420p"]
        }
        for (name, args) in [("dark first rows", scope("drawbox=x=0:y=0:w=1280:h=10:color=0x0a0a0a:t=fill,", "")), ("letters in the bar", scope("", ",drawbox=x=400:y=652:w=420:h=24:color=white:t=fill:enable='lt(mod(t,5),2)'")), ("a logo over the edge", scope("", ",drawbox=x=1130:y=66:w=90:h=40:color=white:t=fill"))] {
            let room = U206Room(.automatic)
            PC210.open(try film("edge-\(name.filter(\.isLetter)).mkv", args), room)
            room.model.setCrop(.blackBars)
            room.watch(40) { room.model.barDetection != .working && room.model.barDetection != .idle }
            // (Not being sure, and leaving the picture alone, is a right answer too.)
            guard let r = room.model.look.geometry.crop.detected else { PC210.say("CHECK bars, \(name): \(room.model.barDetection)"); XCTAssertTrue(name.hasPrefix("letters"), name); room.end(); continue }
            for (side, into) in [("top", r.y * 720 - 92), ("bottom", (1 - r.y - r.height) * 720 - 92)] {
                XCTAssertLessThanOrEqual(into, 1.01, "\(name), \(side): rows of picture cut")
                XCTAssertGreaterThanOrEqual(into, -12, "\(name), \(side): rows of black left")
            }
            room.end()
        }
    }

    /// An HDR film that names its curve and colors but not the matrix looks as the same film that names all three.
    func testAnHDRFilmWithoutAMatrixLooksLikeItself() throws {
        for trc in ["smpte2084", "arib-std-b67"] {
            let named = try PC210.film(.init(name: "check-\(trc)", matrix: .m2020, depth: 10, trc: trc, encoder: PC210.x265))
            let bare = try film("bare-\(trc).mkv", ["-i", named.path, "-c", "copy", "-bsf:v", "hevc_metadata=matrix_coefficients=2", "-colorspace", "unknown"])
            func look(_ url: URL) throws -> PC210.Colors {
                let o = try MediaProbe.open(url, interrupt: IOInterruptToken()), v = try XCTUnwrap(o.info.primaryVideo), d = o.demuxer
                d.setActiveStreams([v.index])
                let decoder = try VideoDecoder(parameters: d.codecParameters(v.index), timeBase: d.timeBase(v.index), frameRate: 10, startOffsetSeconds: d.startOffsetSeconds, hardware: true, containerColor: v.hdr)
                while case .packet(let p) = d.readPacket() {
                    guard p.streamIndex == v.index else { continue }
                    _ = decoder.send(p)
                    if case .frame(let out) = decoder.receive() { return try PC210.draw(try XCTUnwrap(CMSampleBufferGetImageBuffer(out.sampleBuffer))) }
                }
                throw CancellationError()
            }
            let a = PC210.apart(try look(bare), try look(named))
            XCTAssertLessThanOrEqual(Double(a.0), 3, "\(trc): \(a)")
        }
    }
}

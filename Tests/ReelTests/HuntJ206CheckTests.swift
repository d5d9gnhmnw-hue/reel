import AVFoundation
import CFFmpeg
import XCTest
@testable import Reel

/// The check of lane J206: films the left-out pictures and the sound that is not waited for could hurt. Every film is made here.
@MainActor
final class HuntJ206CheckTests: XCTestCase {
    private var scratch: URL!
    private var server: Server?
    private var stages: [W205.Stage] = []
    override func setUpWithError() throws { scratch = try X5.scratch("j206c") }
    override func tearDownWithError() throws {
        stages.forEach { $0.close() }; stages = []
        server?.stop(); server = nil
        try? FileManager.default.removeItem(at: scratch)
    }

    /// A film on 127.0.0.1 that comes at `rate` bytes a second on every connection.
    final class Server: @unchecked Sendable {
        private let stub: StubServer
        let url: URL
        init(_ film: URL, rate: Double, type: String, knownLength: Bool = true) throws {
            stub = try StubServer()
            url = stub.base("/\(film.lastPathComponent)")
            let data = try Data(contentsOf: film)
            stub.route("/") { request, connection in
                let from = knownLength ? min(request.headers["range"].flatMap { Int($0.dropFirst(6).prefix { $0.isNumber }) } ?? 0, data.count - 1) : 0
                connection.send(knownLength
                    ? "HTTP/1.1 206 Partial Content\r\nContent-Type: \(type)\r\nAccept-Ranges: bytes\r\nContent-Length: \(data.count - from)\r\nContent-Range: bytes \(from)-\(data.count - 1)/\(data.count)\r\nConnection: close\r\n\r\n"
                    : "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nConnection: close\r\n\r\n")
                let began = Date()
                var at = from
                while at < data.count {
                    let due = from + Int(Date().timeIntervalSince(began) * rate) + 16 << 10
                    guard at < min(due, data.count) else { Thread.sleep(forTimeInterval: 0.002); continue }
                    let next = min(data.count, due, at + 8 << 10)
                    guard connection.send(data[at..<next]) else { break }
                    at = next
                }
                connection.close()
            }
        }
        func stop() { stub.stop() }
    }

    private static let numbered = "format=yuv420p,geq=lum='if(lt(Y,40),if(bitand(N,pow(2,floor(X/32))),220,30),p(X,Y))':cb='if(lt(Y,20),128,p(X,Y))':cr='if(lt(Y,20),128,p(X,Y))'"

    private func refreshed() throws -> URL {
        let url = scratch.appendingPathComponent("refreshed.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=40", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=40", "-map", "0:v", "-map", "1:a", "-c:a", "aac", "-vf", Self.numbered,
                       "-c:v", "libx264", "-preset", "veryfast", "-g", "100", "-x264-params", "intra-refresh=1:bframes=3", "-pix_fmt", "yuv420p", "-y", url.path])
        return url
    }

    /// H.264 that is refreshed bit by bit (no key pictures behind the first one): a picture left out made libavcodec's threads forget how soon the film is whole again,
    /// and the first picture after the jump was one from up to four seconds later.
    func testAJumpInAFilmRefreshedBitByBitShowsItsPicture() throws {
        let url = try refreshed()
        let s = W205.Stage(); stages.append(s)
        s.open(url, autoplay: false)
        var off: [String] = []
        for place in [19.39, 28.06, 18.81, 26.69, 15.2, 30.9, 23.58] {   // places where 2.0.5 shows the right picture
            s.model.seek(to: place)
            let wanted = Int((place * 25).rounded(.down))
            s.watch(2) { s.shown == wanted }
            s.watch(0.2)
            if s.shown != wanted { off.append("\(place): \(s.shown ?? -1) for \(wanted)") }
        }
        print("CHECK a film refreshed bit by bit: \(off.count) of 7 places wrong: \(off.joined(separator: "; "))")
        XCTAssertEqual(off, [])
    }

    /// H.264 in open groups, decoded by the chip: after a jump it must not show a picture of another place. Not a fault of lane J206 (it is there with the lane's
    /// changes off as well); part C of REVIEWS/J206-cure.diff cures it.
    func testAJumpInAFilmInOpenGroupsShowsItsPicture() throws {
        let url = scratch.appendingPathComponent("open.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=40", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=40", "-map", "0:v", "-map", "1:a", "-c:a", "aac", "-vf", Self.numbered,
                       "-c:v", "libx264", "-preset", "veryfast", "-g", "50", "-x264-params", "open-gop=1:bframes=3", "-pix_fmt", "yuv420p", "-y", url.path])
        let s = W205.Stage(); stages.append(s)
        s.open(url, autoplay: false)
        let dice = K6.Dice(5)
        var off: [String] = []
        for _ in 0..<40 {
            let place = 0.5 + Double(dice.next(100_000)) / 100_000 * 36.5, wanted = Int((place * 25).rounded(.down))
            s.model.seek(to: place)
            s.watch(1.5) { s.shown == wanted }
            s.watch(0.15)
            if s.shown != wanted { off.append(String(format: "%.2f: %d for %d", place, s.shown ?? -1, wanted)) }
        }
        print("CHECK a film in open groups: \(off.count) of 40 places wrong: \(off.joined(separator: "; "))")
        XCTAssertEqual(off, [])
    }

    /// One damaged time on the key picture a jump begins with, hours too late: every picture behind it is "shown before it". Only the few an open group can have
    /// are left out, not the rest of the film.
    func testADamagedTimeOnTheKeyPictureOfAnOpenGroupDoesNotKeepTheFilmAway() throws {
        let url = scratch.appendingPathComponent("late.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=20", "-c:v", "libx264", "-preset", "veryfast", "-g", "50",
                       "-x264-params", "open-gop=1:bframes=3", "-pix_fmt", "yuv420p", "-y", url.path])
        for hoursLate in [Int64(0), 10] {
            let demuxer = try Demuxer(url: url), index = try XCTUnwrap(demuxer.info.primaryVideo?.index)
            let decoder = try VideoDecoder(parameters: demuxer.codecParameters(index), timeBase: demuxer.timeBase(index), frameRate: 25, startOffsetSeconds: demuxer.startOffsetSeconds, hardware: true)
            demuxer.setActiveStreams([index])
            try demuxer.seek(to: 10.5)
            var sent = 0, came = 0
            while sent < 120, case .packet(let packet) = demuxer.readPacket() {
                if sent == 0 {
                    XCTAssertTrue(packet.isKeyframe)
                    packet.pointer.pointee.pts += hoursLate * 3_600_000   // (Matroska counts in milliseconds)
                }
                sent += 1
                var result = decoder.send(packet)
                while true {
                    if case .frame = decoder.receive() { came += 1; continue }
                    guard result == REEL_AVERROR_EAGAIN else { break }
                    result = decoder.send(packet)
                }
            }
            print("CHECK the key picture's time \(hoursLate) h late: \(came) pictures of \(sent) packets")
            XCTAssertGreaterThan(came, 60, "\(hoursLate) h late")
        }
    }

    /// Sound that lies seconds behind its picture in the file (a recorded broadcast) and comes from a server: it is waited for before the film goes on, not after.
    func testABroadcastFromAServerDoesNotStandAgainRightAfterAJump() throws {
        for (late, rate) in [(1.0, 1.5), (2.5, 3)] {
            let film = try C7.broadcast(late: late), size = try XCTUnwrap(film.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            server?.stop()
            let from = try Server(film, rate: Double(size) / 60 * rate, type: "video/mp2t")
            server = from
            let e = try HybridEngine(url: from.url, options: EngineOptions())
            defer { e.shutdown() }
            e.volume = 0
            e.load(); e.play()
            C7.spin(20) { e.clockRate > 0 && e.currentTime > 0.3 }
            var again = 0, words: [String] = []
            for place in [20.1, 30.05, 40.3, 15.2] {
                let began = Date(), waits = e.sourceWaits.count
                e.seek(to: place)
                C7.spin(8) { e.clockRate > 0 && e.currentTime > place + 0.02 && e.currentTime < place + 2 }
                let first = Date().timeIntervalSince(began)
                C7.spin(2.5)
                again += e.sourceWaits.count - waits
                words.append(String(format: "%.2f after %.2f s, stood again %d times", place, first, e.sourceWaits.count - waits))
            }
            print("CHECK sound \(late) s behind, server at \(rate) times the film: \(words.joined(separator: "; "))")
            XCTAssertEqual(again, 0, "sound \(late) s behind its picture")
        }
    }
}

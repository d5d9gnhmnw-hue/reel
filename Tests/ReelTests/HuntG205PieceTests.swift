import CFFmpeg
import XCTest
@testable import Reel

/// 2.0.5: where the pieces of a stream meet. The muxer puts the first picture of a piece where the one before it ends by its stated length.
/// No video hardware: one stored picture is written again and again at the times each test asks for.
final class HuntG205PieceTests: XCTestCase {
    private struct Sample { var time: Double; var key = false; var length = 0.033 }

    /// Writes `pictures` (and sound every 20 ms from the first picture on, if asked for) and reads the stream back: the times of the pictures and of the sound,
    /// and the lengths in the list.
    private func stream(_ pictures: [Sample], sound: Bool = false, exactTimes: Bool = false) throws -> (pictures: [Double], sound: [Double], listed: [Double]) {
        let source = try Demuxer(url: X5.fixture("pattern-h264-aac.mp4"))
        let info = source.info
        let videoIn = try XCTUnwrap(info.primaryVideo).index
        let audioIn = try XCTUnwrap(info.audioStreams.first).index
        var picture: Packet?, noise: Packet?
        while picture == nil || noise == nil, case .packet(let p) = source.readPacket() {
            if p.streamIndex == videoIn, picture == nil { picture = p }
            if p.streamIndex == audioIn, noise == nil { noise = p }
        }
        let store = StreamStore()
        let writer = try FragmentWriter(store: store, target: 2, exactTimes: exactTimes)
        let ms = AVRational(num: 1, den: 1000)
        let videoOut = try writer.addCopiedStream(parameters: source.context.pointee.streams[videoIn]!.pointee.codecpar, timeBase: ms)
        let audioOut = sound ? try writer.addCopiedStream(parameters: source.context.pointee.streams[audioIn]!.pointee.codecpar, timeBase: ms) : nil
        try writer.begin()
        func write(_ packet: Packet?, _ index: Int, at time: Double, length: Double, key: Bool) throws {
            var copy = av_packet_clone(try XCTUnwrap(packet).pointer)
            defer { av_packet_free(&copy) }
            let p = try XCTUnwrap(copy)
            p.pointee.pts = Int64((time * 1000).rounded()); p.pointee.dts = p.pointee.pts
            p.pointee.duration = Int64((length * 1000).rounded())
            p.pointee.flags = key ? AV_PKT_FLAG_KEY : 0
            try writer.write(p, outputIndex: index, timeBase: ms)
        }
        var nextSound = pictures.first?.time ?? 0
        for one in pictures {
            while let audioOut, nextSound < one.time { try write(noise, audioOut, at: nextSound, length: 0.02, key: true); nextSound += 0.02 }
            try write(picture, videoOut, at: one.time, length: one.length, key: one.key)
        }
        writer.finish()
        var file = try XCTUnwrap(store.initializationData)
        for i in 0..<store.segmentCount { file.append(try XCTUnwrap(store.segment(i))) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("g205-\(UUID().uuidString).mp4")
        try file.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let made = try Demuxer(url: url)
        var seen: [Double] = [], heard: [Double] = []
        let first = try XCTUnwrap(made.info.primaryVideo).index
        while case .packet(let p) = made.readPacket() {
            guard let t = FFmpeg.seconds(p.pointer.pointee.pts, made.timeBase(p.streamIndex)) else { continue }
            if p.streamIndex == first { seen.append(t) } else { heard.append(t) }
        }
        let listed = try XCTUnwrap(store.playlist()).components(separatedBy: "\n").filter { $0.hasPrefix("#EXTINF:") }.compactMap { Double($0.dropFirst(8).dropLast()) }
        return (seen, heard, listed)
    }

    private func check(_ made: [Double], against asked: [Sample], file: StaticString = #filePath, line: UInt = #line) {
        guard made.count == asked.count, let start = made.first, let from = asked.first?.time else { return XCTFail("\(made.count) pictures of \(asked.count)", file: file, line: line) }
        for (n, (a, b)) in zip(made, asked).enumerated() { XCTAssertEqual(a - start, b.time - from, accuracy: 0.002, "picture \(n)", file: file, line: line) }
    }

    /// A screen that stands still: three pictures a second, each stated as a thirtieth of a second long.
    func testPicturesFarApartKeepTheirTimesWhereAPieceBegins() throws {
        let asked = (0..<24).map { Sample(time: 1 + Double($0) * 0.317, key: $0 % 8 == 0) }
        let made = try stream(asked)
        XCTAssertEqual(made.listed.count, 3)
        check(made.pictures, against: asked)
    }

    /// The window begins to move just as a piece is due: pictures come much closer together than their stated length.
    func testPicturesCloseTogetherKeepTheirTimesWhereAPieceBegins() throws {
        var asked = (0..<8).map { Sample(time: 1 + Double($0) * 0.317, key: $0 == 0) }
        let last = asked[7].time
        asked += [Sample(time: last + 0.001, key: true), Sample(time: last + 0.002), Sample(time: last + 0.009), Sample(time: last + 0.017), Sample(time: last + 0.033), Sample(time: last + 0.05)]
        let made = try stream(asked)
        XCTAssertEqual(made.listed.count, 2)
        check(made.pictures, against: asked)
    }

    /// Sound beside the pictures stays where it is, and every sound of a piece is in it.
    func testSoundKeepsItsTimesBesidePicturesFarApart() throws {
        let asked = (0..<24).map { Sample(time: 1 + Double($0) * 0.317, key: $0 % 8 == 0) }
        let made = try stream(asked, sound: true)
        check(made.pictures, against: asked)
        XCTAssertGreaterThan(made.sound.count, 350)
        for (a, b) in zip(made.sound, made.sound.dropFirst()) { XCTAssertEqual(b - a, 0.02, accuracy: 0.002) }
        XCTAssertEqual(try XCTUnwrap(made.sound.first), try XCTUnwrap(made.pictures.first), accuracy: 0.002)
    }

    /// A file whose pictures state no length or a wrong one, on the way to a TV.
    func testAFilesPicturesKeepTheirTimesWhateverLengthTheyState() throws {
        for length in [0, 0.01, 0.5] {
            let asked = (0..<150).map { Sample(time: 1 + Double($0) * 0.04, key: $0 % 60 == 0, length: length) }
            let made = try stream(asked, exactTimes: true)
            XCTAssertEqual(made.listed.count, 3)
            check(made.pictures, against: asked)
        }
    }

    /// The last picture is held back until the end is known, and is not lost there. A stream of one picture has it too.
    func testTheLastPictureIsInTheStream() throws {
        for count in [1, 2, 9] {
            let asked = (0..<count).map { Sample(time: 1 + Double($0) * 0.317, key: $0 % 8 == 0) }
            let made = try stream(asked)
            check(made.pictures, against: asked)
            let shown = (asked.last?.time ?? 0) + 0.033 - 1
            XCTAssertEqual(made.listed.reduce(0, +), max(shown, 0.04), accuracy: 0.01)
        }
    }
}

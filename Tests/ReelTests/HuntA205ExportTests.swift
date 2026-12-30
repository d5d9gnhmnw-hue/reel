import AVFoundation
import XCTest
@testable import Reel

/// Lane A205 (from the hunt H205): files whose pictures come unevenly (a screen recording sends one only when something changed). What stands still at the start, in the middle or at the
/// end of a chosen range must be as long in what Reel makes of it. No hardware encoder: the re-encoding tests put libx264 into the finished plan.
final class HuntA205ExportTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("a205export") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    // MARK: Sources: ten pictures a second from 0 to 2 s, a still from 1.9 to 8.0 s, ten a second from 8 to 10 s, a still from 9.9 to 15.0 s.

    private static let pick = "select='lt(t,2)+gte(t,8)'"
    private static let lastStands = "setts=duration='if(gte(PTS*TB,9.85),5.1/TB,DURATION)'"

    private func screen(_ name: String, codec: [String] = ["-c:v", "libx264", "-bf", "0", "-g", "10"], sound: Bool = false, lastStands: Bool = true) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=10"] + (sound ? ["-f", "lavfi", "-i", "sine=d=15", "-c:a", "aac"] : [])
                      + ["-vf", Self.pick, "-fps_mode", "vfr"] + codec + ["-pix_fmt", "yuv420p"] + (lastStands ? ["-bsf:v", Self.lastStands] : []) + ["-y", url.path])
        return url
    }

    /// Time and length of every picture packet, in seconds.
    private func pictures(_ url: URL) throws -> [(time: Double, length: Double)] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        p.arguments = ["-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time,duration_time", "-of", "csv=p=0", url.path]
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text.split(separator: "\n").map { line in
            let f = line.split(separator: ",").map { Double($0) ?? .nan }
            return (f.first ?? .nan, f.count > 1 ? f[1] : 0)
        }.sorted { $0.0 < $1.0 }
    }

    // MARK: GIF

    private func gif(_ source: URL, _ from: Double, _ to: Double, label: String) throws -> (length: Double, count: Int) {
        let out = scratch.appendingPathComponent("\(label).gif")
        var o = GifExporter.Options()
        o.width = 320; o.frameRate = 10; o.start = from; o.end = to
        let result = try GifExporter(source: source, destination: out, options: o).run()
        let all = try pictures(out)
        let length = (all.last.map { $0.time + $0.length } ?? 0) - (all.first?.time ?? 0)
        print(String(format: "A205 gif %@ %.1f-%.1f s: asked %.1f s, got %.2f s, %d pictures (written %d)", label, from, to, to - from, length, all.count, result.frames))
        return (length, all.count)
    }

    func testAGifIsAsLongAsTheRange() throws {
        let source = try screen("screen.mp4")
        for (n, range) in [(0.0, 2.0), (1.0, 7.0), (4.0, 9.0), (3.0, 6.0), (9.0, 14.0), (11.0, 14.0)].enumerated() {
            do {
                let made = try gif(source, range.0, range.1, label: "g\(n)")
                XCTAssertEqual(made.length, range.1 - range.0, accuracy: 0.21, "range \(range)")
            } catch { print("A205 gif range \(range): \(error.localizedDescription)"); XCTFail("range \(range): \(error.localizedDescription)") }
        }
    }

    func testAGifOfAFileWithSoundIsAsLongAsTheRange() throws {
        let source = try screen("sound.mp4", sound: true, lastStands: false)
        for (n, range) in [(1.0, 7.0), (4.0, 9.0), (3.0, 6.0), (9.0, 14.0)].enumerated() {
            do {
                let made = try gif(source, range.0, range.1, label: "s\(n)")
                XCTAssertEqual(made.length, range.1 - range.0, accuracy: 0.21, "range \(range)")
            } catch { print("A205 gif with sound range \(range): \(error.localizedDescription)"); XCTFail("range \(range): \(error.localizedDescription)") }
        }
    }

    /// Reel's own recording of a still screen: a picture a second.
    func testAGifOfReelsOwnRecordingIsAsLongAsTheRange() throws {
        let url = scratch.appendingPathComponent("own.mov")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=1:duration=12", "-c:v", "libx264", "-bf", "0", "-pix_fmt", "yuv420p", "-y", url.path])
        for (n, range) in [(2.1, 6.9), (3.0, 5.0)].enumerated() {
            let made = try gif(url, range.0, range.1, label: "o\(n)")
            XCTAssertEqual(made.length, range.1 - range.0, accuracy: 0.21, "range \(range)")
        }
    }

    // MARK: Convert and Export Clip

    private func convert(_ source: URL, from: Double?, to: Double?, copy: Bool, container: OutputContainer = .mp4, label: String) throws -> (start: Double, end: Double, format: Double, failed: [String], count: Int) {
        let out = scratch.appendingPathComponent("\(label).\(container == .matroska ? "mkv" : "mp4")")
        var r = ConvertRequest(source: source, destination: out, preset: copy ? .keepQuality : .appleHEVC)
        r.container = container
        r.from = from; r.to = to; r.isClip = from != nil || to != nil
        let info = try MediaProbe.probe(source)
        var plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
        if !copy {
            for i in plan.tracks.indices {
                if case .encodeVideo(var v) = plan.tracks[i].action { v.encoder = "libx264"; v.tenBit = false; plan.tracks[i].action = .encodeVideo(v) }
            }
        }
        let converter = MediaConverter(request: r, info: info, plan: plan)
        converter.storesInShownOrderForTests = true
        let result = try converter.run()
        let failed = ConvertVerify.verify(plan: plan, source: info, request: r, output: result.url, measuredSeconds: result.mediaSeconds)
            .filter { !$0.passed && $0.name != "Picture codec" && $0.name != "HEVC tag" }.map { "\($0.name): \($0.detail)" }
        let all = try pictures(out)
        let start = all.first?.time ?? .nan, end = all.map { $0.time + $0.length }.max() ?? .nan
        let length = try MediaProbe.probe(out).duration
        print(String(format: "A205 %@ %@: asked %.2f s, first picture at %.2f s, last picture ends at %.2f s, file states %.2f s, %d pictures, checks failed: %@", copy ? "copy" : "encode", label,
                     (to ?? info.duration) - (from ?? 0), start, end, length, all.count, failed.description))
        return (start, end, length, failed, all.count)
    }

    func testAWholeRecordingKeepsItsLengthWhenConverted() throws {
        let made = try convert(try screen("whole.mov", codec: ["-c:v", "ffv1"]), from: nil, to: nil, copy: false, label: "whole")
        XCTAssertEqual(made.format, 15, accuracy: 0.11)
        XCTAssertEqual(made.failed, [])
    }

    func testAWholeRecordingKeepsItsLengthWhenCopied() throws {
        let source = try screen("wholecopy.mp4")
        for container in [OutputContainer.mp4, .matroska] {
            let made = try convert(source, from: nil, to: nil, copy: true, container: container, label: "wholecopy-\(container)")
            XCTAssertEqual(made.format, 15, accuracy: 0.11)
            XCTAssertEqual(made.failed, [])
        }
    }

    /// (With B pictures a packet's stored length is the step between decode times, so the end is the file's stated length and what the system's player shows.)
    func testAnEncodedClipBeginsAndEndsWithTheStillPicture() async throws {
        let source = try screen("clip.mov", codec: ["-c:v", "ffv1"])
        for (n, range) in [(4.0, 9.0), (1.0, 7.0), (3.0, 6.0), (9.0, 14.0), (11.0, 14.0)].enumerated() {
            do {
                let made = try convert(source, from: range.0, to: range.1, copy: false, label: "clip\(n)")
                XCTAssertEqual(made.start, 0, accuracy: 0.11, "range \(range): the clip begins without a picture")
                XCTAssertEqual(made.format, range.1 - range.0, accuracy: 0.11, "range \(range)")
                XCTAssertEqual(made.failed, [], "range \(range)")
                let shown = try await seen(scratch.appendingPathComponent("clip\(n).mp4"), at: [0.05, (range.1 - range.0) / 2, range.1 - range.0 - 0.2])
                print("A205 clip \(range): \(shown)")
                XCTAssertFalse(shown.contains("NO PICTURE"), shown)
            } catch { print("A205 encode clip \(range): \(error.localizedDescription)"); XCTFail("range \(range): \(error.localizedDescription)") }
        }
    }

    func testACopiedClipEndsWhereItWasCut() throws {
        let source = try screen("clipcopy.mp4")
        for (n, range) in [(0.0, 4.0), (0.0, 9.0), (8.0, 11.0)].enumerated() {
            let made = try convert(source, from: range.0 > 0 ? range.0 : nil, to: range.1, copy: true, label: "clipcopy\(n)")
            XCTAssertEqual(made.end, range.1 - range.0, accuracy: 0.11, "range \(range)")
            XCTAssertEqual(made.failed, [], "range \(range)")
        }
    }

    // MARK: What a person gets

    /// The clip in the system's player: its length, and whether there is a picture at the times given.
    private func seen(_ url: URL, at places: [Double]) async throws -> String {
        let asset = AVURLAsset(url: url)
        let length = try await asset.load(.duration).seconds
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var out = String(format: "system player: %.2f s", length)
        for t in places {
            if let made = try? await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)) { out += String(format: ", at %.1f the picture of %.2f", t, made.actualTime.seconds) }
            else { out += String(format: ", at %.1f NO PICTURE", t) }
        }
        return out
    }

    func testAnEncodedClipWithSoundFromAStill() async throws {
        let source = try screen("withsound.mov", codec: ["-c:v", "ffv1"], sound: true, lastStands: false)
        _ = try convert(source, from: 4, to: 9, copy: false, label: "sound4-9")
        let clip = try await seen(scratch.appendingPathComponent("sound4-9.mp4"), at: [0.5, 2, 3.5, 4.5])
        print("A205 encoded clip with sound 4-9 s: \(clip)")
        XCTAssertFalse(clip.contains("NO PICTURE"), clip)
        // A second of the still at the start: what Reel's own recording of a still screen has (a picture a second).
        let own = scratch.appendingPathComponent("own.mov")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=1:duration=12", "-f", "lavfi", "-i", "sine=d=12", "-c:v", "ffv1", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", own.path])
        let made = try convert(own, from: 2.1, to: 6.9, copy: false, label: "own")
        let ownClip = try await seen(scratch.appendingPathComponent("own.mp4"), at: [0.1, 0.5, 1.5])
        print("A205 encoded clip of Reel's own recording 2.1-6.9 s: \(ownClip)")
        XCTAssertEqual(made.start, 0, accuracy: 0.05)
    }

    /// A film with an even rate cut between two pictures: at most a picture's length without a picture.
    func testAnEncodedClipOfAnEvenFilm() async throws {
        let url = scratch.appendingPathComponent("even.mov")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=10", "-f", "lavfi", "-i", "sine=d=10", "-c:v", "ffv1", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        let made = try convert(url, from: 2.03, to: 5.51, copy: false, label: "even")
        XCTAssertLessThan(made.start, 0.04)
        XCTAssertEqual(made.end, 3.48, accuracy: 0.06)
        XCTAssertEqual(made.failed, [])
    }

    /// A phone's film: about 30 a second, each picture a few milliseconds beside its place.
    func testAPhoneFilmKeepsItsTimesWhenConverted() throws {
        let url = scratch.appendingPathComponent("phone.mov")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=10", "-f", "lavfi", "-i", "sine=d=10", "-vf", "settb=1/600,setpts='floor(N*20+random(1)*4)'", "-fps_mode", "passthrough", "-enc_time_base", "1/600",
                       "-c:v", "ffv1", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        let made = try convert(url, from: nil, to: nil, copy: false, label: "phone")
        let a = try pictures(url), b = try pictures(scratch.appendingPathComponent("phone.mp4"))
        let worst = zip(a, b).map { abs($0.time - $1.time) }.max() ?? 99
        print(String(format: "A205 phone film: %d pictures in, %d out, times at most %.2f ms apart; rate read %.2f", a.count, b.count, worst * 1000, try MediaProbe.probe(url).primaryVideo?.frameRate ?? 0))
        XCTAssertEqual(a.count, b.count)
        XCTAssertLessThan(worst, 0.002)
        XCTAssertEqual(made.failed, [])
    }

    /// "At most … a second" with a cut that ends in a still.
    func testAnEvenedClipEndsWhereItWasCut() throws {
        let source = try screen("evened.mov", codec: ["-c:v", "ffv1"])
        for (n, range) in [(0.0, 4.0), (9.0, 12.0), (0.0, 7.0), (1.0, 7.0)].enumerated() {
            let out = scratch.appendingPathComponent("evened\(n).mp4")
            var r = ConvertRequest(source: source, destination: out, preset: .appleHEVC)
            r.from = range.0 > 0 ? range.0 : nil; r.to = range.1; r.isClip = true; r.maxFrameRate = 5
            let info = try MediaProbe.probe(source)
            var plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
            for i in plan.tracks.indices { if case .encodeVideo(var v) = plan.tracks[i].action { v.encoder = "libx264"; v.tenBit = false; plan.tracks[i].action = .encodeVideo(v) } }
            let converter = MediaConverter(request: r, info: info, plan: plan)
            converter.storesInShownOrderForTests = true
            let result = try converter.run()
            let length = try MediaProbe.probe(result.url).duration
            print(String(format: "A205 evened clip %.0f-%.0f s: asked %.2f s, file states %.2f s", range.0, range.1, range.1 - range.0, length))
            XCTAssertEqual(length, range.1 - range.0, accuracy: 0.25, "range \(range)")
        }
    }
    /// The same screen recording as MKV (what OBS and browsers write): no length is stated for a still, the next picture's time says how long it stands.
    func testACopiedClipOfAMatroskaRecordingEndsWhereItWasCut() throws {
        let source = try screen("clipcopy.mkv", lastStands: false)
        for (n, range) in [(0.0, 4.0), (0.0, 9.0)].enumerated() {
            for container in [OutputContainer.mp4, .matroska] {
                let made = try convert(source, from: nil, to: range.1, copy: true, container: container, label: "mkvcopy\(n)-\(container)")
                XCTAssertEqual(made.format, range.1 - range.0, accuracy: 0.11, "range \(range) \(container)")
                XCTAssertEqual(made.failed, [], "range \(range) \(container)")
            }
        }
    }

    /// B pictures: the last picture stored is not the last one shown. (The only key pictures are at 0 and 8 s, so a copied cut from 1 s begins at 0. The file's
    /// stated length is what counts: with B pictures a packet's stored length is the step between decode times.)
    func testACopiedClipWithBPicturesEndsWhereItWasCut() throws {
        let source = try screen("bclip.mp4", codec: ["-c:v", "libx264", "-bf", "3", "-b_strategy", "0", "-g", "20"], lastStands: false)
        for (n, range) in [(0.0, 4.0), (0.0, 9.0), (1.0, 4.0), (0.0, 1.5)].enumerated() {
            let made = try convert(source, from: range.0 > 0 ? range.0 : nil, to: range.1, copy: true, label: "bclip\(n)")
            XCTAssertEqual(made.format, range.1, accuracy: 0.25, "range \(range)")
            XCTAssertEqual(made.failed, [], "range \(range)")
        }
    }


    /// A range that reaches past the end of the file (what the command line asks for without --to) is not padded, and the 30 s limit holds for a long still.
    func testAGifNeverOutlastsItsFileOrItsLimit() throws {
        let short = scratch.appendingPathComponent("short.mov")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=10", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-y", short.path])
        XCTAssertEqual(try gif(short, 6, 36, label: "past").length, 4, accuracy: 0.11)
        XCTAssertEqual(try gif(short, 0, 30, label: "whole").length, 10, accuracy: 0.11)
        let long = scratch.appendingPathComponent("long.mov")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=100", "-vf", "select='lt(t,2)+gte(t,98)'", "-fps_mode", "vfr", "-c:v", "libx264", "-bf", "0", "-pix_fmt", "yuv420p", "-y", long.path])
        for range in [(1.0, 60.0), (40.0, 100.0)] {
            XCTAssertEqual(try gif(long, range.0, range.1, label: "limit\(Int(range.0))").length, 30, accuracy: 0.11, "range \(range)")
        }
    }

    /// The window's crop and turn go with the picture that stood on screen.
    func testAGifOfAStillWithTheWindowsCrop() throws {
        let source = try screen("cropped.mp4")
        let out = scratch.appendingPathComponent("crop.gif")
        var o = GifExporter.Options()
        o.width = 320; o.frameRate = 10; o.start = 3; o.end = 6
        o.picture.rotationDegrees = 90
        let made = try GifExporter(source: source, destination: out, options: o).run()
        XCTAssertEqual(made.frames, 30)
        XCTAssertGreaterThan(made.height, made.width)
    }

    /// Deinterlacing sits between the cut and the encoder; a still wholly inside it still gives its picture.
    func testADeinterlacedClipInsideAStill() throws {
        let source = try screen("lace.mov", codec: ["-c:v", "ffv1"])
        for (n, range) in [(3.0, 6.0), (4.0, 9.0)].enumerated() {
            let out = scratch.appendingPathComponent("lace\(n).mp4")
            var r = ConvertRequest(source: source, destination: out, preset: .appleHEVC)
            r.from = range.0; r.to = range.1; r.isClip = true
            let info = try MediaProbe.probe(source)
            var plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
            for i in plan.tracks.indices { if case .encodeVideo(var v) = plan.tracks[i].action { v.encoder = "libx264"; v.tenBit = false; v.deinterlace = true; plan.tracks[i].action = .encodeVideo(v) } }
            let converter = MediaConverter(request: r, info: info, plan: plan)
            converter.storesInShownOrderForTests = true
            let result = try converter.run()
            XCTAssertEqual(try MediaProbe.probe(result.url).duration, range.1 - range.0, accuracy: 0.11, "range \(range)")
        }
    }

    /// The check after making: a clip whose picture begins long after its sound is named, unless the original's picture begins that late itself.
    func testTheCheckNoticesAPictureThatBeginsLate() throws {
        let whole = scratch.appendingPathComponent("whole.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=12", "-f", "lavfi", "-i", "sine=d=12", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", whole.path])
        let late = scratch.appendingPathComponent("late.mp4")
        try X5.ffmpeg(["-itsoffset", "3", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=2", "-f", "lavfi", "-i", "sine=d=5", "-map", "0:v", "-map", "1:a",
                       "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", late.path])
        let lateSource = scratch.appendingPathComponent("latesource.mp4")
        try X5.ffmpeg(["-itsoffset", "8", "-i", whole.path, "-i", whole.path, "-map", "0:v", "-map", "1:a", "-c", "copy", "-y", lateSource.path])
        func checked(_ source: URL, _ output: URL, from: Double) throws -> [String] {
            var r = ConvertRequest(source: source, destination: output, preset: .appleHEVC)
            r.from = from; r.to = from + 5; r.isClip = true
            let info = try MediaProbe.probe(source)
            let plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
            return ConvertVerify.verify(plan: plan, source: info, request: r, output: output).filter { !$0.passed && $0.name == "Picture from the start" }.map(\.detail)
        }
        XCTAssertEqual(try checked(whole, late, from: 4).count, 1)
        // The original's own picture begins at 8 s: nothing is missing in a clip from 4 s.
        XCTAssertEqual(try checked(lateSource, late, from: 4), [])
    }


    /// A phone's film states a fine grid (here 120 a second) for 30 uneven pictures: a cut between two of them gets no picture of its own for that.
    func testAClipOfAFilmOnAFineGridGetsNoExtraPictures() throws {
        let url = scratch.appendingPathComponent("grid.mov")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=10", "-vf", "settb=1/120,setpts='N*4+mod(N,2)'", "-fps_mode", "passthrough", "-enc_time_base", "1/120",
                       "-c:v", "ffv1", "-pix_fmt", "yuv420p", "-y", url.path])
        for (n, range) in [(2.02, 5.51), (3.05, 7.0)].enumerated() {
            let made = try convert(url, from: range.0, to: range.1, copy: false, label: "grid\(n)")
            let inside = try pictures(url).filter { $0.time >= range.0 - 0.0001 && $0.time < range.1 - 0.0001 }.count
            let rate = try MediaProbe.probe(url).primaryVideo?.frameRate ?? 0
            XCTAssertEqual(made.count, inside, "range \(range), rate \(rate)")
        }
    }

}

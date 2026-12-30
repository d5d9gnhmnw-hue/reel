import CryptoKit
import XCTest
@testable import Reel

/// Lane C205: Save Frame and Copy Frame give the picture that stands at the place, not a later one.
final class HuntC205SaveFrameTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("c205frame") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private static let h264 = ["-c:v", "libx264", "-preset", "ultrafast", "-g", "10", "-pix_fmt", "yuv420p"]
    private static let vp9 = ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-pix_fmt", "yuv420p"]

    /// Takes the stated picture length out of a Matroska or WebM file (the track's and every picture's own), as browsers write them.
    private func unstated(_ url: URL) throws -> URL {
        let file = try AdvO1Case.MKV(url)
        var bytes = file.data
        func void(_ n: AdvO1Case.Node) {
            let total = n.end - n.at
            guard total >= 2, total < 120 else { return }
            bytes[n.at] = 0xEC; bytes[n.at + 1] = 0x80 | UInt8(total - 2)
            for i in n.at + 2..<n.end { bytes[i] = 0 }
        }
        for tracks in file.all(0x1654_AE6B) { for t in file.kids(tracks) { for n in file.kids(t) where n.id == 0x23E383 { void(n) } } }
        for cluster in file.all(0x1F43_B675) { for g in file.kids(cluster) where g.id == 0xA0 { for n in file.kids(g) where n.id == 0x9B { void(n) } } }
        let out = url.deletingLastPathComponent().appendingPathComponent("unstated-" + url.lastPathComponent)
        try Data(bytes).write(to: out)
        return out
    }

    /// The times of the pictures as the app counts them: from the first one.
    private func times(_ url: URL) throws -> [Double] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        p.arguments = ["-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time", "-of", "csv=p=0", url.path]
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let all = text.split(whereSeparator: { ",\n".contains($0) }).compactMap { Double($0) }.sorted()
        return all.map { $0 - (all.first ?? 0) }
    }

    private func browser() throws -> URL {
        let url = scratch.appendingPathComponent("browser.webm")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=6", "-vf", "settb=1/1000,setpts='floor(N*1000/30+random(1)*14)'", "-fps_mode", "passthrough", "-enc_time_base", "1/1000",
                       "-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "500k", "-y", url.path])
        return url
    }

    /// Ten pictures a second from 0 to 2 s and from 8 to 10 s, a still between them.
    private func still(_ name: String, codec: [String]) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=10", "-vf", "select='lt(t,2)+gte(t,8)'", "-fps_mode", "passthrough"] + codec + ["-y", url.path])
        return url
    }

    private func saved(_ generator: FFmpegFrameGenerator, _ place: Double) throws -> (time: Double, hash: String) {
        let made = try generator.frame(FrameRequest(seconds: place, maxDimension: 160, exact: true))
        let png = FrameExporter.pngData(made.image) ?? Data()
        return (made.time ?? -1, SHA256.hash(data: png).prefix(6).map { String(format: "%02x", $0) }.joined())
    }

    func testTheSavedPictureOfAStillIsTheOneThatStandsThere() throws {
        let webm = try still("still.webm", codec: Self.vp9)
        var files = [("WebM", webm), ("WebM, nothing stated", try unstated(webm))]
        for name in ["still.mkv", "still.mp4", "still.mov", "still.ts"] { files.append((name, try still(name, codec: Self.h264 + ["-bf", "0"]))) }
        files.append(("MKV with B pictures", try still("stillb.mkv", codec: Self.h264 + ["-preset", "medium", "-bf", "3"])))
        files.append(("TS with B pictures", try still("stillb.ts", codec: Self.h264 + ["-preset", "medium", "-bf", "3"])))
        for (label, url) in files {
            let generator = FFmpegFrameGenerator(url: url)
            for place in [1.95, 5.0, 7.95] {
                XCTAssertEqual(try saved(generator, place).time, 1.9, accuracy: 0.01, "\(label), at \(place)")
            }
            XCTAssertEqual(try saved(generator, 8.0).time, 8.0, accuracy: 0.01, "\(label), the first picture after the still")
            XCTAssertEqual(try saved(generator, 0).time, 0, accuracy: 0.01, "\(label), the first picture")
            XCTAssertEqual(try saved(generator, 30).time, 9.9, accuracy: 0.01, "\(label), past the end")
        }
    }

    /// A hundred places between the pictures and every picture's own time (where a paused player stands after a step), in films of several kinds.
    /// The lines printed (time and picture of each) are compared between before and after the cure.
    func testEveryPlaceGivesThePictureOnScreen() throws {
        func film(_ name: String, _ codec: [String], rate: String = "24000/1001", size: String = "320x180") throws -> URL {
            let url = scratch.appendingPathComponent(name)
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=\(rate):duration=6"] + codec + ["-y", url.path])
            return url
        }
        let b = ["-c:v", "libx264", "-g", "48", "-bf", "3", "-pix_fmt", "yuv420p"]
        let hdr = ["-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc",
                   "-x265-params", "colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:bframes=3:keyint=48:log-level=error"]
        let films = [("even MKV with B pictures", try film("even.mkv", b)), ("even MP4 with B pictures", try film("even.mp4", b)), ("even TS", try film("even.ts", b)),
                     ("HDR MKV", try film("hdr.mkv", hdr)), ("browser's, stated", try browser()), ("browser's, nothing stated", try unstated(try browser()))]
        for (label, url) in films {
            let all = try times(url)
            let generator = FFmpegFrameGenerator(url: url)
            let between = (0..<100).map { 0.5 + Double($0) * 0.05137 }
            var wrong = 0, wrongOnPicture = 0, line: [String] = []
            // (A picture's own time: two ticks of a transport stream later, its start is rounded to one.)
            for place in between + all.prefix(100).map({ $0 + 0.00002 }) {
                let wanted = all.last { $0 <= place } ?? 0
                let got = try saved(generator, place)
                if abs(got.time - wanted) > 0.001 { print(String(format: "C205 WRONG %@: at %.6f wanted %.6f got %.6f", label, place, wanted, got.time)) }
                if abs(got.time - wanted) > 0.001 { if between.contains(place) { wrong += 1 } else { wrongOnPicture += 1 } }
                line.append(String(format: "%.3f=%.3f:", place, got.time) + got.hash)
            }
            print("C205 FILM \(label): " + line.joined(separator: " "))
            print("C205 \(label): \(wrong) of 100 places between and \(wrongOnPicture) of \(min(100, all.count)) pictures' own times are not the picture on screen")
            XCTAssertEqual(wrong, 0, label)
            XCTAssertEqual(wrongOnPicture, 0, label)
        }
    }

    /// Not a check: prints how long fifty saved pictures and fifty slider pictures take.
    func testFiftyPicturesTimed() throws {
        let url = scratch.appendingPathComponent("timed.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=20", "-c:v", "libx264", "-preset", "veryfast", "-g", "60", "-pix_fmt", "yuv420p", "-y", url.path])
        for round in 1...3 {
            var spent: [Double] = []
            for exact in [true, false] {
                let generator = FFmpegFrameGenerator(url: url)
                _ = try generator.frame(FrameRequest(seconds: 1, maxDimension: 320, exact: exact))
                let began = Date()
                for n in 0..<50 { _ = try generator.frame(FrameRequest(seconds: 0.3 + Double(n) * 0.391, maxDimension: 320, exact: exact)) }
                spent.append(Date().timeIntervalSince(began))
            }
            print(String(format: "C205 TIMED round %d: 50 saved pictures %.3f s, 50 slider pictures %.3f s", round, spent[0], spent[1]))
        }
    }
}

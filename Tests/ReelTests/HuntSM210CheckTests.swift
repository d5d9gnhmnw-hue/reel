import AVFoundation
import CFFmpeg
import XCTest
@testable import Reel

/// SM210, from the check: what a converted film keeps and what is said about it. Software encoders only (`CV209.convert`).
final class HuntSM210CheckTests: XCTestCase {
    private static var directory: URL { Fixtures.dir.appendingPathComponent("sm210k", isDirectory: true) }
    override class func tearDown() { try? FileManager.default.removeItem(at: directory); super.tearDown() }
    private func folder() throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        return Self.directory
    }
    private let x264 = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le"]
    private func film(_ name: String, _ args: [String] = [], sound: [String] = ["-c:a", "aac"], seconds: Double = 12) throws -> URL {
        _ = try folder()
        return try Fixtures.make("sm210k/" + name, args + x264 + sound, seconds: seconds)
    }
    private func convert(_ source: URL, _ name: String, _ container: OutputContainer = .mp4, preset: ConvertPreset = .keepQuality, from: Double? = nil, until: Double? = nil,
                         set: (inout ConvertRequest) -> Void = { _ in }) throws -> (plan: ConvertPlan, result: ConvertResult, info: MediaInfo, failed: [String]) {
        let out = try folder().appendingPathComponent(name)
        try? FileManager.default.removeItem(at: out)
        let made = try CV209.convert(source, to: out, preset: preset, container: container, from: from, until: until, set: set)
        return (made.plan, made.result, try MediaProbe.forConverting(made.result.url), made.failed)
    }

    // MARK: Whole films must not be called incomplete

    /// A file cut from a MakeMKV or MKVToolNix one carries the old tags "DURATION-eng" and so on beside the true one. Several of them here, so that
    /// taking any of them cannot pass by luck (the order of the tags differs from one run of the program to the next).
    func testAnOldDurationTagIsNotBelieved() throws {
        let old = ["eng", "ger", "fre", "spa", "ita", "jpn", "por", "dut"].flatMap { language in
            ["-metadata:s:v:0", "DURATION-\(language)=01:40:00.000000000", "-metadata:s:a:0", "DURATION-\(language)=01:40:00.000000000"]
        }
        let tagged = try Fixtures.transcode(try film("base.mkv"), to: "sm210k/tagged.mkv", ["-c", "copy"] + old)
        XCTAssertNil(try convert(tagged, "old-tag.mp4").result.endsEarlyNote)
    }

    /// Slides and screen recordings: a picture a second or slower.
    func testSlowPicturesInMatroska() throws {
        _ = try folder()
        for (fps, seconds) in [("1", 60.0), ("1/5", 100), ("1/30", 300)] {
            let name = "sm210k/slow-\(fps.replacingOccurrences(of: "/", with: "_")).mkv"
            let url = try Fixtures.make(name, ["-vf", "fps=\(fps)", "-c:v", "libx264", "-preset", "veryfast", "-bf", "0", "-pix_fmt", "yuv420p", "-an"], seconds: seconds)
            XCTAssertNil(try convert(url, "slow.mp4").result.endsEarlyNote, "\(fps) pictures a second")
        }
    }

    // MARK: What a phone's film keeps

    /// A phone's film that was given a title and a cover (as Edit Details does it: in iTunes' boxes) keeps them, as any other film does.
    func testAPhoneFilmKeepsItsTitleAndCover() async throws {
        let base = try film("base3.mkv", seconds: 3)
        let picture = try folder().appendingPathComponent("cover.jpg")
        _ = try Fixtures.transcode(base, to: "sm210k/cover.jpg", ["-frames:v", "1", "-update", "1", "-pix_fmt", "yuvj420p"])
        for date in [false, true] {
            let plain = try Fixtures.transcode(base, to: "sm210k/p\(date).mov", ["-map", "0", "-c", "copy", "-metadata", "creation_time=2024-05-06T07:08:09Z"]
                + (date ? ["-movflags", "use_metadata_tags", "-metadata", "com.apple.quicktime.creationdate=2024-05-06T09:08:09+0200", "-metadata", "com.apple.quicktime.make=Apple", "-metadata", "com.apple.quicktime.location.ISO6709=+48.8583+002.2944+035.0/"] : []))
            let source = try folder().appendingPathComponent("named-\(date).mov")
            try? FileManager.default.removeItem(at: source)
            try FileManager.default.copyItem(at: plain, to: source)
            let prepared = try MetadataWriter.prepare(url: source, changes: [("title", "Summer at the lake"), ("artist", "Someone")], cover: .replace(try Data(contentsOf: picture)))
            try MetadataWriter.commit(prepared)
            for container in [OutputContainer.mp4, .mov] {
                let made = try convert(source, "title-\(date).\(container.fileExtension)", container)
                let asset = AVURLAsset(url: made.result.url)
                let when = try await asset.load(.creationDate)?.load(.dateValue)
                let common = try await asset.load(.commonMetadata)
                var tags: [String] = []
                for item in common { tags.append("\(item.commonKey?.rawValue ?? "?")=\(try await item.load(.stringValue) ?? "data")") }
                if container == .mp4 { XCTAssertEqual(made.info.streams.filter(\.isAttachedPicture).count, 1, "phone keys \(date), \(container): the cover") }   // (the MOV writer knows no covers)
                XCTAssertTrue(tags.contains("title=Summer at the lake"), "phone keys \(date), \(container): the title other apps read: \(tags)")
                if date { XCTAssertEqual(when?.timeIntervalSince1970 ?? 0, 1_714_979_289, accuracy: 1, "the day other apps read") }
            }
        }
    }

    /// A spatial or 3D film is not marked as two views where one comes out, or where the right eye is first.
    func testNoFilmIsMarkedAsTwoViewsThatIsNot() throws {
        _ = try folder()
        for (name, container, preset) in [("spatial-mvhevc.mov", OutputContainer.mp4, ConvertPreset.appleHEVC), ("spatial-mvhevc.mov", .mov, .appleHEVC),
                                          ("stereo-tb-righteyefirst.mkv", .mp4, .keepQuality), ("stereo-sbs-half-st3d.mp4", .mp4, .keepQuality)] {
            // (The deinterlacer takes the pictures into memory, where the stand-in encoder can read them.)
            let made = try convert(try ProjectionDetectionTests.fixture(name), "mark-\(name).\(container.fileExtension)", container, preset: preset) {
                if preset.reencodesVideo { $0.deinterlace = true; $0.deinterlaceAutomatic = false }
            }
            let n = try XCTUnwrap(made.info.primaryVideo)
            let now = ProjectionDetector.detect(url: made.result.url, width: n.width, height: n.height)
            XCTAssertNotEqual(now.setup.layout, .multiView, "\(name) to \(container) \(preset.cliName)")
        }
    }
}

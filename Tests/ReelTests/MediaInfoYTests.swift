import XCTest
@testable import Reel

/// Lane Y: Media Info's bit rate fallback, HDR rows, the playback comparison and the JSON form.
final class MediaInfoYTests: XCTestCase {
    private func stream(kind: StreamInfo.Kind = .video, bitRate: Int64 = 0) -> StreamInfo {
        var s = StreamInfo(index: 0, kind: kind, codecName: "hevc")
        s.width = 3840; s.height = 2160; s.bitDepth = 10; s.bitRate = bitRate
        return s
    }

    func testBitRateFallsBackToTheBPSTag() {
        var details = MediaDetails()
        details.tracks = [MediaDetails.Track(index: 0, rows: [], tags: [MediaDetails.Row(label: "BPS-eng", value: "18250000")])]
        XCTAssertEqual(MediaInfoReport.bitRate(of: stream(bitRate: 5_000_000), details: details)?.source, "stated")
        let fallback = MediaInfoReport.bitRate(of: stream(), details: details)
        XCTAssertEqual(fallback?.value, 18_250_000)
        XCTAssertEqual(fallback?.source, "from the BPS tag")
        XCTAssertTrue(MediaInfoReport.bitRateText(of: stream(), details: details)?.contains("(from the BPS tag)") == true)
        XCTAssertNil(MediaInfoReport.bitRate(of: stream(), details: nil))
        details.tracks = [MediaDetails.Track(index: 0, rows: [], tags: [MediaDetails.Row(label: "BPS", value: "lots")])]
        XCTAssertNil(MediaInfoReport.bitRate(of: stream(), details: details))
    }

    func testHDRRowsCoverMasteringLightLevelsAndDolbyVision() {
        var hdr = HDRMetadata()
        hdr.transfer = "smpte2084"; hdr.maxLuminance = 1000; hdr.minLuminance = 0.0001; hdr.maxCLL = 1000; hdr.maxFALL = 400
        hdr.dolbyVisionProfile = 8; hdr.dolbyVisionLevel = 6; hdr.dolbyVisionCompatibility = 1
        let rows = Dictionary(MediaInfoReport.hdrRows(hdr).map { ($0.0, $0.1) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(rows["Content light"], "MaxCLL 1000 nits · MaxFALL 400 nits")
        XCTAssertEqual(rows["Dolby Vision"], "Profile 8, level 6")
        XCTAssertEqual(rows["Dolby Vision base"], "HDR10 base layer")
        XCTAssertNotNil(rows["Mastering display"])
        XCTAssertTrue(MediaInfoReport.hdrRows(HDRMetadata()).isEmpty)
    }

    func testCompareLineNamesTheEngineAndTheDecodePathAndNothingAboutLooks() throws {
        let line = try XCTUnwrap(MediaInfoReport.compareLine(video: stream(), engine: "Native", decoding: "HEVC", hardware: true))
        XCTAssertTrue(line.contains("HEVC 3840×2160, 10-bit") && line.contains("Native engine") && line.contains("VideoToolbox (hardware)"), line)
        XCTAssertTrue(try XCTUnwrap(MediaInfoReport.compareLine(video: stream(), engine: "Extended", decoding: nil, hardware: false)).contains("software"))
        XCTAssertNil(MediaInfoReport.compareLine(video: stream(), engine: nil, decoding: nil, hardware: nil))
        for word in ["looks", "brighter", "better", "sounds"] { XCTAssertFalse(line.contains(word)) }
    }

    func testJSONOfARealFile() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let url = try Fixtures.make("y-info.mp4", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p", "-metadata", "title=Info Title", "-metadata", "artist=An Artist"])
        let info = try MediaProbe.probe(url)
        let data = try MediaInfoReport.json(info: info, details: MediaDetails.load(url), engine: "Native", decoding: "H.264", hardware: true, speed: "1×")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((object["file"] as? [String: Any])?["name"] as? String, "y-info.mp4")
        XCTAssertEqual((object["tags"] as? [String: Any])?["title"] as? String, "Info Title")
        let streams = try XCTUnwrap(object["streams"] as? [[String: Any]])
        XCTAssertEqual(streams.map { $0["kind"] as? String }.sorted { ($0 ?? "") < ($1 ?? "") }, ["audio", "video"])
        let video = try XCTUnwrap(streams.first { $0["kind"] as? String == "video" })
        XCTAssertEqual(video["width"] as? Int, 320)
        XCTAssertNotNil(video["comparedWithPlayback"])
        // No path of the owner's folders in the report: only the file's own name.
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(url.deletingLastPathComponent().path))
        // The text form carries the new rows too.
        let text = MediaInfoText.make(info: info, details: MediaDetails.load(url), engine: "Native", decoding: "H.264", hardware: true, speed: nil)
        XCTAssertTrue(text.contains("Compare with playback"), text)
    }
}

import CFFmpeg
import XCTest
@testable import Reel

/// A re-encode of an HDR10 video keeps its mastering display and content light level: checked by opening the new file again and reading the
/// stream's side data, for Convert and for Stream to Network. The fixture carries them only inside its pictures (as many HDR10 files do).
@MainActor
final class HDRMetadataKeptTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func fixture(_ name: String) -> URL { root.appendingPathComponent("Fixtures/\(name)") }
    private func scratch(_ name: String) -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("hdrkept-\(UUID().uuidString)-\(name)") }

    struct Facts: Equatable {
        var maxLuminance: Double
        var minLuminance: Double
        var maxCLL: Int
        var maxFALL: Int
        var primariesX: [Double]
    }

    /// What the new file's picture stream says (stream side data), read with the same demuxer the player uses.
    private func facts(of url: URL) throws -> (facts: Facts?, transfer: AVColorTransferCharacteristic, codec: String) {
        let demuxer = try Demuxer(url: url)
        let index = Int(av_find_best_stream(demuxer.context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        let par = demuxer.stream(index).pointee.codecpar!
        let mastering = av_packet_side_data_get(par.pointee.coded_side_data, par.pointee.nb_coded_side_data, AV_PKT_DATA_MASTERING_DISPLAY_METADATA)
        let light = av_packet_side_data_get(par.pointee.coded_side_data, par.pointee.nb_coded_side_data, AV_PKT_DATA_CONTENT_LIGHT_LEVEL)
        var result: Facts?
        if let mastering, let light {
            let m = UnsafeRawPointer(mastering.pointee.data).loadUnaligned(as: AVMasteringDisplayMetadata.self)
            let l = UnsafeRawPointer(light.pointee.data).loadUnaligned(as: AVContentLightMetadata.self)
            func d(_ r: AVRational) -> Double { Double(r.num) / Double(r.den) }
            result = Facts(maxLuminance: d(m.max_luminance), minLuminance: d(m.min_luminance), maxCLL: Int(l.MaxCLL), maxFALL: Int(l.MaxFALL),
                           primariesX: [d(m.display_primaries.0.0), d(m.display_primaries.1.0), d(m.display_primaries.2.0)])
        }
        return (result, par.pointee.color_trc, FFmpeg.codecName(par.pointee.codec_id))
    }

    /// The source's own values, from its pictures.
    private func sourceFacts(_ name: String) -> Facts? {
        let url = fixture(name)
        guard let demuxer = try? Demuxer(url: url) else { return nil }
        let index = Int(av_find_best_stream(demuxer.context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        let data = VideoTranscoder.firstPictureSideData(of: url, streamIndex: index)
        guard let mastering = data[AV_PKT_DATA_MASTERING_DISPLAY_METADATA], let light = data[AV_PKT_DATA_CONTENT_LIGHT_LEVEL] else { return nil }
        let m = mastering.withUnsafeBytes { $0.loadUnaligned(as: AVMasteringDisplayMetadata.self) }
        let l = light.withUnsafeBytes { $0.loadUnaligned(as: AVContentLightMetadata.self) }
        func d(_ r: AVRational) -> Double { Double(r.num) / Double(r.den) }
        return Facts(maxLuminance: d(m.max_luminance), minLuminance: d(m.min_luminance), maxCLL: Int(l.MaxCLL), maxFALL: Int(l.MaxFALL),
                     primariesX: [d(m.display_primaries.0.0), d(m.display_primaries.1.0), d(m.display_primaries.2.0)])
    }

    func testTheFixtureReallyCarriesTheValuesWeCheckFor() throws {
        let source = try XCTUnwrap(sourceFacts("hdr10-pq.mp4"))
        XCTAssertEqual(source.maxLuminance, 1000, accuracy: 0.01)
        XCTAssertEqual(source.minLuminance, 0.0001, accuracy: 0.00001)
        XCTAssertEqual(source.maxCLL, 1000)
        XCTAssertEqual(source.maxFALL, 400)
    }

    func testConvertKeepsTheMasteringDisplayAndLightLevelOfAnHDR10Video() async throws {
        let source = try XCTUnwrap(sourceFacts("hdr10-pq.mp4"))
        let out = scratch("converted.mp4")
        defer { try? FileManager.default.removeItem(at: out) }
        let queue = ConversionQueue()
        let job = queue.enqueue(ConvertRequest(source: fixture("hdr10-pq.mp4"), destination: out, preset: .appleHEVC), title: "hdr")
        let end = Date().addingTimeInterval(90)
        while job.state.isActive, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(job.state, .finished)
        let reopened = try facts(of: out)
        XCTAssertEqual(reopened.codec, "hevc")
        XCTAssertEqual(reopened.transfer, AVCOL_TRC_SMPTE2084)
        XCTAssertEqual(try XCTUnwrap(reopened.facts, "no mastering display or light level in the converted file"), source)
    }

    func testStreamToNetworkKeepsThemWhenItReencodesAnHDR10Video() async throws {
        let source = try XCTUnwrap(sourceFacts("hdr10-pq.mp4"))
        let url = fixture("hdr10-pq.mp4")
        let plan = StreamPlan.make(info: try Demuxer(url: url).info, forceEncode: true)
        guard case .encode(let codec, _) = plan.video else { return XCTFail("expected a re-encode: \(plan.video)") }
        XCTAssertEqual(codec, .hevc)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: false)
        defer { session.stop() }
        let end = Date().addingTimeInterval(90)
        while Date() < end, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNil(session.productionStats.failure)
        XCTAssertTrue(session.productionStats.encoderName.contains("hevc"))
        var data = try XCTUnwrap(session.store.initializationData)
        for i in 0..<session.store.segmentCount { if let s = session.store.segment(i) { data.append(s) } }
        let file = scratch("stream.mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        let reopened = try facts(of: file)
        XCTAssertEqual(reopened.codec, "hevc")
        XCTAssertEqual(reopened.transfer, AVCOL_TRC_SMPTE2084)
        XCTAssertEqual(try XCTUnwrap(reopened.facts, "no mastering display or light level in the stream"), source)
    }
}

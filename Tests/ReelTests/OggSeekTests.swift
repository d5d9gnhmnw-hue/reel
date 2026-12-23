import CFFmpeg
import CoreMedia
import XCTest
@testable import Reel

/// FFmpeg's Ogg seek starts from an index entry left by an earlier read or seek: the data lands on the start of the page holding the target
/// but the first packets are labeled with the entry's time, up to a page too late. Every Ogg file (Vorbis, Opus, FLAC, video) is read past
/// the target, seeked back, and compared with a straight read: the same packet must carry the same time.
final class OggSeekTests: XCTestCase {
    private func make(_ name: String, video: Bool, _ codec: [String]) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var args = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "aevalsrc=0.3*sin(2*PI*(300*t+60*t*t))|0.3*sin(2*PI*(400*t+40*t*t)):s=48000:d=8"]
        if video { args += ["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=15"] }
        args += ["-t", "8", "-ac", "2"] + codec + ["-f", "ogg", url.path]
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = args
        try process.run()
        process.waitUntilExit()
        try reelSkipUnless(process.terminationStatus == 0, "ffmpeg could not build \(name)")
        return url
    }

    private struct Seen { var stream: Int; var time: Double; var key: Int }

    private func read(_ d: Demuxer, count: Int) -> [Seen] {
        var out: [Seen] = []
        while out.count < count, case .packet(let p) = d.readPacket() {
            let raw = p.pts != Int64.min ? p.pts : p.dts
            guard raw != Int64.min else { continue }
            let tb = d.timeBase(p.streamIndex)
            let bytes = UnsafeBufferPointer(start: p.pointer.pointee.data, count: Int(p.pointer.pointee.size))
            var hasher = Hasher(); hasher.combine(bytes.count); for b in bytes { hasher.combine(b) }
            out.append(Seen(stream: p.streamIndex, time: Double(raw) * Double(tb.num) / Double(tb.den), key: hasher.finalize()))
        }
        return out
    }


    // Decoded check (audio): after the seek, the decoded sound at each label must be the sound a straight decode has at that label.
    private func frames(_ d: Demuxer, _ decoder: AudioDecoder, _ index: Int, limit: Int) -> [(time: Double, samples: [Float])] {
        var out: [(Double, [Float])] = []
        func drain() {
            while case .sample(let o) = decoder.receive() {
                let n = CMSampleBufferGetNumSamples(o.sampleBuffer)
                var data = [Float](repeating: 0, count: n * 2)
                data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(CMSampleBufferGetDataBuffer(o.sampleBuffer)!, atOffset: 0, dataLength: n * 8, destination: $0.baseAddress!) }
                out.append((o.start.seconds, (0..<n).map { data[$0 * 2] }))
            }
        }
        while out.count < limit, case .packet(let p) = d.readPacket() { if p.streamIndex == index { _ = decoder.send(p); drain() } }
        return out
    }

    private func checkDecoded(_ url: URL, label: String) throws {
        func open() throws -> (Demuxer, AudioDecoder, Int) {
            let d = try Demuxer(url: url)
            let st = try XCTUnwrap(d.info.audioStreams.first)
            d.setActiveStreams([st.index])
            return (d, try AudioDecoder(parameters: d.codecParameters(st.index), timeBase: d.timeBase(st.index), startOffsetSeconds: d.startOffsetSeconds, preferStereo: false), st.index)
        }
        let (d0, dec0, i0) = try open()
        let straight = frames(d0, dec0, i0, limit: 100_000)
        XCTAssertGreaterThan(straight.count, 50, label)
        for scenario in ["on a fresh demuxer", "after a full read", "after the duration probe and a seek to the end"] {
            for target in [0.5, 2.26, 3.7, 6.9, 7.3, 7.7] {
                let (d, dec, idx) = try open()
                switch scenario {
                case "after a full read": _ = frames(d, dec, idx, limit: 100_000)
                case "after the duration probe and a seek to the end": _ = MediaProbe.refined(d.info, using: d); try d.seek(to: 7.5); _ = frames(d, dec, idx, limit: 5)
                default: break
                }
                try d.seek(to: target); dec.flush()
                let after = frames(d, dec, idx, limit: 40).dropFirst(12)
                XCTAssertFalse(after.isEmpty, "\(label): nothing after the seek")
                var compared = 0
                for f in after {
                    guard let ref = straight.first(where: { abs($0.time - f.time) < 0.0005 }) else { continue }
                    var sum = 0.0
                    for k in 0..<min(ref.samples.count, f.samples.count) { let e = Double(ref.samples[k] - f.samples[k]); sum += e * e }
                    let rms = (sum / Double(max(1, min(ref.samples.count, f.samples.count)))).squareRoot()
                    XCTAssertLessThan(rms, 0.001, "\(label), \(scenario), seek to \(target): the sound labeled \(f.time) s is not what a straight decode has there (RMS \(rms))")
                    compared += 1
                }
                XCTAssertGreaterThan(compared, after.count / 2, "\(label), \(scenario), seek to \(target): the labels after the seek do not line up with the straight decode at all")
            }
        }
    }

    private func check(_ url: URL, label: String) throws {
        let first = try Demuxer(url: url)
        let straight = read(first, count: 100_000)
        XCTAssertGreaterThan(straight.count, 100, label)
        var truth: [Int: Double] = [:]
        for s in straight { truth[s.key] = s.time }
        for scenario in ["on a fresh demuxer", "after a full read", "after playing a little past the target", "after the duration probe and a seek to the end", "after a seek forward"] {
            for target in [0.5, 2.26, 3.7, 6.9, 7.3, 7.7] {
                let d = try Demuxer(url: url)
                d.setActiveStreams(Set(0..<d.streamCount))
                switch scenario {
                case "on a fresh demuxer": break
                case "after a full read": _ = read(d, count: 100_000)
                case "after the duration probe and a seek to the end": _ = MediaProbe.refined(d.info, using: d); try d.seek(to: 7.5); _ = read(d, count: 5)
                case "after a seek forward": try d.seek(to: 5.0); _ = read(d, count: 30)
                default: _ = read(d, count: max(1, straight.filter { $0.time < target + 0.4 }.count))
                }
                try d.seek(to: target)
                let after = read(d, count: 40)
                XCTAssertFalse(after.isEmpty, "\(label): nothing after the seek")
                var checked = 0
                for s in after {
                    guard let real = truth[s.key] else { continue }
                    XCTAssertEqual(s.time, real, accuracy: 0.0005, "\(label), \(scenario), seek to \(target): a packet is labeled \(s.time) s but is the one at \(real) s")
                    checked += 1
                }
                XCTAssertGreaterThan(checked, after.count / 2, "\(label): most packets after the seek should be found in the straight read")
            }
        }
    }

    func testVorbisInOgg() throws { let u = try make("oggseek-vorbis.ogg", video: false, ["-strict", "-2", "-c:a", "vorbis"]); try check(u, label: "Vorbis"); try checkDecoded(u, label: "Vorbis decoded") }
    func testOpusInOgg() throws { let u = try make("oggseek-opus.opus", video: false, ["-c:a", "libopus"]); try check(u, label: "Opus"); try checkDecoded(u, label: "Opus decoded") }
    func testFlacInOgg() throws { let u = try make("oggseek-flac.oga", video: false, ["-c:a", "flac"]); try check(u, label: "FLAC"); try checkDecoded(u, label: "FLAC decoded") }
    /// VP8 in Ogg stands in for Theora, which the installed ffmpeg cannot encode.
    func testVideoInOgg() throws { try check(try make("oggseek-video.ogv", video: true, ["-map", "1:v", "-map", "0:a", "-c:v", "libvpx", "-g", "15", "-b:v", "60k", "-c:a", "libopus"]), label: "Ogg video") }
}

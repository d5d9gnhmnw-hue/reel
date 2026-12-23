import CFFmpeg
import XCTest
@testable import Reel

/// Ogg files that are several files in a row (a chain: each link starts its own stream) and Ogg files with chapters and subtitles: a seek
/// must label every packet the way a straight read does, the chapter list must not change, and the subtitle at a moment must be the right one.
@MainActor
final class OggChainAndChapterTests: XCTestCase {
    private func ffmpeg(_ args: [String]) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private func scratch(_ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        return Fixtures.dir.appendingPathComponent("ogg-r-" + name)
    }

    private func poll(_ limit: Double, _ until: () -> Bool) async {
        let deadline = Date().addingTimeInterval(limit)
        while !until(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Two Ogg files of different tones, one after the other in one file.
    private func chain(_ name: String, codec: [String], links: Int = 2, seconds: Int = 5) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try scratch(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var data = Data()
        for i in 0..<links {
            let part = try scratch("\(name)-part\(i).ogg")
            try reelSkipUnless(try ffmpeg(["-f", "lavfi", "-i", "aevalsrc=0.3*sin(2*PI*(\(300 + 170 * i)*t+\(40 + 30 * i)*t*t)):s=48000:d=\(seconds)", "-ac", "2"] + codec + ["-f", "ogg", part.path]), "ffmpeg could not build a link")
            data.append(try Data(contentsOf: part))
            try? FileManager.default.removeItem(at: part)
        }
        try data.write(to: url)
        return url
    }

    private struct Seen { var time: Double; var key: Int; var stream: Int }

    private func read(_ d: Demuxer, count: Int) -> [Seen] {
        var out: [Seen] = []
        while out.count < count, case .packet(let p) = d.readPacket() {
            let raw = p.pts != Int64.min ? p.pts : p.dts
            guard raw != Int64.min else { continue }
            let tb = d.timeBase(p.streamIndex)
            let bytes = UnsafeBufferPointer(start: p.pointer.pointee.data, count: Int(p.pointer.pointee.size))
            var hasher = Hasher(); hasher.combine(bytes.count); for b in bytes { hasher.combine(b) }
            out.append(Seen(time: Double(raw) * Double(tb.num) / Double(tb.den), key: hasher.finalize(), stream: p.streamIndex))
        }
        return out
    }

    private func checkChain(_ url: URL, label: String, targets: [Double]) throws {
        let first = try Demuxer(url: url)
        let straight = read(first, count: 100_000)
        XCTAssertGreaterThan(straight.count, 100, label)
        var truth: [Int: Double] = [:]
        for s in straight { truth[s.key] = s.time }
        for scenario in ["fresh", "after a full read", "after a seek forward"] {
            for target in targets {
                let d = try Demuxer(url: url)
                d.setActiveStreams(Set(0..<d.streamCount))
                switch scenario {
                case "after a full read": _ = read(d, count: 100_000)
                case "after a seek forward": try d.seek(to: 1.0); _ = read(d, count: 30)
                default: break
                }
                try d.seek(to: target)
                let after = read(d, count: 40)
                XCTAssertFalse(after.isEmpty, "\(label): nothing after the seek to \(target)")
                var checked = 0
                for s in after {
                    guard let real = truth[s.key] else { continue }
                    XCTAssertEqual(s.time, real, accuracy: 0.0005, "\(label), \(scenario), seek to \(target): a packet is labeled \(s.time) s but is the one at \(real) s")
                    checked += 1
                }
                XCTAssertGreaterThan(checked, after.count / 2, "\(label), \(scenario), seek to \(target): most packets after the seek should be found in the straight read")
            }
        }
    }

    func testAChainedVorbisFileKeepsItsLabelsAfterASeekIntoEveryLink() throws {
        try checkChain(try chain("chain-vorbis.ogg", codec: ["-strict", "-2", "-c:a", "vorbis"]), label: "chained Vorbis", targets: [0.4, 2.2, 4.7, 5.3, 7.1, 9.6])
    }

    func testAChainedOpusFileKeepsItsLabelsAfterASeekIntoEveryLink() throws {
        try checkChain(try chain("chain-opus.opus", codec: ["-c:a", "libopus"]), label: "chained Opus", targets: [0.4, 2.2, 4.7, 5.3, 7.1, 9.6])
    }

    func testAChainedFlacFileKeepsItsLabelsAfterASeekIntoEveryLink() throws {
        try checkChain(try chain("chain-flac.oga", codec: ["-c:a", "flac"]), label: "chained FLAC", targets: [0.4, 2.2, 4.7, 5.3, 7.1, 9.6])
    }

    func testAThreeLinkChainPlaysThroughAndSeeksBackFromTheEnd() throws {
        let url = try chain("chain3-opus.opus", codec: ["-c:a", "libopus"], links: 3, seconds: 4)
        try checkChain(url, label: "three links", targets: [0.3, 3.9, 4.2, 7.8, 8.4, 11.5])
    }

    /// The labels of a chain run on from one link to the next (they restarted at every link), so the length is the sum and a play-through ends at it.
    func testAChainRunsOnFromLinkToLinkAndHasTheLengthOfAllLinks() throws {
        let url = try chain("chain-length.opus", codec: ["-c:a", "libopus"], links: 3, seconds: 4)
        let d = try Demuxer(url: url)
        XCTAssertTrue(d.isChainedAudioOgg)
        let straight = read(d, count: 100_000)
        XCTAssertEqual(straight.last?.time ?? 0, 12.0, accuracy: 0.05, "the last packet ends where the third link ends")
        var drops = 0
        for (a, b) in zip(straight, straight.dropFirst()) where b.time < a.time - 0.001 { drops += 1 }
        XCTAssertEqual(drops, 0, "the labels never go back")
        let measured = MediaProbe.refined(try Demuxer(url: url).info, using: try Demuxer(url: url))
        XCTAssertEqual(measured.duration, 12.0, accuracy: 0.1, "the length is the sum of the links")
        // A plain file and a multiplexed one are not chains.
        XCTAssertFalse(try Demuxer(url: try chain("single.opus", codec: ["-c:a", "libopus"], links: 1)).isChainedAudioOgg)
        let video = try scratch("mux.ogv")
        if !FileManager.default.fileExists(atPath: video.path) {
            try reelSkipUnless(try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=15:duration=3", "-f", "lavfi", "-i", "sine=frequency=300:sample_rate=48000:duration=3",
                                           "-c:v", "libvpx", "-b:v", "60k", "-c:a", "libopus", "-f", "ogg", video.path]), "ffmpeg could not build the Ogg video")
        }
        XCTAssertFalse(try Demuxer(url: video).isChainedAudioOgg, "a multiplexed Ogg video starts all its streams at the top")
    }

    /// In the player: a chain is as long as all its links, a seek into the last link and back to the first lands where it was asked, and
    /// the end of the last link ends the playback.
    func testAChainPlaysAndSeeksAcrossLinksInThePlayer() async throws {
        let url = try chain("chain-player.opus", codec: ["-c:a", "libopus"], links: 3, seconds: 4)
        let prefs = Preferences(defaults: MemoryDefaults()); prefs.resumePlayback = false
        let model = PlayerModel(preferences: prefs); model.volume = 0
        defer { model.close() }
        model.open(url, autoplay: true)
        await poll(15) { model.status == .ready && model.duration > 0 }
        XCTAssertEqual(model.duration, 12.0, accuracy: 0.2, "all three links")
        for target in [9.0, 1.0, 5.5, 11.0, 0.5] {
            model.seek(to: target)
            await poll(8) { model.currentTime >= target - 0.1 && model.currentTime < target + 1.5 }
            XCTAssertEqual(model.currentTime, target + 0.2, accuracy: 1.5, "after a seek to \(target) s")
        }
    }

    // MARK: Chapters and subtitles in an Ogg file

    private func oggWithChapters() throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try scratch("chapters.ogg")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let meta = try scratch("chapters.ffmeta")
        try """
        ;FFMETADATA1
        title=Chaptered
        [CHAPTER]
        TIMEBASE=1/1000
        START=0
        END=4000
        title=One
        [CHAPTER]
        TIMEBASE=1/1000
        START=4000
        END=8000
        title=Two
        [CHAPTER]
        TIMEBASE=1/1000
        START=8000
        END=12000
        title=Three
        """.write(to: meta, atomically: true, encoding: .utf8)
        try reelSkipUnless(try ffmpeg(["-f", "lavfi", "-i", "sine=frequency=330:sample_rate=48000:duration=12", "-i", meta.path, "-map_metadata", "1", "-map_chapters", "1", "-c:a", "libopus", "-f", "ogg", url.path]), "ffmpeg could not build the chaptered Ogg file")
        return url
    }

    func testAnOggFilesChaptersSurviveSeeksAndFollowThePlace() async throws {
        let url = try oggWithChapters()
        let prefs = Preferences(defaults: MemoryDefaults()); prefs.resumePlayback = false
        let model = PlayerModel(preferences: prefs); model.volume = 0
        defer { model.close() }
        model.open(url, autoplay: true)
        await poll(15) { model.status == .ready && !model.chapters.isEmpty }
        try reelSkipUnless(model.chapters.count == 3, "this build of FFmpeg did not read chapters from the Ogg file")
        XCTAssertEqual(model.chapters.map(\.title), ["One", "Two", "Three"])
        for (target, expected) in [(9.0, 2), (5.0, 1), (0.5, 0), (11.0, 2), (3.9, 0), (4.1, 1)] {
            model.seek(to: target)
            await poll(5) { abs(model.currentTime - target) < 0.6 }
            XCTAssertEqual(model.currentChapterIndex, expected, "after a seek to \(target) s")
            XCTAssertEqual(model.chapters.count, 3, "the chapter list is the same after the seek")
        }
    }

    func testASubtitleBesideAnOggFileShowsTheRightLineAfterASeek() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try scratch("subs.ogv")
        if !FileManager.default.fileExists(atPath: url.path) {
            try reelSkipUnless(try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=15:duration=12", "-f", "lavfi", "-i", "sine=frequency=300:sample_rate=48000:duration=12",
                                           "-c:v", "libvpx", "-g", "15", "-b:v", "60k", "-c:a", "libopus", "-f", "ogg", url.path]), "ffmpeg could not build the Ogg video")
        }
        let srt = url.deletingPathExtension().appendingPathExtension("srt")
        try "1\n00:00:01,000 --> 00:00:03,000\nalpha\n\n2\n00:00:05,000 --> 00:00:07,000\nbeta\n\n3\n00:00:09,000 --> 00:00:11,000\ngamma\n".write(to: srt, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: srt) }
        let prefs = Preferences(defaults: MemoryDefaults()); prefs.resumePlayback = false
        let model = PlayerModel(preferences: prefs); model.volume = 0
        defer { model.close() }
        model.open(url, autoplay: true)
        await poll(15) { model.status == .ready }
        model.loadSubtitleFile(srt)
        for (target, expected) in [(9.5, "gamma"), (5.5, "beta"), (1.5, "alpha"), (10.2, "gamma"), (4.0, nil), (6.5, "beta")] as [(Double, String?)] {
            model.seek(to: target)
            await poll(6) { abs(model.currentTime - target) < 0.5 && model.activeCues.first?.text == expected }
            XCTAssertEqual(model.activeCues.first?.text, expected, "after a seek to \(target) s")
        }
    }
}

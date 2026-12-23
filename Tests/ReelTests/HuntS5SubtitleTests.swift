import CFFmpeg
import CoreImage
import XCTest
@testable import Reel

/// Lane S5: subtitle and caption findings.
final class HuntS5SubtitleTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("s5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    // subtitles-1
    func testAHostileCaptionTimeDoesNotCrash() throws {
        let decoder = try CaptionDecoder(field: 0)
        for time in [1e18, -1e18, 1.1e14, Double.greatestFiniteMagnitude] {
            _ = decoder.decode(triplets: [0xFC, 0x94, 0x2C], at: time)
        }
    }

    // subtitles-2
    func testAWordHeardPastTheEndOfAStretchDoesNotCrash() {
        let window = SyncWindow(start: 10, end: 40, words: [TimedWord(text: "early", start: 12, end: 12.5), TimedWord(text: "late", start: 40.05, end: 40.3),
                                                           TimedWord(text: "before", start: 8, end: 9)])
        let index = SubtitleSync.ActivityIndex(windows: [window], cues: [SyncCue(start: 12, end: 13, text: "Early.")])
        XCTAssertEqual(index.windows[0].spans.count, 1)
        XCTAssertEqual(index.windows[0].total, 0.5, accuracy: 0.001)
    }

    // subtitles-3
    func testAFloodOfUnmatchedBracesIsQuick() {
        let braces = String(repeating: "{", count: 100_000), angles = String(repeating: "<i ", count: 60_000), overrides = String(repeating: "{\\", count: 60_000)
        let started = Date()
        XCTAssertEqual(SubtitleText.stripMarkup(braces, htmlTags: false), braces)
        XCTAssertEqual(SubtitleTranslationPlan.stripTags(angles), angles)
        XCTAssertEqual(SubtitleTranslationPlan.stripTags(overrides), overrides)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        // Real markup is still removed, also after an unmatched character.
        XCTAssertEqual(SubtitleText.stripMarkup("a {\\i1}b{\\i0} {c"), "a b {c")
        XCTAssertEqual(SubtitleTranslationPlan.stripTags("<i>a</i> {\\b1}b x < y <i>c</i>"), "a b x < y c")
    }

    // subtitles-4
    private func segment(_ type: UInt8, _ pts: UInt32, _ body: [UInt8]) -> [UInt8] {
        func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
        return [0x50, 0x47] + be32(pts) + be32(0) + [type, UInt8(body.count >> 8), UInt8(body.count & 255)] + body
    }

    /// One 800 x 80 line of a 1920 x 1080 Blu-ray picture subtitle at (560, 930), then a clear.
    private func writeSup() throws -> URL {
        func be(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 255), UInt8(v & 255)] }
        let width = 800, height = 80
        var rle: [UInt8] = []
        for _ in 0..<height { rle += [0x00, 0xC0 | UInt8(width >> 8), UInt8(width & 255), 0x01, 0x00, 0x00] }
        var file: [UInt8] = []
        file += segment(0x16, 90_000, be(1920) + be(1080) + [0x10] + be(0) + [0x80, 0x00, 0x00, 0x01] + be(0) + [0x00, 0x00] + be(560) + be(930))
        file += segment(0x17, 90_000, [0x01, 0x00] + be(560) + be(930) + be(width) + be(height))
        file += segment(0x14, 90_000, [0x00, 0x00, 0x01, 0xEB, 0x80, 0x80, 0xFF])
        let length = rle.count + 4
        file += segment(0x15, 90_000, be(0) + [0x00, 0xC0, UInt8(length >> 16 & 255), UInt8(length >> 8 & 255), UInt8(length & 255)] + be(width) + be(height) + rle)
        file += segment(0x80, 90_000, [])
        file += segment(0x16, 270_000, be(1920) + be(1080) + [0x10] + be(1) + [0x00, 0x00, 0x00, 0x00])
        file += segment(0x17, 270_000, [0x01, 0x00] + be(560) + be(930) + be(width) + be(height))
        file += segment(0x80, 270_000, [])
        let url = folder.appendingPathComponent("line.sup")
        try Data(file).write(to: url)
        return url
    }

    func testAPictureSubtitleSizeLearnedWhileDecodingIsUsed() throws {
        let demuxer = try Demuxer(url: writeSup())
        let stream = try XCTUnwrap(demuxer.info.subtitleStreams.first)
        // What a film whose first subtitle comes after the probe gives: no size in the stream's header.
        let parameters = demuxer.codecParameters(stream.index)
        parameters.pointee.width = 0
        parameters.pointee.height = 0
        let decoder = try SubtitleDecoder(parameters: parameters, timeBase: demuxer.timeBase(stream.index), startOffsetSeconds: 0)
        demuxer.setActiveStreams([stream.index])
        var cues: [SubtitleCue] = []
        while case .packet(let packet) = demuxer.readPacket() { cues += decoder.decode(packet) }
        let picture = try XCTUnwrap(cues.first { $0.isBitmap })
        XCTAssertEqual(picture.bitmaps.first?.rect, CGRect(x: 560, y: 930, width: 800, height: 80))
        XCTAssertEqual(picture.canvasSize, CGSize(width: 1920, height: 1080))
    }

    // subtitles-5
    private func block(_ color: CGColor) -> CGImage {
        let context = CGContext(data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        return context.makeImage()!
    }

    private func alpha(_ image: CIImage, x: Int, y: Int) -> UInt8 {
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(image, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        return pixel[3]
    }

    func testLinesThatOverlapInTimeAreAllBurnedIn() throws {
        let size = CGSize(width: 200, height: 100)
        func cue(_ start: Double, _ end: Double, x: Double) -> SubtitleCue {
            SubtitleCue(start: start, end: end, text: nil, bitmaps: [.init(image: block(CGColor(red: 1, green: 0, blue: 0, alpha: 1)), rect: CGRect(x: x, y: 40, width: 20, height: 20))], canvasSize: size)
        }
        // A long line under five short ones.
        let cues = [cue(0, 30, x: 0)] + (0..<5).map { cue(1 + Double($0), 1.5 + Double($0), x: 40) } + [cue(8, 10, x: 80)]
        let burner = SubtitleBurner(cues: cues, style: ConvertSubtitleStyle(), startOffset: 0)
        let both = try XCTUnwrap(burner.overlay(at: 9, size: size))
        XCTAssertGreaterThan(alpha(both, x: 10, y: 50), 200, "the long line")
        XCTAssertGreaterThan(alpha(both, x: 90, y: 50), 200, "the newer line")
        let alone = try XCTUnwrap(burner.overlay(at: 7, size: size), "the long line, after five short ones")
        XCTAssertGreaterThan(alpha(alone, x: 10, y: 50), 200)
        XCTAssertEqual(alpha(alone, x: 90, y: 50), 0)
        XCTAssertNil(burner.overlay(at: 31, size: size))
    }

    func testBurnedTextKeepsAngleBracketsThePlayerShows() {
        XCTAssertEqual(SubtitleBurner.plain("<Anna>: hello"), "<Anna>: hello")
        XCTAssertEqual(SubtitleBurner.plain("<i>hello</i>\\Nthere {\\an8}"), "hello\nthere")
    }

    // subtitles-6
    func testMicroDVDFollowsTheVideosFrameRate() throws {
        let url = folder.appendingPathComponent("frames.sub")
        try "{2500}{2550}Hello\n{2600}{2650}Two\n{2700}{2750}Three\n".write(to: url, atomically: true, encoding: .utf8)
        let at25 = try SubtitleFile.loadDetailed(url, frameRate: 25).cues
        XCTAssertEqual(at25.first?.start ?? 0, 100, accuracy: 0.01)
        XCTAssertEqual(at25.first?.end ?? 0, 102, accuracy: 0.01)
        XCTAssertEqual(try SubtitleFile.loadDetailed(url).cues.first?.start ?? 0, 2500 * 125 / 2997.0, accuracy: 0.01)
        // A file that states its own rate keeps it.
        try "{1}{1}50\n{2500}{2550}Hello\n{2600}{2650}Two\n{2700}{2750}Three\n".write(to: url, atomically: true, encoding: .utf8)
        let own = try SubtitleFile.loadDetailed(url, frameRate: 25).cues
        XCTAssertEqual(own.first { $0.text == "Hello" }?.start ?? 0, 50, accuracy: 0.01)
    }

    // subtitles-7
    func testFormatsThatCannotBeReadAreNotOffered() {
        XCTAssertFalse(SubtitleFile.extensions.contains("ttml"))
        XCTAssertFalse(SubtitleFile.extensions.contains("dfxp"))
    }

    // subtitles-13
    func testAFloodOfLinesAtOneTimeIsBounded() {
        let track = SubtitleTrack()
        let started = Date()
        track.add((0..<30_000).map { SubtitleCue(start: 0, end: 5, text: "line \($0)") })
        XCTAssertLessThanOrEqual(track.count, 1_000)
        XCTAssertGreaterThanOrEqual(track.count, 500)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    // check: the rate line in the other spellings FFmpeg reads
    func testAMicroDVDFileThatStatesItsRateInAnotherSpellingKeepsIt() throws {
        let frames = "{2500}{2550}Hello\n{2600}{2650}Two\n{2700}{2750}Three\n"
        let url = folder.appendingPathComponent("own.sub")
        for head in ["{1}{1}25.000", "{1}{}25.000", "{0}{}25", "{1}{1}25.000 fps", "{1}{1}25.000|"] {
            try (head + "\n" + frames).write(to: url, atomically: true, encoding: .utf8)
            XCTAssertEqual(try SubtitleFile.loadDetailed(url, frameRate: 25).cues.first { $0.text == "Hello" }?.start ?? 0, 100, accuracy: 0.01, head)
        }
        // A first line that is a number but no rate.
        try ("{0}{50}1941\n" + frames).write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(try SubtitleFile.loadDetailed(url, frameRate: 25).cues.first { $0.text == "Hello" }?.start ?? 0, 100, accuracy: 0.01)
    }

    // check: a read that is ended early must not pass for the whole track
    func testAnInterruptedReadOfATrackIsNotTakenForTheWholeTrack() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let srt = folder.appendingPathComponent("many.srt")
        func clock(_ ms: Int) -> String { String(format: "00:%02d:%02d,%03d", ms / 60_000, ms / 1000 % 60, ms % 1000) }
        try (0..<1200).map { "\($0 + 1)\n\(clock($0 * 100)) --> \(clock($0 * 100 + 90))\nLine \($0)\n" }.joined(separator: "\n").write(to: srt, atomically: true, encoding: .utf8)
        // Raw pictures: a large file that takes a moment to read, made without any encoder.
        let film = folder.appendingPathComponent("many.mkv")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-i", srt.path,
                             "-map", "0:v", "-map", "1:s", "-c:v", "rawvideo", "-pix_fmt", "yuv420p", "-c:s", "srt", "-t", "120", film.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let index = try XCTUnwrap(MediaProbe.probe(film).subtitleStreams.first?.index)
        let started = Date()
        XCTAssertEqual(try SubtitleFile.loadEmbedded(of: film, streamIndex: index).count, 1200)
        let seconds = Date().timeIntervalSince(started)
        var partial: [Int] = []
        for i in 1...60 {
            let token = IOInterruptToken()
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + seconds * Double(i) / 61) { token.cancel() }
            let count = await Task.detached { try? SubtitleFile.loadEmbedded(of: film, streamIndex: index, interrupt: token).count }.value
            if let count, count != 1200 { partial.append(count) }
        }
        XCTAssertEqual(partial, [], "lines of reads that were ended early and passed for the track")
    }
}

/// Lane S5: the player's side of the subtitle findings.
@MainActor
final class HuntS5SubtitlePlayerTests: XCTestCase {
    private var folder: URL!
    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("s5p-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    // check: the film and its frame-numbered subtitle file opened in one go
    func testMicroDVDOpenedTogetherWithTheFilmFollowsItsFrameRate() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let film = folder.appendingPathComponent("film.mkv")
        try FileManager.default.copyItem(at: Fixtures.make("s5-30fps.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 3), to: film)
        let subtitle = folder.appendingPathComponent("film.sub")
        try "{2500}{2550}Hello\n{2600}{2650}Two\n{2700}{2750}Three\n".write(to: subtitle, atomically: true, encoding: .utf8)
        for automatic in [false, true] {
            let preferences = Preferences(defaults: MemoryDefaults())
            preferences.autoLoadSubtitles = automatic
            let model = PlayerModel(preferences: preferences)
            defer { model.shutdown() }
            model.open(film, autoplay: false)
            model.loadSubtitleFile(subtitle)
            await wait { model.status == .ready && model.activeExternalSubtitleID != nil }
            let frameRate = try XCTUnwrap(model.info?.primaryVideo?.frameRate)
            XCTAssertEqual(model.externalSubtitles.first?.track.all.first?.start ?? 0, 2500 / frameRate, accuracy: 0.05, "found beside the film too: \(automatic)")
        }
    }

    // check: a format Reel cannot read is not taken for a film
    func testATTMLFileDoesNotTakeAFilmsPlace() async throws {
        for ext in ["ttml", "dfxp"] {
            let url = folder.appendingPathComponent("film.\(ext)")
            try "<tt xmlns=\"http://www.w3.org/ns/ttml\"><body/></tt>".write(to: url, atomically: true, encoding: .utf8)
            XCTAssertEqual(WindowManager.dropPlan(for: [url], windowHasMedia: true)?.media, [])
            XCTAssertEqual(WindowManager.dropPlan(for: [url], windowHasMedia: true)?.subtitles, [url], "the drop is taken and answered")
            XCTAssertEqual(WindowManager.mediaURLs(in: [url]), [])
            XCTAssertThrowsError(try SubtitleFile.loadDetailed(url)) { XCTAssertTrue($0.localizedDescription.contains("cannot read \(ext.uppercased())"), $0.localizedDescription) }
            guard case .explain(let title, _) = WindowManager.subtitleOnlyOutcome(for: [url], windowHasMedia: false) else { return XCTFail("nothing is said") }
            XCTAssertEqual(title, "Reel cannot read these subtitles")
        }
    }

    // subtitles-8
    func testAPictureTrackThatCouldNotBeReadCanBeTriedAgain() async {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let url = folder.appendingPathComponent("gone.sup")
        model.listPictureSubtitle(SubtitleSidecars.File(url: url))
        let id = model.externalSubtitles.first?.id ?? ""
        model.readPendingSubtitle(id)
        XCTAssertNil(model.externalSubtitles.first?.pendingStream)
        await wait { model.externalSubtitles.first?.pendingStream != nil }
        XCTAssertNotNil(model.externalSubtitles.first?.pendingStream)
        model.shutdown()
    }

    // subtitles-9
    func testCancelingACaptionExportAlsoStopsAStalledRead() {
        let cancel = CaptionExportCancel()
        XCTAssertFalse(cancel.interrupt.isCancelled)
        cancel.cancel()
        XCTAssertTrue(cancel.interrupt.isCancelled)
    }

    // subtitles-11
    func testChangingTheTextEncodingKeepsTheSyncCorrection() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let video = try Fixtures.make("s5-sync.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 6)
        let subtitle = folder.appendingPathComponent("s5.srt")
        var bytes = Data("1\n00:00:01,000 --> 00:00:02,000\n".utf8)
        bytes.append(contentsOf: [0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2, 0x0A])
        try bytes.write(to: subtitle)
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.autoLoadSubtitles = false
        let model = PlayerModel(preferences: preferences)
        defer { model.shutdown() }
        model.open(video, autoplay: false)
        await wait { model.status == .ready }
        model.loadSubtitleFile(subtitle)
        await wait { model.activeExternalSubtitleID != nil }
        model.setTextEncoding(try XCTUnwrap(SubtitleTextEncoding.all.first { $0.id == "windows-1251" }))
        await wait { model.externalSubtitles.first?.track.all.first?.text == "Привет" }
        let key = try XCTUnwrap(model.activeSubtitleSyncKey)
        let before = try XCTUnwrap(model.currentSubtitleFingerprint())
        preferences.updateRememberedTracks(for: video) { $0.subtitleSync = RememberedSync(subtitle: key, offset: 1.5, rate: 1, fingerprint: before, split: true) }
        model.setTextEncoding(try XCTUnwrap(SubtitleTextEncoding.all.first { $0.id == "windows-1252" }))
        await wait { model.currentSubtitleFingerprint() != before }
        XCTAssertEqual(preferences.rememberedTracks(for: video)?.subtitleSync?.fingerprint, model.currentSubtitleFingerprint())
    }

    // subtitles-12
    func testAWholeFileSubtitleReadStopsWhenItIsReplacedOrTheVideoChanges() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let first = model.newSubtitleRead("second")
        let other = model.newSubtitleRead("save")
        let next = model.newSubtitleRead("second")
        XCTAssertTrue(first.isCancelled)
        XCTAssertFalse(other.isCancelled)
        model.shutdown()
        XCTAssertTrue(next.isCancelled)
        XCTAssertTrue(other.isCancelled)
    }
}

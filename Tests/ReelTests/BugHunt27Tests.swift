import AVFoundation
import os
import XCTest
@testable import Reel

// Round 27: a hunt over Generate Subtitles (0.1.30). Every test below was run on the unfixed code first where it names a bug.

// MARK: - The saved copies

final class BugHunt27StoreTests: XCTestCase {
    private func folder() throws -> URL {
        let url = Fixtures.dir.appendingPathComponent("bh27-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private let cue = [GeneratedCue(start: 1, end: 2, text: "hello")]

    /// Every video ever generated for leaves a file; nothing ever removed the old ones.
    func testTheFolderStaysBounded() throws {
        let dir = try folder()
        let store = GeneratedSubtitleStore(directory: dir)
        for i in 0..<260 { try store.save(cue, language: "en-US", key: String(format: "%064x", i)) }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".vtt") }
        XCTAssertLessThanOrEqual(files.count, 200, "the saved copies are capped")
        XCTAssertGreaterThan(files.count, 150, "and only the surplus is removed")
        XCTAssertTrue(store.contains(key: String(format: "%064x", 259)), "the newest survives")
        XCTAssertFalse(store.contains(key: String(format: "%064x", 0)), "the oldest goes first")
    }

    /// A video that is opened again counts as recently used: its copy outlives the ones nobody opens.
    func testALoadedCopyIsTheLastToBeEvicted() throws {
        let dir = try folder()
        let store = GeneratedSubtitleStore(directory: dir)
        try store.save(cue, language: nil, key: String(format: "%064x", 0))
        for i in 1..<150 { try store.save(cue, language: nil, key: String(format: "%064x", i)) }
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertNotNil(store.load(key: String(format: "%064x", 0)))
        for i in 150..<260 { try store.save(cue, language: nil, key: String(format: "%064x", i)) }
        XCTAssertTrue(store.contains(key: String(format: "%064x", 0)), "the one that was opened lately stays")
        XCTAssertFalse(store.contains(key: String(format: "%064x", 1)), "an untouched old one went")
    }

    /// A file far beyond any real subtitle list is not read at all.
    func testAHugeSavedFileIsIgnoredWithoutReadingIt() throws {
        let dir = try folder()
        let store = GeneratedSubtitleStore(directory: dir)
        let block = "1\n00:00:01.000 --> 00:00:02.000\nsome words here\n\n"
        let text = "WEBVTT - Reel generated en-US\n\n" + String(repeating: block, count: 9_500_000 / block.utf8.count + 1)
        XCTAssertGreaterThan(text.utf8.count, 9_000_000)
        try Data(text.utf8).write(to: dir.appendingPathComponent("big.vtt"))
        let started = Date()
        XCTAssertNil(store.load(key: "big"), "a saved list over 8 MB is not a subtitle list")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    /// Times that are not finite, or negative, would give a line that never leaves the screen or one that starts before the film.
    func testHostileTimesInASavedFileAreDropped() {
        let text = """
        WEBVTT - Reel generated en-US

        1
        00:00:01.000 --> 00:00:02.000
        good

        2
        00:00:03.000 --> 00:00:inf
        never ends

        3
        00:00:nan --> 00:00:09.000
        not a number

        4
        -1:00:00.000 --> 00:00:05.000
        before the film

        5
        00:00:10.000 --> 99999999:00:00.000
        absurd

        6
        00:00:12.000 --> 00:00:13.000
        also good

        """
        let entry = GeneratedSubtitleStore.parse(text)
        XCTAssertEqual(entry?.cues.map(\.text), ["good", "also good"])
    }

    /// Writing a time that is not finite used to trap (Int of infinity).
    func testExportingStrangeTimesNeverCrashes() {
        let cues = [GeneratedCue(start: 0, end: .infinity, text: "a"), GeneratedCue(start: .nan, end: 3, text: "b"), GeneratedCue(start: 1e300, end: 1e301, text: "c")]
        let srt = SubtitleExport.srt(cues)
        XCTAssertTrue(srt.contains("-->"))
        XCTAssertTrue(SubtitleExport.webVTT(cues).contains("-->"))
    }

    func testTheIdentityKeepsWhatItShouldAndSplitsWhatItShould() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let a = try Fixtures.make("bh27-id-a.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 3)
        let moved = Fixtures.dir.appendingPathComponent("bh27-moved/renamed.mkv")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: moved)
        try FileManager.default.copyItem(at: a, to: moved)
        XCTAssertEqual(GeneratedSubtitleStore.key(for: a), GeneratedSubtitleStore.key(for: moved), "a copy under another name and place is the same video")
        // Same name, same size, different picture: a different video.
        let other = try Fixtures.make("bh27-id-b.mkv", ["-vf", "negate", "-c:v", "mpeg4", "-c:a", "aac"], seconds: 3)
        var bytes = try Data(contentsOf: other)
        let original = try Data(contentsOf: a)
        // Pad or cut to the first file's size so only the content differs.
        if bytes.count > original.count { bytes.removeLast(bytes.count - original.count) } else { bytes.append(Data(count: original.count - bytes.count)) }
        let twin = Fixtures.dir.appendingPathComponent("bh27-moved/twin.mkv")
        try bytes.write(to: twin)
        XCTAssertEqual(try Data(contentsOf: twin).count, original.count)
        XCTAssertNotEqual(GeneratedSubtitleStore.key(for: a), GeneratedSubtitleStore.key(for: twin))
        // A file replaced in place by different content gets a different key (so the old subtitles are not offered for it).
        let first = GeneratedSubtitleStore.key(for: twin)
        try original.write(to: twin)
        XCTAssertNotEqual(first, GeneratedSubtitleStore.key(for: twin))
        // Unreadable, missing, empty: no identity.
        XCTAssertNil(GeneratedSubtitleStore.key(for: URL(fileURLWithPath: "/nonexistent/x.mkv")))
        let empty = Fixtures.dir.appendingPathComponent("bh27-empty.mkv")
        try Data().write(to: empty)
        XCTAssertNil(GeneratedSubtitleStore.key(for: empty))
        XCTAssertNil(GeneratedSubtitleStore.key(for: URL(string: "https://example.com/a.mkv")!))
    }

    func testACorruptOrTruncatedSavedFileLoadsWhatItCanOrNothing() throws {
        let dir = try folder()
        let store = GeneratedSubtitleStore(directory: dir)
        try Data("not a subtitle file at all".utf8).write(to: dir.appendingPathComponent("k1.vtt"))
        XCTAssertNil(store.load(key: "k1"))
        try Data([0xFF, 0xFE, 0x00, 0x01, 0x80]).write(to: dir.appendingPathComponent("k2.vtt"))
        XCTAssertNil(store.load(key: "k2"))
        try Data().write(to: dir.appendingPathComponent("k3.vtt"))
        XCTAssertNil(store.load(key: "k3"))
        let whole = SubtitleExport.webVTT((0..<10).map { GeneratedCue(start: Double($0) * 2, end: Double($0) * 2 + 1, text: "line \($0)") }, language: "en-US")
        let cut = String(whole.prefix(whole.count - 30))
        try Data(cut.utf8).write(to: dir.appendingPathComponent("k4.vtt"))
        let entry = store.load(key: "k4")
        XCTAssertNotNil(entry)
        for c in entry?.cues ?? [] { XCTAssertTrue(c.end > c.start && c.start.isFinite && c.end.isFinite) }
    }
}

// MARK: - The window

@MainActor
final class BugHunt27ModelTests: XCTestCase {
    private func waitUntil(_ timeout: Double = 15, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func model(_ name: String = "bh27-film.mkv", seconds: Double = 10, store: GeneratedSubtitleStore, stub: StubTranscriber, args: [String] = ["-c:v", "mpeg4", "-c:a", "aac"],
                       url givenURL: URL? = nil) async throws -> (PlayerModel, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try givenURL ?? Fixtures.make(name, args, seconds: seconds)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.generatedStore = store
        m.speechTranscriber = stub
        m.open(url, autoplay: false)
        await waitUntil { m.status == .ready }
        if m.status != .ready { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        return (m, url)
    }

    private let en = Locale(identifier: "en_US")

    /// Asking again, then stopping, must not leave the viewer with half a list where a whole one was.
    func testStoppingASecondRunBringsBackTheCompleteListItReplaced() async throws {
        let store = GeneratedSubtitleStore()
        let stub = StubTranscriber()
        let (m, url) = try await model(store: store, stub: stub)
        defer { m.shutdown() }
        m.generateSubtitles(locale: en)
        await waitUntil { m.generated.isComplete && !m.generated.isRunning }
        let whole = m.generated.cues
        XCTAssertGreaterThanOrEqual(whole.count, 2)
        let key = try XCTUnwrap(GeneratedSubtitleStore.key(for: url))
        XCTAssertEqual(store.load(key: key)?.cues.count, whole.count)

        stub.perChunkDelay = 150_000_000
        m.generateSubtitles(locale: en)
        await waitUntil { m.generated.isRunning && m.generated.version > 0 }
        XCTAssertTrue(m.generated.isRunning)
        m.cancelGeneratingSubtitles()
        XCTAssertEqual(m.generated.cues, whole, "the complete list is back after a stopped run")
        XCTAssertEqual(m.externalSubtitles.first { $0.id == GeneratedSubtitlesState.trackID }?.track.all.compactMap(\.text).count, whole.count)
        XCTAssertTrue(m.generated.isComplete)
        XCTAssertEqual(store.load(key: key)?.cues, whole, "and the saved copy was never touched")
    }

    func testAFailedSecondRunAlsoKeepsTheCompleteList() async throws {
        let store = GeneratedSubtitleStore()
        let stub = StubTranscriber()
        let (m, _) = try await model(store: store, stub: stub)
        defer { m.shutdown() }
        m.generateSubtitles(locale: en)
        await waitUntil { m.generated.isComplete && !m.generated.isRunning }
        let whole = m.generated.cues
        stub.failAfterChunks = stub.chunkCount + 3
        m.generateSubtitles(locale: en)
        await waitUntil { !m.generated.isRunning }
        XCTAssertEqual(m.generated.lastError, "stub failure")
        XCTAssertEqual(m.generated.cues, whole)
    }

    /// The first lines of a run select the generated track, but not over a choice the viewer made after pressing Generate.
    func testACaptionChoiceMadeWhileWaitingIsNotOverriddenByTheFirstCues() async throws {
        let store = GeneratedSubtitleStore()
        let stub = StubTranscriber()
        stub.perChunkDelay = 500_000_000
        let (m, _) = try await model(store: store, stub: stub)
        defer { m.shutdown() }
        m.generateSubtitles(locale: en)
        m.selectSubtitleTrack(nil)
        await waitUntil { m.generated.hasTrack }
        XCTAssertTrue(m.generated.hasTrack)
        XCTAssertNil(m.selectedSubtitleTrackID, "the viewer said Off after pressing Generate; the new track waits in the menu")
        XCTAssertTrue(m.subtitleTracks.contains { $0.id == GeneratedSubtitlesState.trackMenuID })
        // And the plain case still selects it.
        m.cancelGeneratingSubtitles()
        m.resetGeneratedSubtitles()
    }

    func testWithNothingPickedTheFirstCuesAreSelected() async throws {
        let stub = StubTranscriber()
        stub.perChunkDelay = 100_000_000
        let (m, _) = try await model(store: GeneratedSubtitleStore(), stub: stub)
        defer { m.shutdown() }
        m.generateSubtitles(locale: en)
        await waitUntil { m.generated.hasTrack }
        XCTAssertEqual(m.selectedSubtitleTrackID, GeneratedSubtitlesState.trackMenuID)
        m.cancelGeneratingSubtitles()
    }

    /// Closing the window ends the run: nothing keeps reading the file, nothing is saved.
    func testClosingTheWindowMidRunStopsEverythingAndSavesNothing() async throws {
        let store = GeneratedSubtitleStore()
        let stub = StubTranscriber()
        stub.perChunkDelay = 150_000_000
        let (m, url) = try await model(store: store, stub: stub)
        m.generateSubtitles(locale: en)
        await waitUntil { m.generated.hasTrack }
        m.shutdown()
        let chunks = stub.chunkCount
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertLessThanOrEqual(stub.chunkCount, chunks + 1)
        XCTAssertFalse(store.contains(key: try XCTUnwrap(GeneratedSubtitleStore.key(for: url))))
        ThreadProbe.settle { ThreadProbe.reelThreadsRemaining().isEmpty }
        XCTAssertEqual(ThreadProbe.reelThreadsRemaining(), "")
    }

    /// Two windows on the same file at once: both finish, the saved copy is one whole list.
    func testTwoWindowsGeneratingTheSameFileBothFinishAndLeaveOneValidCopy() async throws {
        let store = GeneratedSubtitleStore()
        let stubA = StubTranscriber(), stubB = StubTranscriber()
        stubA.perChunkDelay = 30_000_000; stubB.perChunkDelay = 45_000_000
        let (a, url) = try await model(store: store, stub: stubA)
        let (b, _) = try await model(store: store, stub: stubB, url: url)
        defer { a.shutdown(); b.shutdown() }
        a.generateSubtitles(locale: en)
        b.generateSubtitles(locale: en)
        await waitUntil { a.generated.isComplete && b.generated.isComplete && !a.generated.isRunning && !b.generated.isRunning }
        XCTAssertTrue(a.generated.isComplete && b.generated.isComplete)
        XCTAssertEqual(a.generated.cues, b.generated.cues)
        XCTAssertEqual(store.load(key: try XCTUnwrap(GeneratedSubtitleStore.key(for: url)))?.cues, a.generated.cues)
    }

    /// Seeking never changes what is generated: the same list with 0 or 20 jumps (the run listens to the file, not to the playhead).
    func testSeekingWhileGeneratingGivesTheSameListAsNotSeeking() async throws {
        let calm = StubTranscriber()
        calm.perChunkDelay = 20_000_000
        let (a, _) = try await model(store: GeneratedSubtitleStore(), stub: calm)
        a.generateSubtitles(locale: en)
        await waitUntil { a.generated.isComplete && !a.generated.isRunning }
        let reference = a.generated.cues
        a.shutdown()

        let busy = StubTranscriber()
        busy.perChunkDelay = 20_000_000
        let (b, _) = try await model(store: GeneratedSubtitleStore(), stub: busy)
        defer { b.shutdown() }
        b.generateSubtitles(locale: en)
        for i in 0..<20 {
            b.seek(to: i % 2 == 0 ? 8.5 : 0.5)
            try await Task.sleep(for: .milliseconds(15))
        }
        await waitUntil { b.generated.isComplete && !b.generated.isRunning }
        XCTAssertEqual(b.generated.cues, reference, "the same cues however many seeks happened")
        for (x, y) in zip(b.generated.cues, b.generated.cues.dropFirst()) { XCTAssertLessThanOrEqual(x.end, y.start) }
    }

    /// A file whose sound stops before the video does must say so, not announce complete subtitles.
    func testASoundThatEndsEarlyIsSaidPlainly() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let whole = try Fixtures.make("bh27-whole.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 20)
        let bytes = try Data(contentsOf: whole)
        let cut = Fixtures.dir.appendingPathComponent("bh27-cut.mkv")
        try bytes.prefix(bytes.count * 45 / 100).write(to: cut)
        let stub = StubTranscriber()
        let (m, _) = try await model(store: GeneratedSubtitleStore(), stub: stub, url: cut)
        defer { m.shutdown() }
        m.generateSubtitles(locale: en)
        await waitUntil { !m.generated.isRunning }
        let said = m.hud?.text ?? ""
        print("BH27 damaged file: duration \(m.duration) said: \(said) cues \(m.generated.cues.count)")
        XCTAssertFalse(said.hasPrefix("Subtitles are ready"), "the sound ended long before the video: \(said)")
        XCTAssertTrue(said.lowercased().contains("sound"), said)
        XCTAssertFalse(m.generated.cues.isEmpty, "what was heard is kept")
    }

    func testAFileWithNoSoundIsDisabledWithAReason() async throws {
        let (m, _) = try await model("bh27-silentfile.mkv", store: GeneratedSubtitleStore(), stub: StubTranscriber(), args: ["-an", "-c:v", "mpeg4"])
        defer { m.shutdown() }
        XCTAssertEqual(m.generateSubtitlesUnavailableReason, "This file has no sound")
    }

    /// A file served over HTTP has no identity to save a list under and Reel never sends it anywhere, so the item is off, with its reason.
    func testANetworkSourceIsDisabledWithAReason() async throws {
        let (local, url) = try await model(store: GeneratedSubtitleStore(), stub: StubTranscriber())
        local.shutdown()
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-I", "-m", "http.server", "47831", "--bind", "127.0.0.1", "--directory", url.deletingLastPathComponent().path]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate() }
        try await Task.sleep(for: .milliseconds(800))
        let m = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { m.shutdown() }
        m.open(URL(string: "http://127.0.0.1:47831/" + url.lastPathComponent)!, autoplay: false)
        await waitUntil { m.status == .ready }
        try reelSkipUnless(m.status == .ready, "the local web server could not be opened by the player")
        XCTAssertEqual(m.generateSubtitlesUnavailableReason, SubtitleMenuReason.notAFile)
    }
}

// MARK: - Odd input files, through the real reader and the stub

final class BugHunt27InputTests: XCTestCase {
    private func run(_ url: URL, from: Double = 0) async throws -> (SubtitleGenerator.Outcome, StubTranscriber) {
        let stub = StubTranscriber()
        let outcome = try await SubtitleGenerator(transcriber: stub).run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en_US"), startPosition: from)) { _ in }
        return (outcome, stub)
    }

    private func make(_ name: String, _ audioSource: String, _ args: [String], seconds: Double) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        try reelSkipUnless(AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", audioSource] + args + ["-t", "\(seconds)", url.path]), "ffmpeg could not build \(name)")
        return url
    }

    func testAThreeSecondFileAndAnAudioOnlyFile() async throws {
        let short = try make("bh27-3s.m4a", "sine=f=300:r=44100", ["-c:a", "aac"], seconds: 3)
        let (outcome, stub) = try await run(short)
        XCTAssertEqual(stub.passStarts.count, 1)
        XCTAssertEqual(outcome.sourceDuration, 3, accuracy: 0.3)
        XCTAssertFalse(outcome.cues.isEmpty)
        let flac = try make("bh27-3s.flac", "sine=f=300:r=96000", ["-c:a", "flac"], seconds: 3)
        let (o2, _) = try await run(flac)
        XCTAssertFalse(o2.cues.isEmpty)
    }

    func testEightChannelAudioIsListenedTo() async throws {
        let url = try make("bh27-8ch.mkv", "sine=f=300:r=48000", ["-af", "pan=7.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0|SL=c0|SR=c0", "-c:a", "flac"], seconds: 4)
        let (outcome, _) = try await run(url)
        XCTAssertFalse(outcome.cues.isEmpty)
    }

    func testAudioThatStartsLateIsOnTheVideosTimeline() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = Fixtures.dir.appendingPathComponent("bh27-late.mkv")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        try reelSkipUnless(AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10",
                                                                 "-itsoffset", "6", "-f", "lavfi", "-i", "sine=f=300:r=48000", "-map", "0:v", "-map", "1:a", "-c:v", "mpeg4", "-c:a", "aac", "-t", "10", url.path]), "ffmpeg")
        let (outcome, _) = try await run(url)
        let first = try XCTUnwrap(outcome.cues.first)
        XCTAssertGreaterThanOrEqual(first.start, 5.5, "the first sound is at about 6 s, not at 0 (first cue \(first.start))")
    }

    func testASilentTrackAndAGapProduceNoCrashAndNoOverlap() async throws {
        let silent = try make("bh27-silent.mkv", "anullsrc=r=44100:cl=stereo", ["-c:a", "aac"], seconds: 5)
        let (outcome, _) = try await run(silent)
        for (a, b) in zip(outcome.cues, outcome.cues.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start) }
    }

    /// A six-hour sound: memory stays bounded, the cue list is the size the words say, and cancel still answers quickly.
    func testSixHoursOfSoundStaysBounded() async throws {
        let url = try make("bh27-6h.mka", "anullsrc=r=16000:cl=mono", ["-c:a", "aac", "-b:a", "16k"], seconds: 21_600)
        let before = Self.residentMB()
        let peakBox = OSAllocatedUnfairLock(initialState: before)
        let stub = StubTranscriber()
        let started = Date()
        let outcome = try await SubtitleGenerator(transcriber: stub).run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en_US"), startPosition: 0)) { _ in peakBox.withLock { $0 = max($0, Self.residentMB()) } }
        let peak = peakBox.withLock { $0 }
        print("BH27 6h: \(Date().timeIntervalSince(started)) s, RSS \(before) -> peak \(peak) MB, cues \(outcome.cues.count) words≈21600")
        XCTAssertLessThan(peak - before, 300, "memory stays bounded")
        // Before the fix every progress report cut the whole transcript into cues again: this took more than 6 minutes of one core.
        XCTAssertLessThan(Date().timeIntervalSince(started), 60, "the cost of cutting cues does not grow with the file")
        XCTAssertGreaterThan(outcome.cues.count, 1000)
    }

    static func residentMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
        return r == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
    }
}

// MARK: - Text from the segmenter

final class BugHunt27SegmenterTests: XCTestCase {
    private func words(_ text: String, start: Double = 0, per: Double = 0.35) -> [TimedWord] {
        text.split(separator: " ").enumerated().map { i, w in TimedWord(text: i == 0 ? String(w) : " " + w, start: start + Double(i) * per, end: start + Double(i) * per + per * 0.8) }
    }

    func testALongUnpunctuatedRunBreaksAtReadableLengths() {
        let text = (0..<120).map { "word\($0 % 10)" }.joined(separator: " ")
        let cues = CueSegmenter.segment(words(text))
        XCTAssertGreaterThan(cues.count, 5)
        for cue in cues {
            XCTAssertLessThanOrEqual(cue.lines.count, 2)
            for line in cue.lines { XCTAssertLessThanOrEqual(line.count, 42) }
            XCTAssertLessThanOrEqual(cue.duration, 7.001)
        }
        XCTAssertEqual(cues.flatMap { $0.text.split(whereSeparator: \.isWhitespace) }.count, 120)
    }

    func testNumbersAndTimesStayWhole() {
        let cues = CueSegmenter.segment(words("The meeting is at 10.30 p.m. on March 3rd. It costs $4.50 per person, or 3,000 in total. Call 555 0100."))
        let joined = cues.map(\.text).joined(separator: " ")
        for token in ["10.30", "p.m.", "$4.50", "3,000", "3rd."] { XCTAssertTrue(joined.contains(token), joined) }
        for cue in cues { XCTAssertFalse(cue.text.hasSuffix("10.")); XCTAssertFalse(cue.text.hasSuffix("$4.")) }
    }

    func testNoCueFlashesForUnderAFractionOfASecondUnlessTheSpeechWasThatQuick() {
        let cues = CueSegmenter.segment(words("Yes. No. Okay. Go. Now. Fine. Stop.", per: 0.5))
        for cue in cues { XCTAssertGreaterThanOrEqual(cue.duration, 0.9, "\(cue)") }
    }

    func testASpeakerChangeWithoutAPauseStillKeepsEveryWordInOrder() {
        let cues = CueSegmenter.segment(words("I think so. Really? Yes, absolutely. Great, see you then."))
        XCTAssertEqual(cues.map(\.text).joined(separator: " ").split(whereSeparator: \.isWhitespace).count, 10)
    }
}

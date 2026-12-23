import AVFoundation
import CFFmpeg
import XCTest
@testable import Reel

/// Tests make scratch defaults suites ("ReelBugHunt2-<UUID>", "reel.a11y.<UUID>" …); each one leaves a plist in
/// ~/Library/Preferences. A year of runs left over a thousand. Files that appear during a run are removed when it ends;
/// anything that was there before the run started is never touched.
final class SuiteLitterSweeper: NSObject, XCTestObservation {
    static let prefixes = ["ReelBugHunt", "ReelHunt", "ReelThumbLoop", "reel.a11y.", "reel.locale.", "reel.", "Reel"]
    static let shared = SuiteLitterSweeper()
    static let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
    private var before: Set<String>?

    /// Plists that look like a test suite: a known prefix followed by a dash or dot and a UUID, before ".plist".
    static func isSuiteFile(_ name: String) -> Bool {
        guard name.hasSuffix(".plist"), prefixes.contains(where: { name.hasPrefix($0) }) else { return false }
        let stem = String(name.dropLast(".plist".count))
        guard stem.count >= 36 else { return false }
        return UUID(uuidString: String(stem.suffix(36))) != nil
    }

    static func sweep(in folder: URL, keeping: Set<String>) -> Int {
        var removed = 0
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where isSuiteFile(name) && !keeping.contains(name) {
            if (try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))) != nil { removed += 1 }
        }
        return removed
    }

    static func install() {
        guard shared.before == nil else { return }
        shared.before = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        XCTestObservationCenter.shared.addTestObserver(shared)
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        _ = Self.sweep(in: Self.folder, keeping: before ?? [])
    }
}

/// Round 9: tests and debug flags must never touch the owner's real state; security of what 0.1.5–0.1.8 added.
@MainActor
final class BugHunt9Tests: XCTestCase {
    override class func setUp() { SuiteLitterSweeper.install() }

    func testSweeperRemovesOnlySuiteFilesThatAppearedDuringTheRun() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bh9-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = "ReelBugHunt2-\(UUID().uuidString).plist"
        let new1 = "reel.a11y.\(UUID().uuidString).plist"
        let new2 = "ReelHunt7-\(UUID().uuidString).plist"
        let owner = ["Reel.plist", "local.reel.app.plist", "com.apple.finder.plist", "reel.a11y.notes.plist"]
        for name in [old, new1, new2] + owner { try Data().write(to: dir.appendingPathComponent(name)) }
        XCTAssertEqual(SuiteLitterSweeper.sweep(in: dir, keeping: [old]), 2)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        XCTAssertEqual(left, Set([old] + owner))
    }

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private var reelBinary: URL {
        Bundle(for: BugHunt9Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
    }

    // MARK: - 1. Real state

    /// The shared preferences are what the app, the debug flags and any test that builds a PlayerModel without its own
    /// suite write to. While a test or a debug flag runs they must not be the user's real domain.
    func testSharedPreferencesAreIsolatedWhileTesting() {
        XCTAssertTrue(StateIsolation.isActive)
        let key = "volume"
        let before = UserDefaults.standard.object(forKey: key) as? Double
        let prefs = Preferences.shared
        let original = prefs.volume
        defer { prefs.volume = original }
        prefs.volume = 0.4242
        XCTAssertEqual(UserDefaults.standard.object(forKey: key) as? Double, before, "Preferences.shared wrote to the real defaults domain")
    }

    func testRecentFilesDoNotReachTheSystemRecentList() {
        let url = fixture("bands-sdr.mp4")
        let before = NSDocumentController.shared.recentDocumentURLs
        let recents = RecentFiles()
        recents.note(url)
        XCTAssertEqual(NSDocumentController.shared.recentDocumentURLs, before, "RecentFiles added to the real Open Recent list")
        XCTAssertEqual(recents.urls.first, url, "the in-memory list still works")
    }

    private func run(_ arguments: [String], environment: [String: String] = [:], timeout: TimeInterval = 40) throws -> String {
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: reelBinary.path), "no Reel binary next to the tests")
        let process = Process()
        process.executableURL = reelBinary
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(timeout)
        DispatchQueue.global().async {
            while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
            if process.isRunning { process.terminate() }
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// The unbundled binary's defaults domain is its own name.
    private func realDomain() -> NSDictionary {
        (UserDefaults.standard.persistentDomain(forName: "Reel") ?? [:]) as NSDictionary
    }

    func testDecodeTestLeavesRealDefaultsAndRecentsAlone() throws {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("bh9-\(UUID().uuidString.prefix(8)).mp4")
        try FileManager.default.copyItem(at: fixture("bands-sdr.mp4"), to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        let before = realDomain()
        // REEL_ENGINE makes --decode-test write the engine preference.
        let engine = (before["engineMode"] as? String) == "native" ? "extended" : "native"
        _ = try run(["--decode-test", copy.path, "1"], environment: ["REEL_ENGINE": engine])
        let after = realDomain()
        if let original = before["engineMode"] as? String, after["engineMode"] as? String != original {
            // Put the owner's value back before failing.
            UserDefaults.standard.setPersistentDomain(before as? [String: Any] ?? [:], forName: "Reel")
            _ = original
        }
        XCTAssertEqual(after["engineMode"] as? String, before["engineMode"] as? String, "--decode-test changed the real engine preference")
        XCTAssertTrue(after.isEqual(to: before), "--decode-test changed the real defaults domain")
        let menu = try run(["--menus"])
        XCTAssertFalse(menu.contains(copy.lastPathComponent), "--decode-test added its file to the real Open Recent list")
    }

    // MARK: - 2. Hostile files next to the video

    /// A named pipe that nobody writes to: open(2) on it blocks forever.
    private func makeFIFO(_ name: String) throws -> (url: URL, release: () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bh9-fifo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        XCTAssertEqual(mkfifo(url.path, 0o600), 0)
        // Unblocks a reader that did get stuck, so a failing run does not leave a thread behind.
        return (url, {
            let fd = open(url.path, O_WRONLY | O_NONBLOCK)
            if fd >= 0 { close(fd) }
            try? FileManager.default.removeItem(at: dir)
        })
    }

    /// Runs `work` off the main thread; false when it has not returned after `seconds`.
    private func finishes(within seconds: TimeInterval, _ work: @escaping @Sendable () -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { work(); done.signal() }
        return done.wait(timeout: .now() + seconds) == .success
    }

    func testASubtitleThatIsAPipeDoesNotHangTheLoader() throws {
        let (url, release) = try makeFIFO("Movie.srt")
        defer { release() }
        XCTAssertTrue(finishes(within: 4) { _ = try? SubtitleFile.load(url) }, "loading a named pipe called Movie.srt never returned")
    }

    func testAnEpisodeThatIsAPipeDoesNotHangTheDemuxer() throws {
        let (url, release) = try makeFIFO("Episode 2.mkv")
        defer { release() }
        XCTAssertTrue(finishes(within: 4) { _ = try? Demuxer(url: url) }, "opening a named pipe called Episode 2.mkv never returned")
    }

    /// A playlist or script on disk, opened by the main demuxer, the thumbnail demuxer or the playlist metadata reader
    /// (all of them `Demuxer`), must not open a network connection.
    func testALocalPlaylistCannotReachTheNetwork() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(listener, 8), 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) } }
        let port = UInt16(bigEndian: address.sin_port)
        _ = fcntl(listener, F_SETFL, O_NONBLOCK)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bh9-net-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let hls = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nhttp://127.0.0.1:\(port)/seg.ts\n#EXT-X-ENDLIST\n"
        let concat = "ffconcat version 1.0\nfile 'http://127.0.0.1:\(port)/a.mp4'\n"
        let sdp = "v=0\no=- 0 0 IN IP4 127.0.0.1\ns=x\nc=IN IP4 127.0.0.1\nt=0 0\nm=video \(port) RTP/AVP 96\na=rtpmap:96 H264/90000\n"
        for (name, body) in [("evil.m3u8", hls), ("evil.ffconcat", concat), ("evil.sdp", sdp), ("hls.mkv", hls), ("hls.mp4", hls)] {
            let url = dir.appendingPathComponent(name)
            try body.write(to: url, atomically: true, encoding: .utf8)
            _ = finishes(within: 8) { _ = try? Demuxer(url: url) }
        }
        let connection = accept(listener, nil, nil)
        XCTAssertLessThan(connection, 0, "a playlist on disk opened a network connection")
        if connection >= 0 { close(connection) }
    }

    // MARK: - 3. Bundle check

    private var projectRoot: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    private func shell(_ launch: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// check-bundle.sh against a copy of the built app with one defect, re-signed so the signature itself is fine.
    private func checkBroken(_ name: String, _ damage: (URL) throws -> Void) throws -> (status: Int32, output: String) {
        let app = projectRoot.appendingPathComponent("Reel.app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.path), "build the app first (./build-app.sh)")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bh9-bundle-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = dir.appendingPathComponent("Reel.app")
        XCTAssertEqual(try shell("/usr/bin/ditto", [app.path, copy.path]).status, 0)
        try damage(copy.appendingPathComponent("Contents/Frameworks"))
        _ = try shell("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", "--options", "runtime", copy.path])
        return try shell("/bin/bash", [projectRoot.appendingPathComponent("tools/check-bundle.sh").path, copy.path])
    }

    func testBundleCheckCatchesAMissingLibrary() throws {
        let result = try checkBroken("missing") { try FileManager.default.removeItem(at: $0.appendingPathComponent("libvmaf.3.dylib")) }
        XCTAssertNotEqual(result.status, 0, "a bundle without libvmaf (needed by libavfilter) passed the check:\n\(result.output)")
    }

    func testBundleCheckCatchesALibraryTheBundleDoesNotHold() throws {
        let result = try checkBroken("dangling") {
            let lib = $0.appendingPathComponent("libavfilter.12.dylib").path
            _ = try shell("/usr/bin/install_name_tool", ["-change", "@executable_path/../Frameworks/libvmaf.3.dylib", "@executable_path/../Frameworks/libnothere.dylib", lib])
        }
        XCTAssertNotEqual(result.status, 0, "a reference to a library that is not in the bundle passed:\n\(result.output)")
    }

    func testBundleCheckCatchesAnAbsolutePathOutsideTheSystem() throws {
        let result = try checkBroken("absolute") {
            let lib = $0.appendingPathComponent("libavfilter.12.dylib").path
            _ = try shell("/usr/bin/install_name_tool", ["-change", "@executable_path/../Frameworks/libvmaf.3.dylib", "/Users/someone/lib/libvmaf.3.dylib", lib])
        }
        XCTAssertNotEqual(result.status, 0, "an absolute path into a home folder passed:\n\(result.output)")
    }

    func testBundleCheckCatchesAnUnsignedLibrary() throws {
        let app = projectRoot.appendingPathComponent("Reel.app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.path))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bh9-bundle-unsigned-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = dir.appendingPathComponent("Reel.app")
        _ = try shell("/usr/bin/ditto", [app.path, copy.path])
        _ = try shell("/usr/bin/codesign", ["--remove-signature", copy.appendingPathComponent("Contents/Frameworks/libavfilter.12.dylib").path])
        let result = try shell("/bin/bash", [projectRoot.appendingPathComponent("tools/check-bundle.sh").path, copy.path])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("libavfilter.12.dylib is not signed"), result.output)
    }

    func testBundleCheckPassesTheRealBundle() throws {
        let app = projectRoot.appendingPathComponent("Reel.app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.path))
        let result = try shell("/bin/bash", [projectRoot.appendingPathComponent("tools/check-bundle.sh").path, app.path])
        XCTAssertEqual(result.status, 0, result.output)
    }

    // MARK: - 4. Bitmap subtitles after a seek

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// bitmap-dvdsub.mkv: a keyframe every 5 s; DVD subtitle cues at 2.0–14.0 s and 16.0–18.0 s (tools/make-bitmap-subtitle-fixture.sh).
    private func bitmapEngine() throws -> HybridEngine {
        let engine = try HybridEngine(url: fixture("bitmap-dvdsub.mkv"), options: EngineOptions())
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        engine.selectSubtitleTrack("s:2")
        spin(1)
        return engine
    }

    func testBitmapCueAfterTheKeyframeSurvivesASeekWithPositiveDelay() throws {
        let engine = try bitmapEngine()
        defer { engine.shutdown() }
        let track = try XCTUnwrap(engine.embeddedSubtitles)
        // 16.0–18.0 s shown 2 s late is on screen from 18 to 20 s. The keyframe before 19 s is at 15 s, so the cue is read again.
        engine.seek(to: 19)
        spin(5) { track.count > 0 }
        XCTAssertEqual(track.cues(at: 19 - 2).count, 1, "the bitmap cue was lost after a seek with a +2 s delay")
        XCTAssertTrue(track.cues(at: 17).first?.isBitmap ?? false)
    }

    /// A bitmap cue that began before the seek's keyframe (2.0–14.0 s, keyframes at 5 and 10 s) is not read again, and bitmap
    /// cues are not kept across a seek, so nothing is shown until the next cue. Same with a delay of 0.
    func testBitmapCueThatBeganBeforeTheKeyframeIsStillShownAfterASeek() throws {
        let engine = try bitmapEngine()
        defer { engine.shutdown() }
        let track = try XCTUnwrap(engine.embeddedSubtitles)
        engine.seek(to: 12)
        spin(3)
        XCTAssertEqual(track.cues(at: 12).count, 1, "the cue 2.0–14.0 s vanished after seeking to 12 s")
    }

    // MARK: - 5. Audio delay on the Dolby path after a PCM fallback

    /// The system renderer rejects the Dolby stream, the engine falls back to PCM for the rest of the file; the audio delay
    /// the user set (or that was remembered) must still be on every buffer afterwards, at the start of playback and after seeks.
    func testAudioDelaySurvivesTheFallbackToPCM() throws {
        try audioDelayAfterFallback()
    }

    private func audioDelayAfterFallback() throws {
        // A delay larger than anything the files' own timing could explain: a buffer from the start of the file lands at
        // 2.5 s on the clock, whatever the keyframe layout around the seek target is. Without the delay it lands near 0 or near 1.0.
        for file in ["dolby-ac3-20.mkv", "dolby-eac3-51.ts"] {
            let engine = try HybridEngine(url: fixture(file), options: EngineOptions())
            engine.simulateSystemAudioFailure = true
            engine.audioDelay = 2.5
            engine.load()
            engine.play()
            spin(6) { engine.systemAudioFallbackReason != nil && engine.firstAudioTimestamp != nil }
            XCTAssertNotNil(engine.systemAudioFallbackReason, file)
            spin(1) { engine.firstAudioTimestamp != nil }
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(engine.firstAudioTimestamp, file), 2.44, "\(file): audio after the fallback is not 2.5 s late")
            engine.seek(to: 1.0)
            spin(1.5)
            let afterFallback = try XCTUnwrap(engine.firstAudioTimestamp, file)
            XCTAssertGreaterThanOrEqual(afterFallback, 2.44, "\(file): audio after the fallback and a seek to 1.0 s is not 2.5 s late")
            // Changing the delay on the PCM path still restarts the audio on the new offset.
            let restartedAt = engine.currentTime
            engine.audioDelay = 0.5
            spin(1.5)
            let moved = try XCTUnwrap(engine.firstAudioTimestamp, file)
            // The restart begins at the clock (trimmed to it) or up to the delay later, never at the old run's 2.5 s offset.
            XCTAssertGreaterThanOrEqual(moved, restartedAt - 0.1, "\(file): audio did not restart at the new delay")
            XCTAssertLessThanOrEqual(moved, restartedAt + 0.6, "\(file): audio did not restart at the new delay")
            engine.shutdown()
        }
    }

    // MARK: - 6. Oversize subtitle files

    /// A text subtitle file next to the video is loaded without being asked. A real one is a few hundred kilobytes; a
    /// 100 MB "Movie.srt" took 14 s and a gigabyte of memory to read. Text subtitle files over 16 MB are refused.
    func testAHugeTextSubtitleFileIsRefusedQuickly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bh9-huge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Movie.srt")
        var text = ""
        for i in 1...260_000 { text += "\(i)\n00:00:\(String(format: "%02d", i % 60)),000 --> 00:00:\(String(format: "%02d", i % 60)),500\nLine \(i) of a long subtitle file\n\n" }
        XCTAssertGreaterThan(text.utf8.count, 17 * 1024 * 1024)
        try text.write(to: url, atomically: true, encoding: .utf8)
        let started = Date()
        XCTAssertThrowsError(try SubtitleFile.load(url), "a text subtitle file over 16 MB was read in full")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    // MARK: - 7. Debug flags clean up after themselves

    /// `--accessibility-dump` makes a folder of symlinks in the temp folder; it must not stay behind (27 had piled up).
    func testAccessibilityDumpLeavesNothingInTheTempFolder() async throws {
        try skipUnlessAccessibilityTests()
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: reelBinary.path), "no Reel binary next to the tests")
        let file = fixture("pattern-h264-aac.mp4")
        let binary = reelBinary
        // A child still running after 100 s (the 41-scene dump takes 40 to 55 s) is sampled (its stack goes to a file named in the failure message) and killed at 200 s.
        let outcome: (pid: Int32, status: Int32, sampleFile: String?) = await Task.detached { () -> (Int32, Int32, String?) in
            let process = Process()
            process.executableURL = binary
            process.arguments = ["--accessibility-dump", file.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            // The child's own watchdog would end it at 240 s; this test's limits sit inside that, so the test's sample is the one kept.
            do { try process.run() } catch { return (-1, -1, nil) }
            let id = process.processIdentifier
            let samplePath = FileManager.default.temporaryDirectory.appendingPathComponent("reel-bughunt9-hang-\(id).txt").path
            let sampled = SampleFlag()
            let sampler = DispatchWorkItem {
                guard process.isRunning else { return }
                let sample = Process()
                sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                sample.arguments = [String(id), "5", "-file", samplePath]
                sample.standardOutput = FileHandle.nullDevice
                sample.standardError = FileHandle.nullDevice
                if (try? sample.run()) != nil { sample.waitUntilExit(); sampled.value = true }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 100, execute: sampler)
            let killer = DispatchWorkItem { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 200, execute: killer)
            process.waitUntilExit()
            killer.cancel(); sampler.cancel()
            return (id, process.terminationStatus, sampled.value ? samplePath : nil)
        }.value
        let pid = outcome.pid
        XCTAssertGreaterThan(pid, 0)
        defer { try? FileManager.default.removeItem(atPath: FileManager.default.temporaryDirectory.appendingPathComponent("reel-bughunt9-hang-\(pid).txt").path) }
        XCTAssertNil(outcome.sampleFile, "the accessibility dump child \(pid) ran longer than 100 s; its stack is in \(outcome.sampleFile ?? "")")
        XCTAssertTrue([0, 1].contains(outcome.status), "the dump ended with status \(outcome.status) (3 = its own watchdog fired, see reel-hang-\(pid).txt in the temp folder)")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-ax-\(pid)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "a debug flag left \(folder.lastPathComponent) in the temp folder")
        let clip = FileManager.default.temporaryDirectory.appendingPathComponent("reel-bright-\(pid).mp4")
        XCTAssertFalse(FileManager.default.fileExists(atPath: clip.path))
    }
}

/// A flag set from a dispatch work item and read after the child has exited.
final class SampleFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return flag }
        set { lock.lock(); flag = newValue; lock.unlock() }
    }
}

import Darwin
import XCTest
@testable import Reel

/// Round H5: discs and disc images. The fixtures are generated (tools/make-disc-fixtures.py, nothing here is a real disc) and rebuilt on demand.
final class DiscTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let discs = root.appendingPathComponent("Fixtures/disc")

    /// A fixture folder or image, generated first when it is not there; skips when the tools to make it are missing.
    private func fixture(_ name: String, only: String) throws -> URL {
        let url = Self.discs.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try reelSkipUnless(FileManager.default.fileExists(atPath: "/opt/homebrew/bin/ffmpeg"), "ffmpeg is needed to build disc fixtures")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [Self.root.appendingPathComponent("tools/make-disc-fixtures.py").path, "--only", only]
            try process.run()
            process.waitUntilExit()
        }
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "could not build \(name)")
        return url
    }

    override func setUp() {
        // Tests read the structure in process: no helper process of the app's executable exists in a test host.
        DiscGuard.helperExecutable = nil
    }

    private func readAll(_ demuxer: Demuxer, limit: Int = 100_000) -> (packets: Int, lastVideoSeconds: Double, monotonic: Bool) {
        var packets = 0
        var last = -Double.infinity
        var monotonic = true
        let video = demuxer.info.primaryVideo!.index
        let base = demuxer.timeBase(video)
        while packets < limit, case .packet(let p) = demuxer.readPacket() {
            packets += 1
            guard p.streamIndex == video else { continue }
            let seconds = Double(p.dts) * Double(base.num) / Double(base.den)
            if seconds + 0.5 < last { monotonic = false }
            last = max(last, seconds)
        }
        return (packets, last, monotonic)
    }

    // MARK: Detection

    func testDetectsFoldersAndImagesByContent() throws {
        let dvd = try fixture("dvd-basic", only: "dvd")
        let iso = try fixture("dvd-basic.iso", only: "dvd")
        XCTAssertEqual(DiscDetector.detect(dvd)?.kind, .dvd)
        XCTAssertEqual(DiscDetector.detect(dvd.appendingPathComponent("VIDEO_TS"))?.kind, .dvd, "the VIDEO_TS folder itself")
        XCTAssertNotNil(DiscDetector.detect(iso), "an image is recognized from its volume descriptors")
        XCTAssertEqual(DiscDetector.classify(image: iso)?.kind, .dvd)
        let stray = FileManager.default.temporaryDirectory.appendingPathComponent("disc-test-not-a-disc-\(UUID().uuidString).iso")
        try Data(repeating: 0x41, count: 200_000).write(to: stray)
        defer { try? FileManager.default.removeItem(at: stray) }
        XCTAssertNil(DiscDetector.detect(stray), "a file named .iso with no volume descriptor is not a disc")
    }

    /// Found by the full run: looking inside an unknown file opened a named pipe, which can be opened only once (BugHunt23 saw SIGPIPE).
    func testDetectionNeverOpensAPipe() throws {
        let fifo = FileManager.default.temporaryDirectory.appendingPathComponent("disc-fifo-\(UUID().uuidString).iso")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        defer { unlink(fifo.path) }
        // If detection opened the pipe for reading, this would block forever (no writer): bound it.
        let done = expectation(description: "detect returns")
        DispatchQueue.global().async { XCTAssertNil(DiscDetector.detect(fifo)); done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    func testBlurayImageClassifiesAsBluray() throws {
        let iso = try fixture("bluray-basic.iso", only: "bluray")
        XCTAssertEqual(DiscDetector.classify(image: iso)?.kind, .bluray)
    }

    @MainActor
    func testWindowManagerTreatsADiscFolderAsOneMedia() throws {
        let dvd = try fixture("dvd-basic", only: "dvd")
        XCTAssertEqual(WindowManager.mediaURLs(in: [dvd]), [dvd])
        XCTAssertNotNil(WindowManager.dropPlan(for: [dvd], windowHasMedia: false))
        let plain = FileManager.default.temporaryDirectory
        XCTAssertTrue(WindowManager.mediaURLs(in: [plain]).isEmpty, "an ordinary folder is still not media")
    }

    // MARK: DVD

    func testDVDTitleStreamsChaptersAndPlayback() throws {
        for name in ["dvd-basic", "dvd-basic.iso"] {
            let demuxer = try Demuxer(url: try fixture(name, only: "dvd"))
            let info = demuxer.info
            XCTAssertEqual(info.container, "mpeg", name)
            XCTAssertEqual(info.duration, 12.2, accuracy: 0.3, name)
            XCTAssertEqual(info.chapters.count, 3, name)
            XCTAssertEqual(info.audioStreams.count, 2, name)
            XCTAssertEqual(info.audioStreams.map(\.language), ["eng", "deu"], name)
            XCTAssertEqual(info.subtitleStreams.count, 1, name)
            XCTAssertEqual(info.subtitleStreams.first?.language, "eng", name)
            XCTAssertEqual(demuxer.disc?.kind, .dvd)
            demuxer.setActiveStreams(Set(info.streams.map(\.index)))
            let result = readAll(demuxer)
            XCTAssertGreaterThan(result.packets, 200, name)
            XCTAssertEqual(result.lastVideoSeconds, 12.0, accuracy: 1.0, "timeline follows the title: \(name)")
            XCTAssertTrue(result.monotonic, "timestamps do not jump back: \(name)")
        }
    }

    func testDVDSeekLandsNearTheTarget() throws {
        let demuxer = try Demuxer(url: try fixture("dvd-basic", only: "dvd"))
        let video = try XCTUnwrap(demuxer.info.primaryVideo).index
        demuxer.setActiveStreams([video])
        let base = demuxer.timeBase(video)
        try demuxer.seek(to: 7.0)
        for _ in 0..<200 {
            guard case .packet(let p) = demuxer.readPacket() else { break }
            if p.streamIndex == video {
                let seconds = Double(p.pts) * Double(base.num) / Double(base.den)
                XCTAssertEqual(seconds, 7.0, accuracy: 1.2)
                return
            }
        }
        XCTFail("no video after the seek")
    }

    func testDVDMainTitleGuardsAndStructure() throws {
        let dvd = try XCTUnwrap(DiscDetector.detect(try fixture("dvd-basic", only: "dvd")))
        let titles = DiscRouter.titles(of: dvd)
        XCTAssertEqual(titles.count, 1)
        XCTAssertEqual(titles.first?.isMain, true, "the only title is the main one even when short")
        XCTAssertEqual(titles.first?.chapterCount, 3)
    }

    func testProtectedDVDIsRefusedWithOnePlainSentence() throws {
        let url = try fixture("dvd-protected", only: "protected")
        XCTAssertThrowsError(try Demuxer(url: url)) { error in
            XCTAssertEqual(error.localizedDescription, "This disc is copy-protected. Reel plays only unprotected discs.")
        }
    }

    func testTruncatedVOBPlaysWhatIsThereAndEnds() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("disc-truncated-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.copyItem(at: try fixture("dvd-basic", only: "dvd"), to: work)
        let vob = work.appendingPathComponent("VIDEO_TS/VTS_01_1.VOB")
        let handle = try FileHandle(forWritingTo: vob)
        try handle.truncate(atOffset: 1_000_000 + 700)     // ends in the middle of a sector
        try handle.close()
        let started = Date()
        let demuxer = try Demuxer(url: work)
        demuxer.setActiveStreams([try XCTUnwrap(demuxer.info.primaryVideo).index])
        let result = readAll(demuxer)
        XCTAssertGreaterThan(result.packets, 50)
        XCTAssertLessThan(Date().timeIntervalSince(started), 20, "a cut-off disc must not hang")
    }

    func testDamagedIFOIsRefusedNotCrashed() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("disc-damaged-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.copyItem(at: try fixture("dvd-basic", only: "dvd"), to: work)
        for name in ["VIDEO_TS.IFO", "VIDEO_TS.BUP", "VTS_01_0.IFO", "VTS_01_0.BUP"] {
            try Data(repeating: 0xFF, count: 4096).write(to: work.appendingPathComponent("VIDEO_TS/\(name)"))
        }
        XCTAssertThrowsError(try Demuxer(url: work))
    }

    // MARK: Blu-ray

    func testBlurayMainTitleAvoidsTheFakePlaylist() throws {
        for name in ["bluray-basic", "bluray-basic.iso"] {
            let demuxer = try Demuxer(url: try fixture(name, only: "bluray"))
            let titles = try XCTUnwrap(demuxer.disc).titles
            XCTAssertEqual(titles.count, 3, name)
            let main = try XCTUnwrap(titles.first(where: \.isMain))
            XCTAssertEqual(main.playlist, 0, "the 36 second playlist repeats two clips and is not the feature: \(name)")
            XCTAssertNotNil(titles.first(where: { $0.playlist == 2 })?.caution)
            XCTAssertEqual(demuxer.info.container, "mpegts")
            XCTAssertEqual(demuxer.info.duration, 12.0, accuracy: 0.3, name)
            XCTAssertEqual(demuxer.info.chapters.count, 3, name)
            XCTAssertEqual(demuxer.info.audioStreams.map(\.language), ["eng", "deu"], "the null packet PID is not a track: \(name)")
        }
    }

    func testBlurayPlaysAcrossTheClipJoinAndSeeks() throws {
        let demuxer = try Demuxer(url: try fixture("bluray-basic", only: "bluray"))
        let video = try XCTUnwrap(demuxer.info.primaryVideo).index
        demuxer.setActiveStreams([video])
        let result = readAll(demuxer)
        XCTAssertEqual(result.lastVideoSeconds, 12.0, accuracy: 1.0, "both clips play on one timeline")
        XCTAssertTrue(result.monotonic)
        try demuxer.seek(to: 8.0)
        let base = demuxer.timeBase(video)
        for _ in 0..<300 {
            guard case .packet(let p) = demuxer.readPacket() else { break }
            if p.streamIndex == video {
                XCTAssertEqual(Double(p.pts) * Double(base.num) / Double(base.den), 8.0, accuracy: 1.5)
                return
            }
        }
        XCTFail("no video after the seek")
    }

    func testBlurayTitleChoiceByURLFragment() throws {
        let url = try fixture("bluray-basic", only: "bluray")
        let titled = DiscSelection.url(url, choosing: 2)
        XCTAssertEqual(DiscSelection.choice(from: titled)?.title, 2)
        let demuxer = try Demuxer(url: titled)
        XCTAssertEqual(demuxer.disc?.layout.title.id, 2)
        XCTAssertNil(DiscSelection.choice(from: url), "no fragment means the main title")
    }

    // MARK: Hostile input

    func testGarbageImagesNeverCrashTheProbe() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("disc-fuzz-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let source = try Data(contentsOf: try fixture("dvd-basic.iso", only: "dvd"))
        var generator = SystemRandomNumberGenerator()
        for round in 0..<40 {
            var bytes = source
            // Damage the volume structure area and the start of the file system, where parsers look first.
            for _ in 0..<(1 + round % 8) {
                let offset = Int.random(in: 0x8000..<min(bytes.count, 0x30000), using: &generator)
                bytes[offset] = UInt8.random(in: 0...255, using: &generator)
            }
            if round % 5 == 0 { bytes = bytes.prefix(Int.random(in: 0x8000...0x20000, using: &generator)) }
            let url = work.appendingPathComponent("mutant-\(round).iso")
            try bytes.write(to: url)
            // Anything may come back (a disc, an error); the process must survive and not hang.
            let deadline = Date().addingTimeInterval(20)
            _ = try? Demuxer(url: url)
            XCTAssertLessThan(Date(), deadline)
        }
    }

    // MARK: Leaks

    func testOpenAndCloseCyclesLeakNeitherThreadsNorDescriptors() throws {
        let urls = [try fixture("dvd-basic", only: "dvd"), try fixture("bluray-basic", only: "bluray")]
        func descriptors() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
        for url in urls { autoreleasepool { _ = try? Demuxer(url: url) } }       // warm up (one-time caches)
        let fdBefore = descriptors()
        let threadsBefore = ThreadProbe.census()
        for i in 0..<60 {
            autoreleasepool {
                let demuxer = try? Demuxer(url: urls[i % 2])
                for _ in 0..<5 { _ = demuxer?.readPacket() }
            }
        }
        XCTAssertTrue(ThreadProbe.settle { ThreadProbe.census().total <= threadsBefore.total + 2 },
                      "threads grew: \(ThreadProbe.growth(from: threadsBefore, to: ThreadProbe.census()))")
        XCTAssertLessThanOrEqual(descriptors(), fdBefore + 2, "file descriptors leaked")
    }

    /// Found by the disc soak (seed 3605, dvd-basic.iso: descriptors 45 -> 84): each fixture on its own, reading deep and seeking like the player.
    func testEveryDiscKindClosesItsDescriptors() throws {
        func descriptors() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
        for name in ["dvd-basic", "dvd-basic.iso", "bluray-basic", "bluray-basic.iso"] {
            let url = try fixture(name, only: name.hasPrefix("dvd") ? "dvd" : "bluray")
            autoreleasepool { _ = try? Demuxer(url: url) }
            let before = descriptors()
            for _ in 0..<25 {
                autoreleasepool {
                    guard let demuxer = try? Demuxer(url: url) else { return }
                    for _ in 0..<40 { _ = demuxer.readPacket() }
                    try? demuxer.seek(to: 3)
                    for _ in 0..<40 { _ = demuxer.readPacket() }
                    try? demuxer.rewind()
                }
            }
            XCTAssertLessThanOrEqual(descriptors(), before + 2, "\(name) leaks descriptors")
        }
    }

    // MARK: Resume

    @MainActor
    func testWholeDiscOpenResumesTheTitleItWasLeftAt() throws {
        let disc = try fixture("bluray-basic", only: "bluray")
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        // Nothing remembered: the plain URL stays plain.
        XCTAssertNil(model.discResumeTarget(for: disc))
        // Title 2 was played and left at 40 s: opening the whole disc goes back there.
        let second = DiscSelection.url(disc, choosing: 2)
        model.noteDiscOpened(second)
        XCTAssertNil(model.discResumeTarget(for: disc), "no saved position yet, nothing to resume")
        model.preferences.savePosition(40, for: second, duration: 100)
        XCTAssertEqual(model.discResumeTarget(for: disc), second)
        // Play Main Title is explicit and never redirects.
        let main = DiscSelection.url(disc, choosing: nil, explicitMain: true)
        XCTAssertNil(model.discResumeTarget(for: main))
        XCTAssertNil(DiscSelection.choice(from: main)?.title)
        // Another disc is not affected, and an ordinary file is ignored.
        XCTAssertNil(model.discResumeTarget(for: Self.discs.appendingPathComponent("dvd-basic")))
        XCTAssertNil(model.discResumeTarget(for: Self.root.appendingPathComponent("Fixtures/bands-sdr.mp4")))
        // Finishing the title clears its position: the next whole-disc open starts normally.
        model.preferences.savePosition(nil, for: second)
        XCTAssertNil(model.discResumeTarget(for: disc))
    }

    // MARK: Menu

    @MainActor
    func testDiscMenuIsOffWithoutADisc() {
        let model = PlayerModel()
        XCTAssertNil(model.discSource)
        XCTAssertEqual(model.discTitles.count, 0)
        XCTAssertEqual(model.discUnavailableReason, MenuReasons.noVideo)
        XCTAssertFalse(model.canStepDiscTitle.next)
    }
}

/// DVD menus, end to end against the generated menu disc (tools/make-disc-fixtures.py --only menu): a first-play jump to the root menu
/// (a still with two buttons that jump to title 1 and title 2). Nothing here ran against a real disc.
final class DVDMenuTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func menuDisc() throws -> URL {
        let url = Self.root.appendingPathComponent("Fixtures/disc/dvd-menu")
        if !FileManager.default.fileExists(atPath: url.path) {
            try reelSkipUnless(FileManager.default.fileExists(atPath: "/opt/homebrew/bin/ffmpeg"), "ffmpeg is needed to build disc fixtures")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [Self.root.appendingPathComponent("tools/make-disc-fixtures.py").path, "--only", "menu"]
            try p.run(); p.waitUntilExit()
        }
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "could not build the menu disc")
        return url
    }

    /// Reads a stream on its own thread, like the demuxer does, until stopped.
    private final class Reader: @unchecked Sendable {
        let stream: DVDStream
        let token = IOInterruptToken()
        private(set) var bytes = 0
        private let lock = NSLock()
        init(_ stream: DVDStream) { self.stream = stream }
        func start() {
            stream.openingFinished()      // what the demuxer does once the streams are worked out
            let stream = self.stream, token = self.token
            Thread.detachNewThread { [self] in
                var buffer = [UInt8](repeating: 0, count: 32768)
                while !token.isCancelled {
                    let n = buffer.withUnsafeMutableBufferPointer { stream.read(into: $0.baseAddress!, capacity: 32768, interrupt: token) }
                    if n <= 0 { break }
                    lock.lock(); bytes += n; lock.unlock()
                    usleep(4_000)      // a player reads as fast as it plays, not as fast as it can
                }
            }
        }
        func stop() { token.cancel() }
    }

    /// Waits for `condition` while letting the main actor run (a test that is itself on the main actor cannot spin the run loop).
    @MainActor
    private func until(_ seconds: Double, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
        return condition()
    }

    @MainActor
    private func waitFor(_ what: String, seconds: Double = 15, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        return condition()
    }

    @MainActor
    func testMenuShowsButtonsSelectMovesAndActivateJumpsToTheRightTitle() throws {
        DiscGuard.helperExecutable = nil
        let source = try XCTUnwrap(DiscDetector.detect(try menuDisc()))
        let stream = try DVDStream(source: source, mode: .menu(.title))
        var latest = DVDMenuState()
        var destination: DVDDestination?
        stream.onMenuChanged = { latest = $0 }
        stream.onNavigatedAway = { destination = $0 }
        let reader = Reader(stream)
        reader.start()
        defer { reader.stop(); stream.close() }
        XCTAssertTrue(waitFor("two buttons") { latest.buttons.count == 3 && latest.selected == 1 }, "state: \(latest)")
        XCTAssertEqual(latest.buttons.map(\.number), [1, 2, 3])
        XCTAssertEqual(latest.buttons[0], DVDButtonRect(x0: 100, y0: 180, x1: 340, y1: 260, number: 1))
        XCTAssertTrue(latest.interactive)
        XCTAssertGreaterThan(latest.selectColor.alpha, 0, "the select color comes from the button table and the palette")
        XCTAssertTrue(waitFor("still") { stream.menuState.still }, "the menu waits for a choice")
        // right moves to button 2, left back to 1
        stream.moveSelection(.right)
        XCTAssertTrue(waitFor("select 2") { latest.selected == 2 }, "state: \(latest)")
        stream.moveSelection(.left)
        XCTAssertTrue(waitFor("select 1") { latest.selected == 1 })
        // hovering selects, activating the second jumps to title 2
        stream.select(button: 2)
        XCTAssertTrue(waitFor("hover 2") { latest.selected == 2 })
        stream.activateSelection()
        XCTAssertTrue(waitFor("title 2") { destination != nil }, "no jump")
        XCTAssertEqual(destination, .title(2, part: 1))
    }

    @MainActor
    func testActivatingTheFirstButtonPlaysTitleOneAndTheMenuReopens() throws {
        DiscGuard.helperExecutable = nil
        let source = try XCTUnwrap(DiscDetector.detect(try menuDisc()))
        let stream = try DVDStream(source: source, mode: .menu(.title))
        var destination: DVDDestination?
        var latest = DVDMenuState()
        stream.onNavigatedAway = { destination = $0 }
        stream.onMenuChanged = { latest = $0 }
        let reader = Reader(stream)
        reader.start()
        defer { reader.stop(); stream.close() }
        XCTAssertTrue(waitFor("button") { latest.interactive })
        stream.activate(button: 1)
        XCTAssertTrue(waitFor("jump") { destination != nil })
        XCTAssertEqual(destination, .title(1, part: 1))
    }

    @MainActor
    func testTheMenuCanBeCalledFromATitleAndTheDiscSaysWhichMenusItHas() throws {
        DiscGuard.helperExecutable = nil
        let source = try XCTUnwrap(DiscDetector.detect(try menuDisc()))
        let structure = try DVDStructure(path: source.root.path)
        let menus = structure.menuAvailability()
        XCTAssertTrue(menus.root)
        XCTAssertTrue(menus.title)
        XCTAssertTrue(menus.goUp, "the sub menu names the title menu as its parent")
        let plain = try XCTUnwrap(DiscDetector.detect(Self.root.appendingPathComponent("Fixtures/disc/dvd-basic")))
        XCTAssertFalse(try DVDStructure(path: plain.root.path).menuAvailability().any, "a disc without menus has none")
        let stream = try DVDStream(source: source, mode: .title(2))
        var destination: DVDDestination?
        stream.onNavigatedAway = { destination = $0 }
        let reader = Reader(stream)
        reader.start()
        defer { reader.stop(); stream.close() }
        XCTAssertTrue(waitFor("playing") { reader.bytes > 60_000 })
        XCTAssertTrue(stream.callMenu(.root))
        XCTAssertTrue(waitFor("menu") { destination == .menu }, "calling the menu from a title leaves for the menu: \(String(describing: destination))")
    }

    @MainActor
    func testAFiniteStillHoldsForItsTimeAndThenTheTitleEnds() throws {
        DiscGuard.helperExecutable = nil
        let source = try XCTUnwrap(DiscDetector.detect(try menuDisc()))
        let stream = try DVDStream(source: source, mode: .title(2))
        stream.openingFinished()
        let reader = Reader(stream)
        let started = Date()
        var finished: Date?
        let done = expectation(description: "read to the end")
        nonisolated(unsafe) let unsafeStream = stream
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 32768)
            let token = IOInterruptToken()
            while true {
                let n = buffer.withUnsafeMutableBufferPointer { unsafeStream.read(into: $0.baseAddress!, capacity: 32768, interrupt: token) }
                if n <= 0 { break }
            }
            finished = Date()
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        _ = reader
        defer { stream.close() }
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 1.8, "the cell holds its last picture for 2 seconds")
        XCTAssertNotNil(finished)
        XCTAssertEqual(stream.statistics().contains { $0.contains("still pictures: 1") }, true, "\(stream.statistics())")
    }

    @MainActor
    func testSubMenuAndGoUpOnTheLiveStream() throws {
        DiscGuard.helperExecutable = nil
        let source = try XCTUnwrap(DiscDetector.detect(try menuDisc()))
        let stream = try DVDStream(source: source, mode: .menu(.title))
        var latest = DVDMenuState()
        var destination: DVDDestination?
        stream.onMenuChanged = { latest = $0 }
        stream.onNavigatedAway = { destination = $0 }
        let reader = Reader(stream)
        reader.start()
        defer { reader.stop(); stream.close() }
        XCTAssertTrue(waitFor("menu") { latest.interactive })
        stream.activate(button: 3)          // the third button opens the sub menu (a second menu PGC), which still has the same buttons
        XCTAssertTrue(waitFor("sub menu") { stream.menuState.still && !latest.activated }, "\(latest)")
        XCTAssertNil(destination, "a sub menu stays in the menu")
        XCTAssertTrue(stream.goUp(), "the sub menu names the title menu above it")
        XCTAssertNil(destination)
        XCTAssertTrue(waitFor("back") { latest.interactive })
        // The menu above takes its first button first; pressing right until it moves is the same as a person doing it.
        var attempts = 0
        XCTAssertTrue(waitFor("selection", seconds: 10) {
            if latest.selected != 2, attempts < 100 { attempts += 1; stream.moveSelection(.right); RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            return latest.selected == 2
        }, "\(latest)")
    }

    func testOverlayScalesButtonsWithThePictureAndNamesThem() {
        let button = DVDButtonRect(x0: 100, y0: 180, x1: 340, y1: 260, number: 2)
        let full = DiscMenuOverlay.frame(of: button, pictureHeight: 480, in: CGRect(x: 0, y: 0, width: 720, height: 480))
        XCTAssertEqual(full, CGRect(x: 100, y: 180, width: 240, height: 80))
        let big = DiscMenuOverlay.frame(of: button, pictureHeight: 480, in: CGRect(x: 40, y: 20, width: 1440, height: 960))
        XCTAssertEqual(big, CGRect(x: 240, y: 380, width: 480, height: 160))
        let pixel = DiscMenuOverlay.pixel(at: CGPoint(x: 240, y: 380), pictureHeight: 480, in: CGRect(x: 40, y: 20, width: 1440, height: 960))
        XCTAssertEqual(pixel?.x, 100); XCTAssertEqual(pixel?.y, 180)
        XCTAssertNil(DiscMenuOverlay.pixel(at: CGPoint(x: 5, y: 5), pictureHeight: 480, in: CGRect(x: 40, y: 20, width: 1440, height: 960)))
        XCTAssertEqual(DiscMenuOverlay.label(for: 2, of: 3), "Button 2")
        XCTAssertFalse(DVDMenuState(inMenu: true).interactive, "a menu without buttons leaves the keys to the player")
        XCTAssertTrue(DVDMenuState(inMenu: true, buttons: [button], selected: 2).interactive)
        XCTAssertFalse(DVDMenuState(inMenu: false, buttons: [button], selected: 2).interactive)
    }

    @MainActor
    func testStartAtMenuSettingOpensTheMenuOnlyWhenTheDiscHasOne() throws {
        let key = "discStartsAtMenu"
        let old = UserDefaults.standard.object(forKey: key)
        defer { if let old { UserDefaults.standard.set(old, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        UserDefaults.standard.set(true, forKey: key)
        DiscGuard.helperExecutable = nil
        let token = IOInterruptToken()
        let withMenu = try XCTUnwrap(DiscRouter.openStream(for: try menuDisc(), interrupt: token) as? DVDStream)
        defer { withMenu.close() }
        XCTAssertEqual(withMenu.titleNumber, 0, "opened at a menu")
        let plain = try XCTUnwrap(DiscRouter.openStream(for: Self.root.appendingPathComponent("Fixtures/disc/dvd-basic"), interrupt: token) as? DVDStream)
        defer { plain.close() }
        XCTAssertNotEqual(plain.titleNumber, 0, "a disc without menus plays its title")
        let explicit = try XCTUnwrap(DiscRouter.openStream(for: DiscSelection.url(try menuDisc(), choosing: nil, explicitMain: true), interrupt: token) as? DVDStream)
        defer { explicit.close() }
        XCTAssertNotEqual(explicit.titleNumber, 0, "Play Main Title is explicit")
        UserDefaults.standard.set(false, forKey: key)
        let off = try XCTUnwrap(DiscRouter.openStream(for: try menuDisc(), interrupt: token) as? DVDStream)
        defer { off.close() }
        XCTAssertNotEqual(off.titleNumber, 0, "the default plays the main title")
    }

    /// The whole player: opens the menu disc at its menu, presses button 2 and ends up playing title 2, with the keys the player's again.
    @MainActor
    func testPlayerFollowsAMenuButtonToItsTitle() async throws {
        DiscGuard.helperExecutable = nil
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        model.open(DiscSelection.menuURL(try menuDisc(), .title))
        let menuShows = await until(30) { model.discMenu.interactive }
        XCTAssertTrue(menuShows, "\(model.discMenu) \(model.status)")
        XCTAssertEqual(model.discMenus.title, true)
        XCTAssertNil(model.discMenuReason(.disc), "this disc has a root menu")
        XCTAssertNil(model.discMenuReason(.goUp), "the disc has a menu above another, and a menu is showing")
        // The test machine's player does not run its clock (no output device), so the disc is read here the way the demuxer would.
        let live = try XCTUnwrap(model.discStream as? DVDStream)
        let reader = Reader(live)
        reader.start()
        defer { reader.stop() }
        model.pressDiscButton(2)
        let atTitle2 = await until(30) { model.url?.fragment == "title=2" && model.status == .ready }
        XCTAssertTrue(atTitle2, "\(String(describing: model.url)) \(model.status) playing=\(model.isPlaying) t=\(model.currentTime) menu=\(model.discMenu.selected)")
        XCTAssertFalse(model.discMenu.interactive, "the keys are the player's again")
        XCTAssertEqual(model.discTitleNumber, 2)
        XCTAssertNotNil(model.discMenuReason(.goUp), "only a menu goes up")
        // Calling the title menu comes back to the buttons.
        model.showDiscMenu(.title)
        let again = await until(30) { model.discMenu.interactive }
        XCTAssertTrue(again)
        XCTAssertEqual(model.url?.fragment, "menu=title")
        XCTAssertNil(model.preferences.lastDiscURL(for: try XCTUnwrap(DiscDetector.detect(try menuDisc())).identity).flatMap { $0.fragment?.hasPrefix("menu") == true ? $0 : nil }, "menus are not remembered as the title")
    }
}

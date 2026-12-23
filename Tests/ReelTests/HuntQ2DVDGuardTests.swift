import CDisc
import Darwin
import XCTest
@testable import Reel

/// A DVD whose commands libdvdnav does not accept. In 1.0.3 it ended the whole app (an assert in the library); now it ends the disc.
final class HuntQ2DVDGuardTests: XCTestCase {
    private var scratch: URL!
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    /// JumpTT 1: allowed in the disc's own menu only.
    private static let jumpToTitle: [UInt8] = [0x30, 0x02, 0, 0, 0, 1, 0, 0]

    override func setUpWithError() throws {
        DiscGuard.helperExecutable = nil
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("reel-q2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private enum Place { case atTheEnd, afterTheFirstCell }

    /// The generated disc `dvd-menu-end` (its film ends with a command) with the forbidden command in the given place.
    private func disc(_ place: Place) throws -> URL {
        let source = Self.root.appendingPathComponent("Fixtures/disc/dvd-menu-end")
        if !FileManager.default.fileExists(atPath: source.path) {
            try reelSkipUnless(FileManager.default.fileExists(atPath: "/opt/homebrew/bin/ffmpeg"), "ffmpeg is needed to build disc fixtures")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [Self.root.appendingPathComponent("tools/make-disc-fixtures.py").path, "--only", "menuend"]
            try process.run()
            process.waitUntilExit()
        }
        try reelSkipUnless(FileManager.default.fileExists(atPath: source.path), "could not build the disc")
        let copy = scratch.appendingPathComponent("disc-\(place)")
        try FileManager.default.copyItem(at: source, to: copy)
        for name in ["VTS_01_0.IFO", "VTS_01_0.BUP"] {
            let url = copy.appendingPathComponent("VIDEO_TS/\(name)")
            guard var bytes = try? [UInt8](Data(contentsOf: url)) else { continue }
            func word(_ at: Int) -> Int { Int(bytes[at]) << 8 | Int(bytes[at + 1]) }
            func long(_ at: Int) -> Int { word(at) << 16 | word(at + 2) }
            let table = long(0xCC) * 2048, chain = table + long(table + 12), commands = chain + word(chain + 0xE4)
            XCTAssertEqual(word(commands + 2), 1, "the film has one end command")
            bytes.replaceSubrange(commands + 8..<commands + 16, with: Self.jumpToTitle)
            switch place {
            case .atTheEnd: break
            case .afterTheFirstCell:
                bytes[commands + 3] = 0; bytes[commands + 5] = 1
                XCTAssertGreaterThan(bytes[chain + 3], 1, "the film has more than one cell")
                bytes[chain + word(chain + 0xE8) + 3] = 1      // the first cell's command number
            }
            try Data(bytes).write(to: url)
        }
        return copy
    }

    private func open(_ url: URL) throws -> DVDStream {
        try DVDStream(source: try XCTUnwrap(DiscDetector.detect(url)), mode: .title(1))
    }

    /// Reads to the end; the bytes read and the last answer (0 = the end, below 0 = failed).
    private func readAll(_ stream: DVDStream) -> (bytes: Int, last: Int) {
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
        defer { buffer.deallocate() }
        var bytes = 0
        while true {
            let n = stream.read(into: buffer, capacity: 65_536, interrupt: IOInterruptToken())
            if n <= 0 { return (bytes, n) }
            bytes += n
        }
    }

    private func openFiles(under folder: URL) -> Int {
        let real = folder.resolvingSymlinksInPath().path.replacingOccurrences(of: "/private", with: "")
        return (0..<getdtablesize()).filter { fd in
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(fd, F_GETPATH, &path) == 0 else { return false }
            return String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self).contains(real)
        }.count
    }

    func testAForbiddenEndCommandEndsTheFilmNotTheApp() throws {
        let plain = readAll(try open(Self.root.appendingPathComponent("Fixtures/disc/dvd-menu-end")))
        let url = try disc(.atTheEnd), stream = try open(url)
        let result = readAll(stream)
        XCTAssertEqual(result.last, 0, "the film is over")
        XCTAssertEqual(result.bytes, plain.bytes, "all of it was read")
        XCTAssertGreaterThan(openFiles(under: url), 0)
        // Everything the window can still ask for answers, and nothing waits for the lock libdvdnav left taken.
        let asked = expectation(description: "answers")
        Thread.detachNewThread {
            XCTAssertFalse(stream.callMenu(.root))
            stream.moveSelection(.down); stream.activateSelection(); stream.pointer(x: 10, y: 10, activate: true)
            _ = stream.angles(); _ = stream.angleCount(of: 1); _ = stream.menuState
            stream.close()
            asked.fulfill()
        }
        wait(for: [asked], timeout: 5)
        XCTAssertEqual(openFiles(under: url), 0, "the disc can be ejected")
        XCTAssertGreaterThan(readAll(try open(url)).bytes, 0, "the disc opens again")
    }

    /// The film is over because its end command stopped libdvdnav: it is played again, from its start and from a place in it, as often as asked.
    func testAFilmThatEndsWithAForbiddenCommandPlaysAgain() throws {
        let url = try disc(.atTheEnd), stream = try open(url)
        let whole = readAll(stream)
        XCTAssertNotNil(stream.stopReason)
        let files = openFiles(under: url)
        for round in 1...3 {
            XCTAssertTrue(stream.restart(), "round \(round)")
            let again = readAll(stream)
            XCTAssertEqual(again.last, 0)
            XCTAssertGreaterThan(again.bytes, whole.bytes - 65_536, "round \(round): all of it but the made-up first sectors")
            XCTAssertTrue(stream.seek(toSeconds: 3), "round \(round)")
            let part = readAll(stream)
            XCTAssertEqual(part.last, 0)
            XCTAssertGreaterThan(part.bytes, 0)
            XCTAssertLessThan(part.bytes, again.bytes)
        }
        XCTAssertLessThanOrEqual(openFiles(under: url), files, "the files of the stopped ones are closed")
        stream.close()
        XCTAssertEqual(openFiles(under: url), 0)
    }

    /// In the window: Play after the end, and Loop.
    @MainActor
    func testAFilmThatEndsWithAForbiddenCommandPlaysAgainInTheWindow() throws {
        func until(_ seconds: Double, _ condition: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
            return condition()
        }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        model.open(DiscSelection.url(try disc(.atTheEnd), choosing: 1), autoplay: true)
        XCTAssertTrue(until(20) { model.status == .ready && model.isPlaying })
        XCTAssertTrue(until(20) { model.currentTime > model.duration - 1 })
        XCTAssertTrue(until(10) { !model.isPlaying }, "the film ends")
        model.loopEnabled = true
        model.togglePlayPause()
        XCTAssertTrue(until(5) { model.isPlaying && model.currentTime > 0.5 && model.currentTime < 5 }, "Play begins the film again")
        XCTAssertTrue(until(20) { model.currentTime > model.duration - 1 })
        XCTAssertTrue(until(5) { model.isPlaying && model.currentTime > 0.3 && model.currentTime < 3 }, "Loop begins it again")
        XCTAssertEqual(model.status, .ready)
    }

    /// The window asks for the button under the pointer at every move of the mouse: that must not wait for the drive, as the reading thread does.
    /// A named pipe in the place of the film stands for a drive that takes its time: opening it waits until someone writes.
    func testTheButtonUnderThePointerDoesNotWaitForTheDrive() throws {
        let url = try disc(.atTheEnd), film = url.appendingPathComponent("VIDEO_TS/VTS_01_1.VOB")
        try FileManager.default.removeItem(at: film)
        XCTAssertEqual(mkfifo(film.path, 0o600), 0)
        let handle = try XCTUnwrap(reel_dvdnav_open(url.path, reel_dvdnav_logger()))
        XCTAssertEqual(reel_dvdnav_title_play(handle, 1), DVDNAV_STATUS_OK)
        let read = expectation(description: "read"), chosen = expectation(description: "chosen")
        nonisolated(unsafe) var waiting = true
        Thread.detachNewThread {
            let block = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
            var event: Int32 = 0, length: Int32 = 0
            for _ in 0..<20 where reel_dvdnav_get_next_block(handle, block, &event, &length) == DVDNAV_STATUS_OK {}
            waiting = false
            block.deallocate()
            read.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(waiting, "the reading thread waits for the drive")
        Thread.detachNewThread {
            _ = reel_dvdnav_button_select(handle, reel_dvdnav_get_current_nav_pci(handle), 1)
            chosen.fulfill()
        }
        wait(for: [chosen], timeout: 1)
        let writer = Darwin.open(film.path, O_RDWR | O_NONBLOCK)
        wait(for: [read], timeout: 5)
        reel_dvdnav_close(handle)
        Darwin.close(writer)
    }

    func testAForbiddenCommandInTheMiddleIsAReadErrorNotTheEnd() throws {
        let plain = readAll(try open(Self.root.appendingPathComponent("Fixtures/disc/dvd-menu-end")))
        let stream = try open(try disc(.afterTheFirstCell))
        let result = readAll(stream)
        XCTAssertLessThan(result.last, 0, "the film is not over")
        XCTAssertGreaterThan(result.bytes, 0)
        XCTAssertLessThan(result.bytes, plain.bytes)
        XCTAssertLessThan(readAll(stream).last, 0, "asked again it fails again")
    }

    /// The root menu of the generated disc has a button with a command that only the disc's own menu may use; one click on it ended the app.
    /// The same command in the title menu, where it is allowed, still leads to the film, also when the button is clicked twice.
    func testAForbiddenMenuButtonStopsTheMenuNotTheApp() throws {
        _ = try disc(.atTheEnd)      // builds the discs when they are not there
        let source = try XCTUnwrap(DiscDetector.detect(Self.root.appendingPathComponent("Fixtures/disc/dvd-menu-end")))
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
        defer { buffer.deallocate() }
        func menu(_ which: DVDStream.StartMode.Menu) throws -> DVDStream {
            let stream = try DVDStream(source: source, mode: .menu(which))
            for _ in 0..<60 where stream.menuState.buttons.isEmpty { _ = stream.read(into: buffer, capacity: 65_536, interrupt: IOInterruptToken()) }
            XCTAssertFalse(stream.menuState.buttons.isEmpty)
            return stream
        }
        let root = try menu(.root)
        root.activate(button: 1)
        XCTAssertNotNil(root.stopReason)
        XCTAssertLessThan(root.read(into: buffer, capacity: 65_536, interrupt: IOInterruptToken()), 0)
        root.close()
        XCTAssertNil(root.stopReason)

        let title = try menu(.title)
        title.activate(button: 1); title.activate(button: 1)
        for _ in 0..<5 where title.departure == nil { _ = title.read(into: buffer, capacity: 65_536, interrupt: IOInterruptToken()) }
        XCTAssertNil(title.stopReason)
        XCTAssertEqual(title.departure, .title(1, part: 1))
        title.close()
    }

    /// Two discs, one of them stopped, read at the same time: only that one ends.
    func testTheOtherDiscPlaysOn() throws {
        let good = Self.root.appendingPathComponent("Fixtures/disc/dvd-menu-end"), bad = try disc(.afterTheFirstCell)
        let expected = readAll(try open(good)).bytes
        DispatchQueue.concurrentPerform(iterations: 12) { n in
            guard let stream = try? open(n % 2 == 0 ? good : bad) else { return XCTFail("does not open") }
            let result = readAll(stream)
            if n % 2 == 0 { XCTAssertEqual(result.bytes, expected); XCTAssertEqual(result.last, 0) } else { XCTAssertLessThan(result.last, 0) }
            stream.close()
        }
    }
}

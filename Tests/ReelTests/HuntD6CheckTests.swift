import XCTest
@testable import Reel

/// Three questions of the check of jumps in a DVD title (HuntD6DVDJumpTests): the chapter after a held picture, a film that sets the button of its menu as it
/// ends, and what the disc says about itself after a jump back from that menu.
final class HuntD6CheckTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var scratch: URL!
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 32_768)

    override func setUpWithError() throws {
        DiscGuard.helperExecutable = nil
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("reel-d6c-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }
    deinit { buffer.deallocate() }

    private func fixture(_ name: String) throws -> URL {
        let url = Self.root.appendingPathComponent("Fixtures/disc/\(name)")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "the disc fixture \(name) is missing (tools/make-disc-fixtures.py)")
        return url
    }

    private func read(_ stream: DVDStream) -> Int { stream.read(into: buffer, capacity: 32_768, interrupt: IOInterruptToken()) }

    private func until(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        return condition()
    }

    /// A copy of a menu disc with the table of its title set changed: `change` gets the bytes, where the table of program chains begins and where the one of title 1 does.
    private func disc(_ name: String, _ change: (inout [UInt8], Int, Int) -> Void) throws -> URL {
        let copy = scratch.appendingPathComponent("disc-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: try fixture(name), to: copy)
        for file in ["VTS_01_0.IFO", "VTS_01_0.BUP"] {
            let url = copy.appendingPathComponent("VIDEO_TS/\(file)")
            var bytes = [UInt8](try Data(contentsOf: url))
            func long(_ at: Int) -> Int { bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
            let table = long(0xCC) * 2048
            change(&bytes, table, table + long(table + 12))
            try Data(bytes).write(to: url)
        }
        return copy
    }

    /// Title 1 with its first cell held until someone goes on; the cell says that it is four seconds and `frames` long, so there chapter 2 begins.
    private func slides(_ frames: UInt8) throws -> URL {
        try disc("dvd-menu") { bytes, _, chain in
            let cell = chain + (Int(bytes[chain + 0xE8]) << 8 | Int(bytes[chain + 0xE9]))
            bytes[cell + 2] = 255; bytes[cell + 6] = 4; bytes[cell + 7] = 0xC0 | (frames / 10) << 4 | frames % 10
        }
    }

    /// Next Chapter in a slide show. 4 s 3 and 4 s 11 are starts that are no whole ticks as a Double: cut, they are the tick before, which is the slide before.
    @MainActor
    func testTheNextChapterAfterAHeldPictureIsTheNextOne() throws {
        for frames in [UInt8(3), 11, 0] {
            let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            defer { model.shutdown() }
            model.open(DiscSelection.url(try slides(frames), choosing: 1), autoplay: true)
            XCTAssertTrue(until(6) { model.status == .ready && model.chapters.count > 1 && model.currentTime > 1 })
            let stream = try XCTUnwrap(model.discStream as? DVDStream)
            XCTAssertTrue(until(6) { stream.menuState.still }, "the first slide is held")
            model.seek(to: model.chapters[1].start)
            _ = until(0.15) { false }
            XCTAssertTrue(until(4) { (model.engine as? HybridEngine)?.diagnostics.videoFrames ?? 0 > 20 }, "4 s \(frames): chapter 2 plays")
            XCTAssertFalse(stream.menuState.still, "4 s \(frames): the first slide again")
        }
    }

    /// Many discs choose the button of the menu as the film ends. libdvdnav tells that between the last cell and the menu.
    func testAJumpBackFromTheVeryLastSectorsOfAFilmThatSetsAButton() throws {
        let url = try disc("dvd-menu-end") { bytes, table, chain in
            // Its commands written again behind the table, with one more in front: SetHL_BTNN 2, then the call of the menu.
            let old = chain + (Int(bytes[chain + 0xE4]) << 8 | Int(bytes[chain + 0xE5]))
            let call = Array(bytes[old + 8..<old + 16])
            let end = table + bytes[table + 4..<table + 8].reduce(0) { $0 << 8 | Int($1) } + 1
            let new = end + end % 2
            let commands: [UInt8] = [0, 0, 0, 2, 0, 0, 0, 23, 0x56, 0, 0, 0, 0x08, 0, 0, 0] + call
            bytes.replaceSubrange(new..<new + commands.count, with: commands)
            bytes[chain + 0xE4] = UInt8((new - chain) >> 8); bytes[chain + 0xE5] = UInt8((new - chain) & 0xFF)
            let last = new + commands.count - 1 - table
            for i in 0..<4 { bytes[table + 4 + i] = UInt8(last >> (24 - 8 * i) & 0xFF) }
        }
        let source = try XCTUnwrap(DiscDetector.detect(url))
        let whole = try DVDStream(source: source, mode: .title(1))
        var reads = 0, bytes = 0
        while case let n = read(whole), n > 0 { reads += 1; bytes += n }
        XCTAssertEqual(whole.departure, .menu)
        whole.close()
        for left in 0..<4 {
            let stream = try DVDStream(source: source, mode: .title(1))
            defer { stream.close() }
            for _ in 0..<reads - left { XCTAssertGreaterThan(read(stream), 0) }
            XCTAssertTrue(stream.seek(toSeconds: 1), "\(left) reads before the end")
            var again = 0
            while case let n = read(stream), n > 0 { again += n }
            XCTAssertGreaterThan(again, bytes / 2, "\(left) reads before the end: the title goes on from the place")
        }
    }

    /// A film that ended with its menu, wound back: the disc is in a title again, and Go Up is off.
    @MainActor
    func testAfterAJumpBackFromTheMenuTheDiscIsInItsTitle() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        model.open(DiscSelection.url(try fixture("dvd-menu-end"), choosing: 1), autoplay: true)
        XCTAssertTrue(until(6) { model.status == .ready && model.duration > 0 })
        XCTAssertNotNil(model.discMenuReason(.goUp))
        let stream = try XCTUnwrap(model.discStream as? DVDStream)
        XCTAssertTrue(until(12) { stream.departure != nil }, "read to its end")
        model.seek(to: 1)
        XCTAssertTrue(until(4) { model.currentTime > 1.3 && model.currentTime < 4 })
        XCTAssertFalse(stream.menuState.inMenu)
        XCTAssertFalse(model.discMenu.inMenu)
        XCTAssertNotNil(model.discMenuReason(.goUp))
    }
}

import CDisc
import Foundation
import XCTest
@testable import Reel

/// Dec 24 2026: a DVD whose VIDEO_TS.IFO is cut short crashed libdvdread in the helper process. Reel refused the disc, although the disc brings a copy of
/// that file (VIDEO_TS.BUP), and macOS opened a "Problem Report for Reel" window while Reel went on running.
final class HuntDamagedDVDTests: XCTestCase {
    private var scratch: URL!
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-damaged-dvd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        DiscGuard.helperExecutable = nil
        for folder in folders() { try? FileManager.default.removeItem(at: folder) }
        try? FileManager.default.removeItem(at: scratch)
    }

    /// The folders of links made for this test's discs.
    private func folders() -> [URL] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []).filter {
            $0.lastPathComponent.hasPrefix("reel-dvd-")
                && ((try? fm.destinationOfSymbolicLink(atPath: $0.appendingPathComponent("VIDEO_TS/VIDEO_TS.BUP").path)) ?? "").contains(scratch.lastPathComponent)
        }
    }

    private func helper() throws -> URL {
        let url = Self.root.appendingPathComponent(".build/debug/Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: url.path), "the app executable is not built")
        return url
    }

    private func copied(of fixture: String = "dvd-basic", as name: String = "disc") throws -> URL {
        let src = Self.root.appendingPathComponent("Fixtures/disc/\(fixture)")
        try reelSkipUnless(FileManager.default.fileExists(atPath: src.path), "disc fixture is missing")
        let copy = scratch.appendingPathComponent(name)
        try FileManager.default.copyItem(at: src, to: copy)
        return copy
    }

    private func cut(_ name: String, of disc: URL, to count: Int) throws {
        let file = disc.appendingPathComponent("VIDEO_TS/\(name)")
        try Data(contentsOf: file).prefix(count).write(to: file)
    }

    /// The helper's own end: a disc that crashes the library must not look like a crash of Reel (a report and, for the installed app, a window).
    func testADamagedDiscEndsTheHelperWithoutACrash() throws {
        let disc = try copied()
        for name in ["VIDEO_TS.IFO", "VIDEO_TS.BUP"] { try cut(name, of: disc, to: 2048) }
        let process = Process()
        process.executableURL = try helper()
        process.arguments = ["--disc-probe", disc.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .exit, "the helper died of signal \(process.terminationStatus)")
        XCTAssertNotEqual(process.terminationStatus, 0, "a disc without a readable title list was accepted")
        DiscGuard.helperExecutable = try helper()
        XCTAssertThrowsError(try DiscGuard.resolve(try XCTUnwrap(DiscDetector.detect(disc))))
    }

    /// Cut anywhere in the title list, where libdvdread crashed before it came to the copy; and at the start, in the middle and just before the end.
    func testADiscWhoseMainFileIsCutShortIsReadFromItsCopy() throws {
        DiscGuard.helperExecutable = try helper()
        let good = try DVDStructure(path: try copied(as: "good").path).titles()
        XCTAssertFalse(good.isEmpty)
        for count in [0, 1000, 2048, 2050, 2060, 3000, 4095, 4096, 6143] {
            let disc = try copied(as: "cut-\(count)")
            try cut("VIDEO_TS.IFO", of: disc, to: count)
            let source = try XCTUnwrap(DiscDetector.detect(disc), "cut to \(count)")
            // The helper first: on the old code the lines after this one would have taken the tests with them.
            guard let resolved = try? DiscGuard.resolve(source) else { XCTFail("cut to \(count) bytes: refused"); continue }
            XCTAssertEqual(resolved.root, source.root, "places and bookmarks go by the disc's own folder")
            XCTAssertEqual(resolved.identity, source.identity)
            XCTAssertEqual(try DVDStructure(path: resolved.root.path).titles().map(\.duration), good.map(\.duration), "cut to \(count)")
        }
    }

    /// The film and the menu are read by a second library, which opens the disc by itself.
    func testAFilmAndAMenuPlayFromADiscWithACutMainFile() throws {
        DiscGuard.helperExecutable = try helper()
        for fixture in ["dvd-basic", "dvd-menu"] {
            let whole = try copied(of: fixture, as: fixture), disc = try copied(of: fixture, as: fixture + "-cut")
            try cut("VIDEO_TS.IFO", of: disc, to: 2048)
            let expected = try firstBytes(of: whole)
            XCTAssertGreaterThan(expected.count, 100_000)
            guard (try? DiscGuard.resolve(try XCTUnwrap(DiscDetector.detect(disc)))) != nil else { XCTFail("\(fixture): refused"); continue }
            XCTAssertEqual(try firstBytes(of: disc), expected, fixture)
        }
    }

    /// A scratch: the file has its full length, but cannot be read to its end.
    func testAMainFileThatCannotBeReadIsReplacedByItsCopyAndAGoodDiscIsLeftAlone() throws {
        let disc = try copied()
        XCTAssertEqual(DVDBackupFiles.readablePath(disc.path), disc.path, "a good disc is opened where it is")
        let main = "VIDEO_TS.IFO"
        for unreadable in [Data?.none, Data(count: 2048)] {
            let path = DVDBackupFiles.readablePath(disc.path) { $0.lastPathComponent == main ? unreadable : try? Data(contentsOf: $0) }
            XCTAssertNotEqual(path, disc.path)
            let link = URL(fileURLWithPath: path).appendingPathComponent("VIDEO_TS/\(main)")
            XCTAssertEqual(link.resolvingSymlinksInPath().lastPathComponent, "VIDEO_TS.BUP")
            XCTAssertEqual(try DVDStructure(path: path).titles().count, try DVDStructure(path: disc.path).titles().count)
        }
        // Without a whole copy there is nothing to go to.
        XCTAssertEqual(DVDBackupFiles.readablePath(disc.path) { _ in nil }, disc.path)
        XCTAssertEqual(DVDBackupFiles.readablePath(disc.path) { $0.lastPathComponent == main ? nil : Data(count: 6144) }, disc.path)
        let image = Self.root.appendingPathComponent("Fixtures/disc/dvd-basic.iso").path
        XCTAssertEqual(DVDBackupFiles.readablePath(image), image)
    }

    func testAFolderOfLinksThatLostAFileIsMadeAgain() throws {
        let disc = try copied()
        try cut("VIDEO_TS.IFO", of: disc, to: 2048)
        let path = DVDBackupFiles.readablePath(disc.path)
        XCTAssertNotEqual(path, disc.path)
        XCTAssertEqual(DVDBackupFiles.readablePath(disc.path), path, "one folder for all who ask")
        XCTAssertEqual(folders().count, 1)
        try FileManager.default.removeItem(atPath: path + "/VIDEO_TS/VTS_01_1.VOB")
        XCTAssertEqual(DVDBackupFiles.readablePath(disc.path), path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/VIDEO_TS/VTS_01_1.VOB"))
    }

    /// Index files made anew and shorter beside the old copies: they are whole, and the copies tell of another disc.
    func testAShorterMainFileThatIsWholeIsNotTakenForACutOne() throws {
        let disc = try copied(), other = try copied(of: "dvd-menu", as: "other")
        for name in ["VIDEO_TS.BUP", "VTS_01_0.BUP"] {
            let copy = disc.appendingPathComponent("VIDEO_TS/\(name)"), longer = other.appendingPathComponent("VIDEO_TS/\(name)")
            XCTAssertGreaterThan(try Data(contentsOf: longer).count, try Data(contentsOf: copy).count)
            try FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: longer, to: copy)
        }
        XCTAssertEqual(DVDBackupFiles.readablePath(disc.path), disc.path)
        XCTAssertEqual(try firstBytes(of: disc), try firstBytes(of: try copied(as: "untouched")))
    }

    /// The disc's files right in the folder, without VIDEO_TS around them: Reel opens such a folder too.
    func testACutMainFileInAFolderWithoutVIDEO_TS() throws {
        DiscGuard.helperExecutable = try helper()
        let disc = try copied()
        let folder = disc.appendingPathComponent("VIDEO_TS")
        XCTAssertEqual(DVDBackupFiles.readablePath(folder.path), folder.path)
        let bare = scratch.appendingPathComponent("My film")
        try FileManager.default.copyItem(at: folder, to: bare)
        XCTAssertEqual(DVDBackupFiles.readablePath(bare.path), bare.path)
        try Data(contentsOf: bare.appendingPathComponent("VIDEO_TS.IFO")).prefix(2048).write(to: bare.appendingPathComponent("VIDEO_TS.IFO"))
        guard let resolved = try? DiscGuard.resolve(try XCTUnwrap(DiscDetector.detect(bare))) else { return XCTFail("refused") }
        XCTAssertEqual(try DVDStructure(path: resolved.root.path).titles().count, try DVDStructure(path: disc.path).titles().count)
    }

    /// Player, previews and a second window ask at the same moment while the folder of links has lost a file: nobody may get the damaged folder, which
    /// crashes the library, and nobody a folder with a file missing.
    func testNobodyGetsTheDamagedFolderWhileTheLinksAreMadeAgain() throws {
        let disc = try copied()
        try cut("VIDEO_TS.IFO", of: disc, to: 2048)
        let path = DVDBackupFiles.readablePath(disc.path)
        let count = try FileManager.default.contentsOfDirectory(atPath: path + "/VIDEO_TS").count
        let lock = NSLock()
        nonisolated(unsafe) var damaged = 0, incomplete = 0
        for _ in 0..<60 {
            try FileManager.default.removeItem(atPath: path + "/VIDEO_TS/VTS_01_1.VOB")
            DispatchQueue.concurrentPerform(iterations: 4) { _ in
                let given = DVDBackupFiles.readablePath(disc.path)
                let files = (try? FileManager.default.contentsOfDirectory(atPath: given + "/VIDEO_TS").count) ?? 0
                lock.lock(); defer { lock.unlock() }
                if given == disc.path { damaged += 1 }
                if files != count { incomplete += 1 }
            }
        }
        XCTAssertEqual(damaged, 0, "the damaged folder was given out")
        XCTAssertEqual(incomplete, 0, "a folder without all files was given out")
        XCTAssertEqual(folders().count, 1, "drafts were left behind")
    }

    /// No room for the links (a full disk): the disc is refused in the usual way, never opened as it is.
    func testWithoutAPlaceForTheLinksTheDamagedFolderIsStillNotOpened() throws {
        let disc = try copied()
        try cut("VIDEO_TS.IFO", of: disc, to: 2048)
        let file = scratch.appendingPathComponent("not a folder")
        try Data().write(to: file)
        let path = DVDBackupFiles.readablePath(disc.path, links: file)
        XCTAssertNotEqual(path, disc.path)
        XCTAssertThrowsError(try DVDStructure(path: path))
    }

    private func firstBytes(of disc: URL) throws -> Data {
        let token = IOInterruptToken()
        let stream = try XCTUnwrap(DiscRouter.openStream(for: disc, interrupt: token))
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while data.count < 200_000 {
            let n = stream.read(into: &buffer, capacity: buffer.count, interrupt: token)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        return data
    }

    /// The soak of Dec 26 2026 ended with 22 open descriptors: every disc looked at left the pipe to its helper open until the thread that had asked was done.
    func testLookingAtADiscLeavesNoPipeOpen() throws {
        DiscGuard.helperExecutable = try helper()
        let disc = try XCTUnwrap(DiscDetector.detect(try XCTUnwrap(["Fixtures/disc/dvd-basic"].map { URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent($0) }.first { FileManager.default.fileExists(atPath: $0.path) })))
        func pipes() -> Int { DescriptorAccounting.snapshot().values.filter { $0 == "pipe" }.count }
        let before = pipes()
        var after = 0, failed = 0
        let thread = Thread {   // (a thread without a pool of its own, as a queue's are while they are busy)
            for _ in 0..<10 { if (try? DiscGuard.resolve(disc)) == nil { failed += 1 } }
            after = pipes()
        }
        thread.start()
        let end = Date().addingTimeInterval(30)
        while !thread.isFinished, Date() < end { usleep(20_000) }
        XCTAssertTrue(thread.isFinished)
        XCTAssertEqual(failed, 0)
        XCTAssertLessThanOrEqual(after, before + 1, "ten looks at a disc left \(after - before) pipes open")
    }
}

import CDisc
import XCTest
@testable import Reel

/// Opening a Blu-ray folder or image must never make the app look for program code outside itself: no decryption library for a disc that
/// carries protection data, no Java runtime for a disc whose index names a Java title. (Reel plays neither; see BlurayDisc.)
/// Fixtures are generated; nothing here is a real disc.
final class HuntSEC1DiscLibraryTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var scratch: URL!

    override func setUpWithError() throws {
        DiscGuard.helperExecutable = nil
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("sec1-disc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() {
        bd_set_debug_mask(0)
        try? FileManager.default.removeItem(at: scratch)
    }

    private func disc(_ name: String, protected: Bool = false, javaTitle: Bool = false) throws -> URL {
        let source = Self.root.appendingPathComponent("Fixtures/disc/bluray-basic")
        try reelSkipUnless(FileManager.default.fileExists(atPath: source.path), "disc fixture is missing")
        let copy = scratch.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: copy)
        if protected {
            let folder = copy.appendingPathComponent("AACS")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 0, count: 64).write(to: folder.appendingPathComponent("Unit_Key_RO.inf"))
        }
        if javaTitle {
            // The one title of the index becomes a Java title (the playlists stay as they are).
            for file in ["BDMV/index.bdmv", "BDMV/BACKUP/index.bdmv"] {
                let url = copy.appendingPathComponent(file)
                guard var data = try? Data(contentsOf: url), data.count > 12 else { continue }
                data.replaceSubrange((data.count - 12)..., with: [0x80, 0, 0, 0, 0x80, 0] + Array("00000".utf8) + [0])
                try data.write(to: url)
            }
        }
        return copy
    }

    /// What libbluray says while `work` runs, file and library look-ups included.
    private func libraryLog(_ work: () -> Void) throws -> [String] {
        // The first disc installs Reel's log handler (and sets the mask to nothing); then the mask is widened for this test.
        _ = try? Demuxer(url: try disc("plain-\(UUID().uuidString)"))
        bd_set_debug_mask(UInt32(DBG_FILE.rawValue | DBG_BDJ.rawValue | DBG_CRIT.rawValue))
        DiscLog.shared.reset()
        work()
        bd_set_debug_mask(0)
        return DiscLog.shared.recent
    }

    func testAProtectedFolderIsRefusedWithoutAnyLibraryBeingLookedFor() throws {
        let hostile = try disc("protected", protected: true)
        var refusal: Error?
        let lines = try libraryLog { do { _ = try Demuxer(url: hostile) } catch { refusal = error } }
        XCTAssertEqual(refusal?.localizedDescription, "This disc is copy-protected. Reel plays only unprotected discs.")
        XCTAssertEqual(lines.filter { $0.contains("library") }, [], "opening the disc went looking for a library outside the app")
        XCTAssertEqual(DiscRouter.titles(of: try XCTUnwrap(DiscDetector.detect(hostile))).count, 0)
    }

    func testTheTitleListOfAProtectedFolderLooksForNoLibraryEither() throws {
        let hostile = try disc("protected-titles", protected: true)
        let source = try XCTUnwrap(DiscDetector.detect(hostile))
        var titles = -1
        let lines = try libraryLog { titles = DiscRouter.titles(of: source).count }
        XCTAssertEqual(titles, 0)
        XCTAssertEqual(lines.filter { $0.contains("library") }, [])
    }

    func testAProtectedImageIsRefusedWithoutAnyLibraryBeingLookedFor() throws {
        let folder = try disc("protected-image", protected: true)
        let image = scratch.appendingPathComponent("protected.iso")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["makehybrid", "-quiet", "-udf", "-udf-version", "1.02", "-iso", "-joliet", "-default-volume-name", "SEC1", "-o", image.path, folder.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try reelSkipUnless(process.terminationStatus == 0 && FileManager.default.fileExists(atPath: image.path), "hdiutil could not write the image")
        XCTAssertTrue(BlurayDisc.isProtected(root: image.path))
        XCTAssertFalse(BlurayDisc.isProtected(root: Self.root.appendingPathComponent("Fixtures/disc/bluray-basic.iso").path))
        var refusal: Error?
        let lines = try libraryLog { do { _ = try Demuxer(url: image) } catch { refusal = error } }
        XCTAssertEqual(refusal?.localizedDescription, "This disc is copy-protected. Reel plays only unprotected discs.")
        XCTAssertEqual(lines.filter { $0.contains("library") }, [], "opening the image went looking for a library outside the app")
    }

    func testADiscWithAJavaTitleOpensWithoutAskingForJavaOrLoadingItsRuntime() throws {
        let hostile = try disc("java", javaTitle: true)
        var titles = 0
        var failure: Error?
        let lines = try libraryLog {
            do { titles = try XCTUnwrap(try Demuxer(url: hostile).disc).titles.count } catch { failure = error }
        }
        XCTAssertNil(failure)
        XCTAssertEqual(titles, 3, "the playlists of such a disc still play")
        // Proof that the index was read as a Java disc and the question of a runtime came up at all.
        XCTAssertTrue(lines.contains { $0.contains("application-provided") }, "the fixture did not reach the Java check: \(lines.suffix(12))")
        let runtime = lines.filter { $0.contains("libjvm") && $0.contains("Opening") }
        XCTAssertEqual(runtime.filter { !$0.contains("Opening \(BlurayDisc.noJava)/") }, [], "a Java runtime was looked for outside the fixed empty place")
        XCTAssertEqual(lines.filter { $0.contains("java_home") || $0.contains("default locations") }, [], "the system was asked where Java is")
    }

    func testAnUnprotectedDiscStillOpensAndListsItsTitles() throws {
        let plain = try disc("plain")
        XCTAssertFalse(BlurayDisc.isProtected(root: plain.path))
        XCTAssertEqual(DiscRouter.titles(of: try XCTUnwrap(DiscDetector.detect(plain))).count, 3)
        let bd = try BlurayDisc.open(plain.path)
        bd_close(bd)
        XCTAssertThrowsError(try BlurayDisc.open(scratch.appendingPathComponent("nothing-here").path))
    }

    /// The helper that looks at a disc first passes a protected one on, so that the person reads why it does not play (not "could not be read").
    func testTheHelperPassesAProtectedDiscOnToThePlainRefusal() throws {
        let binary = Self.root.appendingPathComponent(".build/debug/Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "the app binary is not built")
        let hostile = try disc("protected-helper", protected: true)
        DiscGuard.helperExecutable = binary
        defer { DiscGuard.helperExecutable = nil }
        XCTAssertThrowsError(try Demuxer(url: hostile)) { error in
            XCTAssertEqual(error.localizedDescription, "This disc is copy-protected. Reel plays only unprotected discs.")
        }
    }
}

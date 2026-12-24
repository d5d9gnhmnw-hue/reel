import CDisc
import XCTest
@testable import Reel

/// From the independent check of the SEC1 cures: a disc with a Java title must load nothing from any folder the Blu-ray library puts in front of
/// the fixed Java location, and a certificate folder the person chose themselves keeps working like a certificate file they chose.
final class HuntSEC1CheckTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("sec1-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: scratch) }

    private func run(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The Blu-ray library also looks for the Java location below other folders (its own, the program's, a shared one for all programs). A copy of the
    /// app's binary in a folder of this test stands for all of them: a library waiting there must not run.
    func testAJavaTitleLoadsNothingFromBelowTheFoldersTheLibraryPutsInFront() throws {
        let binary = Self.root.appendingPathComponent(".build/debug/Reel")
        let fixture = Self.root.appendingPathComponent("Fixtures/disc/bluray-basic")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path) && FileManager.default.fileExists(atPath: fixture.path), "the app binary or the disc fixture is missing")
        let disc = scratch.appendingPathComponent("java")
        try FileManager.default.copyItem(at: fixture, to: disc)
        for file in ["BDMV/index.bdmv", "BDMV/BACKUP/index.bdmv"] {
            let url = disc.appendingPathComponent(file)
            guard var data = try? Data(contentsOf: url), data.count > 12 else { continue }
            data.replaceSubrange((data.count - 12)..., with: [0x80, 0, 0, 0, 0x80, 0] + Array("00000".utf8) + [0])
            try data.write(to: url)
        }
        let marker = scratch.appendingPathComponent("marker")
        let source = scratch.appendingPathComponent("marker.c")
        try """
        #include <stdio.h>
        __attribute__((constructor)) static void loaded(void) { FILE *f = fopen("\(marker.path)", "w"); if (f) { fputs("loaded", f); fclose(f); } }
        """.write(to: source, atomically: true, encoding: .utf8)
        let library = scratch.appendingPathComponent("marker.dylib")
        try reelSkipUnless(try run("/usr/bin/xcrun", ["clang", "-dynamiclib", "-o", library.path, source.path]).status == 0, "no C compiler to build the marker library")
        // The marker library works: loaded directly, it leaves its mark.
        XCTAssertNotNil(dlopen(library.path, RTLD_NOW))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        try FileManager.default.removeItem(at: marker)

        let program = scratch.appendingPathComponent("program")
        for place in ["lib/server", "jre/lib/server"] {
            for start in ["", "lib/"] {
                let folder = program.appendingPathComponent(start + "var/empty/" + place)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: library, to: folder.appendingPathComponent("libjvm.dylib"))
            }
        }
        let copy = program.appendingPathComponent("Reel")
        try FileManager.default.copyItem(at: binary, to: copy)
        let probe = try run(copy.path, ["--disc-probe", disc.path])
        XCTAssertEqual(probe.status, 0)
        XCTAssertTrue(probe.output.contains("\"titles\":3"), "the playlists of such a disc still play: \(probe.output)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "a library from outside the app ran in the disc helper")
    }

    /// Whatever folder is put in front of the fixed Java location, the result is the empty system folder.
    func testTheFixedJavaLocationIsTheEmptySystemFolderFromEveryStart() throws {
        let deep = scratch.appendingPathComponent("a/b/c/d/e/f")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        for start in ["", "/usr/lib/", scratch.path + "/", deep.path + "/"] {
            let resolved = realpath(start + BlurayDisc.noJava, nil).map { text in defer { free(text) }; return String(cString: text) }
            XCTAssertEqual(resolved, "/private/var/empty", "with \(start) in front")
        }
    }

    /// A person with a server of their own can name a folder with its certificate authority, as they can name a file: both are left alone.
    func testACertificateFolderThePersonChoseIsLeftAlone() throws {
        _ = FFmpeg.configure
        let before = getenv("SSL_CERT_DIR").map { String(cString: $0) }
        defer { if let before { setenv("SSL_CERT_DIR", before, 1) } else { unsetenv("SSL_CERT_DIR") } }
        setenv("SSL_CERT_DIR", scratch.path, 1)
        FFmpeg.useTheSystemsCertificates()
        XCTAssertEqual(getenv("SSL_CERT_DIR").map { String(cString: $0) }, scratch.path)
        unsetenv("SSL_CERT_DIR")
        FFmpeg.useTheSystemsCertificates()
        XCTAssertEqual(getenv("SSL_CERT_DIR").map { String(cString: $0) }, "/etc/ssl/certs", "without one, never the folder of the Mac the library was built on")
    }
}

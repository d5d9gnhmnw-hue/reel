import CDisc
import CFFmpeg
import Darwin
import XCTest
@testable import Reel

/// Security pass, lane SEC4: the libraries Reel bundles must run nothing that lies outside the app. Each test puts a small library of its own
/// (it only writes a marker file when it is loaded) where a bundled library would look, and expects the marker never to appear.
final class HuntSEC4LibraryLoadingTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-sec4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A library that writes `marker` when it is loaded. Skips where there is no compiler.
    private func markerLibrary(named name: String, marker: URL, extra: String = "") throws -> URL {
        let source = folder.appendingPathComponent(UUID().uuidString + ".c")
        let code = """
        #include <stdio.h>
        __attribute__((constructor)) static void loaded(void) { FILE *f = fopen("\(marker.path)", "w"); if (f) { fputs("loaded", f); fclose(f); } }
        \(extra)
        """
        try code.write(to: source, atomically: true, encoding: .utf8)
        let library = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: library.deletingLastPathComponent(), withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["clang", "-dynamiclib", "-o", library.path, source.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try reelSkipUnless(process.terminationStatus == 0 && FileManager.default.fileExists(atPath: library.path), "no C compiler to build the marker library")
        return library
    }

    /// The marker library itself works: loaded directly, it writes its marker. Without this the tests below could pass for the wrong reason.
    func testTheMarkerLibraryWritesItsMarkerWhenLoaded() throws {
        let marker = folder.appendingPathComponent("control-marker")
        let library = try markerLibrary(named: "control.dylib", marker: marker)
        let handle = dlopen(library.path, RTLD_NOW)
        XCTAssertNotNil(handle)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        if let handle { dlclose(handle) }
    }

    // MARK: Blu-ray

    private func bluray() throws -> URL {
        let fixture = Self.root.appendingPathComponent("Fixtures/disc/bluray-basic")
        if !FileManager.default.fileExists(atPath: fixture.path) {
            try reelSkipUnless(FileManager.default.fileExists(atPath: "/opt/homebrew/bin/ffmpeg"), "ffmpeg is needed to build disc fixtures")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [Self.root.appendingPathComponent("tools/make-disc-fixtures.py").path, "--only", "bluray"]
            try process.run()
            process.waitUntilExit()
        }
        try reelSkipUnless(FileManager.default.fileExists(atPath: fixture.path), "could not build bluray-basic")
        let disc = folder.appendingPathComponent("disc")
        try FileManager.default.copyItem(at: fixture, to: disc)
        return disc
    }

    func testTheDiscLibrariesAreKeptInsideTheAppFromTheStart() {
        XCTAssertEqual(reel_disc_library_locked(), 1)
        for name in ["LIBAACS_PATH", "LIBBDPLUS_PATH", "JAVA_HOME"] {
            let value = getenv(name).map { String(cString: $0) } ?? ""
            XCTAssertTrue(value.hasPrefix("/usr/lib/") || value == "/var/empty", "\(name) must name a place only the system writes")
        }
        XCTAssertNil(getenv("LIBBLURAY_CP"))
    }

    /// A disc folder that says it is protected makes the Blu-ray library look for helper libraries. Whatever lies in the working folder under
    /// their names must not be loaded.
    func testAProtectedDiscLoadsNoHelperLibraryFromTheWorkingFolder() throws {
        let disc = try bluray()
        for mark in ["AACS/Unit_Key_RO.inf", "BDSVM/00000.svm"] {
            let file = disc.appendingPathComponent(mark)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0]).write(to: file)
        }
        let marker = folder.appendingPathComponent("disc-marker")
        let planted = try markerLibrary(named: "work/libaacs.dylib", marker: marker)
        for other in ["libbdplus.dylib", "libmmbd.dylib"] {
            try FileManager.default.copyItem(at: planted, to: planted.deletingLastPathComponent().appendingPathComponent(other))
        }

        let before = FileManager.default.currentDirectoryPath
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(planted.deletingLastPathComponent().path))
        defer { _ = FileManager.default.changeCurrentDirectoryPath(before) }

        let handle = try XCTUnwrap(bd_open(disc.path, nil))
        defer { bd_close(handle) }
        let info = try XCTUnwrap(bd_get_disc_info(handle))
        XCTAssertEqual(info.pointee.aacs_detected, 1, "the disc must look protected, or nothing was tried")
        XCTAssertEqual(info.pointee.aacs_handled, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "a library from the working folder ran inside the player")
    }

    /// A disc with a Java title makes the Blu-ray library look for a Java runtime. Reel plays no Java titles, so whatever lies in the working folder under
    /// that name must not be loaded.
    func testADiscWithAJavaTitleLoadsNoJavaRuntimeFromTheWorkingFolder() throws {
        let disc = try bluray()
        // The first title of the index becomes a Java title: its kind is the top two bits of the first object (the index part starts at a big-endian offset at byte 8, after its length).
        let index = disc.appendingPathComponent("BDMV/index.bdmv")
        var bytes = [UInt8](try Data(contentsOf: index))
        let first = bytes[8..<12].reduce(0) { $0 << 8 | Int($1) } + 4
        XCTAssertLessThan(first, bytes.count)
        bytes[first] = bytes[first] & 0x3F | 0x80
        try Data(bytes).write(to: index)

        let marker = folder.appendingPathComponent("java-marker")
        let planted = try markerLibrary(named: "work/libjvm.dylib", marker: marker)
        let before = FileManager.default.currentDirectoryPath
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(planted.deletingLastPathComponent().path))
        defer { _ = FileManager.default.changeCurrentDirectoryPath(before) }

        let handle = try XCTUnwrap(bd_open(disc.path, nil))
        defer { bd_close(handle) }
        let info = try XCTUnwrap(bd_get_disc_info(handle))
        XCTAssertEqual(info.pointee.bdj_detected, 1, "the disc must have a Java title, or nothing was tried")
        XCTAssertEqual(info.pointee.libjvm_detected, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "a library from the working folder ran inside the player")
    }

    // MARK: TLS

    /// The TLS library trusts every certificate in its certificate folder, besides the certificate file. Both must be the system's.
    func testCertificatesAreTrustedOnlyFromTheSystemsOwnPlaces() throws {
        _ = FFmpeg.configure
        let given = getenv("SSL_CERT_DIR").map { String(cString: $0) }
        // A folder named by whoever started the tests is left alone, as the certificate file is.
        try reelSkipIf(given != nil && given != "/etc/ssl/certs", "the folder was given from outside")
        XCTAssertEqual(getenv("SSL_CERT_DIR").map { String(cString: $0) }, "/etc/ssl/certs")
        let attributes = try FileManager.default.attributesOfItem(atPath: "/etc/ssl/certs")
        XCTAssertEqual((attributes[.ownerAccountID] as? NSNumber)?.intValue, 0, "only the system may add certificates there")
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o777
        XCTAssertEqual(mode & 0o022, 0)
    }

    private typealias Initialize = @convention(c) (UInt64, UnsafeRawPointer?) -> Int32

    /// What the TLS library does by itself on the first https connection: it asks for its configuration file. A file that names a library to load must
    /// not get that library loaded.
    func testTheTLSLibraryLoadsNothingAConfigurationFileNames() throws {
        // An FFmpeg built with OpenSSL must have its library found: a lookup that misses it after an upgrade would switch the protection off without a word.
        try reelSkipUnless(String(cString: avformat_configuration()).contains("--enable-openssl"), "this FFmpeg has no OpenSSL")
        XCTAssertNotNil(reel_tls_library_symbol("OPENSSL_init_crypto"))
        XCTAssertEqual(reel_tls_library_locked(), 1)
        let crypto = unsafeBitCast(try XCTUnwrap(reel_tls_library_symbol("OPENSSL_init_crypto")), to: Initialize.self)
        let ssl = unsafeBitCast(try XCTUnwrap(reel_tls_library_symbol("OPENSSL_init_ssl")), to: Initialize.self)
        // The functions belong to the bundled library, not to a system library that has functions of the same names.
        var owner = Dl_info()
        XCTAssertNotEqual(dladdr(unsafeBitCast(crypto, to: UnsafeRawPointer.self), &owner), 0)
        let ownerPath = owner.dli_fname.map { String(cString: $0) } ?? ""
        XCTAssertTrue(ownerPath.contains("libcrypto."), ownerPath)
        XCTAssertFalse(ownerPath.hasPrefix("/usr/lib/") || ownerPath.hasPrefix("/System/"), ownerPath)

        let marker = folder.appendingPathComponent("tls-marker")
        let module = try markerLibrary(named: "module.dylib", marker: marker, extra: "int OSSL_provider_init(void *a, void *b, void **c, void **d) { return 0; }")
        let configuration = folder.appendingPathComponent("openssl.cnf")
        try """
        openssl_conf = init
        [init]
        providers = list
        [list]
        default = builtin
        extra = outside
        [builtin]
        activate = 1
        [outside]
        module = \(module.path)
        activate = 1
        """.write(to: configuration, atomically: true, encoding: .utf8)

        let before = getenv("OPENSSL_CONF").map { String(cString: $0) }
        setenv("OPENSSL_CONF", configuration.path, 1)
        defer { if let before { setenv("OPENSSL_CONF", before, 1) } else { unsetenv("OPENSSL_CONF") } }
        _ = crypto(0x40, nil)   // OPENSSL_INIT_LOAD_CONFIG
        _ = ssl(0, nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "a library named by a configuration file ran inside the player")
    }
}

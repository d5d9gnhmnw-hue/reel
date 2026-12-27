import CryptoKit
import XCTest
@testable import Reel

/// Lane PUB: nothing private in what goes out. The private-looking values are put together at run time, so that the
/// check does not refuse this file.
final class HuntPUBPrivacyTests: HuntPUBCase {
    private var scanner: String { Self.root.appendingPathComponent("tools/check-private.py").path }
    private let home = "/Users/" + "quentinfake"

    private func scan(_ mode: String, _ folder: URL) throws -> (status: Int32, output: String) {
        try run(["python3", "-B", scanner, mode, folder.path, "--home", home, "--user", "quentinfake", "--full-name", "Quentin Fakename"])
    }

    func testABundleThatNamesItsBuilderIsRefused() throws {
        let app = temp.appendingPathComponent("Reel.app")
        try write("\0binary\0" + home + "/Desktop/Reel/Sources/x.swift\0", "Contents/MacOS/Reel", in: app)
        try write("\0built by QuentinFake\0", "Contents/Frameworks/libx.dylib", in: app)
        try write("nothing here, /Users/test/a.mkv", "Contents/Resources/note.txt", in: app)
        let result = try scan("bundle", app)
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("Contents/MacOS/Reel: home path"), result.output)
        XCTAssertTrue(result.output.contains("Contents/Frameworks/libx.dylib: account name"), result.output)
        XCTAssertFalse(result.output.contains("note.txt"), result.output)
        XCTAssertFalse(result.output.contains("quentinfake/Desktop"), "what was found is not printed: " + result.output)
    }

    func testAnExportWithPrivateThingsIsRefusedKindByKind() throws {
        let cases: [(file: String, text: String, kind: String)] = [
            ("a.swift", "// see " + "/Users/" + "realperson/Movies", "home path"),
            ("b.md", "write to real.person" + "@" + "mailprovider.com", "e-mail address"),
            ("c.txt", "-----BEGIN " + "PRIVATE KEY-----", "private key"),
            ("d.sh", "PASS" + "WORD=\"tiger-lily\"", "password"),
            ("e.sh", "security unlock-" + "keychain -p \"tiger-lily\" \"$K\"", "password"),
            ("f.swift", "let t = \"ghp_" + String(repeating: "a1", count: 18) + "\"", "access token"),
            ("g.swift", "write(\"/private/tmp/" + "claude-501/x\")", "private session folder"),
            ("BACKLOG.md", "notes", "private file"),
            (".signing-password", "x", "private file"),
            ("clip.mkv", "x", "media file"),
            ("reel-update-key.txt", "x", "key file"),
        ]
        let folder = temp.appendingPathComponent("export")
        for item in cases { try write(item.text, item.file, in: folder) }
        let result = try scan("export", folder)
        XCTAssertEqual(result.status, 1)
        for item in cases { XCTAssertTrue(result.output.contains("\(item.file): \(item.kind)"), "\(item.file) \(item.kind)\n\(result.output)") }
        XCTAssertFalse(result.output.contains("tiger-lily"), result.output)
    }

    /// 2.0 speaks to people's own servers: a sign-in or the name of a real server, pasted into a test or a note, must not go out. (Invented ones are said to be invented.)
    func testAServersSignInAndItsNameAreRefusedAndInventedOnesPass() throws {
        let token = "aB3" + "xYz_9Kq-LmN4pQ7r"
        let web = "ey" + "JhbGciOiJFZERTQSJ9" + ".ey" + "JzdWIiOiIxMjM0NTYifQ" + ".c2lnbmF0dXJl"
        let server = "1f2e3d4c5b6a79880f1e2d3c4b5a6978"
        let cases = [
            ("a.swift", "http://10.0.0.5:32400/library?X-Plex-" + "Token=\(token)&a=1", "server sign-in"),
            ("b.swift", "URLQueryItem(name: \"X-Plex-" + "Token\", value: \"\(token)\")", "server sign-in"),
            ("c.json", "{\"auth" + "Token\": \"\(token)\"}", "server sign-in"),
            ("d.xml", "<Device access" + "Token=\"\(token)\"/>", "server sign-in"),
            ("e.md", "it answered \(web)", "server sign-in"),
            ("f.md", "https://192-0-2-4.\(server).plex" + ".direct:32400", "server name"),
        ]
        let folder = temp.appendingPathComponent("export")
        for item in cases { try write(item.1, item.0, in: folder) }
        try write("""
        X-Plex-Token=STAND-IN-TOKEN-2 {"authToken": "STAND-IN-TOKEN-10000000"} X-Plex-Token=SECRETTOKEN "X-Plex-Token", "auth_token"
        203-0-113-7.0123456789abcdef0123456789abcdef.plex.direct *.plex.direct accessToken|authenticationToken let authToken: String?
        """, "invented.swift", in: folder)
        let result = try scan("export", folder)
        XCTAssertEqual(result.status, 1)
        for item in cases { XCTAssertTrue(result.output.contains("\(item.0): \(item.2)"), "\(item.0) \(item.2)\n\(result.output)") }
        XCTAssertFalse(result.output.contains("invented.swift"), result.output)
        XCTAssertFalse(result.output.contains(token) || result.output.contains(server), "what was found is not printed: " + result.output)
    }

    /// The real project, not a stand-in: whatever a test or a tool brings in must not stop a release on the day it is published.
    func testTheProjectItselfMayBePublished() throws {
        let result = try run(["python3", "-B", Self.root.appendingPathComponent("tools/export-source.py").path, temp.appendingPathComponent("source").path])
        XCTAssertEqual(result.status, 0, result.output)
    }

    /// `generate_keys` without an account name (what the owner ran) keeps the key under Sparkle's default one.
    func testPublishingLooksForTheKeyWhereSparkleKeepsIt() throws {
        let script = try String(contentsOf: Self.root.appendingPathComponent("tools/publish.py"), encoding: .utf8)
        XCTAssertTrue(script.contains("\nACCOUNT = \"ed25519\"\n"))
    }

    func testInventedNamesAndExampleAddressesPass() throws {
        let folder = temp.appendingPathComponent("export")
        try write("""
        /Users/test/a.mkv /Users/someone/b me@example.invalid x@files.example.com icon@2x.png
        smb://owner:pw@nas.local/media https://user@www.opensubtitles.com/x
        PASSWORD="$(tools/signing-password.sh)"; -passout "pass:$P12"; security unlock-keychain -p "$PASSWORD" "$KEYCHAIN"
        """, "ok.sh", in: folder)
        try write("Copyright author@" + "somewhere.org", "Vendor/Lib/LICENSE", in: folder)
        let result = try scan("export", folder)
        XCTAssertEqual(result.status, 0, result.output)
    }

    /// The update signing key is one bare line of 44 Base64 characters, whatever the file is called.
    func testAnUpdateKeyUnderAnyNameIsRefusedAndThePublicKeyPasses() throws {
        let secret = Data((0..<32).map { UInt8($0 * 7 % 251) }).base64EncodedString()
        let published = Data((0..<32).map { UInt8($0 * 11 % 251) }).base64EncodedString()
        let folder = temp.appendingPathComponent("export")
        try write(secret + "\n", "tools/key.txt", in: folder)
        try write("let k = \"\(secret)\"", "Vendor/Lib/a.swift", in: folder)
        try write("REPOSITORY=a/b\nPUBLIC_KEY=\(published)\n", "Resources/updates.conf", in: folder)
        try write("The public key is \(published).\n", "README.md", in: folder)
        // A code signature lists checksums of the same shape.
        try write("<data>\n\(secret)\n</data>\n", "Vendor/X.framework/_CodeSignature/CodeResources", in: folder)
        let result = try scan("export", folder)
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertEqual(result.output.split(separator: "\n").map(String.init).sorted(),
                       ["Vendor/Lib/a.swift: update signing key (line 1)", "tools/key.txt: update signing key (line 1)"])
        XCTAssertFalse(result.output.contains(secret), "what was found is not printed")
    }

    /// A library's author or a plain word can be somebody's account name: a build says so and goes on. A home path stops it.
    func testABuildOnlyWarnsAboutTheAccountName() throws {
        let app = temp.appendingPathComponent("Reel.app")
        try write("Copyright quentinfake, Quentin Fakename", "Contents/Resources/Acknowledgments.txt", in: app)
        let warned = try run(["python3", "-B", scanner, "bundle", app.path, "--names-warn", "--home", home, "--user", "quentinfake", "--full-name", "Quentin Fakename"])
        XCTAssertEqual(warned.status, 0, warned.output)
        XCTAssertTrue(warned.output.contains("warning: Contents/Resources/Acknowledgments.txt: account name"), warned.output)
        XCTAssertEqual(try scan("bundle", app).status, 1, "publishing still refuses")
        try write("\0" + home + "/x\0", "Contents/MacOS/Reel", in: app)
        let refused = try run(["python3", "-B", scanner, "bundle", app.path, "--names-warn", "--home", home, "--user", "quentinfake"])
        XCTAssertEqual(refused.status, 1, refused.output)
        XCTAssertTrue(refused.output.contains("Contents/MacOS/Reel: home path"), refused.output)

        let check = try String(contentsOf: Self.root.appendingPathComponent("tools/check-bundle.sh"), encoding: .utf8)
        XCTAssertTrue(check.contains("check-private.py\" bundle \"$APP\" --names-warn"))
        let publish = try String(contentsOf: Self.root.appendingPathComponent("tools/publish.py"), encoding: .utf8)
        XCTAssertFalse(publish.contains("--names-warn"))
    }

    /// The source tree's path may be compiled into debug builds only.
    func testTheShippedProgramHasNoSourcePathFallback() throws {
        let sources = Self.root.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        for file in files {
            var debug = 0
            for line in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#if") { if debug > 0 || trimmed == "#if DEBUG" { debug += 1 } }
                if trimmed.hasPrefix("#else") && debug == 1 { debug = 0 }
                if trimmed.hasPrefix("#endif") && debug > 0 { debug -= 1 }
                if !trimmed.hasPrefix("//") && trimmed.contains("#filePath") { XCTAssertGreaterThan(debug, 0, "\(file.lastPathComponent): \(trimmed)") }
            }
        }
    }

    func testTheSigningPasswordComesFromTheEnvironmentOrThePrivateFile() throws {
        try copy("tools/signing-password.sh", to: temp)
        let script = temp.appendingPathComponent("tools/signing-password.sh").path
        XCTAssertEqual(try run([script]).status, 1)
        try write("from-file\n", ".signing-password")
        XCTAssertEqual(try run([script]).output, "from-file")
        XCTAssertEqual(try run([script], environment: ["REEL_SIGNING_PASSWORD": "from-env"]).output, "from-env")
    }

    // MARK: package.sh

    /// A project whose build-app.sh is a stand-in.
    private func packaging(build: String) throws -> URL {
        let project = temp.appendingPathComponent("project")
        try copy("package.sh", to: project)
        try copy("Resources/Info.plist", to: project)
        try write("#!/bin/bash\n" + build, "build-app.sh", in: project, executable: true)
        return project
    }

    private let oldApp = """
    mkdir -p Reel.app/Contents/MacOS; cp Resources/Info.plist Reel.app/Contents/Info.plist
    /usr/libexec/PlistBuddy -c 'Set :CFBundleShortVersionString 0.0.1' Reel.app/Contents/Info.plist

    """

    func testAFailedBuildStopsPackaging() throws {
        // What a compile error leaves behind: the app of the last build, and a failing exit code.
        let project = try packaging(build: oldApp + "echo 'error: cannot find x in scope'; exit 1\n")
        let result = try run(["./package.sh", "--skip-tests"], in: project)
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("the build failed"), result.output)
        XCTAssertTrue(result.output.contains("cannot find x in scope"), result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("dist").path))
    }

    func testAnAppOfAnotherVersionIsNotPackaged() throws {
        let project = try packaging(build: oldApp)
        let result = try run(["./package.sh", "--skip-tests"], in: project)
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("has CFBundleShortVersionString '0.0.1'"), result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("dist").path))
    }

    /// What tools/ship.sh relies on: a good build still ends in the two archives and their checksums.
    /// The list is of what was there before the build: what changes while it builds is noticed by publish.sh too.
    func testPackagingNotesWhichSourceWasBuilt() throws {
        let project = try packaging(build: """
        mkdir -p Reel.app/Contents/MacOS; cp Resources/Info.plist Reel.app/Contents/Info.plist
        cp /usr/bin/true Reel.app/Contents/MacOS/Reel; codesign --force --sign - Reel.app
        echo changed during the build > README.md

        """)
        try copy("tools/export-source.py", to: project)
        try write("before\n", "README.md", in: project)
        let result = try run(["./package.sh", "--skip-tests"], in: project)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(try run(["/bin/sh", "-c", "[ \"$(grep '  README.md$' dist/SOURCE.sums | cut -d' ' -f1)\" = \"$(printf 'before\\n' | shasum -a 256 | cut -d' ' -f1)\" ]"], in: project).status, 0)
    }

    func testAGoodBuildIsPackaged() throws {
        let project = try packaging(build: """
        mkdir -p Reel.app/Contents/MacOS; cp Resources/Info.plist Reel.app/Contents/Info.plist
        cp /usr/bin/true Reel.app/Contents/MacOS/Reel; codesign --force --sign - Reel.app
        echo 'Built Reel.app'

        """)
        let result = try run(["./package.sh", "--skip-tests"], in: project)
        XCTAssertEqual(result.status, 0, result.output)
        for file in ["Reel.dmg", "Reel.zip", "SHA256SUMS"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: project.appendingPathComponent("dist/" + file).path), file)
        }
        XCTAssertTrue(result.output.contains("Open Anyway"), result.output)
    }

    // MARK: Acknowledgments

    private func acknowledgments(bundled: [String], more: [(String, [String])] = []) throws -> (status: Int32, output: String, app: URL) {
        let opt = temp.appendingPathComponent("opt")
        for (package, files) in [("x264", ["COPYING"]), ("libdvdread", ["COPYING"]), ("libdvdnav", ["COPYING"])] + more {
            for file in files { try write("license text of \(package)\n", "\(package)/\(file)", in: opt) }
        }
        try write("", "x264/lib/libx264.165.dylib", in: opt)
        for name in bundled {
            if let package = more.first(where: { name.hasPrefix("lib" + ($0.0 == "gettext" ? "intl" : $0.0)) })?.0 { try write("", package + "/lib/" + name, in: opt) }
        }
        let app = temp.appendingPathComponent("Reel.app")
        for name in bundled { try write("", "Contents/Frameworks/" + name, in: app) }
        let tool = Self.root.appendingPathComponent("tools/make-acknowledgments.py").path
        let result = try run(["python3", "-B", tool, app.path], environment: ["REEL_BREW_OPT": opt.path])
        return (result.status, result.output, app)
    }

    @MainActor
    func testAcknowledgmentsHoldEveryLibrarysTextAndTheLicense() throws {
        let result = try acknowledgments(bundled: ["libx264.165.dylib"])
        XCTAssertEqual(result.status, 0, result.output)
        let text = try String(contentsOf: result.app.appendingPathComponent("Contents/Resources/Acknowledgments.txt"), encoding: .utf8)
        for part in ["x264", "libdvdread", "libdvdnav", "GPL-2.0-or-later", "license text of x264", "license text of libdvdnav"] {
            XCTAssertTrue(text.contains(part), part)
        }
        let license = try String(contentsOf: result.app.appendingPathComponent("Contents/Resources/LICENSE"), encoding: .utf8)
        XCTAssertTrue(license.contains("GNU GENERAL PUBLIC LICENSE") && license.contains("Version 3"))
        let bundle = try XCTUnwrap(Bundle(url: result.app))
        XCTAssertEqual(AcknowledgmentsWindow.text(in: bundle), text)
        XCTAssertEqual((AcknowledgmentsWindow.scrollingText(text).documentView as? NSTextView)?.string, text)
    }

    /// Homebrew's own files are not the license for these two: FreeType's is a pointer, gettext's is the GPL 3.
    func testFreeTypeAndLibintlCarryTheirRealLicenseTexts() throws {
        let result = try acknowledgments(bundled: ["libfreetype.6.dylib", "libintl.8.dylib"],
                                         more: [("freetype", ["LICENSE.TXT"]), ("gettext", ["COPYING"])])
        XCTAssertEqual(result.status, 0, result.output)
        let text = try String(contentsOf: result.app.appendingPathComponent("Contents/Resources/Acknowledgments.txt"), encoding: .utf8)
        XCTAssertTrue(text.contains("GNU LESSER GENERAL PUBLIC LICENSE") && text.contains("Version 2.1, February 1999"), "libintl")
        XCTAssertTrue(text.contains("Version 2, June 1991"), "FreeType under its GPL option")
        XCTAssertFalse(text.contains("license text of gettext"), "gettext's COPYING is the GPL 3 of its tools, not of libintl")
        let table = try String(contentsOf: Self.root.appendingPathComponent("tools/licenses/libraries.tsv"), encoding: .utf8)
        let rows = table.split(separator: "\n").map { $0.components(separatedBy: "\t") }
        XCTAssertEqual(rows.first { $0[0] == "libfreetype." }?.last, "yes", "the GPL option asks for the source")
        XCTAssertEqual(rows.first { $0[0] == "libfreetype." }?[3], "GPL-2.0-or-later")
        XCTAssertEqual(rows.first { $0[0] == "libSvtAv1Enc." }?[3], "BSD-3-Clause-Clear")
    }

    func testALibraryThatIsNotInTheTableFailsTheBuild() throws {
        let result = try acknowledgments(bundled: ["libx264.165.dylib", "libsurprise.1.dylib"])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("libsurprise.1.dylib is bundled but not in"), result.output)
    }

    // MARK: Release notes and library sources

    func testReleaseNotesGroupTheLinesOfOneVersion() throws {
        let log = try write("""
        # Log

        ## Unreleased

        - Added: not yet.

        ## 2.0.0 — 2027-01-02

        - Fixed: a thing
          over two lines.
        - ! Added: a feature.
        - Changed: a menu.

        ## 1.0.0 — 2027-01-01

        - Added: old.
        """, "CHANGELOG.md")
        let tool = Self.root.appendingPathComponent("tools/release-notes.py").path
        let result = try run(["python3", "-B", tool, "2.0.0", log.path])
        XCTAssertEqual(result.output, "### Added\n\n- A feature.\n\n### Changed\n\n- A menu.\n\n### Fixed\n\n- A thing over two lines.\n")
        XCTAssertNotEqual(try run(["python3", "-B", tool, "3.0.0", log.path]).status, 0)
    }

    /// Shipping 1.0.6 emptied dist/ and with it the archives that go out beside a release.
    func testArchivesOfTheLibrariesStayAndAreFetchedOnce() throws {
        let project = temp.appendingPathComponent("project")
        for file in ["tools/library-sources.sh", "tools/library-sources.py", "tools/licenses/table.py"] { try copy(file, to: project) }
        try write("libx.\tx\tX\tGPL\tCOPYING\tyes\n", "tools/licenses/libraries.tsv", in: project)
        let sum = SHA256.hash(data: Data("archive\n".utf8)).map { String(format: "%02x", $0) }.joined()
        try write("class X\n  url \"https://ftpmirror.gnu.org/gnu/x/x-1.tar.gz\"\n  mirror \"https://example.org/x-1.tar.gz\"\n  sha256 \"\(sum)\"\nend\n", "opt/x/.brew/x.rb", in: temp)
        // The first address answers with something else, the mirror with the archive.
        try write("""
        #!/bin/bash
        for last; do :; done
        echo "$last" >> "\(temp.path)/asked"
        while [ "$1" != "-o" ]; do shift; done
        case "$last" in *example.org*) echo archive > "$2" ;; *) echo sorry > "$2" ;; esac
        """, "bin/curl", executable: true)
        let environment = ["REEL_BREW_OPT": temp.appendingPathComponent("opt").path, "PATH": temp.appendingPathComponent("bin").path + ":/usr/bin:/bin:/opt/homebrew/bin"]
        for _ in 1...2 {
            let result = try run(["./tools/library-sources.sh", "--download"], in: project, environment: environment)
            XCTAssertEqual(result.status, 0, result.output)
        }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("dist/libraries/x-1.tar.gz"), encoding: .utf8), "archive\n")
        XCTAssertEqual(try String(contentsOf: temp.appendingPathComponent("asked"), encoding: .utf8), "https://ftp.gnu.org/gnu/x/x-1.tar.gz\nhttps://example.org/x-1.tar.gz\n", "each address once, nothing the second time")
        let package = try String(contentsOf: Self.root.appendingPathComponent("package.sh"), encoding: .utf8)
        XCTAssertFalse(package.contains("rm -rf \"$DIST\""))
        XCTAssertTrue(package.contains("! -name libraries -exec rm -rf"))
    }

    func testLibrarySourcesAreListedWithoutDownloading() throws {
        let project = temp.appendingPathComponent("project")
        for file in ["tools/library-sources.sh", "tools/library-sources.py", "tools/licenses/table.py"] { try copy(file, to: project) }
        try write("libx.\tx\tX\tGPL\tCOPYING\tyes\nliby.\ty\tY\tGPL\tCOPYING\tyes\nlibz.\tz\tZ\tBSD\tCOPYING\tno\n", "tools/licenses/libraries.tsv", in: project)
        let sum = String(repeating: "ab", count: 32)
        try write("class X\n  url \"https://example.org/x-1.tar.xz\"\n  sha256 \"\(sum)\"\n  resource \"t\" do\n    url \"https://example.org/test.bin\"\n  end\nend\n", "opt/x/.brew/x.rb", in: temp)
        try write("class Y\n  url \"https://example.org/y.git\",\n      revision: \"0123abcd\"\nend\n", "opt/y/.brew/y.rb", in: temp)
        try write("#!/bin/bash\ntouch \"\(temp.path)/curl-ran\"\n", "bin/curl", executable: true)
        let path = temp.appendingPathComponent("bin").path + ":/usr/bin:/bin:/opt/homebrew/bin"
        let result = try run(["./tools/library-sources.sh"], in: project, environment: ["REEL_BREW_OPT": temp.appendingPathComponent("opt").path, "PATH": path])
        XCTAssertEqual(result.status, 0, result.output)
        let list = try String(contentsOf: project.appendingPathComponent("dist/libraries/SOURCES.txt"), encoding: .utf8)
        for part in ["https://example.org/x-1.tar.xz", sum, "https://example.org/y.git", "git revision 0123abcd"] { XCTAssertTrue(list.contains(part), part + "\n" + list) }
        XCTAssertFalse(list.contains("test.bin") || list.contains("\nz "), list)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.appendingPathComponent("curl-ran").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.appendingPathComponent("dist/libraries/recipes/x.rb").path))
    }
}

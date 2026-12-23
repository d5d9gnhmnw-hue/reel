import CryptoKit
import XCTest

/// Lane PUB: tools/publish.sh on a small stand-in project with a throwaway key, a fake gh, a fake curl (the "public" release
/// is a folder) and a fake codesign that says the app carries a certificate. No keychain, no network, nothing outside the
/// temp folder (CFFIXED_USER_HOME moves generate_appcast's cache there).
final class HuntPUBPublishTests: HuntPUBCase {
    private var project = URL(fileURLWithPath: "/")
    private var environment: [String: String] = [:]
    private let key = Curve25519.Signing.PrivateKey()
    private var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }

    override func setUpWithError() throws {
        try super.setUpWithError()
        project = temp.appendingPathComponent("project")
        for file in ["tools/publish.sh", "tools/publish.py", "tools/export-source.py", "tools/check-private.py", "tools/release-notes.py",
                     "tools/public-key.swift", "Vendor/Sparkle/bin", "LICENSE"] { try copy(file, to: project) }
        try write("// swift-tools-version:6.4\n", "Package.swift", in: project)
        try write("print(1)\n", "Sources/Reel/a.swift", in: project)
        try write("# Reel\n", "README.md", in: project)
        try write("# Features\n", "docs/FEATURES.md", in: project)
        try write("a private remark\n", "docs/lane-notes.md", in: project)
        try write("#!/bin/bash\n", "build-app.sh", in: project, executable: true)
        try write("#!/bin/bash\n", "tools/ship.sh", in: project, executable: true)
        for stays in ["LOOP-STATE.md", "BACKLOG.md", "q.mkv", "Fixtures/a.mp4", ".signing-password", ".git/config"] { try write("private", stays, in: project) }
        try write("# Log\n\n## 2.0.0 — 2027-01-02\n\n- Added: a feature.\n", "CHANGELOG.md", in: project)
        try write("REPOSITORY=someone/reel\nPUBLIC_KEY=\(publicKey)\n", "Resources/updates.conf", in: project)
        try write(plist(version: "2.0.0", build: "200", updates: false), "Resources/Info.plist", in: project)
        try package(version: "2.0.0", build: "200")

        let keyFile = try write(key.rawRepresentation.base64EncodedString(), "throwaway.key")
        try write("""
        #!/bin/bash
        echo "$@" >> "\(temp.path)/gh.log"
        mkdir -p "\(temp.path)/public"
        for f in "$@"; do if [ -f "$f" ]; then cp "$f" "\(temp.path)/public/"; fi; done
        if [ -f "\(temp.path)/gh-fails" ]; then exit 1; fi
        if [ -f "\(temp.path)/lag-after-upload" ]; then cp "\(temp.path)/lag-after-upload" "\(temp.path)/lag"; fi
        """, "bin/gh", executable: true)
        try write("""
        #!/bin/bash
        while [ $# -gt 1 ]; do [ "$1" = "--output" ] && out="$2"; shift; done
        file="\(temp.path)/public/${1##*/}"
        left=$(cat "\(temp.path)/lag" 2>/dev/null || echo 0)
        if [ "$left" -gt 0 ]; then echo $((left - 1)) > "\(temp.path)/lag"; printf 404; exit 0; fi
        if [ -f "$file" ]; then cp "$file" "$out"; printf 200; else printf 404; fi
        """, "bin/curl", executable: true)
        try write("#!/bin/bash\n[ \"$1\" = -dvv ] && { echo 'Authority=Throwaway Certificate' >&2; exit 0; }\nexec /usr/bin/codesign \"$@\"\n", "bin/codesign", executable: true)
        environment = ["PATH": temp.appendingPathComponent("bin").path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"),
                       "REEL_UPDATE_KEY_FILE": keyFile.path, "REEL_PUBLISH_PAUSE": "0", "CFFIXED_USER_HOME": temp.appendingPathComponent("home").path]
    }

    private func plist(version: String, build: String, updates: Bool) -> String {
        var keys = ["CFBundleIdentifier": "local.reel.app", "CFBundleName": "Reel", "CFBundleExecutable": "Reel", "CFBundlePackageType": "APPL",
                    "CFBundleShortVersionString": version, "CFBundleVersion": build, "LSMinimumSystemVersion": "27.0"]
        if updates {
            keys["SUFeedURL"] = "https://github.com/someone/reel/releases/latest/download/appcast.xml"
            keys["SUPublicEDKey"] = publicKey
        }
        var dictionary: [String: Any] = keys
        if updates { dictionary["SURequireSignedFeed"] = true; dictionary["SUVerifyUpdateBeforeExtraction"] = true }
        return String(decoding: try! PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0), as: UTF8.self)
    }

    /// dist/ as package.sh leaves it, with a tiny signed app.
    private func package(version: String, build: String) throws {
        let app = temp.appendingPathComponent("stage/Reel.app")
        try? FileManager.default.removeItem(at: app.deletingLastPathComponent())
        let dist = project.appendingPathComponent("dist")
        try? FileManager.default.removeItem(at: dist)
        try FileManager.default.createDirectory(at: dist, withIntermediateDirectories: true)
        try write(plist(version: version, build: build, updates: true), "Contents/Info.plist", in: app)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: app.appendingPathComponent("Contents/MacOS/Reel").path)
        XCTAssertEqual(try run(["/usr/bin/codesign", "--force", "--sign", "-", app.path]).status, 0)
        XCTAssertEqual(try run(["ditto", "-c", "-k", "--keepParent", app.path, dist.appendingPathComponent("Reel.zip").path]).status, 0)
        try write("stand-in image \(version)", "Reel.dmg", in: dist)
        try run(["python3", "-B", "tools/export-source.py", "--manifest", "dist/SOURCE.sums"], in: project)
        XCTAssertEqual(try run(["/bin/sh", "-c", "shasum -a 256 Reel.dmg Reel.zip > SHA256SUMS"], in: dist).status, 0)
    }

    private func publish(_ arguments: String...) throws -> (status: Int32, output: String) {
        try run(["./tools/publish.sh"] + arguments, in: project, environment: environment)
    }

    private var uploads: String { (try? String(contentsOf: temp.appendingPathComponent("gh.log"), encoding: .utf8)) ?? "" }
    private func released(_ name: String) -> URL { project.appendingPathComponent("dist/publish/release/" + name) }

    func testByDefaultEverythingIsPreparedAndNothingUploaded() throws {
        let result = try publish()
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("Nothing was uploaded"), result.output)
        XCTAssertTrue(result.output.contains("https://github.com/someone/reel/releases/new"), result.output)
        XCTAssertEqual(uploads, "")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: released("").path).sorted(),
                       ["Reel-2.0.0-source.tar.xz", "Reel-2.0.0.zip", "Reel.dmg", "SHA256SUMS", "appcast.xml"])
        // The public source has no updater, the project keeps its own.
        let conf = try run(["tar", "-xOJf", released("Reel-2.0.0-source.tar.xz").path, "Reel-2.0.0/Resources/updates.conf"])
        XCTAssertEqual(conf.output, "REPOSITORY=\nPUBLIC_KEY=\n")
        XCTAssertTrue(try String(contentsOf: project.appendingPathComponent("Resources/updates.conf"), encoding: .utf8).contains("someone/reel"))
        let feed = try String(contentsOf: released("appcast.xml"), encoding: .utf8)
        XCTAssertTrue(feed.contains("sparkle:edSignature=") && feed.contains("releases/download/v2.0.0/Reel-2.0.0.zip"), feed)
        XCTAssertTrue(feed.contains("A feature."), feed)
        XCTAssertEqual(try run(["shasum", "-a", "256", "-c", "SHA256SUMS"], in: released("")).status, 0)
        // The archive: the allow list only, and no account in the entries.
        let list = try run(["tar", "-tvJf", released("Reel-2.0.0-source.tar.xz").path]).output
        XCTAssertTrue(list.contains("Reel-2.0.0/Sources/Reel/a.swift") && list.contains("Reel-2.0.0/LICENSE"), list)
        XCTAssertTrue(list.contains("Reel-2.0.0/docs/FEATURES.md"), list)
        XCTAssertFalse(list.contains("lane-notes"), list)
        for stays in ["LOOP-STATE", "BACKLOG", "q.mkv", "Fixtures", ".signing-password", ".git/", "ship.sh", "dist/"] {
            XCTAssertFalse(list.contains(stays), stays)
        }
        XCTAssertFalse(list.contains(NSUserName()), "the archive names the account")
    }

    func testYesCreatesTheReleaseAndChecksThePublicFiles() throws {
        XCTAssertEqual(try publish().status, 0)
        let result = try publish("--yes")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(uploads.hasPrefix("release create v2.0.0 "), uploads)
        XCTAssertTrue(uploads.contains("--repo someone/reel") && uploads.contains("--latest") && uploads.contains("appcast.xml"), uploads)
        XCTAssertTrue(result.output.contains("OK: the public release"), result.output)

        // The same build again is refused: installed copies would not see it.
        let again = try publish("--yes")
        XCTAssertNotEqual(again.status, 0, again.output)
        XCTAssertTrue(again.output.contains("is not higher than the public one"), again.output)
        XCTAssertEqual(uploads.components(separatedBy: "release create").count, 2, uploads)

        try write("something else", "public/Reel-2.0.0.zip")
        let check = try publish("--check")
        XCTAssertNotEqual(check.status, 0, check.output)
        XCTAssertTrue(check.output.contains("is not the file that was prepared here"), check.output)
    }

    private func assertRefused(_ expected: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let result = try publish()
        XCTAssertNotEqual(result.status, 0, result.output, file: file, line: line)
        XCTAssertTrue(result.output.contains(expected), result.output, file: file, line: line)
        XCTAssertNotEqual(try publish("--yes").status, 0, "a refused dry run leaves nothing to upload", file: file, line: line)
        XCTAssertEqual(uploads, "", file: file, line: line)
    }

    func testPrivateDataInTheSourceStopsThePublishing() throws {
        try write("// ask real.person" + "@" + "mailprovider.com\n", "Sources/Reel/b.swift", in: project)
        try assertRefused("e-mail address")
    }

    func testAnAppOfAnotherVersionIsRefused() throws {
        try write(plist(version: "2.0.1", build: "201", updates: false), "Resources/Info.plist", in: project)
        try write("# Log\n\n## 2.0.1 — 2027-01-03\n\n- Fixed: a thing.\n", "CHANGELOG.md", in: project)
        try assertRefused("dist/Reel.zip holds version 2.0.0")
    }

    func testAnAdHocSignedAppIsRefused() throws {
        try FileManager.default.removeItem(at: temp.appendingPathComponent("bin/codesign"))
        try assertRefused("ad hoc")
    }

    func testAKeyTheAppDoesNotTrustIsRefused() throws {
        try write(Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString(), "throwaway.key")
        try assertRefused("not the one the app trusts")
    }

    func testWithoutConfiguredUpdatesNothingIsPublished() throws {
        try write("REPOSITORY=\nPUBLIC_KEY=\n", "Resources/updates.conf", in: project)
        try package(version: "2.0.0", build: "200")
        try assertRefused("updates are not configured")
        XCTAssertTrue(FileManager.default.fileExists(atPath: released("Reel.dmg").path), "what would go out is still prepared")
    }

    func testChangedDistFilesAreRefused() throws {
        try write("changed after packaging", "dist/Reel.dmg", in: project)
        try assertRefused("disagree")
    }

    func testYesUploadsOnlyWhatTheDryRunPrepared() throws {
        let early = try publish("--yes")
        XCTAssertNotEqual(early.status, 0, early.output)
        XCTAssertTrue(early.output.contains("run tools/publish.sh first"), early.output)
        XCTAssertEqual(uploads, "")

        XCTAssertEqual(try publish().status, 0)
        let shown = try Data(contentsOf: released("Reel-2.0.0-source.tar.xz"))
        try write("// work on the next version\n", "Sources/Reel/next.swift", in: project)
        let result = try publish("--yes")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(try Data(contentsOf: temp.appendingPathComponent("public/Reel-2.0.0-source.tar.xz")), shown)
    }

    func testAPreparedFileThatChangedIsNotUploaded() throws {
        XCTAssertEqual(try publish().status, 0)
        try write("tampered", "Reel.dmg", in: released(""))
        let result = try publish("--yes")
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("changed since the dry run"), result.output)
        XCTAssertEqual(uploads, "")

        XCTAssertEqual(try publish().status, 0)
        try package(version: "2.0.0", build: "201")
        let repackaged = try publish("--yes")
        XCTAssertNotEqual(repackaged.status, 0, repackaged.output)
        XCTAssertEqual(uploads, "")
    }

    func testASourceThatChangedAfterPackagingIsRefused() throws {
        try write("print(2)\n", "Sources/Reel/a.swift", in: project)
        try write("print(3)\n", "Sources/Reel/added.swift", in: project)
        try FileManager.default.removeItem(at: project.appendingPathComponent("README.md"))
        try write("# Reel, unfinished\n", "README.md", in: project)
        try FileManager.default.removeItem(at: project.appendingPathComponent("docs/FEATURES.md"))
        try assertRefused("not the source the app was built from")
        let output = try publish().output
        for name in ["Sources/Reel/a.swift", "Sources/Reel/added.swift", "README.md", "docs/FEATURES.md"] { XCTAssertTrue(output.contains(name), name + "\n" + output) }
    }

    func testAFailedUploadSaysThatTheReleaseMayBePublic() throws {
        XCTAssertEqual(try publish().status, 0)
        try write("", "gh-fails")
        let result = try publish("--yes")
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("may already be public") && result.output.contains("--check"), result.output)
        XCTAssertFalse(result.output.contains("Nothing was uploaded"), result.output)
    }

    func testThePublicAddressIsAskedAgainAndThenTheTruthIsSaid() throws {
        XCTAssertEqual(try publish().status, 0)
        try write("3", "lag-after-upload")
        let slow = try publish("--yes")
        XCTAssertEqual(slow.status, 0, slow.output)
        XCTAssertTrue(slow.output.contains("OK: the public release"), slow.output)

        // The next version: the address never answers.
        try write(plist(version: "2.0.1", build: "201", updates: false), "Resources/Info.plist", in: project)
        try write("# Log\n\n## 2.0.1 — 2027-01-03\n\n- Fixed: a thing.\n", "CHANGELOG.md", in: project)
        try package(version: "2.0.1", build: "201")
        XCTAssertEqual(try publish().status, 0)
        try write("1000", "lag-after-upload")
        let lost = try publish("--yes")
        XCTAssertNotEqual(lost.status, 0, lost.output)
        XCTAssertTrue(lost.output.contains("may already be public"), lost.output)
        XCTAssertFalse(lost.output.contains("Nothing was uploaded"), lost.output)
    }

    func testCheckComparesEveryFileAndNamesWhatIsMissing() throws {
        XCTAssertEqual(try publish().status, 0)
        XCTAssertEqual(try publish("--yes").status, 0)
        for name in ["Reel.dmg", "Reel-2.0.0-source.tar.xz", "SHA256SUMS"] { try FileManager.default.removeItem(at: temp.appendingPathComponent("public/" + name)) }
        let result = try publish("--check")
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertFalse(result.output.contains("OK: the public release"), result.output)
        for name in ["/Reel.dmg", "/Reel-2.0.0-source.tar.xz", "/SHA256SUMS"] { XCTAssertTrue(result.output.contains(name), name + "\n" + result.output) }
    }

    func testTheDryRunNamesEveryNewFile() throws {
        let first = try publish().output
        for name in ["docs/FEATURES.md", "tools/publish.py", "Resources/Info.plist", "LICENSE"] { XCTAssertTrue(first.contains("new: " + name), name + "\n" + first) }
        XCTAssertFalse(first.contains("new: Sources/"), first)
        XCTAssertEqual(try publish("--yes").status, 0)
        try write("notes\n", "tools/notes.txt", in: project)
        try write("// more\n", "Sources/Reel/more.swift", in: project)
        try package(version: "2.0.0", build: "200")
        let next = try publish().output
        XCTAssertTrue(next.contains("new: tools/notes.txt") && next.contains("new: Sources/Reel/more.swift"), next)
        XCTAssertFalse(next.contains("new: LICENSE") || next.contains("new: Sources/Reel/a.swift"), next)
    }
}

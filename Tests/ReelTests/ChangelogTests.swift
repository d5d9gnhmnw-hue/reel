import XCTest
@testable import Reel

final class ChangelogTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    func testParsesReleasedSectionsAndIgnoresUnreleased() {
        let text = """
        # Reel changelog

        ## Unreleased

        - Not shipped yet.

        ## 0.2.0 — 2026-12-01

        - Newer thing.
        - Another thing.

        ## 0.1.0 — 2026-11-11

        - First.
        """
        let entries = Changelog.parse(text)
        XCTAssertEqual(entries.map(\.version), ["0.2.0", "0.1.0"])
        XCTAssertEqual(entries[0].date, "2026-12-01")
        XCTAssertEqual(entries[0].lines, ["Newer thing.", "Another thing."])
        XCTAssertEqual(entries[1].lines, ["First."])
    }

    func testEmptyUnreleasedIsIgnored() {
        let entries = Changelog.parse("## Unreleased\n\n## 0.1.0 — 2026-11-11\n\n- First.\n")
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].version, "0.1.0")
        XCTAssertTrue(Changelog.parse("## Unreleased\n\n").isEmpty)
    }

    func testRealChangelogMatchesInfoPlist() throws {
        let text = try String(contentsOf: Self.root.appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
        let entries = Changelog.parse(text)
        let newest = try XCTUnwrap(entries.first)
        XCTAssertFalse(newest.lines.isEmpty)
        let plist = try XCTUnwrap(NSDictionary(contentsOf: Self.root.appendingPathComponent("Resources/Info.plist")))
        let version = try XCTUnwrap(plist["CFBundleShortVersionString"] as? String)
        XCTAssertEqual(Changelog.normalized(newest.version), Changelog.normalized(version))
    }

    private func runBump(_ args: [String], plist: URL, log: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = Self.root.appendingPathComponent("tools/bump-version.sh")
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["REEL_PLIST"] = plist.path
        env["REEL_CHANGELOG"] = log.path
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func testBumpScript() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ReelBump-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plist = dir.appendingPathComponent("Info.plist")
        let log = dir.appendingPathComponent("CHANGELOG.md")
        // A fixed starting point (0.1 / build 1), independent of the project's current version.
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleShortVersionString</key><string>0.1</string>
        <key>CFBundleVersion</key><string>1</string>
        </dict></plist>
        """.write(to: plist, atomically: true, encoding: .utf8)

        // Empty Unreleased: refused, nothing changes.
        let original = "# Reel changelog\n\n## Unreleased\n\n## 0.1.0 — 2026-11-11\n\n- First.\n"
        try original.write(to: log, atomically: true, encoding: .utf8)
        let refused = try runBump([], plist: plist, log: log)
        XCTAssertEqual(refused.status, 1, refused.output)
        XCTAssertTrue(refused.output.contains("Unreleased"), refused.output)
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), original)

        // With a line: 0.1 → 0.1.1, build 2, section renamed, fresh Unreleased on top.
        try "# Reel changelog\n\n## Unreleased\n\n- A fix.\n\n## 0.1.0 — 2026-11-11\n\n- First.\n"
            .write(to: log, atomically: true, encoding: .utf8)
        let done = try runBump([], plist: plist, log: log)
        XCTAssertEqual(done.status, 0, done.output)
        XCTAssertTrue(done.output.contains("Reel 0.1 → 0.1.1 (build 2)"), done.output)
        let info = try XCTUnwrap(NSDictionary(contentsOf: plist))
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String, "0.1.1")
        XCTAssertEqual(info["CFBundleVersion"] as? String, "2")
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(text.contains("## Unreleased\n\n## 0.1.1 — "), text)
        let entries = Changelog.parse(text)
        XCTAssertEqual(entries.map(\.version), ["0.1.1", "0.1.0"])
        XCTAssertEqual(entries[0].lines, ["A fix."])
    }

    func testNormalizedVersions() {
        XCTAssertEqual(Changelog.normalized("0.1"), "0.1.0")
        XCTAssertEqual(Changelog.normalized("1.2.3"), "1.2.3")
    }
}

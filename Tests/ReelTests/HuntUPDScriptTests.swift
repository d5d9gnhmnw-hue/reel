import XCTest
@testable import Reel

/// Updates: the two shell scripts that switch them on, and the one place that starts the updater.
final class HuntUPDScriptTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let key = Data(repeating: 7, count: 32).base64EncodedString()
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("huntupd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func run(_ script: String, _ arguments: [String], _ extra: [String: String]) throws -> (status: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [root.appendingPathComponent("tools/\(script)").path] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "REEL_APP_OUT")
        environment.removeValue(forKey: "REEL_UPDATES_FEED")
        environment.merge(extra) { _, new in new }
        process.environment = environment
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private var conf: URL { scratch.appendingPathComponent("updates.conf") }
    private var written: String { (try? String(contentsOf: conf, encoding: .utf8)) ?? "" }
    private func configure(_ arguments: [String]) throws -> Int32 { try run("configure-updates.sh", arguments, ["REEL_UPDATES_CONF": conf.path]).status }

    func testConfiguringChecksBothValuesAndKeepsThem() throws {
        XCTAssertNotEqual(try configure(["only-a-name", key]), 0)
        XCTAssertNotEqual(try configure(["o/r", "short="]), 0)
        XCTAssertNotEqual(try configure(["o/r"]), 0)
        XCTAssertEqual(written, "")
        XCTAssertEqual(try configure(["owner/reel", key]), 0)
        XCTAssertEqual(written, "REPOSITORY=owner/reel\nPUBLIC_KEY=\(key)\n")
        XCTAssertEqual(try configure(["owner/reel", key]), 0, "the same values again are fine")
        let other = Data(repeating: 9, count: 32).base64EncodedString()
        XCTAssertNotEqual(try configure(["owner/reel", other]), 0)
        XCTAssertNotEqual(try configure(["owner/other", key]), 0)
        XCTAssertEqual(written, "REPOSITORY=owner/reel\nPUBLIC_KEY=\(key)\n")
        XCTAssertEqual(try configure(["owner/reel", other, "--cut-off-old-copies"]), 0)
        XCTAssertEqual(written, "REPOSITORY=owner/reel\nPUBLIC_KEY=\(other)\n")
    }

    private func bundle() throws -> URL {
        let app = scratch.appendingPathComponent("Fake.app", isDirectory: true)
        try? FileManager.default.removeItem(at: app)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Frameworks"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "local.reel.update-test"], format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        return app
    }

    private func info(_ app: URL) -> [String: Any] {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
    }

    private func framework(_ app: URL) -> Bool { FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Frameworks/Sparkle.framework").path) }

    private func embed(_ text: String, _ extra: [String: String] = [:]) throws -> (status: Int32, app: URL) {
        try text.write(to: conf, atomically: true, encoding: .utf8)
        let app = try bundle()
        var environment = extra
        if environment["REEL_APP_OUT"] == nil { environment["REEL_UPDATES_CONF"] = conf.path }
        return (try run("embed-sparkle.sh", [app.path], environment).status, app)
    }

    func testAnEmptyConfigurationEmbedsNothing() throws {
        for text in ["REPOSITORY=\nPUBLIC_KEY=\n", "REPOSITORY=o/r\nPUBLIC_KEY=\n", "REPOSITORY=\nPUBLIC_KEY=\(key)\n"] {
            let made = try embed(text)
            XCTAssertEqual(made.status, 0, text)
            XCTAssertFalse(framework(made.app), text)
            XCTAssertNil(info(made.app)["SUFeedURL"], text)
            XCTAssertNil(info(made.app)["SUPublicEDKey"], text)
        }
    }

    func testABundleBuiltElsewhereGetsNoUpdates() throws {
        let made = try embed("REPOSITORY=o/r\nPUBLIC_KEY=\(key)\n", ["REEL_APP_OUT": "/nowhere/Reel.app"])
        XCTAssertEqual(made.status, 0)
        XCTAssertFalse(framework(made.app))
    }

    func testAFilledConfigurationIsAcceptedByTheApp() throws {
        let made = try embed("REPOSITORY=owner/reel\nPUBLIC_KEY=\(key)\n")
        XCTAssertEqual(made.status, 0)
        XCTAssertTrue(framework(made.app))
        let configuration = try XCTUnwrap(UpdateConfiguration(info: info(made.app)))
        XCTAssertEqual(configuration.feed.absoluteString, "https://github.com/owner/reel/releases/latest/download/appcast.xml")
        XCTAssertEqual(info(made.app)["SUAllowsAutomaticUpdates"] as? Bool, false)
        XCTAssertEqual(info(made.app)["SUSignedFeedFailureExpirationInterval"] as? Int, 0)
        for part in ["XPCServices", "Headers", "PrivateHeaders", "Modules", "Versions/B/XPCServices", "Versions/B/Headers"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: made.app.appendingPathComponent("Contents/Frameworks/Sparkle.framework/\(part)").path), part)
        }
    }

    /// A value the app would quietly refuse must stop the build: the copies given out would never update.
    func testAWrongValueStopsTheBuild() throws {
        for text in ["REPOSITORY=o/r\nPUBLIC_KEY=abc\n", "REPOSITORY=o/r\nPUBLIC_KEY=\(key) \n", "REPOSITORY=https://github.com/o/r\nPUBLIC_KEY=\(key)\n"] {
            XCTAssertNotEqual(try embed(text).status, 0, text)
        }
        XCTAssertNotEqual(try embed("REPOSITORY=o/r\nPUBLIC_KEY=\(key)\n", ["REEL_UPDATES_FEED": "http://example.invalid/appcast.xml"]).status, 0)
    }

    func testTheUpdaterIsStartedOnlyAfterDebugRunsHaveLeft() throws {
        let app = try String(contentsOf: root.appendingPathComponent("Sources/Reel/ReelApp.swift"), encoding: .utf8)
        let left = try XCTUnwrap(app.range(of: "if DebugCommands.runIfRequested() { return }"))
        let start = try XCTUnwrap(app.range(of: "UpdateController.shared?.start()"))
        XCTAssertLessThan(left.lowerBound, start.lowerBound)
        let sources = root.appendingPathComponent("Sources/Reel")
        let starters = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && (try? String(contentsOf: $0, encoding: .utf8))?.contains("UpdateController.shared?.start(") == true }
        XCTAssertEqual(starters.map(\.lastPathComponent), ["ReelApp.swift"])
    }
}

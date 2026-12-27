import XCTest
@testable import Reel

/// The help's topic about the server: there exactly when the feature is, and every command in it is in the real menu bar.
@MainActor
final class PlexHelpTopicTests: XCTestCase {
    override func tearDown() async throws { PlexFeature.forced = nil }

    func testTheTopicIsThereOnlyWithTheFeature() {
        PlexFeature.forced = false
        XCTAssertFalse(ReelHelpTopic.all.contains { $0.title == PlexFeature.name })
        PlexFeature.forced = true
        XCTAssertEqual(ReelHelpTopic.all.firstIndex { $0.title == PlexFeature.name }, 1, "right after Open")
        XCTAssertEqual(Set(ReelHelpTopic.all.map(\.title)).count, ReelHelpTopic.all.count)
        XCTAssertEqual(Set(ReelHelpTopic.all.flatMap(\.lines).map(\.command)).count, ReelHelpTopic.all.flatMap(\.lines).count, "each command once: the list is kept by it")
    }

    func testItsCommandsAreInTheMenuBar() throws {
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "no Reel binary next to the tests")
        let process = Process(), pipe = Pipe()
        process.executableURL = binary
        process.arguments = ["--menus"]
        process.environment = ProcessInfo.processInfo.environment.merging(["REEL_SHOWS_XELP": "1"]) { $1 }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let menus = Set(String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.split(separator: "\t").first.map(String.init) ?? "" })
        XCTAssertGreaterThan(menus.count, 200, "the menu bar printed too little")
        let check = "Help ▸ Check This Server…"
        for line in ReelHelpTopic.server.lines where line.command != check { XCTAssertTrue(menus.contains(line.command), line.command) }
        // This one is only there for somebody who has signed in, and its line says so.
        XCTAssertFalse(menus.contains(check))
        XCTAssertEqual(ReelHelpTopic.server.lines.last?.command, check)
        XCTAssertTrue(ReelHelpTopic.server.lines.last?.text.contains("once you have signed in") == true)
        let source = try String(contentsOf: HuntPUBCase.root.appendingPathComponent("Sources/Reel/Plex/House/PlexServerCheck.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains(#"Button("Check This Server…")"#))
    }
}

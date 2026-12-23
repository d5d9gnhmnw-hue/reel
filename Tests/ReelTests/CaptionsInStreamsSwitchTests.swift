import XCTest
@testable import Reel

/// Looking for closed captions in a stream opens a second connection to the same address, so it is a Settings switch, off by default.
@MainActor
final class CaptionsInStreamsSwitchTests: XCTestCase {
    private var server: Process?
    private var port = 0

    override func tearDown() { server?.terminate(); server = nil }

    private func serve(_ directory: URL) throws {
        port = Int.random(in: 20_000...40_000)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-m", "http.server", "\(port)", "--bind", "127.0.0.1", "--directory", directory.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); server = p
        for _ in 0..<50 {
            if (try? Data(contentsOf: URL(string: "http://127.0.0.1:\(port)/")!)) != nil { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTFail("the loopback server did not start")
    }

    func testTheSwitchIsOffByDefault() {
        XCTAssertFalse(Preferences(defaults: MemoryDefaults()).captionsInStreams)
    }

    func testOffMeansNoSecondConnectionAndOnFindsTheCaptions() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
        try reelSkipUnless(FileManager.default.fileExists(atPath: fixtures.appendingPathComponent("cc-708.ts").path), "cc-708.ts is missing")
        try serve(fixtures)
        let url = URL(string: "http://127.0.0.1:\(port)/cc-708.ts")!
        let prefs = Preferences.shared
        let saved = prefs.captionsInStreams
        defer { prefs.captionsInStreams = saved }

        prefs.captionsInStreams = false
        let off = EngineCaptions()
        var offFired = false
        off.beginDetection(url: url) { offFired = true }
        XCTAssertNil(off.detection, "no scan task is started with the switch off")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertNil(off.presence)
        XCTAssertFalse(offFired)

        prefs.captionsInStreams = true
        let on = EngineCaptions()
        var found = false
        on.beginDetection(url: url) { found = true }
        for _ in 0..<100 where !found { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(found, "with the switch on the captions of a stream are found")
        XCTAssertTrue(on.presence?.hasAny == true)
    }
}

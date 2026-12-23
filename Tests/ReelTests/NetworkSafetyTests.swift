import XCTest
@testable import Reel

/// After merging every lane: a freshly launched Reel has no listening socket and no network socket at all until the owner starts a stream, and a
/// running stream listens on the chosen address only.
final class NetworkSafetyTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    private func lsof(_ pid: Int32, _ arguments: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-a", "-p", "\(pid)"] + arguments
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// The real binary, launched as the app (`--stress` plays a fixture in a real window with every feature switched on and off at random, which
    /// is the app doing its normal work), is checked with `lsof -nP -iTCP -sTCP:LISTEN -p PID`.
    func testAFreshlyLaunchedAppHasNoListeningSocketAndNoNetworkSocket() throws {
        let binary = root.appendingPathComponent(".build/debug/Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "the debug binary is not built here")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/sbin/lsof"), "lsof is not available")
        let p = Process()
        p.executableURL = binary
        p.arguments = ["--stress", root.appendingPathComponent("Fixtures/bands-sdr.mp4").path, "--seconds", "14", "--seed", "11", "--only", "togglePlay,seekMiddle,statistics,openDisc,toggleRecording"]
        p.standardOutput = Pipe(); p.standardError = Pipe()
        try p.run()
        defer { if p.isRunning { p.terminate() }; p.waitUntilExit() }
        Thread.sleep(forTimeInterval: 5)
        XCTAssertTrue(p.isRunning, "the app is running")
        let listening = try lsof(p.processIdentifier, ["-iTCP", "-sTCP:LISTEN"])
        XCTAssertEqual(listening.trimmingCharacters(in: .whitespacesAndNewlines), "", "a listening socket in a fresh app: \n\(listening)")
        let anyNetwork = try lsof(p.processIdentifier, ["-i"])
        XCTAssertEqual(anyNetwork.trimmingCharacters(in: .whitespacesAndNewlines), "", "a network socket in a fresh app: \n\(anyNetwork)")
    }

    /// A stream listens on the chosen address only, and its port closes when it stops. Checked from outside with lsof on this process.
    func testARunningStreamListensOnTheChosenAddressOnly() async throws {
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/sbin/lsof"), "lsof is not available")
        let store = StreamStore()
        let server = StreamServer(store: store)
        try await server.start(host: "127.0.0.1")
        let port = server.port
        let during = try lsof(getpid(), ["-iTCP", "-sTCP:LISTEN"])
        XCTAssertTrue(during.contains("127.0.0.1:\(port)"), during)
        XCTAssertFalse(during.contains("*:\(port)"), "bound to every interface: \(during)")
        XCTAssertFalse(during.contains("[::]:\(port)"), during)
        XCTAssertEqual(during.split(separator: "\n").filter { $0.contains(":\(port) ") }.count, 1, "listening more than once: \(during)")
        server.stop()
        try await Task.sleep(for: .milliseconds(300))
        let after = try lsof(getpid(), ["-iTCP", "-sTCP:LISTEN"])
        XCTAssertFalse(after.contains(":\(port) "), "the port stays open after stop: \(after)")
    }
}

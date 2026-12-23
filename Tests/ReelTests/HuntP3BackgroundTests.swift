import AppKit
import Darwin
import XCTest
@testable import Reel

/// Record in Background says when it fails or loses its stream, and its menu item since when it runs.
@MainActor
final class HuntP3BackgroundTests: XCTestCase {
    private var folder: URL!
    private var told: [(title: String, text: String)] = []

    override func setUpWithError() throws {
        folder = try X5.scratch("p3background")
        told = []
    }

    override func tearDown() {
        RecordingRegistry.waitForOK = nil
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func make() -> BackgroundRecordings {
        let recordings = BackgroundRecordings()
        let preferences = ExportPreferences(defaults: MemoryDefaults())
        preferences.chooseRecordingFolder(folder)
        recordings.preferences = preferences
        recordings.tell = { [unowned self] title, text in told.append((title, text)) }
        return recordings
    }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(30)) }
    }

    /// A loopback port: listening (a server that never answers) or closed again.
    private func port(listening: Bool) throws -> (socket: Int32, port: UInt16) {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, length) == 0 && getsockname(s, $0, &length) == 0 } }
        XCTAssertTrue(bound)
        if listening { XCTAssertEqual(listen(s, 4), 0) } else { close(s) }
        return (s, UInt16(bigEndian: address.sin_port))
    }

    func testAnAddressThatDoesNotAnswerIsToldExactlyOnce() async throws {
        let recordings = make()
        let closed = try port(listening: false)
        let why = await recordings.start(URL(string: "http://127.0.0.1:\(closed.port)/show.ts")!)
        XCTAssertNil(why)
        await wait(20) { !told.isEmpty }
        await wait(0.5)
        XCTAssertEqual(told.count, 1, "\(told)")
        XCTAssertEqual(told.first?.title, "Cannot record")
        XCTAssertFalse(recordings.isActive)
    }

    func testStopWhileTheAddressIsOpeningAndQuitSayNothing() async throws {
        let silent = try port(listening: true)
        defer { close(silent.socket) }
        let address = URL(string: "http://127.0.0.1:\(silent.port)/show.ts")!
        let stopped = make()
        _ = await stopped.start(address)
        await wait(0.3)
        stopped.stopAll()
        await wait(10) { !stopped.isActive }
        XCTAssertFalse(stopped.isActive)
        let quit = make()
        _ = await quit.start(address)
        await wait(0.3)
        quit.stopAllForQuit(timeout: 5)
        await wait(0.5)
        XCTAssertEqual(told.count, 0, "\(told)")
    }

    func testASavedBroadcastBecomesTheLastRecording() async throws {
        let server = try StubServer()
        defer { server.stop() }
        server.serve("/show.ts", data: try Data(contentsOf: X5.fixture("pattern-mpeg2-mp2.ts")))
        let recordings = make()
        RecordingRegistry.shared.lastRecording = nil
        _ = await recordings.start(server.base("/show.ts"))
        await wait(30) { !recordings.isActive }
        XCTAssertEqual(RecordingRegistry.shared.lastRecording?.pathExtension, "ts")
        XCTAssertEqual(told.count, 0, "\(told)")
    }

    /// The server sends, hangs up and then has nothing any more: a success for the recorder, but nobody chose this end.
    func testABroadcastThatWentAwayIsToldExactlyOnce() async throws {
        let server = try StubServer()
        defer { server.stop() }
        let data = try Data(contentsOf: X5.fixture("pattern-mpeg2-mp2.ts"))
        let connections = StubServer.Counter()
        server.route("/live.ts") { _, connection in
            defer { connection.close() }
            guard connections.next() <= 2 else { _ = connection.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); return }
            _ = connection.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n")
            _ = connection.send(data)
        }
        let recordings = make()
        RecordingRegistry.shared.lastRecording = nil
        _ = await recordings.start(server.base("/live.ts"))
        recordings.entries.first?.recorder.endRetrySeconds = 2
        await wait(40) { !recordings.isActive }
        await wait(0.3)
        XCTAssertEqual(told.count, 1, "\(told), message \(recordings.message ?? "nil")")
        XCTAssertEqual(told.first?.title, "The background recording ended")
        XCTAssertTrue(told.first?.text.contains(LiveRecorder.lostMessage) == true && told.first?.text.contains("Saved live.ts") == true, "\(told)")
        XCTAssertEqual(RecordingRegistry.shared.lastRecording?.pathExtension, "ts")
    }

    /// SwiftUI asks for the help once, when the list changes: what it says must stay true.
    func testTheMenuItemSaysSinceWhenItRecords() async throws {
        let silent = try port(listening: true)
        defer { close(silent.socket) }
        let recordings = make()
        _ = await recordings.start(URL(string: "http://127.0.0.1:\(silent.port)/show.ts")!)
        let entry = try XCTUnwrap(recordings.entries.first)
        let first = recordings.statusText
        XCTAssertEqual(first, "Recording in the background since \(entry.started.formatted(date: .omitted, time: .shortened)): \(entry.shown)")
        await wait(1.2)
        XCTAssertEqual(recordings.statusText, first)
        recordings.stopAllForQuit(timeout: 5)
    }

    func testRecordFrom30SecondsAgoMakesTheMenuAskAgainAndCountsFromThere() async throws {
        let silent = try port(listening: true)
        defer { close(silent.socket) }
        let recordings = make()
        _ = await recordings.keepLastSeconds(URL(string: "http://127.0.0.1:\(silent.port)/show.ts")!)
        let listening = recordings.statusText
        XCTAssertTrue(listening?.hasPrefix("Keeping the last 30 seconds of http://127.0.0.1") == true, listening ?? "nil")
        let began = try XCTUnwrap(recordings.entries.first?.started)
        await wait(1.2)
        XCTAssertEqual(recordings.statusText, listening)
        nonisolated(unsafe) var asked = false
        withObservationTracking { _ = recordings.isListening; _ = recordings.statusText } onChange: { asked = true }
        XCTAssertTrue(recordings.recordKept())
        XCTAssertTrue(asked, "the menu goes on saying that it keeps the last seconds")
        XCTAssertTrue(recordings.statusText?.hasPrefix("Recording in the background since") == true, recordings.statusText ?? "nil")
        XCTAssertGreaterThan(try XCTUnwrap(recordings.entries.first?.started).timeIntervalSince(began), 1)
        recordings.stopAllForQuit(timeout: 5)
    }

    /// The alert can come half a minute after the button: films in other windows go on while it waits for OK.
    func testAnAlertWithoutAWindowDoesNotHoldTheMainQueue() async throws {
        let ways: [(String, @MainActor () -> Void)] = [
            ("a window's recording", { RecordingRegistry.tell("P3", window: nil) }),
            ("a background recording", { BackgroundRecordings.shared.tell("Cannot record", "P3") }),
        ]
        for (name, say) in ways {
            var served = 0, over = false
            RecordingRegistry.waitForOK = { alert in
                XCTAssertEqual(alert.informativeText, "P3")
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 40), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let end = Timer(timeInterval: 0.6, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        NSApplication.shared.stopModal()
                        NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)
                            .map { NSApplication.shared.postEvent($0, atStart: false) }
                    }
                }
                RunLoop.main.add(end, forMode: .modalPanel)
                let ticks = DispatchSource.makeTimerSource(queue: .main)
                ticks.schedule(deadline: .now(), repeating: 0.05)
                ticks.setEventHandler { served += 1 }
                ticks.resume()
                NSApplication.shared.runModal(for: window)
                ticks.cancel()
                window.close()
                over = true
            }
            Task { @MainActor in say() }
            await wait(8) { over }
            XCTAssertTrue(over, name)
            XCTAssertGreaterThan(served, 3, "\(name): the main queue stood still")
        }
    }

    /// The address was refused, maybe long after the button: the same alert as above, not one that waits inside the task.
    func testOpenURLTellsARefusalTheSameWay() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel/App/WindowManager.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "if choice.record {")), rest = text[start.upperBound...]
        let branch = rest[..<(try XCTUnwrap(rest.range(of: "            return\n")).lowerBound)]
        XCTAssertTrue(branch.contains("BackgroundRecordings.shared.tell("), String(branch))
        XCTAssertFalse(branch.contains("runModal"), String(branch))
    }
}

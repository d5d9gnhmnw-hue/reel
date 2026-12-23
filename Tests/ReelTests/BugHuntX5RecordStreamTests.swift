import XCTest
@testable import Reel

/// Hunt X5, part 3d: recording from a loopback stream that stalls, reconnects, changes codec and ends, with stop and quit at each point.
@MainActor
final class BugHuntX5RecordStreamTests: XCTestCase {
    private var scratch: URL!
    private var server: StubServer!
    private var folder: URL!
    private var streamA: Data!
    private var streamB: Data!

    override func setUpWithError() throws {
        scratch = try X5.scratch("recstream")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func make(_ name: String, audio: String) throws -> Data {
            let url = scratch.appendingPathComponent(name)
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30:duration=8", "-f", "lavfi", "-i", "sine=d=8:sample_rate=48000", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "1500k", "-c:a", audio, "-f", "mpegts", "-y", url.path])
            return try Data(contentsOf: url)
        }
        streamA = try make("a.ts", audio: "aac")
        streamB = try make("b.ts", audio: "ac3")
        server = try StubServer()
    }

    override func tearDownWithError() throws {
        server?.stop()
        try? FileManager.default.removeItem(at: scratch)
    }

    private func recorder(_ path: String) -> LiveRecorder { LiveRecorder(source: server.base(path), folder: folder, baseName: "rec") }

    private var files: [URL] { ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { !$0.lastPathComponent.hasPrefix(".") } }

    private func assertFilesOpen(_ label: String) {
        for file in files {
            if let info = try? MediaProbe.probe(file) { XCTAssertGreaterThan(info.duration, 0, "\(label): \(file.lastPathComponent)") } else { XCTFail("\(label): \(file.lastPathComponent) does not open") }
        }
    }

    /// A finite file: Content-Length known, Range ignored (a plain download link), connection 1 may drop after `dropAfter` bytes.
    private func serveFinite(_ path: String, _ plan: @escaping (Int) -> (data: Data, dropAfter: Int?)) {
        let counter = StubServer.Counter()
        server.route(path) { _, conn in
            let n = counter.next()
            let p = plan(n)
            guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nContent-Length: \(p.data.count)\r\nConnection: close\r\n\r\n") else { conn.close(); return }
            var offset = 0
            while offset < p.data.count {
                if let drop = p.dropAfter, offset >= drop { conn.drop(); return }
                let end = min(p.data.count, offset + 4096)
                if !conn.send(p.data[offset..<end]) { conn.close(); return }
                offset = end
            }
            conn.close()
        }
    }

    /// A live feed: no length, `pace` seconds per 4 KB, and the connection number decides what is sent and when it drops.
    private func serveLive(_ path: String, pace: TimeInterval = 0.0, _ plan: @escaping (Int) -> (data: Data, dropAfter: Int?, stallAt: Int?, stall: TimeInterval)) {
        let counter = StubServer.Counter()
        server.route(path) { _, conn in
            let n = counter.next()
            let p = plan(n)
            guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n") else { conn.close(); return }
            var offset = 0, stalled = false
            while offset < p.data.count {
                if let drop = p.dropAfter, offset >= drop { conn.drop(); return }
                if let at = p.stallAt, !stalled, offset >= at { stalled = true; Thread.sleep(forTimeInterval: p.stall) }
                let end = min(p.data.count, offset + 4096)
                if !conn.send(p.data[offset..<end]) { conn.close(); return }
                offset = end
                if pace > 0 { Thread.sleep(forTimeInterval: pace) }
            }
            conn.close()
        }
    }

    func testAStreamThatDropsIsReconnectedAndTheFileOpens() throws {
        serveFinite("/drop.ts") { n in (self.streamA, n == 1 ? self.streamA.count / 2 : nil) }
        let r = recorder("/drop.ts")
        r.start()
        let result = try XCTUnwrap(r.waitUntilFinished(timeout: 40), "hang")
        guard case .success(let summary) = result else { return XCTFail("\(result)") }
        print("X5-RECORD drop: reconnects \(summary.reconnects), discontinuities \(summary.discontinuities), \(summary.seconds) s, \(summary.bytes) bytes")
        XCTAssertGreaterThanOrEqual(summary.reconnects + summary.discontinuities, 1, "the drop went unnoticed")
        XCTAssertEqual(files.count, 1)
        assertFilesOpen("drop")
    }

    func testAStallThenStopIsPromptAndSavesWhatArrived() throws {
        serveLive("/stall.ts") { _ in (self.streamA, nil, self.streamA.count / 3, 30) }
        let r = recorder("/stall.ts")
        r.start()
        Thread.sleep(forTimeInterval: 2.5)
        let began = Date()
        let result = try XCTUnwrap(r.stop(timeout: 12), "stop hung on a stalled stream")
        let took = Date().timeIntervalSince(began)
        print(String(format: "X5-RECORD stall: stop took %.2f s", took))
        XCTAssertLessThan(took, 6, "stop on a stalled stream took \(took) s")
        if case .failure(let e) = result { XCTFail("\(e)") }
        assertFilesOpen("stall")
        XCTAssertEqual(files.count, 1)
    }

    /// The server answers the reconnect with other content (another sound codec) and ignores Range. FFmpeg's own in-place reconnect meets it first, so the
    /// recorder's track comparison (`tracksMatch`, covered by HuntX2ConvertTests) is not what decides here: this test only requires an end, a sentence or a
    /// success, and a file that opens. What the file holds after the swap is listed as not verified.
    func testACodecChangeAfterAReconnectEndsAndTheFileOpens() throws {
        serveFinite("/swap.ts") { n in n == 1 ? (self.streamA, self.streamA.count / 2) : (self.streamB, nil) }
        let r = recorder("/swap.ts")
        r.start()
        let result = try XCTUnwrap(r.waitUntilFinished(timeout: 40), "hang")
        switch result {
        case .failure(let error): print("X5-RECORD codec change: ended with: \(error.localizedDescription)"); XCTAssertFalse(error.localizedDescription.isEmpty)
        case .success(let summary): print("X5-RECORD codec change: finished, reconnects \(summary.reconnects), \(summary.bytes) bytes")
        }
        assertFilesOpen("swap")
    }

    func testStopAtEveryPointEndsPromptlyAndLeavesOnlyPlayableFiles() throws {
        serveLive("/live.ts", pace: 0.004) { n in (self.streamA, nil, nil, 0) }
        let before = X5.openDescriptors()
        // Before the source opens, right away, mid-stream, while waiting to reconnect (after the drop at the half), and near the end.
        for (label, wait) in [("at once", 0.0), ("early", 0.15), ("midway", 0.8), ("at the drop", 1.3), ("reconnecting", 1.6), ("late", 2.6), ("after the end", 6.0)] {
            for entry in files { try? FileManager.default.removeItem(at: entry) }
            let r = recorder("/live.ts")
            r.start()
            Thread.sleep(forTimeInterval: wait)
            let began = Date()
            let result = r.stop(timeout: 12)
            let took = Date().timeIntervalSince(began)
            XCTAssertNotNil(result, "\(label): stop hung")
            XCTAssertLessThan(took, 6, "\(label): stop took \(took) s")
            print(String(format: "X5-RECORD stop %@: %.2f s, %@, %d file(s)", label, took, String(describing: result.map { r in if case .success = r { return "ok" } else { return "ended with a message" } } ?? "none"), files.count))
            assertFilesOpen(label)
            if case .failure(let e)? = result, let c = e as? ConvertError, c == .cancelled { XCTAssertEqual(files.count, 0, "\(label): a cancelled start left a file") }
        }
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertLessThanOrEqual(X5.openDescriptors(), before + 3, "descriptors leaked")
    }

    func testQuitWhileStalledStopsEveryBackgroundRecording() async throws {
        serveLive("/q.ts") { _ in (self.streamA, nil, self.streamA.count / 3, 30) }
        let recordings = BackgroundRecordings()
        let prefs = ExportPreferences(defaults: MemoryDefaults())
        prefs.chooseRecordingFolder(folder)
        recordings.preferences = prefs
        _ = await recordings.start(server.base("/q.ts"))
        _ = await recordings.start(server.base("/q.ts"))
        try await Task.sleep(for: .seconds(2.5))
        XCTAssertTrue(recordings.isActive)
        let began = Date()
        recordings.stopAllForQuit(timeout: 8)
        let took = Date().timeIntervalSince(began)
        print(String(format: "X5-RECORD quit with two stalled recordings: %.2f s", took))
        XCTAssertLessThan(took, 8)
        XCTAssertFalse(recordings.isActive)
        assertFilesOpen("quit")
    }
}

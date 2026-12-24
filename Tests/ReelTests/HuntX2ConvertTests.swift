import Darwin
import Foundation
import XCTest
@testable import Reel

/// Lane X2 bug hunt over Convert, Export Clip and Record: each test here failed before its fix.
@MainActor
final class HuntX2ConvertTests: XCTestCase {
    fileprivate var scratch: URL!
    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-x2-convert-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    fileprivate func ffmpeg(_ args: [String]) throws {
        let tool = "/opt/homebrew/bin/ffmpeg"
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: tool), "ffmpeg is not installed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = ["-v", "error"] + args
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }

    /// A transport stream cut off in the middle of a picture (a download that stopped, a card pulled out).
    private func damagedTail() throws -> URL {
        let whole = scratch.appendingPathComponent("whole.ts"), cut = scratch.appendingPathComponent("cut.ts")
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=6", "-f", "lavfi", "-i", "sine=d=6", "-c:v", "libx264", "-c:a", "aac", "-y", whole.path])
        let data = try Data(contentsOf: whole)
        try data.prefix(300_000).write(to: cut)
        return cut
    }

    fileprivate func run(_ source: URL, _ preset: ConvertPreset, destination: URL? = nil, ext: String) throws -> ConvertResult {
        var request = ConvertRequest(source: source, destination: destination ?? scratch.appendingPathComponent("out-\(UUID().uuidString.prefix(6)).\(ext)"), preset: preset)
        if let c = OutputContainer.allCases.first(where: { $0.fileExtension == ext }) { request.container = c }
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        return try MediaConverter(request: request, info: info, plan: plan).run()
    }

    /// A copy of a file whose end is damaged still verifies: the length the check expects follows what was really written.
    func testACopyOfADamagedTailVerifies() throws {
        let source = try damagedTail()
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("copy.mp4"), preset: .keepQuality)
        request.container = .mp4
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        let result = try MediaConverter(request: request, info: info, plan: plan).run()
        let checks = ConvertVerify.verify(plan: plan, source: info, request: request, output: result.url, measuredSeconds: result.mediaSeconds)
        for c in checks where !c.passed { XCTFail("\(c.name): \(c.detail)") }
    }

    /// A damaged end must not throw away the good beginning: the picture that could be read is converted.
    func testADamagedTailStillConvertsWhatCanBeRead() throws {
        let source = try damagedTail()
        let result = try run(source, .appleHEVC, ext: "mp4")
        XCTAssertGreaterThan(result.mediaSeconds, 2.0)
        XCTAssertGreaterThan(try MediaProbe.probe(result.url).duration, 2.0)
    }
}

extension HuntX2ConvertTests {
    /// Quitting while a conversion runs must leave no half-written hidden file next to the destination.
    func testQuitCancelsARunningConversionAndRemovesItsPartialFile() async throws {
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=120", "-c:v", "libx264", "-preset", "ultrafast", "-y", scratch.appendingPathComponent("long.mp4").path])
        let queue = ConversionQueue()
        let dest = scratch.appendingPathComponent("long-out.mp4")
        var request = ConvertRequest(source: scratch.appendingPathComponent("long.mp4"), destination: dest, preset: .appleHEVC)
        request.container = .mp4
        let job = queue.enqueue(request)
        let end = Date().addingTimeInterval(20)
        while job.progress.seconds < 1, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(job.state, .running)
        XCTAssertTrue(queue.cancelAllAndWait(), "the running job did not end")
        let names = try FileManager.default.contentsOfDirectory(atPath: scratch.path)
        XCTAssertFalse(names.contains { $0.contains("reel-partial") }, "partial file left: \(names)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
    }
}

extension HuntX2ConvertTests {
    /// The real app (debug binary) with a conversion and a recording running is asked to quit: no hidden partial file stays, and the
    /// recording opens afterward.
    func testTheRunningAppQuitsCleanlyWithAConversionAndARecording() async throws {
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug/Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "the app executable is not built")
        let source = scratch.appendingPathComponent("long.mp4")
        // Ten minutes: two are converted in under five seconds, and the conversion must still be running when the app is asked to quit.
        let part = scratch.appendingPathComponent("part.mp4")
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=60", "-c:v", "libx264", "-preset", "ultrafast", "-y", part.path])
        try ffmpeg(["-stream_loop", "9", "-i", part.path, "-c", "copy", "-y", source.path])
        let out = scratch.appendingPathComponent("quit", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = binary
        p.arguments = ["--quit-test", source.path, out.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        defer { if p.isRunning { p.terminate() } }   // never by force: it encodes in hardware
        let ready = await Task.detached { () -> String in
            var text = ""
            let end = Date().addingTimeInterval(60)
            while Date() < end, !text.contains("ready") {
                let d = pipe.fileHandleForReading.availableData
                if d.isEmpty { break }
                text += String(decoding: d, as: UTF8.self)
            }
            return text
        }.value
        XCTAssertTrue(ready.contains("conversion=running") && ready.contains("recording=yes"), ready)
        p.terminate()
        let end = Date().addingTimeInterval(30)
        while p.isRunning, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(p.isRunning, "the app did not quit")
        let left = ((try? FileManager.default.subpathsOfDirectory(atPath: out.path)) ?? []).map { ($0 as NSString).lastPathComponent }
        XCTAssertFalse(left.contains { $0.contains("reel-partial") }, "a half-written file was left: \(left)")
        XCTAssertFalse(left.contains("converted.mp4"))
        let recording = try XCTUnwrap(left.first { $0.hasSuffix(".mov") || $0.hasSuffix(".mp4") }, "no recording: \(left)")
        let info = try MediaProbe.probe(out.appendingPathComponent("rec/\(recording)"))
        XCTAssertGreaterThan(info.duration, 0.5, "the recording does not open after the quit")
    }
}

extension HuntX2ConvertTests {
    private func gifSource() throws -> URL {
        let url = scratch.appendingPathComponent("gifsrc.mp4")
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=4", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-y", url.path])
        return url
    }

    /// A cancelled or failed GIF export leaves the file the owner chose to replace exactly as it was, and no half-written file.
    func testACancelledGifExportKeepsTheOldFileAndLeavesNothingElse() throws {
        let source = try gifSource()
        let destination = scratch.appendingPathComponent("keep.gif")
        try Data("OLD GIF".utf8).write(to: destination)
        let token = IOInterruptToken()
        token.cancel()
        var options = GifExporter.Options()
        options.end = 3
        XCTAssertThrowsError(try GifExporter(source: source, destination: destination, options: options, interrupt: token).run())
        XCTAssertEqual(try? String(contentsOf: destination, encoding: .utf8), "OLD GIF", "the existing file was destroyed by a cancelled export")
        let names = try FileManager.default.contentsOfDirectory(atPath: scratch.path)
        XCTAssertFalse(names.contains { $0.contains("partial") }, "\(names)")
    }

    /// A GIF export never writes onto the video it reads.
    func testAGifExportRefusesToWriteOverItsSource() throws {
        let source = try gifSource()
        let before = try Data(contentsOf: source)
        var options = GifExporter.Options()
        options.end = 3
        XCTAssertThrowsError(try GifExporter(source: source, destination: source, options: options).run())
        XCTAssertEqual(try Data(contentsOf: source), before)
    }

    /// A finished export appears whole in one step and replaces an older file.
    func testAGifExportReplacesAnOlderFileWhole() throws {
        let source = try gifSource()
        let destination = scratch.appendingPathComponent("new.gif")
        try Data("OLD".utf8).write(to: destination)
        var options = GifExporter.Options()
        options.end = 2
        let result = try GifExporter(source: source, destination: destination, options: options).run()
        XCTAssertGreaterThan(result.frames, 10)
        XCTAssertEqual(try Data(contentsOf: destination).prefix(3), Data("GIF".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path).filter { $0.contains("partial") }, [])
    }
}

extension HuntX2ConvertTests {
    /// Two queued jobs for one name: the second never silently replaces the first one's result.
    func testTwoQueuedJobsWithOneDestinationDoNotReplaceEachOther() async throws {
        let queue = ConversionQueue()
        let gate = DispatchSemaphore(value: 0)
        queue.runner = { _, _ in gate.wait(); throw ConvertError.cancelled }
        let dest = scratch.appendingPathComponent("same.mp4")
        let a = queue.enqueue(ConvertRequest(source: scratch.appendingPathComponent("a.mp4"), destination: dest, preset: .keepQuality))
        let b = queue.enqueue(ConvertRequest(source: scratch.appendingPathComponent("b.mp4"), destination: dest, preset: .keepQuality))
        defer { gate.signal(); gate.signal(); queue.cancelAll() }
        XCTAssertNotEqual(a.outputURL.path, b.outputURL.path, "both jobs write to \(dest.lastPathComponent)")
        XCTAssertEqual(b.outputURL.deletingLastPathComponent().path, dest.deletingLastPathComponent().path)
    }

    /// A job never replaces the file another waiting job still has to read.
    func testAJobDoesNotReplaceTheSourceOfAWaitingJob() async throws {
        let queue = ConversionQueue()
        let gate = DispatchSemaphore(value: 0)
        queue.runner = { _, _ in gate.wait(); throw ConvertError.cancelled }
        defer { gate.signal(); gate.signal(); queue.cancelAll() }
        let a = scratch.appendingPathComponent("a.mp4"), b = scratch.appendingPathComponent("b.mp4")
        _ = queue.enqueue(ConvertRequest(source: a, destination: scratch.appendingPathComponent("out.mp4"), preset: .keepQuality))
        let second = queue.enqueue(ConvertRequest(source: a, destination: b, preset: .keepQuality))
        let third = queue.enqueue(ConvertRequest(source: scratch.appendingPathComponent("c.mp4"), destination: a, preset: .keepQuality))
        XCTAssertNotEqual(third.outputURL.path, a.path, "the third job would overwrite the first job's source")
        XCTAssertEqual(second.outputURL.path, b.path)
    }
}

extension HuntX2ConvertTests {
    private func sh(_ tool: String, _ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        return p.terminationStatus
    }

    /// A small volume (a disk image stands in for a USB stick): converting something that fits works, and a conversion that runs out of space
    /// says so plainly and leaves no partial file.
    func testASmallVolumeIsUsableAndRunningOutOfSpaceLeavesNothing() throws {
        let image = scratch.appendingPathComponent("tiny.dmg"), mount = scratch.appendingPathComponent("vol", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try reelSkipUnless(try sh("/usr/bin/hdiutil", ["create", "-size", "48m", "-fs", "APFS", "-volname", "TinyX2", "-quiet", image.path]) == 0, "hdiutil could not make an image")
        try reelSkipUnless(try sh("/usr/bin/hdiutil", ["attach", image.path, "-mountpoint", mount.path, "-nobrowse", "-quiet"]) == 0, "the image could not be attached")
        defer { _ = try? sh("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"]) }
        let small = scratch.appendingPathComponent("small.mp4")
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=3", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-y", small.path])
        let ok = try run(small, .keepQuality, destination: mount.appendingPathComponent("fits.mp4"), ext: "mp4")
        XCTAssertGreaterThan(ok.bytes, 0)
        let big = scratch.appendingPathComponent("big.mp4")
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=30:duration=8", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", big.path])
        XCTAssertThrowsError(try run(big, .editing, destination: mount.appendingPathComponent("toobig.mov"), ext: "mov")) { error in
            XCTAssertTrue(error.localizedDescription.lowercased().contains("space") || error.localizedDescription.lowercased().contains("full"), error.localizedDescription)
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: mount.path).filter { $0 != "fits.mp4" && !$0.hasPrefix(".fseventsd") && !$0.hasPrefix(".Spotlight") && !$0.hasPrefix(".Trashes") }
        XCTAssertEqual(left, [], "files left on the full volume")
    }
}

extension HuntX2ConvertTests {
    /// A recording that reconnects to a stream that now carries other codecs stops (what arrived is saved) instead of mixing them into one file.
    func testReconnectingToADifferentFormatIsNotMixedIntoTheRecording() throws {
        let a = scratch.appendingPathComponent("a.mkv"), b = scratch.appendingPathComponent("b.mkv"), c = scratch.appendingPathComponent("c.mkv")
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30:duration=1", "-f", "lavfi", "-i", "sine=d=1:sample_rate=48000", "-c:v", "libx264", "-c:a", "aac", "-y", a.path])
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30:duration=1", "-f", "lavfi", "-i", "sine=d=1:sample_rate=48000", "-c:v", "libx264", "-c:a", "ac3", "-y", b.path])
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30:duration=1", "-f", "lavfi", "-i", "sine=d=1:sample_rate=48000", "-c:v", "libx264", "-c:a", "aac", "-y", c.path])
        let da = try Demuxer(url: a), db = try Demuxer(url: b), dc = try Demuxer(url: c)
        XCTAssertFalse(LiveRecorder.tracksMatch(da.context, db.context, inputs: [0, 1]), "AAC sound became AC-3 and the recording went on")
        XCTAssertTrue(LiveRecorder.tracksMatch(da.context, dc.context, inputs: [0, 1]))
    }
}

extension HuntX2ConvertTests {
    /// A stream that sends a little and then goes silent (connection open, no data): Stop still ends the recording within seconds and keeps
    /// what arrived.
    func testStoppingARecordingOfAStalledStreamReturnsAndKeepsWhatArrived() async throws {
        let ts = scratch.appendingPathComponent("s.ts")
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30:duration=4", "-c:v", "libx264", "-g", "15", "-f", "mpegts", "-y", ts.path])
        let payload = try Data(contentsOf: ts).prefix(150_000)
        let server = HuntX2StreamTests.connectListener()
        defer { Darwin.close(server.fd) }
        let queue = DispatchQueue(label: "x2.stall")
        let held = FDBag()
        queue.async {
            let c = accept(server.fd, nil, nil)
            guard c >= 0 else { return }
            held.add(c)
            var buf = [UInt8](repeating: 0, count: 2048)
            _ = recv(c, &buf, buf.count, 0)
            let head = "HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n"
            _ = head.withCString { send(c, $0, strlen($0), 0) }
            _ = payload.withUnsafeBytes { send(c, $0.baseAddress, $0.count, 0) }
            // ... and then nothing, with the connection left open.
        }
        defer { held.closeAll() }
        let folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recorder = LiveRecorder(source: URL(string: "http://127.0.0.1:\(server.port)/live.ts")!, folder: folder, baseName: "stall")
        recorder.start()
        try await Task.sleep(for: .seconds(4))
        let started = Date()
        let result = recorder.stop(timeout: 10)
        XCTAssertLessThan(Date().timeIntervalSince(started), 8, "Stop hung on a silent stream")
        guard case .success(let summary)? = result else { return XCTFail("no summary: \(String(describing: result))") }
        XCTAssertGreaterThan(summary.bytes, 1000)
    }
}

extension HuntX2StreamTests {
    nonisolated static func connectListener() -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var quiet: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &quiet, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        listen(fd, 4)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return (fd, UInt16(bigEndian: addr.sin_port))
    }
}

final class FDBag: @unchecked Sendable {
    private let lock = NSLock(); private var fds: [Int32] = []
    func add(_ fd: Int32) { lock.withLock { fds.append(fd) } }
    func closeAll() { lock.withLock { fds.forEach { Darwin.close($0) }; fds = [] } }
}

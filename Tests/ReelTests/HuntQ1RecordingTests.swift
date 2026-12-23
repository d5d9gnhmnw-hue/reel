import AVFoundation
import XCTest
@testable import Reel

/// A camera recording while the hardware encoder is busy with conversions (Reel's own or another app's), and Reel is asked to quit.
/// In 1.0.3 the encoder served the conversions first: 27 of 30 such recordings could not be finished within the 8 seconds a quit waits, and were lost.
/// That was measured on Dec 22 2026 with several conversions at once. The same load, with encodes ended by force, later made the Mac's encoder driver panic:
/// never build it again. One conversion and one recording, the everyday case, is what is tested here; `testTheRecordingAsksTheEncoderForRealTime` keeps the cure.
final class HuntQ1RecordingTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("reel-q1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    /// The property is set by name (see `expectRealTime`): it must still exist and take the value.
    func testTheRecordingAsksTheEncoderForRealTime() {
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360])
        XCTAssertEqual(input.value(forKey: "expectsMediaDataInRealTime") as? Bool, false)
        LiveFileRecorder.expectRealTime(input)
        XCTAssertEqual(input.value(forKey: "expectsMediaDataInRealTime") as? Bool, true)
    }

    /// Reel converts a film and records a camera and is asked to quit: the recording is whole and the quit does not wait for the encoder.
    func testARecordingIsKeptWhenReelQuitsWhileItConverts() async throws {
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug/Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "the app executable is not built")
        let source = scratch.appendingPathComponent("long.mp4"), part = scratch.appendingPathComponent("part.mp4")
        try run(["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=60", "-c:v", "libx264", "-preset", "ultrafast", "-y", part.path])
        try run(["-stream_loop", "9", "-i", part.path, "-c", "copy", "-y", source.path])

        struct Copy { let process: Process, output: Pipe, folder: URL }
        let copies = try (0..<1).map { n -> Copy in
            let folder = scratch.appendingPathComponent("quit\(n)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let process = Process(), output = Pipe()
            process.executableURL = binary
            process.arguments = ["--quit-test", source.path, folder.path]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            return Copy(process: process, output: output, folder: folder)
        }
        // Asked to stop, never ended by force: a process that is taken away while the encoder works for it can bring the whole Mac down.
        defer { for copy in copies where copy.process.isRunning { copy.process.terminate() } }

        for copy in copies {
            let handle = copy.output.fileHandleForReading
            let said = await Task.detached { () -> String in
                var text = ""
                while !text.contains("ready") {
                    let data = handle.availableData
                    if data.isEmpty { break }
                    text += String(decoding: data, as: UTF8.self)
                }
                return text
            }.value
            XCTAssertTrue(said.contains("recording=yes"), said)
        }
        let asked = Date()
        for copy in copies { copy.process.terminate() }
        while copies.contains(where: \.process.isRunning), Date().timeIntervalSince(asked) < 30 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertLessThan(Date().timeIntervalSince(asked), 6, "the quit waited for the encoder until it gave the recording up")

        for copy in copies {
            let folder = copy.folder.appendingPathComponent("rec")
            let name = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.hasSuffix(".mov") }, "no recording")
            let asset = AVURLAsset(url: folder.appendingPathComponent(name))
            let seconds = (try? await asset.load(.duration).seconds) ?? 0
            XCTAssertGreaterThan(seconds, 0.5, "the recording does not open after the quit")
            guard seconds > 0.5 else { continue }
            let track = try await asset.loadTracks(withMediaType: .video).first
            let pictures = try await XCTUnwrap(track).load(.nominalFrameRate)
            XCTAssertGreaterThan(pictures, 27, "the recording of a 30 pictures a second camera lost pictures")
        }
    }

    private func run(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        process.arguments = ["-v", "error"] + arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}

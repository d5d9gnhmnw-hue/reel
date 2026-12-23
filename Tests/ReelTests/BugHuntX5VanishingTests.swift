import Darwin
import XCTest
@testable import Reel

/// Hunt X5, part 3b: the source deleted or cut short in the middle of a conversion, the destination folder removed in the middle.
@MainActor
final class BugHuntX5VanishingTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("vanish") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func source(seconds: Int = 20) throws -> URL {
        let url = scratch.appendingPathComponent("src.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=\(seconds)", "-f", "lavfi", "-i", "sine=d=\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        return url
    }

    private func converter(_ src: URL, to dest: URL, preset: ConvertPreset, ext: String) throws -> MediaConverter {
        var r = ConvertRequest(source: src, destination: dest, preset: preset)
        if let c = OutputContainer.allCases.first(where: { $0.fileExtension == ext }) { r.container = c }
        let info = try MediaProbe.probe(src)
        let plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        return MediaConverter(request: r, info: info, plan: plan)
    }

    private func leftovers(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0 != "src.mp4" }
    }

    func testTheSourceDeletedMidwayStillFinishesOrFailsPlainly() throws {
        let src = try source()
        let out = scratch.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (preset, ext) in [(ConvertPreset.keepQuality, "mp4"), (ConvertPreset.appleH264, "mp4")] {
            try? FileManager.default.removeItem(at: src)
            _ = try source()
            let c = try converter(src, to: out.appendingPathComponent("o-\(ext)-\(preset.cliName).\(ext)"), preset: preset, ext: ext)
            c.stageHook = { stage in if stage == .midway { try? FileManager.default.removeItem(at: src) } }
            let started = Date()
            do {
                let result = try c.run()
                print("X5-VANISH deleted source, \(preset.cliName): finished, \(result.bytes) bytes in \(Date().timeIntervalSince(started)) s")
                XCTAssertGreaterThan(result.bytes, 0)
            } catch {
                print("X5-VANISH deleted source, \(preset.cliName): \(error.localizedDescription)")
                XCTAssertFalse(error.localizedDescription.isEmpty)
            }
            XCTAssertLessThan(Date().timeIntervalSince(started), 60, "hang")
            XCTAssertFalse(leftovers(in: out).contains { $0.contains("reel-partial") }, "a hidden partial file stayed: \(leftovers(in: out))")
        }
    }

    func testTheSourceCutShortMidwayEndsWithoutAHangAndWithoutAPartialFile() throws {
        for (preset, ext) in [(ConvertPreset.keepQuality, "mp4"), (ConvertPreset.appleH264, "mp4")] {
            let src = try source()
            let full = (try FileManager.default.attributesOfItem(atPath: src.path)[.size] as? Int) ?? 0
            let out = scratch.appendingPathComponent("out-\(preset.cliName)", isDirectory: true)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let c = try converter(src, to: out.appendingPathComponent("o.\(ext)"), preset: preset, ext: ext)
            c.stageHook = { stage in if stage == .firstPacket { truncate(src.path, off_t(full / 4)) } }
            let started = Date()
            var finished: ConvertResult?
            var failure: Error?
            do { finished = try c.run() } catch { failure = error }
            XCTAssertLessThan(Date().timeIntervalSince(started), 60, "hang")
            let files = (try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []
            if let finished {
                // A shorter file than the source claimed: it must be a real, openable file, and the checks must say it is short.
                print("X5-VANISH cut source, \(preset.cliName): finished \(finished.bytes) bytes, \(finished.mediaSeconds) s of 20 s")
                XCTAssertEqual(files, ["o.\(ext)"])
                let info = try MediaProbe.probe(finished.url)
                XCTAssertGreaterThan(info.duration, 0)
                // ConvertVerify alone cannot know the source was longer; the queue compares the file before and after (see the queue test below).
            } else {
                print("X5-VANISH cut source, \(preset.cliName): \(failure?.localizedDescription ?? "?")")
                XCTAssertEqual(files, [], "a partial file stayed: \(files)")
            }
        }
    }

    func testTheDestinationFolderRemovedMidwayFailsPlainlyAndLeavesNothing() throws {
        let src = try source()
        for (n, preset) in [ConvertPreset.keepQuality, .appleH264].enumerated() {
            let out = scratch.appendingPathComponent("gone-\(n)", isDirectory: true)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let c = try converter(src, to: out.appendingPathComponent("o.mp4"), preset: preset, ext: "mp4")
            c.stageHook = { stage in if stage == .midway { try? FileManager.default.removeItem(at: out) } }
            let started = Date()
            do {
                let result = try c.run()
                XCTFail("finished into a folder that no longer exists: \(result.url.path)")
            } catch {
                print("X5-VANISH folder removed, \(preset.cliName): \(error.localizedDescription)")
                XCTAssertFalse(error.localizedDescription.contains("Error Domain"), error.localizedDescription)
                XCTAssertFalse(error.localizedDescription.contains("reel-partial"), "the hidden working name leaked: \(error.localizedDescription)")
                XCTAssertFalse(error.localizedDescription.isEmpty)
            }
            XCTAssertLessThan(Date().timeIntervalSince(started), 60)
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "the folder came back: \(leftovers(in: out))")
        }
    }

    /// Through the queue: the original is cut short while it is converted. The job must not look like a clean success.
    func testAnOriginalCutShortWhileConvertingIsFlaggedByTheJob() throws {
        let src = try source()
        let full = (try FileManager.default.attributesOfItem(atPath: src.path)[.size] as? Int) ?? 0
        let out = scratch.appendingPathComponent("queue-out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let queue = ConversionQueue()
        queue.runner = { _, converter in
            converter.stageHook = { stage in if stage == .firstPacket { truncate(src.path, off_t(full / 4)) } }
            return try converter.run()
        }
        var r = ConvertRequest(source: src, destination: out.appendingPathComponent("o.mp4"), preset: .keepQuality)
        r.container = .mp4
        let job = queue.enqueue(r)
        let end = Date().addingTimeInterval(60)
        while queue.hasActive, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        switch job.state {
        case .finished:
            print("X5-VANISH queue result \(job.result?.mediaSeconds ?? -1) s, source now \((try? FileManager.default.attributesOfItem(atPath: src.path)[.size]) ?? -1) of \(full)")
            print("X5-VANISH queue checks: \(job.checks.map { "\($0.name)=\($0.passed)" })")
            XCTAssertTrue(job.failedChecks.contains { $0.name == "Original unchanged" }, "a 5-of-20-second result with no warning: \(job.checks.map(\.name))")
        case .failed(let why): print("X5-VANISH queue failed: \(why)"); XCTAssertFalse(why.isEmpty)
        default: XCTFail("\(job.state)")
        }
    }
}

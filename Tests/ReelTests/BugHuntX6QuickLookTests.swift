import CoreGraphics
import Foundation
import XCTest
import QuickLookPoster

/// Hunt X6, area 3: the Quick Look picture reader on damaged and oversized files, in this process, with time and memory limits.
final class BugHuntX6QuickLookTests: XCTestCase {
    private func residentMB() -> Double {
        var info = mach_task_basic_info(); var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
        return r == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
    }

    func testRandomlyDamagedFilesFinishQuicklyWithoutGrowingMemory() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let cases: [(String, [String])] = [("x6ql-a.mkv", ["-c:v", "mpeg4", "-c:a", "aac"]), ("x6ql-b.ts", ["-c:v", "mpeg2video", "-c:a", "mp2"]), ("x6ql-c.avi", ["-c:v", "mpeg4", "-c:a", "libmp3lame"]), ("x6ql-d.mp4", ["-c:v", "mpeg4", "-c:a", "aac"])]
        var seed: UInt64 = 0x1234
        func rnd() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed >> 33 }
        let before = residentMB()
        var worst = 0.0, pictures = 0, failures = 0
        for (name, args) in cases {
            let source: URL
            do { source = try Fixtures.make(name, args, seconds: 8) } catch { continue }
            let original = try Data(contentsOf: source)
            for round in 0..<40 {
                var data = original
                switch round % 4 {
                case 0: for _ in 0..<(1 + Int(rnd() % 40)) { data[Int(rnd()) % data.count] = UInt8(truncatingIfNeeded: rnd()) }
                case 1: data = data.prefix(Int(rnd()) % data.count)
                case 2: let a = Int(rnd()) % data.count, b = min(data.count, a + Int(rnd() % 20000)); data.replaceSubrange(a..<b, with: Data(count: b - a))
                default: data.replaceSubrange(0..<min(64, data.count), with: Data((0..<64).map { _ in UInt8(truncatingIfNeeded: rnd()) }))
                }
                let url = Fixtures.dir.appendingPathComponent("x6ql-fuzz-\(name)")
                try data.write(to: url)
                let started = Date()
                if (try? PosterExtractor.poster(for: url, maxDimension: 256, timeLimit: 2)) != nil { pictures += 1 } else { failures += 1 }
                worst = max(worst, Date().timeIntervalSince(started))
            }
        }
        let grew = residentMB() - before
        print("X6 quicklook fuzz: \(pictures) pictures, \(failures) clean failures, slowest \(String(format: "%.2f", worst)) s, resident memory grew \(String(format: "%.0f", grew)) MB")
        XCTAssertLessThan(worst, 6, "a damaged file held the extension too long")
        XCTAssertLessThan(grew, 600, "memory grew while reading damaged files")
    }

    func testAHugeSparseFileAndAHugeDeclaredSizeAreRefusedOrQuick() throws {
        let url = Fixtures.dir.appendingPathComponent("x6ql-sparse.mkv")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data([0x1A, 0x45, 0xDF, 0xA3]))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 40 * 1024 * 1024 * 1024)   // 40 GB of zeros that take no disk space
        try handle.close()
        defer { try? FileManager.default.removeItem(at: url) }
        let before = residentMB()
        let started = Date()
        _ = try? PosterExtractor.poster(for: url, timeLimit: 2)
        let took = Date().timeIntervalSince(started)
        print("X6 quicklook sparse 40 GB file: \(String(format: "%.2f", took)) s, memory grew \(String(format: "%.0f", residentMB() - before)) MB")
        XCTAssertLessThan(took, 6)
        XCTAssertLessThan(residentMB() - before, 400)
    }
}

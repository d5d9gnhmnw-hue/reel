import Darwin
import Foundation
import XCTest
@testable import Reel

/// Shared helpers of the hunt X5 harnesses: fixture folder, ffmpeg, a scratch folder per test, descriptor count.
enum X5 {
    /// The same 20 s test video again at another path (a conversion's source after it was cut short is no longer whole).
    static func regenerated(_ test: XCTestCase, seconds: Int, at url: URL) throws -> URL {
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=\(seconds)", "-f", "lavfi", "-i", "sine=d=\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", url.path])
        return url
    }

    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static func fixture(_ name: String) -> URL { root.appendingPathComponent("Fixtures").appendingPathComponent(name) }

    static func ffmpeg(_ args: [String]) throws {
        let tool = "/opt/homebrew/bin/ffmpeg"
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: tool), "ffmpeg is not installed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = ["-v", "error", "-nostdin"] + args
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "ffmpeg \(args.joined(separator: " "))")
    }

    static func scratch(_ label: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-x5-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Open file descriptors of this process.
    static func openDescriptors() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
    }

    /// A picture-only transport stream with no captions, in the caption fixtures' picture format (160x90, 29.97 fps, H.264 High).
    static func plain(seconds: Int, in folder: URL, as out: String) throws -> URL {
        let url = folder.appendingPathComponent(out)
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=30000/1001:duration=\(seconds)", "-c:v", "libx264", "-profile:v", "high", "-level", "1.1", "-pix_fmt", "yuv420p", "-g", "30", "-x264-params", "a53cc=0", "-an", "-y", url.path])
        return url
    }

    /// A transport stream made of the given fixtures one after the other (stream copy: the caption bytes stay in the pictures).
    static func concatenated(_ names: [String], into folder: URL, as out: String) throws -> URL {
        let list = folder.appendingPathComponent("\(out).txt")
        // A name that exists in the folder is used from there (a generated filler); the others are fixtures.
        try names.map { "file '\(FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) ? folder.appendingPathComponent($0).path : fixture($0).path)'" }.joined(separator: "\n").write(to: list, atomically: true, encoding: .utf8)
        let url = folder.appendingPathComponent(out)
        try ffmpeg(["-f", "concat", "-safe", "0", "-i", list.path, "-map", "0:v", "-c", "copy", "-y", url.path])
        return url
    }
}

/// A small disk image mounted in the test's scratch folder, to run out of space for real. Always detached by `detach()` (and by `addTeardownBlock`).
final class X5SmallVolume {
    let mount: URL
    private let image: URL
    private(set) var attached = false

    /// nil when this Mac cannot make or attach an image (the caller skips).
    init?(megabytes: Int, in folder: URL, label: String = "X5Small") {
        image = folder.appendingPathComponent("\(label).dmg")
        mount = folder.appendingPathComponent("vol-\(label)", isDirectory: true)
        try? FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        guard Self.run("/usr/bin/hdiutil", ["create", "-size", "\(megabytes)m", "-fs", "APFS", "-volname", label, "-quiet", image.path]) == 0,
              Self.run("/usr/bin/hdiutil", ["attach", image.path, "-mountpoint", mount.path, "-nobrowse", "-quiet"]) == 0 else { return nil }
        attached = true
    }

    @discardableResult
    static func run(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    var freeBytes: Int64 {
        var info = statfs()
        guard statfs(mount.path, &info) == 0 else { return -1 }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    /// Writes a filler file until only about `leaving` bytes are free.
    func fill(leaving: Int64) {
        let filler = mount.appendingPathComponent(".filler")
        FileManager.default.createFile(atPath: filler.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: filler) else { return }
        defer { try? handle.close() }
        let chunk = Data(repeating: 0x5A, count: 1 << 20)
        for _ in 0..<400 {
            let toWrite = freeBytes - leaving
            if toWrite < 64 * 1024 { break }
            try? handle.write(contentsOf: toWrite >= Int64(chunk.count) ? chunk : chunk.prefix(Int(toWrite)))
            try? handle.synchronize()
        }
    }

    /// What is on the volume besides the filler and the system's own folders.
    var visibleFiles: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: mount.path)) ?? []).filter { !$0.hasPrefix(".fseventsd") && !$0.hasPrefix(".Spotlight") && !$0.hasPrefix(".Trashes") && $0 != ".filler" && $0 != ".DS_Store" }.sorted()
    }

    func detach() {
        guard attached else { return }
        for _ in 0..<5 where Self.run("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"]) != 0 { Thread.sleep(forTimeInterval: 0.3) }
        attached = false
    }

    /// True when no image of this process's scratch folder is still attached.
    static func anyAttached(under folderName: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["info"]
        let pipe = Pipe()
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).contains(folderName)
    }
}

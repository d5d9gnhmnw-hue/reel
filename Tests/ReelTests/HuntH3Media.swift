import XCTest
@testable import Reel

/// Hunt H3: what a recording holds, decoded: seconds of sound, and the longest hole between two pictures.
enum H3Media {
    private static func output(_ tool: String, _ args: [String], in folder: URL) throws -> Data {
        let out = folder.appendingPathComponent("tool-\(UUID().uuidString).out")
        FileManager.default.createFile(atPath: out.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: out) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/\(tool)")
        p.arguments = args
        p.standardOutput = try FileHandle(forWritingTo: out)
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        return try Data(contentsOf: out)
    }
    /// Length of the decoded first sound track.
    static func soundSeconds(_ url: URL, scratch: URL) throws -> Double {
        Double(try output("ffmpeg", ["-v", "error", "-nostdin", "-i", url.path, "-map", "0:a:0", "-f", "s16le", "-ac", "1", "-ar", "8000", "-"], in: scratch).count) / 16000
    }
    /// The pitch of a sound track that holds one steady tone, from its zero crossings.
    static func tone(_ url: URL, track: Int, scratch: URL) throws -> Double {
        let data = try output("ffmpeg", ["-v", "error", "-nostdin", "-i", url.path, "-map", "0:a:\(track)", "-f", "s16le", "-ac", "1", "-ar", "8000", "-"], in: scratch)
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        guard samples.count > 1 else { return 0 }
        let crossings = zip(samples.dropFirst(), samples).filter { ($0 >= 0) != ($1 >= 0) }.count
        return Double(crossings) / 2 / (Double(samples.count) / 8000)
    }
    /// The first packet time of one stream ("v:0", "a:0"), or nil when it has none.
    static func start(_ url: URL, stream: String, scratch: URL) throws -> Double? {
        let text = String(decoding: try output("ffprobe", ["-v", "error", "-select_streams", stream, "-show_entries", "packet=pts_time", "-of", "csv=p=0", url.path], in: scratch), as: UTF8.self)
        return text.split(separator: "\n").compactMap { Double($0.prefix(while: { $0 != "," })) }.min()
    }
    static func longestPictureHole(_ url: URL, scratch: URL) throws -> Double {
        let text = String(decoding: try output("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time", "-of", "csv=p=0", url.path], in: scratch), as: UTF8.self)
        let times = text.split(separator: "\n").compactMap { Double($0.prefix(while: { $0 != "," })) }.sorted()
        return zip(times.dropFirst(), times).map { $0 - $1 }.max() ?? 0
    }
}

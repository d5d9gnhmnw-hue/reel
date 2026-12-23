import XCTest

/// Shared by the publishing tests: running the project's scripts on copies and stand-ins in a private temp folder.
class HuntPUBCase: XCTestCase {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    var temp = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        temp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("HuntPUB-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: temp) }

    @discardableResult
    func run(_ command: [String], in folder: URL? = nil, environment: [String: String] = [:]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        process.currentDirectoryURL = folder ?? temp
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "REEL_SIGNING_PASSWORD")
        for (key, value) in environment { env[key] = value }
        process.environment = env
        // A file, not a pipe: a long output cannot fill it up.
        let log = temp.appendingPathComponent("output-" + UUID().uuidString)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try FileHandle(forWritingTo: log)
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        process.waitUntilExit()
        try handle.close()
        return (process.terminationStatus, String(decoding: try Data(contentsOf: log), as: UTF8.self))
    }

    @discardableResult
    func write(_ text: String, _ path: String, in folder: URL? = nil, executable: Bool = false) throws -> URL {
        let url = (folder ?? temp).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
        return url
    }

    func copy(_ path: String, to folder: URL) throws {
        let target = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.root.appendingPathComponent(path), to: target)
    }
}

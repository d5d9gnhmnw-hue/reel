import AppKit
import Darwin
import XCTest
@testable import Reel

/// One read of a file answers with an error, once or always from a place on; everything else is the real file. (The place where FFmpeg asks the file is replaced.)
enum H8BadRead {
    typealias Read = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32
    nonisolated(unsafe) static var read: Read?
    nonisolated(unsafe) static var left = 0
    nonisolated(unsafe) static var code: Int32 = -ETIMEDOUT
    nonisolated(unsafe) static var hit = 0
    private static let hook: Read = { opaque, buffer, size in
        if H8BadRead.left > 0 { H8BadRead.left -= 1; H8BadRead.hit += 1; return H8BadRead.code }
        return H8BadRead.read!(opaque, buffer, size)
    }

    static func arm(_ demuxer: Demuxer, times: Int, code: Int32 = -ETIMEDOUT) {
        guard let pb = demuxer.context.pointee.pb, let now = pb.pointee.read_packet else { return }
        self.code = code
        if unsafeBitCast(now, to: Int.self) != unsafeBitCast(hook, to: Int.self) { read = now; pb.pointee.read_packet = hook }
        hit = 0
        left = times
    }
}

/// The same for a reader that keeps its demuxer to itself: for some calls the file's descriptor is a socket that is not connected, so its reads answer
/// "Socket is not connected", as those of a share do that lost its server. Then the file is back at the same place.
final class H8LostShare: @unchecked Sendable {
    private let lock = NSLock()
    private let path: String, first: Int, calls: Int
    private var count = 0, kept: [(file: Int32, copy: Int32)] = []
    private(set) var wasLost = false

    init(_ url: URL, from first: Int, calls: Int = 12) {
        path = url.path.withCString { given in realpath(given, nil).map { real in defer { free(real) }; return String(cString: real) } } ?? url.path
        self.first = first
        self.calls = calls
        Demuxer.beforeRead = { [self] in step() }
    }

    private func step() {
        lock.lock(); defer { lock.unlock() }
        count += 1
        if count == first {
            var name = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
            for file in Int32(3)..<1024 where fcntl(file, F_GETPATH, &name) == 0 && String(cString: name) == path {
                let nowhere = socket(AF_INET, SOCK_STREAM, 0), copy = dup(file)
                guard nowhere >= 0, copy >= 0, dup2(nowhere, file) >= 0 else { continue }
                close(nowhere)
                kept.append((file, copy))
                wasLost = true
            }
        }
        if count == first + calls { for (file, copy) in kept { _ = dup2(copy, file); close(copy) }; kept = [] }
    }

    /// The reader is gone (its descriptors with it).
    func over() {
        Demuxer.beforeRead = nil
        lock.lock(); defer { lock.unlock() }
        for (_, copy) in kept { close(copy) }
        kept = []
    }
}

/// A disk that answers its first question after `seconds` and is awake from then on; or one that takes that long every time.
final class H8WakingDrive: @unchecked Sendable {
    private let lock = NSLock()
    private var start: Date?
    private var n = 0
    let seconds: Double, everyTime: Bool, there: Bool
    init(_ seconds: Double, everyTime: Bool = false, there: Bool = true) { self.seconds = seconds; self.everyTime = everyTime; self.there = there }
    var asked: Int { lock.withLock { n } }
    func look() -> Bool {
        let left = lock.withLock { () -> Double in
            n += 1
            if everyTime { return seconds }
            if start == nil { start = Date() }
            return seconds - Date().timeIntervalSince(start!)
        }
        if left > 0 { Thread.sleep(forTimeInterval: left) }
        return there
    }
}

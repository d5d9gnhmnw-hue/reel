import Foundation

/// The producers that have been told to stop and may still be working on it. Stopping does not wait for them on the main thread; quitting does,
/// for a while, so that an encode is not cut off by the process ending.
enum StreamTeardown {
    static let group = DispatchGroup()
    /// True when all have ended.
    @discardableResult
    static func wait(limit: TimeInterval) -> Bool { group.wait(timeout: .now() + limit) == .success }
}

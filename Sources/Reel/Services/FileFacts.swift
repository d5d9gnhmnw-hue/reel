import Foundation

/// What views want to know about a file, asked away from the main thread: a share that stopped answering would hold the window in the call.
enum FileFacts {
    /// False when the file is not there, or nothing answered within `timeout` seconds.
    static func isThere(_ url: URL, timeout: TimeInterval = 2) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            BoundedFileCheck.check([url], timeout: timeout) { FileManager.default.fileExists(atPath: $0.path) }.existing[url] != nil
        }.value
    }

    /// "1.4 GB", nil for anything that is not a file that answers.
    static func sizeText(_ url: URL) async -> String? {
        guard url.isFileURL, await isThere(url) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        }.value
    }
}

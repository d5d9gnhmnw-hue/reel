import AppKit
import Foundation
import Observation

/// Recently opened files, shared with the system's Open Recent list.
@MainActor
@Observable
final class RecentFiles {
    static let shared = RecentFiles()
    private(set) var urls: [URL] = []
    private let limit = 20

    /// While a test or debug flag runs, the list lives in memory only: the system's Open Recent list is the owner's.
    private let persists = !StateIsolation.isActive

    /// `stored` stands in for the system's list (tests); nil reads it. Nothing is dropped here: a file on a volume that is not
    /// mounted yet is hidden by `existingURLs` and listed again once the volume is back, without a relaunch.
    init(stored: [URL]? = nil, exists: @escaping @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) {
        self.exists = exists
        if let stored {
            urls = stored
            return
        }
        guard persists else { return }
        urls = NSDocumentController.shared.recentDocumentURLs
    }

    private let exists: @Sendable (URL) -> Bool
    /// What the last background check found for files on other volumes (network shares, external disks), by path.
    private(set) var remoteAnswers: [String: Bool] = [:]
    @ObservationIgnored private var verifying = false
    @ObservationIgnored private var laterLooks = 0
    @ObservationIgnored private var laterTask: Task<Void, Never>?

    /// What the Open Recent menu and the welcome window list: files that moved or were deleted since they were opened are left out.
    /// A file on another volume is looked up in the background (`verifyRemote`): a share that stopped answering would otherwise hold the
    /// window up in its `stat` call; until the answer is in, such a file is listed.
    var existingURLs: [URL] {
        urls.filter { url in
            if Self.isOnAnotherVolume(url) { return remoteAnswers[url.path] ?? true }
            return exists(url)
        }
    }

    static func isOnAnotherVolume(_ url: URL) -> Bool { url.path.hasPrefix("/Volumes/") || url.path.hasPrefix("/net/") }

    /// Checks the files on other volumes off the main thread (at most `timeout` seconds; no answer counts as gone) and updates the list.
    /// While a file does not answer it looks a few more times (`BoundedFileCheck.laterLooks`), for a disk that is waking up.
    func verifyRemote(timeout: TimeInterval = 2.0) {
        laterLooks = 0
        laterTask?.cancel()
        look(timeout)
    }

    private func look(_ timeout: TimeInterval) {
        let remote = urls.filter(Self.isOnAnotherVolume)
        guard !remote.isEmpty, !verifying else { return }
        verifying = true
        let check = exists
        Task { [weak self] in
            let answer = await Task.detached(priority: .utility) { BoundedFileCheck.check(remote, timeout: timeout, exists: check) }.value
            guard let self else { return }
            self.verifying = false
            var updated = self.remoteAnswers
            for url in remote { updated[url.path] = answer.existing[url] != nil }
            if updated != self.remoteAnswers { self.remoteAnswers = updated }
            guard remote.contains(where: { !answer.answered.contains($0) }), self.laterLooks < BoundedFileCheck.laterLooks.count else { return }
            let pause = BoundedFileCheck.laterLooks[self.laterLooks]
            self.laterLooks += 1
            self.laterTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(pause))
                guard !Task.isCancelled else { return }
                self?.look(timeout)
            }
        }
    }

    func note(_ url: URL) {
        guard url.isFileURL else { return }
        if persists { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
        urls.removeAll { $0 == url }
        urls.insert(url, at: 0)
        if urls.count > limit { urls.removeLast(urls.count - limit) }
    }

    /// What the system kept of the videos Reel told it about (Spotlight, Handoff). Replaced in tests.
    @ObservationIgnored var forgetDonated: () -> Void = {
        if !StateIsolation.isActive, ActivityDonation.isDeclared { NSUserActivity.deleteAllSavedUserActivities {} }
    }

    func clear() {
        if persists { NSDocumentController.shared.clearRecentDocuments(nil) }
        forgetDonated()
        urls.removeAll()
    }
}

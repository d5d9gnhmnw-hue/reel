import Foundation

extension PlayerModel {
    /// Why Edit Details must not touch what is open, in one sentence; nil when nothing speaks against it. Covers what the file checks in
    /// `MetadataEditSupport.blockedReason` cannot see: a live source, a network stream, a disc, and a file Reel is recording or converting
    /// right now (a rewrite under a running writer would lose either the edit or the recording).
    func detailsEditRefusal(for url: URL?, isDisc: Bool? = nil) -> String? {
        if isLive { return "Details cannot be edited in a live source" }
        // A file that is still being written (the follower keeps reading it) or a stream held in the rewind buffer: rewriting the file would pull it out from under the reader.
        if let timeline = liveTimeline, !timeline.isFinished, url == nil || url?.standardizedFileURL == self.url?.standardizedFileURL {
            return timeline.kind == .growingFile ? "Details cannot be edited while the file is still being written" : "Details cannot be edited in a live stream"
        }
        guard let url else { return nil }
        return DetailsEditRefusal.reason(for: url, isDisc: isDisc)
    }

    /// Why Edit Details is off for the open file, for the menu bar and Media Info. Both are built again and again (at every play and pause), so
    /// nothing here touches the file: the disk is asked in the background, at most every few seconds, since a share may have stopped answering.
    var editDetailsBlockedReason: String? {
        detailsEditHeldReason(for: url, isDisc: discSource != nil) ?? editFileReason
            ?? EditDetailsHold.reason(for: url, excluding: self, isDisc: discSource != nil)
    }

    private var editFileReason: String? {
        let container = info?.container
        guard let url, url.isFileURL else { return MetadataEditSupport.blockedReason(for: url, container: container) }
        let key = EditFileCheck.Key(url: url, container: container, generation: loadGeneration)
        let known = editFileCheck.flatMap { $0.key == key ? $0 : nil }
        if editFileCheckPending != key, known.map({ Date().timeIntervalSince($0.date) > 5 }) ?? true {
            editFileCheckPending = key
            Task { [weak self] in
                let reason = await Task.detached(priority: .utility) { MetadataEditSupport.blockedReason(for: url, container: container) }.value
                guard let self, self.editFileCheckPending == key else { return }
                self.editFileCheckPending = nil
                self.editFileCheck = EditFileCheck(key: key, reason: reason, date: Date())
            }
        }
        if let known { return known.reason }
        return "Details are not available yet"
    }
}

/// The answer to "can this file be edited" as far as the disk says.
struct EditFileCheck: Equatable {
    struct Key: Equatable { var url: URL; var container: String?; var generation: Int }
    var key: Key
    var reason: String?
    var date: Date
}

/// The part of the refusals that depends only on the file: no window is needed, so the Library's batch Edit Details asks it too.
@MainActor
enum DetailsEditRefusal {
    static func reason(for url: URL, isDisc: Bool? = nil) -> String? {
        if !url.isFileURL { return "Details cannot be edited in a network stream or web address" }
        if isDisc ?? (DiscDetector.detect(url) != nil) { return "Details cannot be edited in a disc or a disc folder" }
        let path = url.standardizedFileURL.path
        if RecordingRegistry.shared.sessions.values.contains(where: { $0.sourceURL.standardizedFileURL.path == path }) {
            return "This file is being recorded. Edit its details when the recording has stopped"
        }
        for job in ConversionQueue.shared.active where job.request.destination.standardizedFileURL.path == path || job.request.source.standardizedFileURL.path == path {
            return "This file is being converted. Edit its details when the conversion is done"
        }
        return nil
    }

    /// Everything that keeps `url` from being edited right now, for a batch: the file rules above, then a window that has it open or queued.
    static func reasonIncludingWindows(for url: URL, isDisc: Bool? = nil) -> String? {
        reason(for: url, isDisc: isDisc) ?? EditDetailsHold.reason(for: url, excluding: nil, isDisc: isDisc)
    }
}

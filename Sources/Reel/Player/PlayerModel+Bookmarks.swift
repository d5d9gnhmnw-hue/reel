import AppKit
import Foundation
import UniformTypeIdentifiers

/// Playback ▸ Bookmarks and Go to Time…. Bookmarks belong to one video (stored under a code for the video, see `BookmarkStore`); jumping to one is an
/// ordinary seek, so the A–B loop, skip markers, chapters and both engines treat it like any other seek.
extension PlayerModel {
    // MARK: Availability

    /// Why bookmarks cannot be used with this video, nil when they can.
    var bookmarksUnavailableReason: String? {
        if isFailed { return MenuReasons.failed }
        guard hasMedia else { return "Open a video first" }
        guard bookmarksReady else { return "Getting ready…" }
        if bookmarkKey == nil { return "Bookmarks need a file on this Mac or a web address" }
        return nil
    }

    var canBookmark: Bool { bookmarksUnavailableReason == nil }

    // MARK: Loading and saving

    /// A video was opened: its bookmarks come back from storage (the code for the video is worked out away from the main thread).
    func loadBookmarks() {
        bookmarks = []
        bookmarkKey = nil
        bookmarksReady = false
        showsGoToTime = false
        showsBookmarkName = false
        onceTheDriveAnswers { [weak self] in self?.readBookmarks() }
    }

    private func readBookmarks() {
        guard let url else { return }
        let generation = loadGeneration
        Task.detached(priority: .utility) {
            let key = BookmarkStore.key(for: url)
            let moved = DiscTitleKeys.oldBookmarkKeys(of: url)
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                if let moved {
                    let store = self.preferences.bookmarkStore
                    let old = store.load(key: moved.old, duration: 0)
                    if !old.isEmpty, store.load(key: moved.new, duration: 0).isEmpty { store.save([], key: moved.old); store.save(old, key: moved.new) }
                }
                self.bookmarkKey = key
                self.bookmarksReady = true
                if let key { self.bookmarks = self.preferences.bookmarkStore.load(key: key, duration: self.duration) }
            }
        }
    }

    /// What is stored is the truth: another window on the same video may have added or removed bookmarks since this one loaded its list. Every change
    /// starts from the stored list (one read, change and write on the main thread, so no window's change is lost).
    private func refreshBookmarksFromStore() {
        guard let key = bookmarkKey else { return }
        let stored = preferences.bookmarkStore.load(key: key, duration: duration)
        if stored != bookmarks { bookmarks = stored }
    }

    private func saveBookmarks() {
        guard let key = bookmarkKey else { return }
        preferences.bookmarkStore.save(bookmarks, key: key)
    }

    // MARK: Adding and removing

    /// The name Add Bookmark with Name… offers: the chapter's title inside a named chapter, otherwise the time.
    var defaultBookmarkName: String { BookmarkList.defaultName(at: displayTime, chapters: chapters) }

    /// Playback ▸ Add Bookmark: marks the playhead.
    func addBookmark(named name: String? = nil, at moment: Double? = nil) {
        if let reason = bookmarksUnavailableReason { flash(symbol: "bookmark", text: reason, duration: 2.5, repeating: true); return }
        refreshBookmarksFromStore()
        let time = moment ?? displayTime
        let result = BookmarkList.adding(time: time, name: name, to: bookmarks, duration: duration)
        switch result.outcome {
        case .added(let item):
            bookmarks = result.list
            saveBookmarks()
            flash(symbol: "bookmark.fill", text: "Bookmark added at \(TimeFormatting.clock(item.time, forceHours: true))", duration: 1.8, repeating: true)
        case .existing(let item):
            if result.list != bookmarks { bookmarks = result.list; saveBookmarks() }
            flash(symbol: "bookmark.fill", text: "Bookmark already at \(TimeFormatting.clock(item.time, forceHours: true))", duration: 1.8, repeating: true)
        case .full:
            flash(symbol: "exclamationmark.triangle", text: "Only \(BookmarkList.perVideoLimit) bookmarks fit on one video", duration: 2.5, repeating: true)
        }
    }

    /// Playback ▸ Add Bookmark with Name…
    func askForBookmarkName() {
        if let reason = bookmarksUnavailableReason { flash(symbol: "bookmark", text: reason, duration: 2.5, repeating: true); return }
        showsBookmarkName = true
    }

    func removeBookmarkAtPlayhead() {
        refreshBookmarksFromStore()
        guard let item = bookmarkAtPlayhead else { flash(symbol: "bookmark", text: "No bookmark here", duration: 1.8, repeating: true); return }
        bookmarks.removeAll { $0.id == item.id }
        saveBookmarks()
        flash(symbol: "bookmark.slash", text: "Bookmark removed at \(TimeFormatting.clock(item.time, forceHours: true))", duration: 1.8, repeating: true)
    }

    func removeAllBookmarks() {
        refreshBookmarksFromStore()
        guard !bookmarks.isEmpty else { return }
        let count = bookmarks.count
        bookmarks = []
        saveBookmarks()
        flash(symbol: "bookmark.slash", text: count == 1 ? "Bookmark removed" : "\(count) bookmarks removed", duration: 1.8, repeating: true)
    }

    /// Playback ▸ Remove All Bookmarks…: asks first.
    func confirmRemoveAllBookmarks() {
        guard !bookmarks.isEmpty else { return }
        let alert = ReelAlert()
        alert.messageText = "Remove all \(bookmarks.count) bookmarks from this video?"
        alert.informativeText = "This cannot be undone."
        alert.addButton(withTitle: "Remove All")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        isPresentingSheet = true
        // The film can end, and the next one begin, while the question is open.
        let askedFor = url
        Self.askToRemoveAll(alert, windowController?.window) { [weak self] agreed in
            self?.isPresentingSheet = false
            if agreed, self?.stillPlays(askedFor) == true { self?.removeAllBookmarks() }
        }
    }

    /// Whether what was asked about is still what plays; says so when it is not.
    func stillPlays(_ asked: URL?) -> Bool {
        if url == asked { return true }
        flash(symbol: "exclamationmark.triangle", text: "The video has changed", duration: 2.5)
        return false
    }

    /// Shows the question and hands over the answer. Replaced in tests.
    static var askToRemoveAll: @MainActor (ReelAlert, NSWindow?, @escaping @MainActor (Bool) -> Void) -> Void = { alert, window, answer in
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            MainActor.assumeIsolated { answer(response == .alertFirstButtonReturn) }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    // MARK: Jumping

    func jumpToBookmark(_ item: Bookmark) {
        seek(to: item.time)
        flash(symbol: "bookmark.fill", text: item.shownName, spoken: "Bookmark \(item.shownName)", duration: 1.4, repeating: true)
    }

    func nextBookmark() {
        refreshBookmarksFromStore()
        guard let item = BookmarkList.next(after: displayTime, in: bookmarks) else {
            flash(symbol: "bookmark", text: bookmarks.isEmpty ? "No bookmarks" : "No later bookmark", duration: 1.4, repeating: true)
            return
        }
        jumpToBookmark(item)
    }

    func previousBookmark() {
        refreshBookmarksFromStore()
        guard let item = BookmarkList.previous(before: displayTime, in: bookmarks) else {
            flash(symbol: "bookmark", text: bookmarks.isEmpty ? "No bookmarks" : "No earlier bookmark", duration: 1.4, repeating: true)
            return
        }
        jumpToBookmark(item)
    }

    // MARK: Go to Time

    /// Playback ▸ Go to Time…: false when the text is not a time. Keeps playing or paused as it was.
    @discardableResult
    func goToTime(_ text: String) -> Bool {
        guard hasMedia, let expression = TimeExpression.parse(text) else { return false }
        let target = expression.target(from: displayTime, duration: duration)
        seek(to: target)
        flash(symbol: "arrow.right.to.line", text: "Went to \(TimeFormatting.clock(target, forceHours: target >= 3600 || duration >= 3600))", duration: 1.4)
        return true
    }

    // MARK: Spoken and shown

    /// "3 bookmarks, next at 0:42:10" for the timeline's spoken value; nil with none.
    var bookmarksSpokenSummary: String? {
        guard !bookmarks.isEmpty else { return nil }
        var text = bookmarks.count == 1 ? "1 bookmark" : "\(bookmarks.count) bookmarks"
        if let next = BookmarkList.next(after: displayTime, in: bookmarks) { text += ", next at \(TimeFormatting.spoken(next.time))" }
        return text
    }

    /// Statistics row: "3 on this video · next 0:42:10".
    var bookmarkStatisticsText: String? {
        guard !bookmarks.isEmpty else { return nil }
        var text = "\(bookmarks.count) on this video"
        if let next = BookmarkList.next(after: displayTime, in: bookmarks) { text += " · next \(TimeFormatting.clock(next.time, forceHours: true))" }
        return text
    }

    // MARK: Export

    /// Playback ▸ Bookmarks ▸ Export Bookmarks…: a chapters-style text file, or CSV when the name ends in .csv.
    func exportBookmarks() {
        guard !bookmarks.isEmpty, let name = url?.fileStem else { return }
        let list = bookmarks
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType.plainText, UTType.commaSeparatedText]
        panel.allowsOtherFileTypes = false
        panel.nameFieldStringValue = name + " bookmarks.txt"
        panel.message = "Choose where to save the bookmarks. A name ending in .csv makes a spreadsheet file; .txt makes a chapters file."
        isPresentingSheet = true
        panel.begin { [weak self] response in
            MainActor.assumeIsolated {
                self?.isPresentingSheet = false
                guard response == .OK, let target = panel.url else { return }
                do { try BookmarkExport.text(list, csv: target.pathExtension.lowercased() == "csv").write(to: target, atomically: true, encoding: .utf8) }
                catch { self?.flash(symbol: "exclamationmark.triangle", text: "Could not save: \(error.localizedDescription)", duration: 4) }
            }
        }
    }
}

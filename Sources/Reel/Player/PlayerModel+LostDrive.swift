import AppKit

/// A film whose drive went away while it played or stood, as long as its card stands. Its drive is asked at once (it may have dropped off for a moment only)
/// and whenever a disk is mounted.
@MainActor
final class LostDrive {
    let since = Date()
    /// The newest question; the answer to an older one does not count.
    var question: DriveAnswer<FileLook>? { didSet { oldValue?.callOff() } }
    private let observer: NSObjectProtocol

    init(onMount: @escaping @MainActor () -> Void) {
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { onMount() } }
    }

    isolated deinit {
        question?.callOff()
        NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
}

extension PlayerModel {
    /// The film comes back by itself once in this time, so that a place that can never be read does not open it again and again.
    static let returnPause: TimeInterval = 30
    /// It plays on by itself only this long after its card came: a disk that is plugged in an hour later starts no sound. (Changed in tests.)
    static var returnPlaysWithin: TimeInterval = 60

    func waitForLostDrive() {
        guard let url, url.isFileURL, openedFile != nil else { return }
        lostDrive = LostDrive { [weak self] in self?.askLostDrive() }
        askLostDrive()
    }

    /// Nobody is there to hear or see it any more (the screen locked, the headphones are gone, the sleep timer ran out): the film whose drive comes back stands.
    func keepLostFilmStanding() { if lostDrive != nil || networkPlayback.isAwaitingServer { pausedByViewer = true } }

    private func askLostDrive() {
        guard let lost = lostDrive, let url, let file = openedFile, Date().timeIntervalSince(returnedAt) > Self.returnPause else { return }
        let question = DriveQuestions.ask(about: url.path) { FileLook.of(url) }
        lost.question = question
        Task { [weak self, weak lost] in
            let look = await question.later(within: DriveQuestions.limit)
            guard let self, let lost, self.lostDrive === lost, lost.question === question, case .failed = self.status,
                  let look, look.isPlain(url), look.identity?.isSameFile(as: file) == true else { return }
            self.returnedAt = Date()
            let plays = !self.pausedByViewer && Date().timeIntervalSince(lost.since) < Self.returnPlaysWithin
            self.goOnWithFilm(at: self.networkPlayback.resumeAt, autoplay: plays, word: .known(look))
            if !plays { self.pausedByViewer = true }
        }
    }
}

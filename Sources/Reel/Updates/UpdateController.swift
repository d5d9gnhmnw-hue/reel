import AppKit
import Observation
import Sparkle

/// The one Sparkle updater. It exists only in a configured build that is not a test or debug run, and it never installs without being told to.
@MainActor @Observable
final class UpdateController: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private(set) var canCheck = false
    /// Found by a scheduled check and not shown, because something was playing or running.
    private(set) var waitingVersion: String?
    /// Install was pressed while Reel was busy; runs only when the person asks again.
    private(set) var isInstallWaiting = false
    @ObservationIgnored private var installNow: (() -> Void)?
    @ObservationIgnored private var updater: SPUUpdater?
    @ObservationIgnored var driver: (any SPUUserDriver)?
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?
    @ObservationIgnored private var didOfferWaiting = false
    @ObservationIgnored var busy = UpdateBusy()
    @ObservationIgnored var isPlaying: () -> Bool = { false }
    /// The alert for a postponed install. Replaced in tests.
    @ObservationIgnored var tell: (String) -> Void = { text in
        let alert = NSAlert()
        alert.messageText = "The update is ready."
        alert.informativeText = text
        alert.runModal()
    }

    /// A short message over the picture of the front window; false when it cannot be seen now. Replaced by the player and in tests.
    @ObservationIgnored var announce: (String) -> Bool = { _ in false }
    /// The pause before the first message and between two tries: a film that opens with Reel says where it resumes in the same place.
    @ObservationIgnored var announcePause: Duration = .seconds(5)
    @ObservationIgnored private var announcing: Task<Void, Never>?
    @ObservationIgnored private var didSayWhere = false
    /// The alert for a copy that runs from a place where it cannot update itself. Replaced in tests.
    @ObservationIgnored var tellPlace: (_ title: String, _ text: String) -> Void = { title, text in
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    /// Takes Sparkle's window away. Replaced in tests.
    @ObservationIgnored var closeUpdateWindow: (UpdateController) -> Void = { $0.driver?.dismissUpdateInstallation() }
    /// The check the person asks for. Replaced in tests.
    @ObservationIgnored var askSparkle: (UpdateController) -> Void = { $0.updater?.checkForUpdates() }

    static func make(info: [String: Any], isolated: Bool) -> UpdateController? {
        guard !isolated, UpdateConfiguration(info: info) != nil, NSClassFromString("SPUUpdater") != nil else { return nil }
        return UpdateController()
    }

    /// Once, after launch. The test host passes its own driver; Reel uses Sparkle's window.
    func start(userDriver: (any SPUUserDriver)? = nil) {
        guard updater == nil else { return }
        let used: any SPUUserDriver
        if let userDriver {
            used = userDriver
        } else {
            used = SPUStandardUserDriver(hostBundle: .main, delegate: self)
        }
        driver = used
        let made = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: used, delegate: self)
        do {
            try made.start()
        } catch {
            NSLog("Updates could not start: %@", error.localizedDescription)   // no alert: a video player just plays
            return
        }
        updater = made
        canCheckObservation = made.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            MainActor.assumeIsolated { self?.canCheck = updater.canCheckForUpdates }
        }
    }

    var checksAutomatically: Bool {
        get { updater?.automaticallyChecksForUpdates ?? false }
        set { updater?.automaticallyChecksForUpdates = newValue }
    }

    func checkForUpdates() {
        waitingVersion = nil
        askSparkle(self)
    }

    // MARK: Busy and quitting

    /// True when the relaunch is held back; the block is kept for Install Update and Reopen.
    func postponeIfBusy(_ install: @escaping () -> Void) -> Bool {
        guard let reason = busy.reason else { return false }
        installNow = install
        isInstallWaiting = true
        tell("Reel \(reason). It will be installed when you quit Reel, or choose Install Update and Reopen from the Reel menu when that is finished.")
        // Sparkle's "Ready to Install" window stays up with a button that no longer does anything, and cannot be closed.
        closeUpdateWindow(self)
        return true
    }

    /// Asked from the menu. Still busy: it says so again (the menu item stays on, because not all of that work tells the menu when it ends).
    func installWaitingUpdate() {
        guard let install = installNow else { return }
        if let reason = busy.reason {
            tell("Reel \(reason). Choose Install Update and Reopen again when that is finished.")
            return
        }
        installNow = nil
        isInstallWaiting = false
        install()
    }

    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated { postponeIfBusy(installHandler) }
    }

    nonisolated func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        if StateIsolation.isActive { throw CocoaError(.userCancelled) }
    }

    // MARK: Scheduled checks

    /// A window may come up over the app only right after launch, with nothing playing and nothing running.
    func mayShowScheduled(immediateFocus: Bool) -> Bool { immediateFocus && !isPlaying() && busy.reason == nil }

    /// Not shown now: the menu item says it, and so does one short message, for whoever quits Reel without ever closing its window.
    func noteWaiting(_ version: String) {
        waitingVersion = version
        announceSoon("Reel \(version) is available: choose Reel ▸ Update to Reel \(version)") { $0.waitingVersion == version }
    }

    /// Shows `text` once, as soon as it can be seen (tried for five minutes), unless it no longer holds.
    private func announceSoon(_ text: String, while holds: @escaping (UpdateController) -> Bool) {
        announcing?.cancel()
        let pause = announcePause
        announcing = Task { [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: pause)
                guard !Task.isCancelled, let self, holds(self), !self.announce(text) else { return }
            }
        }
    }

    // MARK: A copy that cannot update itself

    static let cannotUpdateHere = "Reel cannot update itself from here."
    static let moveReel = "Quit Reel, drag it to the Applications folder and open it there."

    /// Started from the disk image or from where it was downloaded, Reel sits on a read-only volume. Sparkle then ends its daily check without a
    /// word (Check for Updates… does explain it). Said once per launch: in an alert, or as a short message while something plays or runs.
    func scheduledCheckEnded(domain: String, code: Int) {
        guard !didSayWhere, domain == "SUSparkleErrorDomain",
              [SUError.runningFromDiskImageError, .runningTranslocated].contains(where: { Int($0.rawValue) == code }) else { return }
        didSayWhere = true
        let pause = announcePause
        Task { [weak self] in
            // A film that was opened together with Reel is loading by then.
            try? await Task.sleep(for: pause)
            guard let self else { return }
            if self.isPlaying() || self.busy.reason != nil {
                self.announceSoon("\(Self.cannotUpdateHere) \(Self.moveReel)") { _ in true }
            } else {
                // From the run loop, not from inside this task: the main queue goes on while the alert waits for OK (a film opened meanwhile loads).
                RunLoop.main.perform { MainActor.assumeIsolated { self.tellPlace(Self.cannotUpdateHere, Self.moveReel) } }
            }
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        guard updateCheck == .updatesInBackground, let error = error as NSError? else { return }
        let domain = error.domain, code = error.code
        MainActor.assumeIsolated { scheduledCheckEnded(domain: domain, code: code) }
    }

    /// A player window closed: a waiting update is shown once per launch, if nothing plays and nothing runs.
    func playerWindowClosed() {
        guard waitingVersion != nil, !didOfferWaiting, !isPlaying(), busy.reason == nil else { return }
        didOfferWaiting = true
        checkForUpdates()
    }

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        let version = update.displayVersionString
        return MainActor.assumeIsolated {
            let show = mayShowScheduled(immediateFocus: immediateFocus)
            if !show { noteWaiting(version) }
            return show
        }
    }
}

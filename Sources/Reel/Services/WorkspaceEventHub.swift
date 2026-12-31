import AppKit

/// One process-wide pair of NSWorkspace observers (will-sleep, did-wake) that any number of listeners share.
///
/// Why: every time the *last* observer leaves NSWorkspace's notification center and a new one arrives, AppKit builds a
/// fresh power notifier that registers with IOKit (`IOPMScheduleUserActivityLevelNotification`) and never takes the
/// registration back. An engine that added its own observers on every open leaked two registrations per file, and when
/// the Mac's user-activity level changed (the display dimming, the user returning) every one of them called back on its
/// own dispatch thread at once: about 90 extra threads for several seconds after a few hundred opens. Observing once, for
/// the life of the process, keeps the registration count at two however many files are opened.
@MainActor
final class WorkspaceEventHub {
    static let shared = WorkspaceEventHub()

    /// How many NSWorkspace observers this hub ever added (tests assert it does not grow with the number of listeners).
    private(set) var workspaceRegistrations = 0
    private var tokens: [NSObjectProtocol] = []
    private var sleepHandlers: [UUID: @MainActor () -> Void] = [:]
    private var wakeHandlers: [UUID: @MainActor () -> Void] = [:]

    /// What player windows hear. Kept apart from the engines' listeners, which `listenerCount` counts.
    private var windowSleepHandlers: [UUID: @MainActor () -> Void] = [:]
    private var windowWakeHandlers: [UUID: @MainActor () -> Void] = [:]
    private var awayHandlers: [UUID: @MainActor () -> Void] = [:]
    private var awayTokens: [NSObjectProtocol] = []

    /// The Mac is between "will sleep" and "did wake". A listener that arrives in that stretch is told about the sleep at once,
    /// so the wake that follows puts it right like every other listener.
    private(set) var isAsleep = false

    var listenerCount: Int { Set(sleepHandlers.keys).union(wakeHandlers.keys).count }

    /// Starts listening; returns the token to hand back to `remove`. Handlers must not capture their owner strongly.
    func add(willSleep: (@MainActor () -> Void)? = nil, didWake: (@MainActor () -> Void)? = nil) -> UUID {
        installIfNeeded()
        let id = UUID()
        if let willSleep { sleepHandlers[id] = willSleep }
        if let didWake { wakeHandlers[id] = didWake }
        if isAsleep, let willSleep { willSleep() }
        return id
    }

    /// For a player window: the Mac's sleep, and the screen going away (locked, put to sleep, or taken over by another user).
    func addWindow(willSleep: @escaping @MainActor () -> Void, didWake: @escaping @MainActor () -> Void = {}, away: @escaping @MainActor () -> Void) -> UUID {
        installIfNeeded()
        installAwayIfNeeded()
        let id = UUID()
        windowSleepHandlers[id] = willSleep
        windowWakeHandlers[id] = didWake
        awayHandlers[id] = away
        return id
    }

    /// Test hook: what a locked screen, a sleeping screen or a user switch does.
    func postAwayForTesting() { deliverAway() }

    private func deliverAway() { deliver(awayHandlers.keys, from: \.awayHandlers) }

    private func installAwayIfNeeded() {
        guard awayTokens.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let heard: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.screensDidSleepNotification), (workspace, NSWorkspace.sessionDidResignActiveNotification),
        ]
        awayTokens = heard.map { center, name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.deliverAway() }
            }
        }
        // A locked screen has no public notification; macOS posts this one.
        awayTokens.append(Self.listen(for: Notification.Name("com.apple.screenIsLocked"), on: .default()) { [weak self] in self?.deliverAway() })
    }

    /// Listens on the distributed center; returns what to hand to `removeObserver`.
    /// AppKit holds distributed notifications back from an app that is not in front, and a block observer cannot ask to have them at once.
    static func listen(for name: Notification.Name, on center: DistributedNotificationCenter, heard: @escaping @MainActor () -> Void) -> NSObject {
        let listener = DistributedListener(heard)
        center.addObserver(listener, selector: #selector(DistributedListener.notified), name: name, object: nil, suspensionBehavior: .deliverImmediately)
        return listener
    }

    func remove(_ id: UUID) {
        windowSleepHandlers[id] = nil
        windowWakeHandlers[id] = nil
        awayHandlers[id] = nil
        sleepHandlers[id] = nil
        wakeHandlers[id] = nil
    }

    /// Test hook: what a real notification does.
    func postForTesting(sleep: Bool) { sleep ? deliverSleep() : deliverWake() }

    private func deliverSleep() {
        isAsleep = true
        deliver(sleepHandlers.keys, from: \.sleepHandlers)
        deliver(windowSleepHandlers.keys, from: \.windowSleepHandlers)
    }

    private func deliverWake() {
        isAsleep = false
        deliver(wakeHandlers.keys, from: \.wakeHandlers)
        deliver(windowWakeHandlers.keys, from: \.windowWakeHandlers)   // after the engines, which are ready again then
    }

    /// Calls every listener that was registered when the event arrived and still is when its turn comes: a handler may remove
    /// other listeners (a window closing in response), and one that left must not be called back into a dead owner. Listeners
    /// added while this runs wait for the next event.
    private func deliver(_ ids: Dictionary<UUID, @MainActor () -> Void>.Keys, from table: KeyPath<WorkspaceEventHub, [UUID: @MainActor () -> Void]>) {
        for id in Array(ids) {
            if let handler = self[keyPath: table][id] { handler() }
        }
    }

    private func installIfNeeded() {
        guard tokens.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        tokens.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.deliverSleep() }
        })
        tokens.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.deliverWake() }
        })
        workspaceRegistrations += 2
    }
}

private final class DistributedListener: NSObject, Sendable {
    private let heard: @MainActor () -> Void
    init(_ heard: @escaping @MainActor () -> Void) { self.heard = heard }
    @objc func notified(_ note: Notification) {
        DispatchQueue.main.async { [heard] in MainActor.assumeIsolated { heard() } }
    }
}

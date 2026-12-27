import AppKit
import Network

/// Says when what is known about the way to a server is not good any more: the Mac woke, or the network changed.
/// Runs only between `start` and `stop` (while a window of the feature is open or a title plays). No timer.
final class PlexChangeWatch: @unchecked Sendable {
    private let changed: @Sendable () -> Void
    private let lock = NSLock()
    private var monitor: NWPathMonitor?
    private var wake: NSObjectProtocol?
    private var last: String?
    private var stopped = false

    init(changed: @escaping @Sendable () -> Void) { self.changed = changed }

    deinit { stop() }

    func start() {
        // Nobody watched since `stop`: the Mac may be somewhere else by now.
        if lock.withLock({ defer { stopped = false }; return stopped }) { changed() }
        lock.withLock {
            guard monitor == nil else { return }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                self?.saw("\(path.status) " + path.availableInterfaces.map(\.name).joined(separator: ",") + " " + path.gateways.map { "\($0)" }.joined(separator: ","))
            }
            monitor.start(queue: DispatchQueue(label: "reel.plex.network"))
            self.monitor = monitor
            wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in self?.changed() }
        }
    }

    func stop() {
        lock.withLock {
            if monitor != nil { stopped = true }
            monitor?.cancel()
            monitor = nil
            last = nil
            if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
            wake = nil
        }
    }

    /// The first report only says how things are.
    func saw(_ network: String) {
        let isNew = lock.withLock {
            defer { last = network }
            return last != nil && last != network
        }
        if isNew { changed() }
    }
}

import Foundation

/// A press in a standing disc menu can make the disc read (another title set), which takes seconds on a drive that has spun down. Presses,
/// arrows and hover run on their own queue. The caller waits only a moment, so that with an awake disc all is done when `run` returns.
/// While a press is under way everything further is dropped; while anything is, so are arrows and hover.
final class DVDPressQueue: @unchecked Sendable {
    private let queue = DispatchQueue(label: "reel.dvd.press", qos: .userInteractive)
    private let lock = NSLock()
    private var waiting = 0
    private var pressing = false

    func run(press: Bool = false, _ body: @escaping @Sendable () -> Void) {
        lock.lock()
        guard !pressing, press || waiting == 0 else { lock.unlock(); return }
        waiting += 1
        if press { pressing = true }
        lock.unlock()
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            body()
            lock.lock()
            waiting -= 1
            if press { pressing = false }
            lock.unlock()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 0.1)
    }
}

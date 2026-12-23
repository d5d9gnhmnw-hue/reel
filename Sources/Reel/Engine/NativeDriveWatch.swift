import Foundation

/// Asks the drive of a local file, while the system player plays it, whether it is still there. AVPlayer does not say when an external drive is pulled: the
/// picture freezes, the clock runs on without an error, and the end it announces then would count as the end of the film. A descriptor of its own gets an
/// error at once; a file that was only moved or deleted can still be read through it.
final class NativeDriveWatch: @unchecked Sendable {
    /// Seconds between two questions, and from one that failed to the next: a single error is no verdict.
    static let interval = 2.0, again = 1.0

    /// Everything below belongs to this queue. A drive that takes its time (one that slept) holds up nobody, and gets no second question meanwhile.
    private let queue = DispatchQueue(label: "reel.native-drive-watch", qos: .utility)
    private let path: String
    private let gone: @Sendable () -> Void
    private var file: Int32 = -1
    private var timer: DispatchSourceTimer?

    init(path: String, gone: @escaping @Sendable () -> Void) {
        self.path = path
        self.gone = gone
    }

    deinit { if file >= 0 { Darwin.close(file) } }

    func start() {
        queue.async { [self] in
            if file < 0 {
                file = Darwin.open(path, O_RDONLY | O_CLOEXEC)
                if file >= 0 { _ = fcntl(file, F_NOCACHE, 1) }
            }
            guard file >= 0, timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.interval, repeating: Self.interval, leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in self?.ask() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }

    private func ask() {
        guard !answers() else { return }
        queue.asyncAfter(deadline: .now() + Self.again) { [weak self] in
            guard let self, self.timer != nil, !self.answers() else { return }
            self.timer?.cancel()
            self.timer = nil
            self.gone()
        }
    }

    private func answers() -> Bool {
        var byte: UInt8 = 0
        while pread(file, &byte, 1, 0) < 0 { if errno != EINTR { return false } }
        return true
    }
}

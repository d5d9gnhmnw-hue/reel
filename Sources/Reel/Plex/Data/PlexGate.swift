import Foundation

/// A few turns, given to what is in view first and then to what comes next; a waiter that is canceled leaves the line.
final class PlexGate: @unchecked Sendable {
    /// Shared with whoever can raise it: what was ahead may come into view while it waits.
    final class Urgency: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: PlexUrgency
        init(_ urgency: PlexUrgency) { kept = urgency }
        var value: PlexUrgency { get { lock.withLock { kept } } set { lock.withLock { kept = newValue } } }
    }

    private let lock = NSLock()
    private var free: Int
    private var line: [(id: UUID, urgency: Urgency, turn: CheckedContinuation<Bool, Never>)] = []
    private var gone: Set<UUID> = []

    init(_ turns: Int) { free = turns }

    /// false: canceled while waiting; there is nothing to give back.
    func enter(_ urgency: Urgency) async -> Bool {
        let id = UUID()
        defer { lock.withLock { _ = gone.remove(id) } }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { turn in
                let now: Bool? = lock.withLock {
                    if gone.remove(id) != nil || Task.isCancelled { return false }
                    if free > 0 { free -= 1; return true }
                    line.append((id, urgency, turn))
                    return nil
                }
                if let now { turn.resume(returning: now) }
            }
        } onCancel: {
            let turn: CheckedContinuation<Bool, Never>? = lock.withLock {
                if let at = line.firstIndex(where: { $0.id == id }) { return line.remove(at: at).turn }
                gone.insert(id)
                return nil
            }
            turn?.resume(returning: false)
        }
    }

    func leave() {
        let turn: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard !line.isEmpty else { free += 1; return nil }
            return line.remove(at: line.firstIndex { $0.urgency.value == .inView } ?? 0).turn
        }
        turn?.resume(returning: true)
    }

    var waiting: Int { lock.withLock { line.count } }
}

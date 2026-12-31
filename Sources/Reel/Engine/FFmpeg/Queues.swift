import Foundation

/// A bounded FIFO shared between one producer and one consumer thread.
/// `close()` wakes both sides; a closed queue refuses new items but hands out
/// what it still holds, so a consumer can drain before it stops.
/// Every access goes through `condition`, so the queue itself may be shared across threads; it exists to hand elements from
/// one thread to another.
final class BoundedQueue<Element>: @unchecked Sendable {
    private var items: [Element?]
    private var head = 0
    private var tail = 0
    private var stored = 0
    private let condition = NSCondition()
    private(set) var isClosed = false
    private let usual: Int
    /// What the elements in it weigh together, and from where on that is as good as the usual number (never with fewer than `fewest` in it).
    private var bytes = 0
    private let byteLimit: Int, fewest: Int
    private let weight: ((Element) -> Int)?

    /// `usual`: how many it holds as long as nobody needs more (see `push`); `capacity` when left out.
    init(capacity: Int, usual: Int? = nil, byteLimit: Int = .max, fewest: Int = 0, weight: ((Element) -> Int)? = nil) {
        items = Array(repeating: nil, count: max(1, capacity))
        self.usual = max(1, min(usual ?? capacity, capacity))
        self.byteLimit = byteLimit
        self.fewest = fewest
        self.weight = weight
    }

    private var hasEnough: Bool { stored >= usual || bytes >= byteLimit && stored >= fewest }

    var count: Int {
        condition.lock(); defer { condition.unlock() }
        return stored
    }

    /// It holds the usual number: whoever fills it has no more to do.
    var isFull: Bool { condition.lock(); defer { condition.unlock() }; return hasEnough }

    /// Blocks while full. False when the queue was closed meanwhile. `needsMore` is asked when the usual number is in it: true lets it fill further, up to
    /// its capacity. Whoever changes the answer calls `wake`.
    @discardableResult
    func push(_ element: Element, needsMore: () -> Bool = { false }) -> Bool {
        condition.lock(); defer { condition.unlock() }
        while !isClosed, stored == items.count || hasEnough && !needsMore() { condition.wait() }
        guard !isClosed else { return false }
        items[tail] = element
        bytes += weight?(element) ?? 0
        tail = (tail + 1) % items.count
        stored += 1
        condition.broadcast()
        return true
    }

    /// Lets a waiting `push` ask again.
    func wake() { condition.lock(); condition.broadcast(); condition.unlock() }

    /// Blocks while empty. Nil once the queue is closed and drained.
    func pop() -> Element? {
        condition.lock(); defer { condition.unlock() }
        while stored == 0 && !isClosed { condition.wait() }
        return takeLocked()
    }

    /// Never blocks.
    func tryPop() -> Element? {
        condition.lock(); defer { condition.unlock() }
        return takeLocked()
    }

    func close() {
        condition.lock(); defer { condition.unlock() }
        isClosed = true
        condition.broadcast()
    }

    func removeAll() {
        condition.lock(); defer { condition.unlock() }
        for i in items.indices { items[i] = nil }
        head = 0; tail = 0; stored = 0; bytes = 0
        condition.broadcast()
    }

    private func takeLocked() -> Element? {
        guard stored > 0 else { return nil }
        let element = items[head]
        if let element { bytes -= weight?(element) ?? 0 }
        items[head] = nil
        head = (head + 1) % items.count
        stored -= 1
        condition.broadcast()
        return element
    }
}

/// Packets flow from the reader to a decoder; `.endOfStream` closes the stream out.
enum PacketItem {
    case packet(Packet)
    case endOfStream

    var bytes: Int { if case .packet(let packet) = self { Int(packet.pointer.pointee.size) } else { 0 } }
}

/// Decoded media flows from a decoder to a renderer feeder.
enum SampleItem<Sample> {
    case sample(Sample)
    case endOfStream
}

import Foundation
import Darwin

/// Thread census for the leak tests: counts the process's threads by name, so a failure says what the extra threads are.
enum ThreadProbe {
    struct Census {
        var total = 0
        /// Thread name (empty names are shown as "(unnamed)") to count.
        var byName: [String: Int] = [:]
        var description: String {
            byName.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                .map { "\($0.key)×\($0.value)" }.joined(separator: ", ")
        }
    }

    static func census() -> Census {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        var result = Census()
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return result }
        result.total = Int(count)
        for i in 0..<Int(count) {
            var name = [CChar](repeating: 0, count: 64)
            if let pt = pthread_from_mach_thread_np(list[i]) { pthread_getname_np(pt, &name, 64) }
            let text = String(cString: name)
            result.byName[text.isEmpty ? "(unnamed)" : text, default: 0] += 1
        }
        for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.size))
        return result
    }

    /// Threads Reel itself starts are named "reel.*" (reel.reader, reel.audio-decode, reel.audio-prime, reel.video-decode, reel.thumbnails).
    /// Everything else in a census is the system's: unnamed GCD workers, "com.apple.coremedia.*" queues, "AudioSession", the audio IO thread.
    static func reelThreads(_ census: Census) -> [String: Int] { census.byName.filter { $0.key.hasPrefix("reel.") } }

    /// CoreMedia and GCD worker threads linger for about four to five seconds after the last engine closes and then fall away (measured in
    /// BugHunt23 and again in the round-24 flake check). A leak check waits for them, a bounded time and never loosening its limit, and only then
    /// compares. `within` says whether the counts are back inside the test's limit; it is polled every half second, 15 s at most.
    @discardableResult
    static func settle(maxSeconds: Double = 15, within: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(maxSeconds)
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        while !within(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.5)) }
        return within()
    }

    /// The strict half of a leak check: once the engines are closed (and the threads settled), no thread of Reel's own may remain.
    static func reelThreadsRemaining() -> String {
        let mine = reelThreads(census())
        return mine.isEmpty ? "" : mine.sorted { $0.key < $1.key }.map { "\($0.key)x\($0.value)" }.joined(separator: ", ")
    }

    /// Per-name growth between two censuses (only names that grew).
    static func growth(from a: Census, to b: Census) -> String {
        var parts: [String] = []
        for (name, n) in b.byName.sorted(by: { $0.key < $1.key }) {
            let d = n - (a.byName[name] ?? 0)
            if d > 0 { parts.append("\(name)+\(d)") }
        }
        return parts.joined(separator: ", ")
    }
}

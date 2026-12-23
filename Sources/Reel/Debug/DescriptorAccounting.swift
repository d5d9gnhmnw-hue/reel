import Foundation
import Darwin

/// Debug-only descriptor accounting for soaks (`Reel --stress`, which is already listed in StateIsolation). With the environment
/// variable REEL_FD_TRACE=PATH the soak appends, to that file, every new high-water mark of open descriptors (what each new
/// descriptor is, and the last actions before it) and a full table every 10 s. `lsof -p PID` is the outside cross-check.
enum DescriptorAccounting {
    /// fd -> "kind target" for every open descriptor of this process.
    static func snapshot() -> [Int32: String] {
        let pid = getpid()
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [:] }
        var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.size + 16)
        let bytes = entries.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard bytes > 0 else { return [:] }
        var table: [Int32: String] = [:]
        for entry in entries.prefix(Int(bytes) / MemoryLayout<proc_fdinfo>.size) {
            table[entry.proc_fd] = describe(entry, pid: pid)
        }
        return table
    }

    private static func describe(_ entry: proc_fdinfo, pid: Int32) -> String {
        switch Int32(entry.proc_fdtype) {
        case PROX_FDTYPE_VNODE:
            var info = vnode_fdinfowithpath()
            let n = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, n) == n else { return "vnode ?" }
            let path = withUnsafePointer(to: &info.pvip.vip_path) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
            return "vnode " + (path.isEmpty ? "(no path)" : path)
        case PROX_FDTYPE_SOCKET:
            var info = socket_fdinfo()
            let n = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDSOCKETINFO, &info, n) == n else { return "socket ?" }
            let s = info.psi
            var text = "socket family=\(s.soi_family) type=\(s.soi_type) proto=\(s.soi_protocol)"
            if s.soi_family == AF_UNIX {
                let path = withUnsafePointer(to: &info.psi.soi_proto.pri_un.unsi_addr.ua_sun.sun_path) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 104) { String(cString: $0) }
                }
                text += " unix=" + (path.isEmpty ? "(unnamed)" : path)
            }
            return text
        case PROX_FDTYPE_PIPE: return "pipe"
        case PROX_FDTYPE_KQUEUE: return "kqueue"
        case PROX_FDTYPE_PSHM: return "shm"
        case PROX_FDTYPE_PSEM: return "sem"
        case PROX_FDTYPE_FSEVENTS: return "fsevents"
        case PROX_FDTYPE_NETPOLICY: return "netpolicy"
        default: return "type\(entry.proc_fdtype)"
        }
    }

    /// Groups a table by kind and target, "count× description", sorted.
    static func grouped(_ table: [Int32: String]) -> [String] {
        var groups: [String: Int] = [:]
        for value in table.values { groups[value, default: 0] += 1 }
        return groups.sorted { $0.key < $1.key }.map { "\($0.value)× \($0.key)" }
    }

    /// What appeared and what vanished between two tables, by description (fd numbers are reused, so they are shown only as a hint).
    static func diff(_ old: [Int32: String], _ new: [Int32: String]) -> (added: [String], removed: [String]) {
        var oldGroups: [String: Int] = [:], newGroups: [String: Int] = [:]
        for v in old.values { oldGroups[v, default: 0] += 1 }
        for v in new.values { newGroups[v, default: 0] += 1 }
        var added: [String] = [], removed: [String] = []
        for key in Set(oldGroups.keys).union(newGroups.keys).sorted() {
            let delta = newGroups[key, default: 0] - oldGroups[key, default: 0]
            if delta > 0 { added.append("+\(delta)× \(key)") } else if delta < 0 { removed.append("\(delta)× \(key)") }
        }
        return (added, removed)
    }

    // MARK: What counts toward the soak's descriptor trend

    /// Descriptors that system frameworks open lazily, once, and keep for the life of the process: the Core Image and Metal shader
    /// libraries and their caches (opened on the first picture the app renders through Core Image, a hover preview, a saved frame, a
    /// conversion; the Metal caches add a second set when a second device context appears) and the Network framework's policy descriptor.
    /// Measured Dec 19 2026: 12 to 16 descriptors in one step, then flat for the rest of the run.
    static func isSystemCache(_ description: String) -> Bool {
        if description == "netpolicy" { return true }
        guard description.hasPrefix("vnode ") else { return false }
        let path = description.dropFirst(6)
        return path.hasPrefix("/System/Library/") || path.hasPrefix("/usr/lib/") || path.contains("/com.apple.metal/") || path.contains("/com.apple.CoreImage/")
    }

    /// The descriptors that can show a leak: everything except ONE descriptor per distinct system-cache target. A system file opened twice, a
    /// second pipe, any socket, any file of ours or any descriptor of unknown kind counts in full, so a real leak is never hidden.
    static func leakRelevantCount(_ table: [Int32: String]) -> Int {
        var seenCache = Set<String>()
        var relevant = 0
        for description in table.values {
            if isSystemCache(description), seenCache.insert(description).inserted { continue }
            relevant += 1
        }
        return relevant
    }

    /// Last quarter of the samples minus the second quarter (the first quarter is warm-up); 0 below 8 samples.
    static func quarterTrend(_ values: [Double]) -> Double {
        guard values.count >= 8 else { return 0 }
        let q = values.count / 4
        let second = values[q..<(2 * q)], last = values[(values.count - q)...]
        return last.reduce(0, +) / Double(last.count) - second.reduce(0, +) / Double(second.count)
    }

    /// The soak fails when the leak-relevant count trends up by more than this.
    static let trendLimit = 10.0
}

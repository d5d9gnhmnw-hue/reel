import Darwin
import Foundation
import Network

/// One address of this Mac a stream can be offered on.
struct NetworkChoice: Identifiable, Equatable, Sendable {
    /// The interface name ("en0").
    var interfaceName: String
    /// Dotted IPv4 address.
    var address: String
    var isLoopback: Bool

    var id: String { address }

    var label: String {
        isLoopback ? "This Mac only (\(address))" : "\(address) (\(interfaceName))"
    }

    /// 10.x, 172.16-31.x and 192.168.x: a home or office network, as opposed to a public or link-local address.
    var isPrivate: Bool { Self.isPrivate(address) }

    static func isPrivate(_ address: String) -> Bool {
        let p = address.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168)
    }
}

enum NetworkInterfaces {
    /// Every IPv4 address of an interface that is up. Nothing is ever offered as "all interfaces".
    static func choices() -> [NetworkChoice] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var out: [NetworkChoice] = []
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = pointer {
            defer { pointer = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, let sa = entry.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(cString: host)
            let name = String(cString: entry.pointee.ifa_name)
            // Link-local addresses and tunnels are not where a TV looks.
            if address.hasPrefix("169.254.") || name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") { continue }
            out.append(NetworkChoice(interfaceName: name, address: address, isLoopback: flags & IFF_LOOPBACK != 0))
        }
        // Local-network addresses first, this Mac only last.
        return out.sorted { a, b in
            if a.isLoopback != b.isLoopback { return !a.isLoopback }
            if a.isPrivate != b.isPrivate { return a.isPrivate }
            return a.interfaceName < b.interfaceName
        }
    }

    /// The address offered first: this Mac's own address on the local network, never "everywhere".
    static func defaultChoice(from choices: [NetworkChoice]) -> NetworkChoice? { choices.first { !$0.isLoopback && $0.isPrivate } ?? choices.first { !$0.isLoopback } }
}

enum StreamServerError: LocalizedError {
    case couldNotListen(String)
    var errorDescription: String? {
        switch self {
        case .couldNotListen(let detail): "Reel could not open a port to stream on: \(detail)"
        }
    }
}

/// A small HTTP server for one stream: it exists only between `start` and `stop`, listens on one address only (never 0.0.0.0), on a random high
/// port, and answers only `StreamRouter`'s own names from `StreamStore`.
final class StreamServer: @unchecked Sendable {
    static let maximumConnections = 24
    /// How many of them one address may hold at a time before it has asked for the stream by its right name, so that a single device on the network
    /// cannot take every place and keep the viewers out. Whoever knows the stream's address is a viewer and is not held to it.
    static let maximumPerAddress = 8
    static let headTimeout: TimeInterval = 8

    let store: StreamStore
    let viewers: StreamViewers
    let token: String
    private let queue = DispatchQueue(label: "reel.stream.server")
    private var listener: NWListener?
    private var admission = StreamAdmission<ObjectIdentifier>(total: StreamServer.maximumConnections, perAddress: StreamServer.maximumPerAddress)
    private var live: [ObjectIdentifier: NWConnection] = [:]
    private let lock = NSLock()
    private(set) var port: UInt16 = 0
    /// How many ports `start` tried (for tests and the report).
    private(set) var startAttempts = 0
    private(set) var host = ""
    private var served = 0, refused = 0, bytesSent = 0

    init(store: StreamStore, viewers: StreamViewers = StreamViewers(), token: String = StreamRouter.makeToken()) {
        self.store = store
        self.viewers = viewers
        self.token = token
    }

    var isListening: Bool { lock.withLock { listener != nil } }
    var counters: (served: Int, refused: Int, bytes: Int) { lock.withLock { (served, refused, bytesSent) } }

    /// The address a viewer opens.
    var pageURL: URL? { port == 0 ? nil : URL(string: "http://\(host):\(port)/s/\(token)/") }
    var playlistURL: URL? { pageURL?.appendingPathComponent("index.m3u8") }

    /// Starts listening on `host` (a dotted IPv4 address of this Mac). A random port from the dynamic range; a busy one is skipped.
    func start(host: String, port requested: UInt16? = nil) async throws {
        guard isListening == false else { return }
        guard IPv4Address(host) != nil else { throw StreamServerError.couldNotListen("\(host) is not an address") }
        var lastError = "no free port"
        attempts: for _ in 0..<12 {
            let candidate = requested ?? UInt16.random(in: 49_152...64_999)
            startAttempts += 1
            guard let nwPort = NWEndpoint.Port(rawValue: candidate) else { continue }
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
            parameters.allowLocalEndpointReuse = false
            let listener: NWListener
            do { listener = try NWListener(using: parameters) } catch { lastError = error.localizedDescription; continue }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            let outcome: Result<Void, Error> = await withCheckedContinuation { continuation in
                let once = Once()
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready: if once.take() { continuation.resume(returning: .success(())) }
                    case .failed(let error): if once.take() { continuation.resume(returning: .failure(error)) }
                    case .cancelled: if once.take() { continuation.resume(returning: .failure(StreamServerError.couldNotListen("canceled"))) }
                    default: break
                    }
                }
                listener.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 4) { if once.take() { listener.cancel(); continuation.resume(returning: .failure(StreamServerError.couldNotListen("timed out"))) } }
            }
            switch outcome {
            case .success:
                self.host = host
                self.port = candidate
                // A stream for this Mac only is reached by this Mac's own programs, all from one address: there the share per address means nothing.
                lock.withLock { self.listener = listener; self.admission.perAddress = Self.isLoopback(host) ? nil : Self.maximumPerAddress }
                return
            case .failure(let error):
                listener.cancel()
                lastError = error.localizedDescription
                if requested != nil { break attempts }   // a port the owner chose is tried once
                // Only a busy port is worth another random port; an address this Mac does not have, or a listener that never answers, would wait 4 s per try.
                if case .posix(let code) = error as? NWError, code == .EADDRINUSE { continue }
                break attempts
            }
        }
        throw StreamServerError.couldNotListen(lastError)
    }

    /// Closes the port and every connection. Safe to call twice.
    func stop() {
        let (listener, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
            defer { self.listener = nil; self.live = [:]; self.admission.removeAll() }
            return (self.listener, Array(self.live.values))
        }
        listener?.newConnectionHandler = nil
        listener?.cancel()
        open.forEach { $0.cancel() }
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let remote = Self.address(of: connection.endpoint)
        let admitted = lock.withLock { () -> Bool in
            guard listener != nil, admission.admit(id, from: remote) else { return false }
            live[id] = connection
            return true
        }
        guard admitted else { connection.cancel(); lock.withLock { refused += 1 }; return }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            if case .cancelled = state, let self { self.lock.withLock { self.admission.release(id); self.live[id] = nil } }
            if case .failed = state { connection?.cancel() }
        }
        connection.start(queue: queue)
        let timeout = DispatchWorkItem { [weak connection] in connection?.cancel() }
        queue.asyncAfter(deadline: .now() + Self.headTimeout, execute: timeout)
        receiveHead(connection, buffer: Data(), timeout: timeout)
    }

    static func isLoopback(_ host: String) -> Bool { host.hasPrefix("127.") }

    /// Tests reach the server over 127.0.0.1 only, where the share per address is off: this turns it on there.
    func setPerAddressLimit(_ limit: Int?) { lock.withLock { admission.perAddress = limit } }

    /// The address a connection comes from, without its port ("" when it has none to tell).
    static func address(of endpoint: NWEndpoint) -> String {
        if case .hostPort(let host, _) = endpoint { return "\(host)" }
        return ""
    }

    private func receiveHead(_ connection: NWConnection, buffer: Data, timeout: DispatchWorkItem) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch StreamRequestParser.parse(buffer) {
            case .needMore:
                if isComplete { connection.cancel() } else { self.receiveHead(connection, buffer: buffer, timeout: timeout) }
            case .rejected(let reason):
                timeout.cancel()
                let status: Int
                switch reason {
                case .tooLarge: status = 431
                case .unsupportedMethod: status = 405
                case .malformed: status = 400
                }
                self.send(.plain(status), on: connection)
            case .request(let request):
                timeout.cancel()
                if StreamRouter.route(path: request.path, token: self.token) != nil { self.lock.withLock { self.admission.knowsTheAddress(ObjectIdentifier(connection)) } }
                self.send(self.respond(to: request, from: connection), on: connection)
            }
        }
    }

    /// The answer to one request. Pure with respect to the socket, so the tests call it directly.
    func respond(to request: StreamRequest, from connection: NWConnection? = nil) -> StreamResponse {
        var response: StreamResponse
        switch StreamRouter.route(path: request.path, token: token) {
        case nil:
            response = .plain(404)
        case .page:
            response = StreamResponse(status: 200, contentType: "text/html; charset=utf-8", body: Data(StreamStore.page.utf8))
        case .playlist:
            noteViewer(connection)
            if let text = store.playlist() {
                response = StreamResponse(status: 200, contentType: "application/vnd.apple.mpegurl", body: Data(text.utf8))
            } else {
                response = .plain(503)   // nothing produced yet: players try again
            }
        case .initSegment:
            if let data = store.initializationData { response = StreamResponse(status: 200, contentType: "video/mp4", body: data) } else { response = .plain(503) }
        case .segment(let number):
            noteViewer(connection)
            if let data = store.segment(number) { response = StreamResponse(status: 200, contentType: "video/mp4", body: data) } else { response = .plain(404) }
        }
        response.headOnly = request.method == "HEAD"
        return response
    }

    private func noteViewer(_ connection: NWConnection?) {
        guard let connection, case .hostPort(let remote, _) = connection.endpoint else { return }
        viewers.note("\(remote)")
    }

    /// How long one piece of an answer may sit unread before the viewer is dropped (a viewer that connects and never reads must not hold a slot forever).
    static let stallTimeout: TimeInterval = 10
    static let chunkBytes = 256 * 1024

    private func send(_ response: StreamResponse, on connection: NWConnection) {
        let wire = response.wire
        sendChunk(wire, from: 0, total: wire.count, on: connection)
    }

    /// Sends `wire` piece by piece; every piece has its own stall timer, so a slow viewer keeps going and a viewer that stopped reading is cut off.
    private func sendChunk(_ wire: Data, from offset: Int, total: Int, on connection: NWConnection) {
        let end = min(total, offset + Self.chunkBytes)
        let stall = DispatchWorkItem { [weak connection] in connection?.cancel() }
        queue.asyncAfter(deadline: .now() + Self.stallTimeout, execute: stall)
        let last = end >= total
        connection.send(content: wire.subdata(in: (wire.startIndex + offset)..<(wire.startIndex + end)), contentContext: .defaultMessage, isComplete: last,
                        completion: .contentProcessed { [weak self] error in
            stall.cancel()
            guard let self else { connection.cancel(); return }
            if error != nil { connection.cancel(); return }
            if last {
                self.lock.withLock { self.served += 1; self.bytesSent += total }
                connection.cancel()
            } else {
                self.sendChunk(wire, from: end, total: total, on: connection)
            }
        })
    }
}

/// Who gets one of the server's places: a limited number in all, and of those a limited number per address for connections that have not yet asked for
/// the stream by its right name.
struct StreamAdmission<ID: Hashable> {
    let total: Int
    /// Nil: no share per address.
    var perAddress: Int?
    /// The address each place counts against; nil inside: against none.
    private var holders: [ID: String?] = [:]
    private var counts: [String: Int] = [:]

    init(total: Int, perAddress: Int?) {
        self.total = total
        self.perAddress = perAddress
    }

    var count: Int { holders.count }

    mutating func admit(_ id: ID, from address: String) -> Bool {
        guard holders.index(forKey: id) == nil, holders.count < total else { return false }
        if let perAddress, counts[address, default: 0] >= perAddress { return false }
        holders[id] = address
        counts[address, default: 0] += 1
        return true
    }

    /// A connection that asked for the stream by its right name is a viewer: it keeps its place and no longer counts against its address.
    mutating func knowsTheAddress(_ id: ID) {
        guard let address = holders[id], let address else { return }
        holders[id] = .some(nil)
        giveBack(address)
    }

    mutating func release(_ id: ID) {
        guard let address = holders.removeValue(forKey: id), let address else { return }
        giveBack(address)
    }

    private mutating func giveBack(_ address: String) {
        if let left = counts[address], left > 1 { counts[address] = left - 1 } else { counts[address] = nil }
    }

    mutating func removeAll() { holders = [:]; counts = [:] }
}

/// Lets exactly one caller through (a continuation must be resumed once).
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool { lock.withLock { if taken { return false }; taken = true; return true } }
}

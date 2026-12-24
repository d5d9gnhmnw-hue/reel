#if DEBUG
// Compiled into debug builds only (tests, captures). A release build has no loopback server at all.
import CryptoKit
import Darwin
import Foundation

/// A tiny HTTP server on 127.0.0.1 for the network tests and the `--snapshot ... --network-only` captures (never used by the player itself): drops, stalls, slow starts, redirects, logins, Range on and
/// off, ICY titles, RSS and DLNA answers. Never talks to anything but the loopback interface.
final class StubServer: @unchecked Sendable {
    struct Request {
        var method: String
        var target: String
        var headers: [String: String]
        var body: Data
        var path: String { String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "") }
        var query: [String: String] {
            guard let q = target.split(separator: "?", maxSplits: 1).dropFirst().first else { return [:] }
            var out: [String: String] = [:]
            for pair in q.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                out[String(kv[0])] = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
            }
            return out
        }
    }

    final class Connection {
        let fd: Int32
        init(fd: Int32) { self.fd = fd }
        /// False once the peer is gone.
        @discardableResult
        func send(_ data: Data) -> Bool {
            var offset = 0
            while offset < data.count {
                let n = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: offset), data.count - offset, 0) }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        @discardableResult
        func send(_ text: String) -> Bool { send(Data(text.utf8)) }
        /// Closes with a reset, the way a dropped connection looks to the client.
        func drop() {
            var l = linger(l_onoff: 1, l_linger: 0)
            setsockopt(fd, SOL_SOCKET, SO_LINGER, &l, socklen_t(MemoryLayout<linger>.size))
            Darwin.close(fd)
        }
        func close() { Darwin.close(fd) }
    }

    typealias Handler = (Request, Connection) -> Void

    private(set) var port: UInt16 = 0
    private var listener: Int32 = -1
    private let lock = NSLock()
    private var handlers: [(prefix: String, handler: Handler)] = []
    private var stopping = false
    private var _requests: [Request] = []
    private var open: Set<Int32> = []
    private var handlersRunning = 0

    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return _requests }
    func base(_ path: String = "") -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    func route(_ prefix: String, _ handler: @escaping Handler) {
        lock.lock(); handlers.insert((prefix, handler), at: 0); lock.unlock()
    }

    init() throws {
        listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw NSError(domain: "stub", code: 1) }
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        // On the listener, and every connection inherits it: on an accepted connection that was already reset macOS refuses it, and the next write
        // would end the whole process without a word.
        setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(listener, 16) == 0 else { throw NSError(domain: "stub", code: 2) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) } }
        port = UInt16(bigEndian: address.sin_port)
        let fd = listener
        // Weak: a server that is released without `stop()` ends its accept thread through `deinit`, and a stop that is followed at once by the
        // release must not leave the woken thread touching a destroyed object.
        let box = WeakServer(self)
        let thread = Thread { Self.acceptLoop(fd, box: box) }
        thread.name = "stub-accept"
        thread.start()
    }

    /// Closes the listener and every open connection, and waits (at most two seconds) for the handlers to finish. A handler that was
    /// still running closed its socket later, by then a number another server's listener might have been given: the next test's station then
    /// refused every connection.
    func stop() {
        lock.lock(); let already = stopping; stopping = true; let fds = open; lock.unlock()
        if !already {
            Darwin.shutdown(listener, SHUT_RDWR)
            Darwin.close(listener)
        }
        for fd in fds { Darwin.shutdown(fd, SHUT_RDWR) }
        let end = Date().addingTimeInterval(2)
        while Date() < end {
            lock.lock(); let running = handlersRunning; lock.unlock()
            if running == 0 { break }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    deinit { stop() }

    private final class WeakServer: @unchecked Sendable {
        weak var server: StubServer?
        init(_ server: StubServer) { self.server = server }
    }

    private static func acceptLoop(_ fd: Int32, box: WeakServer) {
        while true {
            // Not holding the server while blocked in accept: a released server must be able to go away.
            let client = accept(fd, nil, nil)
            guard let server = box.server else { if client >= 0 { Darwin.close(client) }; return }
            server.lock.lock(); let done = server.stopping; server.lock.unlock()
            if client < 0 || done { if client >= 0 { Darwin.close(client) }; return }
            server.lock.lock(); server.open.insert(client); server.handlersRunning += 1; server.lock.unlock()
            let t = Thread { server.serve(client) }
            t.name = "stub-conn"
            t.start()
        }
    }

    private func serve(_ fd: Int32) {
        defer { lock.lock(); open.remove(fd); handlersRunning -= 1; lock.unlock() }
        let conn = Connection(fd: fd)
        while true {
            guard let request = readRequest(fd) else { Darwin.close(fd); return }
            lock.lock(); _requests.append(request); let list = handlers; lock.unlock()
            guard let match = list.first(where: { request.path.hasPrefix($0.prefix) }) else {
                conn.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); Darwin.close(fd); return
            }
            match.handler(request, conn)
            return   // one request per connection: every handler closes it
        }
    }

    private func readRequest(_ fd: Int32) -> Request? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 || data.count > 65_536 { return nil }
            data.append(buffer, count: n)
        }
        let split = data.range(of: Data("\r\n\r\n".utf8))!
        guard let head = String(data: data[..<split.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines { if let c = line.firstIndex(of: ":") { headers[line[..<c].lowercased()] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces) } }
        var body = Data(data[split.upperBound...])
        let wanted = min(Int(headers["content-length"] ?? "") ?? 0, 1_048_576)
        while body.count < wanted {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            body.append(buffer, count: n)
        }
        return Request(method: String(first[0]), target: String(first[1]), headers: headers, body: body)
    }

    // MARK: Ready-made behaviors

    struct FileBehavior {
        var ranges = true
        var contentType = "audio/mpeg"
        /// Reset the connection after this many body bytes, on the first `dropConnections` connections.
        var dropAfter: Int? = nil
        var dropConnections = 1
        var startDelay: TimeInterval = 0
        /// Stop sending for `stall` seconds after this many bytes (first connection only).
        var stallAfter: Int? = nil
        var stall: TimeInterval = 0
        var chunk = 4096
        var pace: TimeInterval = 0
        var unknownLength = false
    }

    /// Serves `data` at `prefix`, with Range support, drops, stalls and slow starts as configured.
    func serve(_ prefix: String, data: Data, _ behavior: FileBehavior = FileBehavior()) {
        let counter = Counter()
        route(prefix) { request, conn in
            let connection = counter.next()
            if behavior.startDelay > 0 { Thread.sleep(forTimeInterval: behavior.startDelay) }
            var start = 0
            var status = "200 OK"
            var extra = ""
            if behavior.ranges, let range = request.headers["range"], range.hasPrefix("bytes="), let from = Int(range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).first ?? "") {
                if from >= data.count { conn.send("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(data.count)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close(); return }
                start = from
                status = "206 Partial Content"
                extra = "Content-Range: bytes \(start)-\(data.count - 1)/\(data.count)\r\n"
            }
            var head = "HTTP/1.1 \(status)\r\nContent-Type: \(behavior.contentType)\r\n"
            if behavior.ranges { head += "Accept-Ranges: bytes\r\n" }
            if !behavior.unknownLength { head += "Content-Length: \(data.count - start)\r\n" }
            head += extra + "Connection: close\r\n\r\n"
            if request.method == "HEAD" { conn.send(head); conn.close(); return }
            guard conn.send(head) else { conn.close(); return }
            var offset = start
            var sent = 0
            while offset < data.count {
                let end = min(data.count, offset + behavior.chunk)
                if let drop = behavior.dropAfter, connection <= behavior.dropConnections, sent >= drop { conn.drop(); return }
                if let stallAt = behavior.stallAfter, connection == 1, sent >= stallAt, sent - behavior.chunk < stallAt { Thread.sleep(forTimeInterval: behavior.stall) }
                if !conn.send(data[offset..<end]) { conn.close(); return }
                sent += end - offset
                offset = end
                if behavior.pace > 0 { Thread.sleep(forTimeInterval: behavior.pace) }
            }
            conn.close()
        }
    }

    /// Shoutcast-style stream: ICY headers, a title block after every `metaint` bytes, runs through `data` once.
    func serveICY(_ prefix: String, data: Data, metaint: Int = 4096, titles: [String], pace: TimeInterval = 0.004, raw: ((Int) -> Data)? = nil, endFirstConnectionAfter: TimeInterval? = nil, refuseAfterFirstFor: TimeInterval = 0) {
        let connections = Counter()
        let firstEnded = Box<Date?>(nil)
        route(prefix) { request, conn in
            let first = connections.next() == 1
            let began = Date()
            // The station is "down" for a while after it hung up: new connections get a 503.
            if !first, refuseAfterFirstFor > 0, let ended = firstEnded.value, Date().timeIntervalSince(ended) < refuseAfterFirstFor {
                conn.send("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close(); return
            }
            let wants = request.headers["icy-metadata"] == "1"
            var head = "ICY 200 OK\r\nicy-name: Test Radio\r\nicy-genre: Tone\r\nicy-br: 64\r\nContent-Type: audio/mpeg\r\n"
            if wants { head += "icy-metaint: \(metaint)\r\n" }
            head += "\r\n"
            guard conn.send(head) else { conn.close(); return }
            var offset = 0, n = 0
            while offset < data.count {
                if first, let limit = endFirstConnectionAfter, Date().timeIntervalSince(began) > limit { firstEnded.value = Date(); conn.close(); return }
                let end = min(data.count, offset + metaint)
                if !conn.send(data[offset..<end]) { conn.close(); return }
                offset = end
                if wants, offset % metaint == 0 {
                    n += 1
                    if let raw { if !conn.send(raw(n)) { conn.close(); return }; continue }
                    let title = Array("StreamTitle='\(titles[(n - 1) % titles.count])';".utf8)
                    let blocks = (title.count + 15) / 16
                    var block = Data([UInt8(blocks)]); block.append(contentsOf: title); block.append(Data(repeating: 0, count: blocks * 16 - title.count))
                    if !conn.send(block) { conn.close(); return }
                }
                if pace > 0 { Thread.sleep(forTimeInterval: pace) }
            }
            conn.close()
        }
    }

    func respond(_ conn: Connection, status: String = "200 OK", type: String, body: Data, extra: String = "") {
        conn.send("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(extra)Connection: close\r\n\r\n")
        conn.send(body)
        conn.close()
    }

    func respond(_ conn: Connection, status: String = "200 OK", type: String, text: String, extra: String = "") {
        respond(conn, status: status, type: type, body: Data(text.utf8), extra: extra)
    }

    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock(); private var _value: T
        init(_ value: T) { _value = value }
        var value: T { get { lock.lock(); defer { lock.unlock() }; return _value } set { lock.lock(); _value = newValue; lock.unlock() } }
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    // MARK: Logins

    /// Requires Basic or Digest credentials before running `then`.
    func protect(_ prefix: String, user: String, password: String, digest: Bool, then: @escaping Handler) {
        let realm = "reel-test"
        let nonce = "dcd98b7102dd2f0e8b11d0f600bfb0c093"
        route(prefix) { request, conn in
            let auth = request.headers["authorization"] ?? ""
            var ok = false
            if digest {
                if auth.hasPrefix("Digest ") {
                    var parts: [String: String] = [:]
                    for piece in auth.dropFirst(7).split(separator: ",") {
                        let kv = piece.split(separator: "=", maxSplits: 1)
                        if kv.count == 2 { parts[kv[0].trimmingCharacters(in: .whitespaces)] = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }
                    }
                    func md5(_ s: String) -> String { Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }
                    let ha1 = md5("\(user):\(realm):\(password)")
                    let ha2 = md5("\(request.method):\(parts["uri"] ?? "")")
                    let expected = parts["qop"] != nil
                        ? md5("\(ha1):\(nonce):\(parts["nc"] ?? ""):\(parts["cnonce"] ?? ""):\(parts["qop"] ?? ""):\(ha2)")
                        : md5("\(ha1):\(nonce):\(ha2)")
                    ok = parts["username"] == user && parts["response"] == expected
                }
            } else {
                ok = auth == "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
            }
            if ok { then(request, conn); return }
            let challenge = digest ? "Digest realm=\"\(realm)\", qop=\"auth\", nonce=\"\(nonce)\", opaque=\"5ccc069c403ebaf9f0171e9517f40e41\", algorithm=MD5" : "Basic realm=\"\(realm)\""
            self.respond(conn, status: "401 Unauthorized", type: "text/plain", text: "no", extra: "WWW-Authenticate: \(challenge)\r\n")
        }
    }
}
#endif

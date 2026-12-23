import Foundation
import Network
import dnssd

/// A byte pipe to a receiver. The real one is TLS over TCP; the tests use plain TCP to a fake receiver written at the protocol level.
protocol CastTransport: AnyObject, Sendable {
    func open(timeout: TimeInterval) async throws
    func send(_ data: Data)
    func setHandlers(onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void)
    func close()
}

enum CastError: LocalizedError, Equatable {
    case couldNotConnect(String)
    case timedOut(String)
    case closed
    case badReply
    case notAllowed(String)

    var errorDescription: String? {
        switch self {
        case .couldNotConnect(let why): "Reel could not reach the Chromecast: \(why)"
        case .timedOut(let what): "The Chromecast did not answer (\(what))."
        case .closed: "The Chromecast closed the connection."
        case .badReply: "The Chromecast sent something Reel does not understand."
        case .notAllowed(let what): what
        }
    }
}

/// TLS to a Cast device. A device's certificate is made by a Google CA that macOS does not trust, and checking it would need Google's device
/// authentication; the connection is only ever made to the one device the owner picked, on their own network, and carries the stream's address.
final class NWCastTransport: CastTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "reel.cast.transport")
    private var onData: (@Sendable (Data) -> Void)?
    private var onClose: (@Sendable () -> Void)?
    private var closed = false
    private let lock = NSLock()

    init(endpoint: NWEndpoint, tls: Bool = true) {
        let parameters: NWParameters
        if tls {
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, _, complete in complete(true) }, DispatchQueue(label: "reel.cast.verify"))
            parameters = NWParameters(tls: options)
        } else {
            parameters = .tcp
        }
        connection = NWConnection(to: endpoint, using: parameters)
    }

    func setHandlers(onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void) {
        self.onData = onData
        self.onClose = onClose
    }

    func open(timeout: TimeInterval) async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if once.take() { continuation.resume() }
                    self?.receiveLoop()
                case .failed(let error):
                    if once.take() { continuation.resume(throwing: CastError.couldNotConnect(error.localizedDescription)) } else { self?.finish() }
                case .waiting(let error):
                    if once.take() { continuation.resume(throwing: CastError.couldNotConnect(error.localizedDescription)); self?.connection.cancel() }
                case .cancelled:
                    if once.take() { continuation.resume(throwing: CastError.closed) } else { self?.finish() }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                if once.take() { continuation.resume(throwing: CastError.timedOut("connecting")); self?.connection.cancel() }
            }
        }
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.onData?(data) }
            if isComplete || error != nil { self.finish(); return }
            self.receiveLoop()
        }
    }

    private func finish() {
        let handler: (@Sendable () -> Void)? = lock.withLock { defer { closed = true }; return closed ? nil : onClose }
        handler?()
    }

    func send(_ data: Data) { connection.send(content: data, completion: .contentProcessed { _ in }) }
    func close() { connection.cancel() }
}

/// A sender: connects, launches the Default Media Receiver, loads the stream address and controls it.
final class CastClient: @unchecked Sendable {
    private let transport: CastTransport
    private let queue = DispatchQueue(label: "reel.cast.client")
    private var buffer = Data()
    private var requestID = 0
    private var waiters: [(id: Int, test: (CastMessage) -> Bool, continuation: CheckedContinuation<CastMessage, Error>)] = []
    private var heartbeat: DispatchSourceTimer?
    private var lastHeard = Date()
    private var failure: CastError?
    private let stateLock = NSLock()
    private var _receiver = CastReceiverStatus()
    private var _media = CastMediaStatus()
    /// What the receiver last reported. Written on the client's queue, readable from any thread.
    private(set) var receiver: CastReceiverStatus {
        get { stateLock.withLock { _receiver } }
        set { stateLock.withLock { _receiver = newValue } }
    }
    private(set) var media: CastMediaStatus {
        get { stateLock.withLock { _media } }
        set { stateLock.withLock { _media = newValue } }
    }
    private var transportID: String?
    /// Called on a private queue when the receiver reports its state or the connection ends (`error` is set then).
    var onUpdate: (@Sendable (CastReceiverStatus, CastMediaStatus, CastError?) -> Void)?
    static let heartbeatInterval: TimeInterval = 5
    static let silenceLimit: TimeInterval = 20

    init(transport: CastTransport) {
        self.transport = transport
        transport.setHandlers(onData: { [weak self] data in self?.queue.async { self?.received(data) } },
                              onClose: { [weak self] in self?.queue.async { self?.fail(.closed) } })
    }

    // MARK: Session

    func connect(timeout: TimeInterval = 8) async throws {
        try await transport.open(timeout: timeout)
        queue.sync { lastHeard = Date() }
        sendJSON(["type": "CONNECT"], namespace: CastNamespace.connection, to: CastIDs.platformReceiver)
        startHeartbeat()
    }

    /// Starts the Default Media Receiver and returns once the device says it is running.
    func launch(timeout: TimeInterval = 12) async throws {
        let id = nextID()
        let reply = try await request(["type": "LAUNCH", "appId": CastIDs.defaultMediaReceiver, "requestId": id], namespace: CastNamespace.receiver, to: CastIDs.platformReceiver,
                                      id: id, timeout: timeout, what: "starting the receiver") { message in
            guard message.namespace == CastNamespace.receiver, let json = CastWire.parse(message.payload), let status = CastReceiverStatus.from(json) else { return false }
            if let other = json["requestId"] as? Int, other != 0, other != id { return false }
            return status.appID == CastIDs.defaultMediaReceiver && status.transportID != nil
        }
        guard let json = CastWire.parse(reply.payload), let status = CastReceiverStatus.from(json), let transport = status.transportID else { throw CastError.badReply }
        queue.sync { transportID = transport; receiver = status }
        sendJSON(["type": "CONNECT"], namespace: CastNamespace.connection, to: transport)
    }

    /// Loads an HLS address and starts it. Returns the first media status (with the media session id every later command needs).
    @discardableResult
    func load(url: URL, contentType: String = "application/x-mpegURL", live: Bool, timeout: TimeInterval = 20) async throws -> CastMediaStatus {
        guard let target = queue.sync(execute: { transportID }) else { throw CastError.notAllowed("The receiver is not running yet.") }
        let id = nextID()
        let body: [String: Any] = ["type": "LOAD", "requestId": id, "autoplay": true, "currentTime": 0,
                                   "media": ["contentId": url.absoluteString, "contentType": contentType, "streamType": live ? "LIVE" : "BUFFERED"]]
        let reply = try await request(body, namespace: CastNamespace.media, to: target, id: id, timeout: timeout, what: "loading the stream") { message in
            guard message.namespace == CastNamespace.media, let json = CastWire.parse(message.payload) else { return false }
            // An answer that names another request (the file that was playing before, a late reply) is not the answer to this one; 0 or none is a broadcast.
            if let other = json["requestId"] as? Int, other != 0, other != id { return false }
            let type = json["type"] as? String
            if type == "LOAD_FAILED" || type == "INVALID_REQUEST" || type == "LOAD_CANCELLED" { return true }
            return CastMediaStatus.from(json)?.mediaSessionID != nil
        }
        guard let json = CastWire.parse(reply.payload) else { throw CastError.badReply }
        if let type = json["type"] as? String, type != "MEDIA_STATUS" { throw CastError.notAllowed("The Chromecast could not play this stream (\(type.lowercased().replacingOccurrences(of: "_", with: " "))).") }
        guard let status = CastMediaStatus.from(json) else { throw CastError.badReply }
        return status
    }

    // MARK: Controls (each a single message; the answer arrives through onUpdate)

    func play() { mediaCommand("PLAY") }
    func pause() { mediaCommand("PAUSE") }
    func seek(to seconds: Double) { mediaCommand("SEEK", extra: ["currentTime": max(0, seconds)]) }
    func stopMedia() { mediaCommand("STOP") }
    func setVolume(_ level: Double) { receiverCommand(["type": "SET_VOLUME", "volume": ["level": min(1, max(0, level))]]) }
    func setMuted(_ muted: Bool) { receiverCommand(["type": "SET_VOLUME", "volume": ["muted": muted]]) }

    /// Stops the receiver app (the TV goes back to its ambient screen) and closes the connection.
    func stopAndClose() {
        let session = queue.sync { receiver.sessionID }
        if let session { receiverCommand(["type": "STOP", "sessionId": session]) }
        // Held until the connection is closed: the window drops its client in the same turn, and a weak capture left the connection open.
        queue.asyncAfter(deadline: .now() + 0.3) { self.shutdown() }
    }

    func close() { queue.async { self.shutdown() } }

    // MARK: Plumbing

    private func nextID() -> Int { queue.sync { requestID += 1; return requestID } }

    private func mediaCommand(_ type: String, extra: [String: Any] = [:]) {
        let (target, session) = queue.sync { (transportID, media.mediaSessionID) }
        guard let target, let session else { return }
        var body: [String: Any] = ["type": type, "mediaSessionId": session, "requestId": nextID()]
        for (k, v) in extra { body[k] = v }
        sendJSON(body, namespace: CastNamespace.media, to: target)
    }

    private func receiverCommand(_ body: [String: Any]) {
        var body = body
        body["requestId"] = nextID()
        sendJSON(body, namespace: CastNamespace.receiver, to: CastIDs.platformReceiver)
    }

    private func sendJSON(_ object: [String: Any], namespace: String, to destination: String) {
        transport.send(CastWire.frame(CastMessage(source: CastIDs.sender, destination: destination, namespace: namespace, payload: CastWire.json(object))))
    }

    private func request(_ body: [String: Any], namespace: String, to destination: String, id: Int, timeout: TimeInterval, what: String,
                         matching test: @escaping (CastMessage) -> Bool) async throws -> CastMessage {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CastMessage, Error>) in
            queue.async { [self] in
                if let failure { continuation.resume(throwing: failure); return }
                waiters.append((id, test, continuation))
                sendJSON(body, namespace: namespace, to: destination)
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self, let index = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                    self.waiters.remove(at: index).continuation.resume(throwing: CastError.timedOut(what))
                }
            }
        }
    }

    private func received(_ data: Data) {
        lastHeard = Date()
        buffer.append(data)
        let frames: [Data]
        do { frames = try CastWire.extractFrames(from: &buffer) } catch { fail(.badReply); return }
        for frame in frames {
            guard let message = try? CastWire.decode(frame) else { continue }
            handle(message)
        }
    }

    private func handle(_ message: CastMessage) {
        if message.namespace == CastNamespace.heartbeat {
            if CastWire.parse(message.payload)?["type"] as? String == "PING" { sendJSON(["type": "PONG"], namespace: CastNamespace.heartbeat, to: message.source) }
            return
        }
        if message.namespace == CastNamespace.connection, CastWire.parse(message.payload)?["type"] as? String == "CLOSE" { fail(.closed); return }
        if let json = CastWire.parse(message.payload) {
            if let status = CastReceiverStatus.from(json) { receiver.appID = status.appID ?? receiver.appID; receiver.volume = status.volume ?? receiver.volume; receiver.muted = status.muted ?? receiver.muted; receiver.transportID = status.transportID ?? receiver.transportID; receiver.sessionID = status.sessionID ?? receiver.sessionID }
            if let status = CastMediaStatus.from(json) { media = status }
            onUpdate?(receiver, media, nil)
        }
        if let index = waiters.firstIndex(where: { $0.test(message) }) { waiters.remove(at: index).continuation.resume(returning: message) }
    }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.heartbeatInterval, repeating: Self.heartbeatInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastHeard) > Self.silenceLimit { self.fail(.timedOut("no heartbeat")); return }
            self.sendJSON(["type": "PING"], namespace: CastNamespace.heartbeat, to: CastIDs.platformReceiver)
            // A receiver says where it is only when it is asked or when its state changes.
            if let target = self.transportID, self.media.mediaSessionID != nil, self.media.state == .playing {
                self.requestID += 1
                self.sendJSON(["type": "GET_STATUS", "requestId": self.requestID], namespace: CastNamespace.media, to: target)
            }
        }
        timer.resume()
        heartbeat = timer
    }

    private func fail(_ error: CastError) {
        guard failure == nil else { return }
        failure = error
        for waiter in waiters { waiter.continuation.resume(throwing: error) }
        waiters = []
        shutdown()
        onUpdate?(receiver, media, error)
    }

    private func shutdown() {
        heartbeat?.cancel()
        heartbeat = nil
        transport.close()
    }
}

// MARK: - Discovery

struct CastDevice: Identifiable, Equatable, @unchecked Sendable {
    var id: String
    var name: String
    var model: String
    var endpoint: NWEndpoint

    static func == (a: CastDevice, b: CastDevice) -> Bool { a.id == b.id && a.name == b.name && a.model == b.model }
}

/// Looks for `_googlecast._tcp` on the local network while the Cast sheet is open (macOS asks about Local Network access the first time).
final class CastDiscovery: @unchecked Sendable {
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "reel.cast.discovery")
    var onChange: (@Sendable ([CastDevice]) -> Void)?
    /// Whether macOS keeps the local network from Reel (the person said no, or has not answered yet).
    var onRefusal: (@Sendable (Bool) -> Void)?

    /// What a state of the search says about that; nil: nothing.
    static func isRefused(_ state: NWBrowser.State) -> Bool? {
        switch state {
        case .ready: false
        case .waiting(.dns(let code)) where Int(code) == kDNSServiceErr_PolicyDenied: true
        default: nil
        }
    }

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_googlecast._tcp", domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.onChange?(results.compactMap(Self.device(from:)).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending })
        }
        browser.stateUpdateHandler = { [weak self] state in
            if let refused = Self.isRefused(state) { self?.onRefusal?(refused) }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    func stop() { browser?.cancel(); browser = nil }

    /// Reads a Bonjour result: `fn` is the friendly name, `md` the model, `id` the device id.
    static func device(from result: NWBrowser.Result) -> CastDevice? {
        guard case .bonjour(let record) = result.metadata else { return nil }
        let name = record["fn"] ?? ""
        guard !name.isEmpty else { return nil }
        return CastDevice(id: record["id"] ?? name, name: name, model: record["md"] ?? "Chromecast", endpoint: result.endpoint)
    }
}

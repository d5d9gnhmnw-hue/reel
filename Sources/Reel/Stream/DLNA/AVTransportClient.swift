import Foundation

/// UPnP AVTransport over SOAP: the few actions needed to push one address to a DLNA renderer and control it. Everything that comes back is
/// treated as hostile: the answer is cut off at 64 KB while it is read, parsed by `BoundedXML` with small limits after a DOCTYPE check of the whole
/// text, redirects and logins are refused, and the control address must be on the renderer's own host. Nothing here is logged.
final class AVTransportClient: @unchecked Sendable {
    enum Failure: LocalizedError, Equatable {
        case unreachable
        case timedOut
        case tooLarge
        case unreadable
        case refused(String)       // the renderer's own error text, cleaned
        case notAllowed(String)

        var errorDescription: String? {
            switch self {
            case .unreachable: "The TV could not be reached."
            case .timedOut: "The TV did not answer in time."
            case .tooLarge: "The TV sent an answer that was too large, so it was not read."
            case .unreadable: "The TV's answer could not be read."
            case .refused(let text): text.isEmpty ? "The TV refused the request." : "The TV refused the request: \(text)"
            case .notAllowed(let text): text
            }
        }
    }

    static let serviceType = "urn:schemas-upnp-org:service:AVTransport:1"
    static let maxResponseBytes = 65_536
    static let limits = BoundedXML.Limits(maxBytes: 65_536, maxDepth: 12, maxNodes: 400, maxTextPerNode: 8192, maxAttributesPerNode: 8)

    struct TransportInfo: Equatable { var state: String; var status: String }
    struct PositionInfo: Equatable { var position: Double?; var duration: Double? }

    let controlURL: URL
    let renderer: URL
    var requestTimeout: TimeInterval = 5
    private let session: URLSession
    private let guardDelegate = Guard()

    /// `renderer` is where the device description came from; `controlURL` must be on the same host.
    init(controlURL: URL, renderer: URL) {
        self.controlURL = controlURL
        self.renderer = renderer
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration, delegate: guardDelegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func close() { session.invalidateAndCancel() }

    /// Refuses redirects (a renderer cannot send this Mac to a third party) and every login challenge.
    private final class Guard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) { (.cancelAuthenticationChallenge, nil) }
    }

    // MARK: Actions

    func setURI(_ url: URL, title: String, protocolInfo: String = "http-get:*:application/vnd.apple.mpegurl:*") async throws {
        _ = try await call("SetAVTransportURI", [("InstanceID", "0"), ("CurrentURI", url.absoluteString), ("CurrentURIMetaData", Self.didl(title: title, url: url, protocolInfo: protocolInfo))])
    }
    func play() async throws { _ = try await call("Play", [("InstanceID", "0"), ("Speed", "1")]) }
    func pause() async throws { _ = try await call("Pause", [("InstanceID", "0")]) }
    func stop() async throws { _ = try await call("Stop", [("InstanceID", "0")]) }
    func seek(to seconds: Double) async throws { _ = try await call("Seek", [("InstanceID", "0"), ("Unit", "REL_TIME"), ("Target", Self.clock(seconds))]) }

    func transportInfo() async throws -> TransportInfo {
        let root = try await call("GetTransportInfo", [("InstanceID", "0")])
        guard let state = Self.value(root, "CurrentTransportState") else { throw Failure.unreadable }
        return TransportInfo(state: String(state.prefix(40)), status: String((Self.value(root, "CurrentTransportStatus") ?? "").prefix(40)))
    }

    func positionInfo() async throws -> PositionInfo {
        let root = try await call("GetPositionInfo", [("InstanceID", "0")])
        return PositionInfo(position: Self.value(root, "RelTime").flatMap(ContentDirectory.duration(from:)), duration: Self.value(root, "TrackDuration").flatMap(ContentDirectory.duration(from:)))
    }

    // MARK: SOAP

    static func escape(_ s: String) -> String {
        var out = ""
        for ch in s.unicodeScalars {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default:
                // Control characters are not legal in XML 1.0.
                if ch.value < 0x20, ch != "\t", ch != "\n", ch != "\r" { continue }
                out.unicodeScalars.append(ch)
            }
        }
        return out
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0).rounded())
        return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    static func envelope(action: String, arguments: [(String, String)]) -> Data {
        let body = arguments.map { "<\($0.0)>\(escape($0.1))</\($0.0)>" }.joined()
        return Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(action) xmlns:u="\(serviceType)">\(body)</u:\(action)></s:Body></s:Envelope>
        """.utf8)
    }

    /// The description of what is sent, as the renderer shows it ("title"). The address is inside it as the resource.
    static func didl(title: String, url: URL, protocolInfo: String) -> String {
        "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\"><item id=\"0\" parentID=\"-1\" restricted=\"1\"><dc:title>\(escape(String(title.prefix(120))))</dc:title><upnp:class>object.item.videoItem</upnp:class><res protocolInfo=\"\(escape(protocolInfo))\">\(escape(url.absoluteString))</res></item></DIDL-Lite>"
    }

    /// Reads an answer: the first element named `name` below the Body, or nil. A fault becomes `Failure.refused` in `call`.
    static func value(_ root: XMLNode, _ name: String) -> String? {
        root.descendants(limit: 400).first { $0.local == name.lowercased() }.map { $0.trimmed }
    }

    /// Parses an answer from the renderer. Any DOCTYPE at all is refused (a SOAP answer never has one), wherever in the text it is.
    static func parseAnswer(_ data: Data) throws -> XMLNode {
        guard data.count <= maxResponseBytes else { throw Failure.tooLarge }
        let lower = String(decoding: data, as: UTF8.self).lowercased()
        if lower.contains("<!doctype") || lower.contains("<!entity") { throw Failure.unreadable }
        do { return try BoundedXML.parse(data, limits: limits) } catch BoundedXML.Failure.tooLarge { throw Failure.tooLarge } catch { throw Failure.unreadable }
    }

    /// The text of a UPnP error, made safe to show: one short line without control characters.
    static func cleaned(_ text: String) -> String {
        String(text.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f }.map(Character.init).prefix(120))
    }

    private func call(_ action: String, _ arguments: [(String, String)]) async throws -> XMLNode {
        guard let host = controlURL.host?.lowercased(), host == renderer.host?.lowercased(), controlURL.scheme?.lowercased() == "http" else {
            throw Failure.notAllowed("The TV's control address is not on the TV itself, so it was not used.")
        }
        var request = URLRequest(url: controlURL, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.httpBody = Self.envelope(action: action, arguments: arguments)
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(Self.serviceType)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        request.setValue("Reel", forHTTPHeaderField: "User-Agent")
        var data = Data()
        var status = 0
        do {
            let (bytes, response) = try await session.bytes(for: request)
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (300..<400).contains(status) { throw Failure.refused("it sent this Mac somewhere else") }
            // The request timeout is an idle timeout: a TV that sends one byte every few seconds never trips it. The whole answer has a limit of its own.
            let deadline = Date().addingTimeInterval(requestTimeout * 2)
            for try await byte in bytes {
                data.append(byte)
                if data.count > Self.maxResponseBytes { throw Failure.tooLarge }
                if Date() > deadline { throw Failure.timedOut }
            }
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw (error as NSError).code == NSURLErrorTimedOut ? Failure.timedOut : Failure.unreachable
        }
        let root = try Self.parseAnswer(data)
        if let fault = root.descendants(limit: 400).first(where: { $0.local == "fault" || $0.local == "upnperror" }) {
            let code = fault.descendants(limit: 50).first { $0.local == "errorcode" }?.trimmed ?? ""
            let text = fault.descendants(limit: 50).first { $0.local == "errordescription" }?.trimmed ?? ""
            throw Failure.refused(Self.cleaned(text.isEmpty ? (code.isEmpty ? "" : "error \(Self.cleaned(code))") : text))
        }
        guard (200..<300).contains(status) else { throw Failure.refused("status \(status)") }
        return root
    }
}

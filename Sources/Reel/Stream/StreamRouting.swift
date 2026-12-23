import Foundation

/// The small HTTP the stream server speaks, kept free of any socket so it can be tested (and fuzzed) on its own.
///
/// The server answers exactly one family of addresses, `/s/<token>/<name>`, where `<name>` is one of a handful of names Reel generates. There is
/// no file lookup anywhere: a request is matched against that list and nothing else, so a path such as `/s/<token>/../../etc/passwd` is not
/// "blocked", it simply is not in the list.
struct StreamRequest: Equatable {
    var method: String
    /// The path as sent, without the query.
    var path: String
    var headers: [String: String]
}

enum StreamRequestError: Error, Equatable {
    /// More than `maximumHeadBytes` arrived without the end of the request head.
    case tooLarge
    /// Not a request Reel understands (garbage, a method other than GET and HEAD, another HTTP version, a bare line feed...).
    case malformed
    case unsupportedMethod
}

enum StreamRequestParser {
    static let maximumHeadBytes = 8 * 1024
    static let maximumHeaders = 64

    enum Progress: Equatable {
        /// The end of the head has not arrived yet.
        case needMore
        case request(StreamRequest)
        case rejected(StreamRequestError)
    }

    /// Looks at the bytes received so far. Never crashes, whatever the bytes are.
    static func parse(_ data: Data) -> Progress {
        let terminator = Data([13, 10, 13, 10])
        guard let end = data.range(of: terminator) else {
            return data.count > maximumHeadBytes ? .rejected(.tooLarge) : .needMore
        }
        if end.upperBound > maximumHeadBytes { return .rejected(.tooLarge) }
        let head = data[data.startIndex..<end.lowerBound]
        // Header text is ASCII; anything else (or a NUL) is not a browser or a player talking.
        guard head.allSatisfy({ $0 >= 0x20 && $0 < 0x7F || $0 == 13 || $0 == 10 || $0 == 9 }) else { return .rejected(.malformed) }
        let text = String(decoding: head, as: UTF8.self)
        // Every line ends in CRLF; a bare line feed is how request-smuggling tricks start.
        if text.contains("\n") && text.replacingOccurrences(of: "\r\n", with: "").contains("\n") { return .rejected(.malformed) }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return .rejected(.malformed) }
        let parts = first.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { return .rejected(.malformed) }
        let method = String(parts[0])
        guard method == "GET" || method == "HEAD" else {
            return method.allSatisfy({ $0.isLetter && $0.isUppercase }) && !method.isEmpty ? .rejected(.unsupportedMethod) : .rejected(.malformed)
        }
        let target = String(parts[1])
        guard target.hasPrefix("/"), !target.hasPrefix("//") else { return .rejected(.malformed) }
        let path = String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard headers.count < maximumHeaders, let colon = line.firstIndex(of: ":"), colon != line.startIndex else { return .rejected(.malformed) }
            let name = line[line.startIndex..<colon].lowercased()
            guard !name.contains(" ") else { return .rejected(.malformed) }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return .request(StreamRequest(method: method, path: path, headers: headers))
    }
}

/// What an address stands for.
enum StreamRoute: Equatable {
    case page
    case playlist
    case initSegment
    case segment(Int)
}

enum StreamRouter {
    /// Names the stream publishes. `segN.m4s` with N a decimal number of at most nine digits.
    static func route(path: String, token: String) -> StreamRoute? {
        guard !token.isEmpty, path.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F && $0 != 0x5C && $0 != 0x25 }) else { return nil }   // no spaces, backslash or %
        guard path.hasPrefix("/s/") else { return nil }
        let rest = path.dropFirst(3)
        guard let slash = rest.firstIndex(of: "/"), constantTimeEquals(String(rest[rest.startIndex..<slash]), token) else { return nil }
        let name = String(rest[rest.index(after: slash)...])
        switch name {
        case "", "index.html": return .page
        case "index.m3u8": return .playlist
        case "init.mp4": return .initSegment
        default:
            guard name.hasPrefix("seg"), name.hasSuffix(".m4s") else { return nil }
            let digits = name.dropFirst(3).dropLast(4)
            guard !digits.isEmpty, digits.count <= 9, digits.allSatisfy({ $0 >= "0" && $0 <= "9" }), let number = Int(digits) else { return nil }
            return .segment(number)
        }
    }

    /// Equal strings, compared over their whole length whatever the first difference is.
    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var difference = UInt8(truncatingIfNeeded: x.count ^ y.count)
        difference |= UInt8(truncatingIfNeeded: (x.count ^ y.count) >> 8)
        for i in 0..<max(x.count, y.count) { difference |= (i < x.count ? x[i] : 0) ^ (i < y.count ? y[i] : 0) }
        return difference == 0
    }

    /// 128 random bits, URL-safe: the "unguessable" part of the address.
    static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess { for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) } }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// A finished answer, ready to send.
struct StreamResponse: Equatable {
    var status: Int
    var contentType: String
    var body: Data
    var headOnly = false

    var statusText: String {
        switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 431: "Request Header Fields Too Large"
        case 503: "Service Unavailable"
        default: "Error"
        }
    }

    /// Bytes on the wire. Responses are never cached (the playlist changes, and a stream is not a file to keep) and never framed by anything
    /// but Content-Length plus Connection: close.
    var wire: Data {
        var head = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\nAccess-Control-Allow-Origin: *\r\n"
        if status == 405 { head += "Allow: GET, HEAD\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        if !headOnly { data.append(body) }
        return data
    }

    static func plain(_ status: Int) -> StreamResponse { StreamResponse(status: status, contentType: "text/plain; charset=utf-8", body: Data()) }
}

import Darwin
import Foundation

/// SSDP, the "who is out there" half of UPnP: one M-SEARCH sent to the multicast group, answers read for a few seconds.
/// Only a standard M-SEARCH is ever sent, only when the owner has the Network browser open. Answers are bounded (4 KB
/// each, 64 devices, a hard time limit) and a device must describe itself from its own address.
enum SSDP {
    static let multicastAddress = "239.255.255.250"
    static let port: UInt16 = 1900
    static let mediaServerTarget = "urn:schemas-upnp-org:device:MediaServer:1"
    static let maxDatagram = 4096
    static let maxDevices = 64

    struct Response: Equatable {
        var location: URL
        var usn: String
        var server: String?
        var target: String?
    }

    static func searchRequest(target: String = mediaServerTarget, maxWait: Int = 2) -> Data {
        Data("M-SEARCH * HTTP/1.1\r\nHOST: \(multicastAddress):\(port)\r\nMAN: \"ssdp:discover\"\r\nMX: \(maxWait)\r\nST: \(target)\r\nUSER-AGENT: Reel\r\n\r\n".utf8)
    }

    /// Reads an answer (or an `ssdp:alive` announcement). `from` is the sender's address: the description must be served from there.
    static func parse(_ data: Data, from sender: String?) -> Response? {
        guard data.count <= maxDatagram, let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first, first.hasPrefix("HTTP/1.1 200") || first.hasPrefix("NOTIFY * HTTP/1.1") else { return nil }
        lines.removeFirst()
        var headers: [String: String] = [:]
        for line in lines.prefix(40) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let raw = headers["location"], raw.count <= 1024, let location = URL(string: raw), location.scheme?.lowercased() == "http", let host = location.host, !host.isEmpty else { return nil }
        // A device that points somewhere else is either broken or trying to make this Mac fetch from a third party.
        if let sender, host != sender { return nil }
        guard let usn = headers["usn"], !usn.isEmpty, usn.count <= 512 else { return nil }
        if let nts = headers["nts"], nts == "ssdp:byebye" { return nil }
        return Response(location: location, usn: usn, server: headers["server"].map { String($0.prefix(200)) }, target: headers["st"] ?? headers["nt"])
    }

    /// Sends one M-SEARCH to `address:port` and collects answers for `seconds` (never more than 8). `cancel` can end it early.
    static func search(target: String = mediaServerTarget, address: String = multicastAddress, port: UInt16 = SSDP.port, seconds: Double = 3, cancel: IOInterruptToken = IOInterruptToken()) -> [Response] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }
        var timeout = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var ttl: UInt8 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &destination.sin_addr) == 1 else { return [] }
        let request = searchRequest(target: target, maxWait: max(1, Int(seconds.rounded(.down)) - 1))
        let sent = request.withUnsafeBytes { bytes in
            withUnsafePointer(to: &destination) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes.baseAddress, request.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        guard sent == request.count else { return [] }
        var found: [String: Response] = [:]
        let deadline = Date().addingTimeInterval(min(max(seconds, 0.3), 8))
        var buffer = [UInt8](repeating: 0, count: maxDatagram + 1)
        while Date() < deadline, !cancel.isCancelled, found.count < maxDevices {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &length) } }
            if n <= 0 { continue }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &from.sin_addr, &text, socklen_t(text.count))
            if let response = parse(Data(buffer[0..<n]), from: String(cString: text)) { found[response.usn] = response }
        }
        return found.values.sorted { $0.usn < $1.usn }
    }
}

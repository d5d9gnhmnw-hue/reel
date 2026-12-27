import Darwin
import Foundation

/// Whether an address is one of a local network: only there may a connection without encryption go. The number itself is judged,
/// in the strict written forms; a name is never private, whatever it might resolve to.
enum PlexAddress {
    /// What a number and the name of an interface are written with. Anything else, a bracket or a zero byte for example, could end the number
    /// early and name another host behind it.
    private static let signs = Set("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.:%".utf8)

    static func isPrivate(_ text: String) -> Bool {
        guard text.utf8.allSatisfy(signs.contains) else { return false }
        var four = in_addr()
        if inet_pton(AF_INET, text, &four) == 1 {
            return isPrivateFour(withUnsafeBytes(of: &four) { Array($0) })
        }
        // (A link-local address may carry the name of its interface: "fe80::1%en0".)
        let parts = text.split(separator: "%", omittingEmptySubsequences: false)
        var six = in6_addr()
        guard inet_pton(AF_INET6, String(parts[0]), &six) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &six) { Array($0) }
        let linkLocal = bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80
        if parts.count > 1 { return linkLocal && parts.count == 2 && !parts[1].isEmpty && !parts[1].contains { ".:".contains($0) } }
        if linkLocal || bytes[0] & 0xFE == 0xFC { return true }
        if bytes == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1] { return true }
        // An address of the old kind written as one of the new ("::ffff:192.168.1.2").
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF { return isPrivateFour(Array(bytes[12...])) }
        return false
    }

    private static func isPrivateFour(_ b: [UInt8]) -> Bool {
        b[0] == 10 || b[0] == 127 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
    }

    /// The number a host is, or has in its name: "192-168-1-2.….plex.direct" (api.md 2.2). nil: a name that says none.
    static func number(in host: String) -> String? {
        func isNumber(_ text: String) -> Bool {
            var four = in_addr(), six = in6_addr()
            return inet_pton(AF_INET, text, &four) == 1 || inet_pton(AF_INET6, text, &six) == 1
        }
        let plain = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if isNumber(plain) { return plain }
        let label = plain.prefix { $0 != "." }
        return [".", ":"].map { label.replacingOccurrences(of: "-", with: $0) }.first(where: isNumber)
    }

    /// `http://address:port` of a private address, nil for every other.
    static func plainURL(address: String, port: Int) -> URL? {
        guard isPrivate(address), (1...65_535).contains(port) else { return nil }
        let host = address.contains(":") ? "[" + address.replacingOccurrences(of: "%", with: "%25") + "]" : address
        return URL(string: "http://\(host):\(port)")
    }
}

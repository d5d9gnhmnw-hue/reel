import Foundation
import NetFS

/// Mounting a file share (SMB, NFS or AFP) the owner picked in Browse Network, through the system's own NetFS. The system shows its sign-in sheet; Reel
/// never receives, keeps or logs a password. Nothing here is reachable from a playlist, a stream address or a reel:// link: only the Connect button calls it.
enum ShareURL {
    static let schemes: Set<String> = ["smb", "nfs", "afp"]
    static let maxLength = 2048

    enum Result: Equatable {
        /// The address to hand to the system: scheme, host, port and path only (any name or password in it is dropped).
        case ok(URL, strippedLogin: Bool)
        case refused(String)
    }

    static func validate(_ text: String) -> Result {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxLength else { return .refused("That address is empty or too long") }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0 == "\u{202E}" || $0 == "\\" }) else { return .refused("The address has characters a share address cannot have") }
        guard let parts = URLComponents(string: trimmed), let scheme = parts.scheme?.lowercased() else { return .refused("That is not a share address") }
        guard schemes.contains(scheme) else { return .refused("Only smb://, nfs:// and afp:// shares can be connected (not \(scheme)://)") }
        guard let rawHost = parts.host, case let host = (rawHost.hasPrefix("[") && rawHost.hasSuffix("]") ? String(rawHost.dropFirst().dropLast()) : rawHost), isPlausible(host: host) else { return .refused("The server name in that address is missing or not valid") }
        if let port = parts.port, !(1...65535).contains(port) { return .refused("The port in that address is not valid") }
        if parts.queryItems?.isEmpty == false || parts.fragment != nil { return .refused("A share address has no query or fragment") }
        let path = parts.percentEncodedPath
        // A path that climbs out of the share, or hides an encoded slash or control character, is refused rather than interpreted.
        let decoded = path.removingPercentEncoding ?? ""
        if path.removingPercentEncoding == nil || decoded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) || decoded.split(separator: "/").contains("..") || path.lowercased().contains("%2f") || path.lowercased().contains("%5c") {
            return .refused("The share path in that address is not valid")
        }
        var clean = URLComponents()
        clean.scheme = scheme
        clean.host = host.contains(":") ? "[\(host)]" : host       // an IPv6 address keeps its brackets, or the port would be read as part of it
        clean.port = parts.port
        clean.percentEncodedPath = path.isEmpty ? "/" : path
        guard let url = clean.url else { return .refused("That is not a share address") }
        return .ok(url, strippedLogin: parts.user != nil || parts.password != nil)
    }

    /// Letters, digits, dots, hyphens and underscores, or a bracketed IPv6 address; at most 253 characters.
    static func isPlausible(host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253 else { return false }
        if host.contains(":") {
            // A link-local address may name its interface ("fe80::1%en0"); nothing else may carry a "%".
            let parts = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 {
                let zone = parts[1]
                guard parts[0].lowercased().hasPrefix("fe80:"), !zone.isEmpty, zone.count <= 16, zone.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return false }
            }
            return parts[0].allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
        }
        return host.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "." || $0 == "-" || $0 == "_" } && !host.hasPrefix(".") && !host.hasPrefix("-")
    }

    /// What may be shown or logged for an address: no login, only scheme, host and path.
    static func display(_ url: URL) -> String {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        c?.user = nil; c?.password = nil; c?.query = nil; c?.fragment = nil
        return c?.string ?? "\(url.scheme ?? "")://\(url.host ?? "")"
    }
}

/// How a mount ended, in words for the Browse Network message line.
enum ShareMountOutcome: Equatable {
    case mounted([URL])
    case cancelled
    case failed(String)

    static func from(status: Int32, mountpoints: [String]) -> ShareMountOutcome {
        if status == 0 || status == EEXIST {
            // Only full paths count: an empty or relative one would mean the folder Reel happens to be running in.
            let urls = mountpoints.filter { $0.hasPrefix("/") && !$0.contains("\u{0}") }.map { URL(fileURLWithPath: $0) }
            return urls.isEmpty ? .failed("The share mounted but gave no folder to browse") : .mounted(urls)
        }
        switch status {
        case ECANCELED, -128: return .cancelled
        case ETIMEDOUT: return .failed("The server did not answer in time")
        case EAUTH, EACCES, EPERM: return .failed("The server did not accept the sign-in")
        case ENOENT: return .failed("The server has no share with that name")
        case EHOSTUNREACH, ENETUNREACH, ECONNREFUSED, EHOSTDOWN: return .failed("The server cannot be reached")
        default: return .failed("The share could not be mounted (system error \(status))")
        }
    }
}

/// The thing that really mounts; replaced in tests so no network and no sign-in sheet is involved.
protocol ShareMounter: AnyObject {
    func mount(_ url: URL, completion: @escaping @Sendable (ShareMountOutcome) -> Void)
    func cancel()
}

final class NetFSShareMounter: ShareMounter, @unchecked Sendable {
    private let lock = NSLock()
    private var request: AsyncRequestID?

    func mount(_ url: URL, completion: @escaping @Sendable (ShareMountOutcome) -> Void) {
        // No user, no password, no "no UI" option: the system asks for the sign-in itself, in its own sheet, when the server wants one.
        var id: AsyncRequestID?
        let status = NetFSMountURLAsync(url as CFURL, nil, nil, nil, nil, nil, &id, DispatchQueue.global(qos: .userInitiated)) { status, _, mountpoints in
            let paths = (mountpoints as? [String]) ?? []
            completion(ShareMountOutcome.from(status: status, mountpoints: paths))
        }
        lock.lock(); request = id; lock.unlock()
        if status != 0 { completion(ShareMountOutcome.from(status: status, mountpoints: [])) }
    }

    func cancel() {
        lock.lock(); let id = request; request = nil; lock.unlock()
        if let id { _ = NetFSMountURLCancel(id) }
    }
}

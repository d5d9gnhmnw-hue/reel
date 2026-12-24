import Foundation

/// A DLNA / UPnP MediaRenderer (a TV, a receiver, a speaker with a network player) found by SSDP.
struct DLNARenderer: Identifiable, Equatable, Sendable {
    var id: String { location.absoluteString }
    var name: String
    var model: String?
    var location: URL
    var controlURL: URL

    static let target = "urn:schemas-upnp-org:device:MediaRenderer:1"

    /// Reads a device description: the AVTransport control address, which must be on the device's own host.
    static func parse(_ data: Data, location: URL) -> DLNARenderer? {
        guard data.count <= 262_144, let root = try? BoundedXML.parse(data, limits: .init(maxBytes: 262_144)), let device = root.child("device") else { return nil }
        let lower = String(decoding: data.prefix(262_144), as: UTF8.self).lowercased()
        if lower.contains("<!entity") { return nil }   // belt and braces: BoundedXML already refuses a declaration anywhere in the document
        let base = root.child("urlbase")?.trimmed.nonEmpty.flatMap { URL(string: $0) } ?? location
        for service in device.descendants().filter({ $0.local == "service" }) {
            guard let type = service.child("servicetype")?.trimmed, type.contains("AVTransport"), let path = service.child("controlurl")?.trimmed,
                  let url = URL(string: path, relativeTo: base)?.absoluteURL, ContentDirectory.sameHost(url, location) else { continue }
            return DLNARenderer(name: clean(device.child("friendlyname")?.trimmed.nonEmpty ?? "TV"), model: device.child("modelname")?.trimmed.nonEmpty.map(clean), location: location, controlURL: url)
        }
        return nil
    }

    private static func clean(_ s: String) -> String { String(s.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f }.map(Character.init).prefix(100)) }

    /// One M-SEARCH (only when the owner opened the DLNA part of the sheet), then each answer's description is read (small, bounded).
    static func discover(address: String = SSDP.multicastAddress, port: UInt16 = SSDP.port, seconds: Double = 3,
                         fetch: @escaping @Sendable (URL) async throws -> Data = { try await StreamResolver.fetch($0, maxBytes: 262_144, timeout: 5, staysOnHost: true) }) async -> [DLNARenderer] {
        let answers = await Task.detached(priority: .userInitiated) { SSDP.search(target: target, address: address, port: port, seconds: seconds) }.value
        // Side by side: a device that answers the search and not the request holds up nobody else.
        var found: [DLNARenderer] = []
        await withTaskGroup(of: DLNARenderer?.self) { group in
            for answer in answers.prefix(SSDP.maxDevices) {
                group.addTask {
                    guard let data = try? await fetch(answer.location) else { return nil }
                    return parse(data, location: answer.location)
                }
            }
            for await device in group {
                if let device, !found.contains(where: { $0.id == device.id }) { found.append(device) }
            }
        }
        return found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

private extension String { var nonEmpty: String? { isEmpty ? nil : self } }

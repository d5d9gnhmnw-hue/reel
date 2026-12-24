import Foundation

/// UPnP/DLNA MediaServer: reading its device description, asking its ContentDirectory service for the folders and items
/// in a folder (SOAP Browse), and turning the DIDL-Lite answer into entries. All XML goes through `BoundedXML`.
enum ContentDirectory {
    struct Device: Equatable, Identifiable {
        var id: String { location.absoluteString }
        var name: String
        var manufacturer: String?
        var model: String?
        var location: URL
        var controlURL: URL
        var iconURL: URL?
    }

    struct Entry: Equatable, Identifiable {
        enum Kind: Equatable { case folder, video, audio, image, other }
        var id: String
        var title: String
        var kind: Kind
        var childCount: Int?
        var url: URL?            // playable address (items only)
        var duration: Double?
        var bytes: Int64?
        var artwork: URL?
    }

    struct Page: Equatable {
        var entries: [Entry]
        var returned: Int
        var total: Int
    }

    static let serviceType = "urn:schemas-upnp-org:service:ContentDirectory:1"
    static let pageSize = 100
    static let maxPages = 20

    // MARK: Device description

    static func device(from data: Data, location: URL) -> Device? {
        guard let root = try? BoundedXML.parse(data, limits: .init(maxBytes: 262_144)), let device = root.child("device") else { return nil }
        let base = root.child("urlbase")?.trimmed.nilIfEmpty.flatMap { URL(string: $0) } ?? location
        var control: URL?
        for service in device.descendants().filter({ $0.local == "service" }) {
            guard let type = service.child("servicetype")?.trimmed, type.contains("ContentDirectory"), let path = service.child("controlurl")?.trimmed,
                  let url = URL(string: path, relativeTo: base)?.absoluteURL else { continue }
            control = url
            break
        }
        // The service must be on the device that answered; a description cannot send this Mac's requests elsewhere.
        guard let control, sameHost(control, location) else { return nil }
        let icon = device.descendants().first { $0.local == "icon" && $0.child("url") != nil }
            .flatMap { URL(string: $0.child("url")!.trimmed, relativeTo: base)?.absoluteURL }
            .flatMap { sameHost($0, location) ? $0 : nil }
        return Device(name: String((device.child("friendlyname")?.trimmed.nilIfEmpty ?? "Media server").prefix(100)),
                      manufacturer: device.child("manufacturer")?.trimmed.nilIfEmpty.map { String($0.prefix(100)) },
                      model: device.child("modelname")?.trimmed.nilIfEmpty.map { String($0.prefix(100)) },
                      location: location, controlURL: control, iconURL: icon)
    }

    static func sameHost(_ a: URL, _ b: URL) -> Bool {
        guard let x = a.host?.lowercased(), let y = b.host?.lowercased() else { return false }
        return x == y && a.scheme?.lowercased() == "http"
    }

    // MARK: Browse

    static func browseBody(objectID: String, start: Int, count: Int) -> Data {
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;") }
        return Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:Browse xmlns:u="\(serviceType)"><ObjectID>\(esc(objectID))</ObjectID><BrowseFlag>BrowseDirectChildren</BrowseFlag><Filter>*</Filter><StartingIndex>\(start)</StartingIndex><RequestedCount>\(count)</RequestedCount><SortCriteria></SortCriteria></u:Browse></s:Body></s:Envelope>
        """.utf8)
    }

    /// The server's answer to Browse: the DIDL-Lite document inside `Result` becomes entries.
    static func parseBrowse(_ data: Data, device: URL) -> Page? {
        // The whole page of items is one text in the envelope.
        guard let envelope = try? BoundedXML.parse(data, limits: .init(maxBytes: 2_097_152, maxNodes: 40_000, maxTextPerNode: 1_572_864)),
              let response = envelope.descendants().first(where: { $0.local == "browseresponse" }),
              let result = response.child("result") else { return nil }
        let returned = response.child("numberreturned")?.trimmed.toInt ?? 0
        let total = response.child("totalmatches")?.trimmed.toInt ?? returned
        guard let didl = try? BoundedXML.parse(Data(result.text.utf8), limits: .init(maxBytes: 1_572_864, maxNodes: 30_000)) else { return nil }
        var entries: [Entry] = []
        for node in didl.children.prefix(500) {
            let id = node.attribute("id") ?? ""
            guard !id.isEmpty, id.count <= 512 else { continue }
            let title = String((node.child("title")?.trimmed ?? "Untitled").prefix(200))
            let artwork = node.child("albumarturi")?.trimmed.nilIfEmpty.flatMap { URL(string: $0, relativeTo: device)?.absoluteURL }.flatMap { sameHost($0, device) ? $0 : nil }
            switch node.local {
            case "container":
                entries.append(Entry(id: id, title: title, kind: .folder, childCount: node.attribute("childCount").flatMap { Int($0) }, url: nil, duration: nil, bytes: nil, artwork: artwork))
            case "item":
                let upnpClass = node.child("class")?.trimmed.lowercased() ?? ""
                let kind: Entry.Kind = upnpClass.contains("videoitem") ? .video : upnpClass.contains("audioitem") ? .audio : upnpClass.contains("imageitem") ? .image : .other
                guard let resource = bestResource(in: node, device: device) else { continue }
                entries.append(Entry(id: id, title: title, kind: kind, childCount: nil, url: resource.url, duration: resource.duration, bytes: resource.bytes, artwork: artwork))
            default: continue
            }
        }
        return Page(entries: entries, returned: returned, total: total)
    }

    /// The first `res` that is plain HTTP on the device itself, preferring the one that is not a transcode of another.
    private static func bestResource(in item: XMLNode, device: URL) -> (url: URL, duration: Double?, bytes: Int64?)? {
        for res in item.all("res") {
            guard let url = URL(string: res.trimmed), sameHost(url, device) else { continue }
            let info = res.attribute("protocolInfo")?.lowercased() ?? ""
            if !info.isEmpty, !info.hasPrefix("http-get") { continue }
            return (url, res.attribute("duration").flatMap(duration(from:)), res.attribute("size").flatMap { Int64($0) })
        }
        return nil
    }

    /// "H:MM:SS", "H:MM:SS.mmm" or "H:MM:SS.F0/F1".
    static func duration(from text: String) -> Double? {
        let parts = text.split(separator: ":")
        guard parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), h >= 0, m >= 0, m < 60 else { return nil }
        let secondsText = parts[2].split(separator: "/").first.map(String.init) ?? String(parts[2])
        guard let s = Double(secondsText), s >= 0, s < 61 else { return nil }
        let total = h * 3600 + m * 60 + s
        return total.isFinite && total < 3600 * 100 ? total : nil
    }

    // MARK: Client

    static func describe(_ response: SSDP.Response) async throws -> Device {
        let data = try await StreamResolver.fetch(response.location, maxBytes: 262_144, timeout: 5, staysOnHost: true)
        guard let device = device(from: data, location: response.location) else { throw StreamResolver.Failure.notAllowed("This device does not offer a media library") }
        return device
    }

    /// One folder, all its pages (bounded).
    static func browse(_ device: Device, objectID: String = "0") async throws -> [Entry] {
        var all: [Entry] = []
        var start = 0
        var totalUnknown = false
        for _ in 0..<maxPages {
            try Task.checkCancellation()
            let page: Page
            do {
                let data = try await StreamResolver.fetch(device.controlURL, maxBytes: 2_097_152, timeout: 8,
                                                          extraHeaders: ["SOAPACTION": "\"\(serviceType)#Browse\"", "Content-Type": "text/xml; charset=\"utf-8\""],
                                                          method: "POST", body: browseBody(objectID: objectID, start: start, count: pageSize), staysOnHost: true)
                guard let parsed = parseBrowse(data, device: device.location) else { throw StreamResolver.Failure.notAllowed("The server's answer could not be read") }
                page = parsed
            } catch {
                try Task.checkCancellation()   // a canceled request comes back as a network failure
                // With no total, the question may have been past the end, and some servers answer that with an error.
                if totalUnknown { break }
                throw error
            }
            all += page.entries
            start += max(page.returned, 0)
            if page.returned == 0 || (page.total > 0 && start >= page.total) { break }
            totalUnknown = page.total <= 0   // 0: the server does not know
        }
        return all
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
    var toInt: Int? { Int(self) }
}

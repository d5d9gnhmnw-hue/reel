import AppKit
import Foundation
import Network
import Observation

/// What File ▸ Open Other ▸ Browse Network… shows: media servers (UPnP/DLNA), other servers announced with Bonjour, and the network
/// shares already mounted in Finder. Nothing here runs until the owner opens the window and agrees on the first use.
@MainActor
@Observable
final class NetworkBrowserModel {
    struct Service: Identifiable, Equatable {
        enum Kind: String { case smb, nfs, afp, webdav, rtsp, ftp
            var label: String {
                switch self {
                case .smb: "Windows file sharing (SMB)"
                case .nfs: "NFS share"
                case .afp: "Apple file sharing"
                case .webdav: "WebDAV"
                case .rtsp: "RTSP stream server"
                case .ftp: "FTP server"
                }
            }
            /// Shares are connected in Finder (Reel has no file-sharing client of its own); streams play directly.
            var playsDirectly: Bool { self == .rtsp }
            var symbol: String { self == .rtsp ? "video.bubble" : "externaldrive.connected.to.line.below" }
            var scheme: String { rawValue == "afp" ? "afp" : rawValue == "webdav" ? "http" : rawValue }
        }
        var id: String { "\(kind.rawValue):\(name)" }
        var name: String
        var kind: Kind
        var endpoint: NWEndpoint
        static func == (a: Service, b: Service) -> Bool { a.id == b.id }
    }

    struct Volume: Identifiable, Equatable {
        var id: URL { url }
        var url: URL
        var name: String
    }

    struct Row: Identifiable, Equatable {
        enum Kind: Equatable { case folder, playable, other }
        var id: String
        var title: String
        var caption: String
        var symbol: String
        var kind: Kind
        var url: URL?
        var artwork: URL?
        var duration: Double?
    }

    /// Where the window is: the top (three lists) or inside a server or a volume.
    enum Place: Equatable {
        case top
        case device(ContentDirectory.Device)
        case folder(device: ContentDirectory.Device, id: String, title: String)
        case volume(URL, title: String)
    }

    private(set) var servers: [ContentDirectory.Device] = []
    private(set) var services: [Service] = []
    private(set) var volumes: [Volume] = []
    /// The volumes have answered once: before that nobody knows whether there are any.
    private(set) var hasListedVolumes = false
    private(set) var rows: [Row] = []
    private(set) var path: [Place] = [.top]
    private(set) var isSearching = false
    private(set) var isLoading = false
    private(set) var message: String?
    var explained: Bool { didSet { StateIsolation.defaults.set(explained, forKey: "networkBrowserExplained") } }

    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var interrupt = IOInterruptToken()
    @ObservationIgnored private var bonjour: [NWBrowser] = []
    @ObservationIgnored private var started = false
    /// How media servers are found: one SSDP search on the network. A seam for the tests and the captures, which use a local stub.
    @ObservationIgnored var discover: (IOInterruptToken) async -> [ContentDirectory.Device] = NetworkBrowserModel.discoverOnNetwork
    @ObservationIgnored var usesBonjour = true
    @ObservationIgnored var mounter: ShareMounter = NetFSShareMounter()
    private(set) var isMounting = false
    /// The mounted network shares. A seam for the tests.
    @ObservationIgnored var listVolumes: @Sendable () -> [Volume] = { NetworkBrowserModel.mountedShares() }
    @ObservationIgnored private var volumeRound = 0
    @ObservationIgnored private var mountRound = 0

    nonisolated static func discoverOnNetwork(_ token: IOInterruptToken) async -> [ContentDirectory.Device] {
        let found = await Task.detached { SSDP.search(seconds: 3, cancel: token) }.value
        var devices: [ContentDirectory.Device] = []
        await withTaskGroup(of: ContentDirectory.Device?.self) { group in
            for response in found { group.addTask { try? await ContentDirectory.describe(response) } }
            for await device in group { if let device { devices.append(device) } }
        }
        return devices
    }

    /// Captures and tests: other servers without listening to Bonjour.
    func showServices(_ list: [Service]) { services = list }

    /// Only what Reel can do something with: WebDAV and FTP servers are not listed, Connect takes SMB, NFS and AFP shares.
    static let bonjourTypes: [(type: String, kind: Service.Kind)] = [("_smb._tcp", .smb), ("_nfs._tcp", .nfs), ("_afpovertcp._tcp", .afp), ("_rtsp._tcp", .rtsp)]

    init() { explained = StateIsolation.defaults.object(forKey: "networkBrowserExplained") as? Bool ?? false }

    var place: Place { path.last ?? .top }
    var isTop: Bool { place == .top }

    var title: String {
        switch place {
        case .top: "Network"
        case .device(let d): d.name
        case .folder(_, _, let t): t
        case .volume(_, let t): t
        }
    }

    var playableRows: [Row] { rows.filter { $0.kind == .playable } }
    func setRowsForTests(_ list: [Row]) { rows = list }

    // MARK: Searching

    /// Starts the search: one SSDP M-SEARCH, Bonjour browsing for the listed types, and a look at the mounted volumes.
    func start() {
        guard explained, !started else { return }
        started = true
        refreshVolumes()
        if usesBonjour { startBonjour() }
        search()
    }

    /// macOS asks about the local network only once and never says that the answer was no, so the way back is named here.
    static let nothingFound = "Nothing found yet; Search Again tries once more. If Reel is off in System Settings ▸ Privacy & Security ▸ Local Network, turn it on there."

    func search() {
        searchTask?.cancel()
        interrupt.cancel()
        interrupt = IOInterruptToken()
        let token = interrupt
        isSearching = true
        message = nil
        searchTask = Task { [weak self] in
            let devices = await self?.discover(token) ?? []
            guard !Task.isCancelled, let self else { return }
            self.servers = devices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            self.isSearching = false
            if self.servers.isEmpty && self.services.isEmpty && self.volumes.isEmpty { self.message = Self.nothingFound }
        }
    }

    private func startBonjour() {
        for entry in Self.bonjourTypes {
            let browser = NWBrowser(for: .bonjour(type: entry.type, domain: nil), using: .tcp)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let found = results.prefix(40).compactMap { result -> Service? in
                    guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                    return Service(name: String(name.prefix(100)), kind: entry.kind, endpoint: result.endpoint)
                }
                Task { @MainActor in self?.setServices(found, kind: entry.kind) }
            }
            browser.start(queue: .main)
            bonjour.append(browser)
        }
    }

    private func setServices(_ found: [Service], kind: Service.Kind) {
        services = (services.filter { $0.kind != kind } + found).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func stop() {
        searchTask?.cancel(); loadTask?.cancel(); interrupt.cancel()
        bonjour.forEach { $0.cancel() }
        bonjour = []
        started = false
        isSearching = false
        isLoading = false
    }

    /// Lists the shares in the background: the system asks each volume itself, and one whose server sleeps or is gone takes long. The last list
    /// stays until the new one is there; `then` runs when it is.
    func refreshVolumes(then: (@MainActor ([Volume]) -> Void)? = nil) {
        volumeRound += 1
        let round = volumeRound, list = listVolumes
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = list()
            Task { @MainActor in
                guard let self else { return }
                if round == self.volumeRound {   // a newer question has its own answer
                    self.volumes = found
                    self.hasListedVolumes = true
                    if !found.isEmpty, self.message == Self.nothingFound { self.message = nil }
                }
                then?(found)
            }
        }
    }

    nonisolated static func mountedShares() -> [Volume] {
        let keys: [URLResourceKey] = [.volumeIsLocalKey, .volumeNameKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.volumeIsLocal == false else { return nil }
            return Volume(url: url, name: values.volumeName ?? url.lastPathComponent)
        }
    }

    // MARK: Moving around

    func enter(device: ContentDirectory.Device) { push(.device(device)) }
    func enter(volume: Volume) { push(.volume(volume.url, title: volume.name)) }

    func enter(row: Row) {
        switch place {
        case .device(let d), .folder(let d, _, _): push(.folder(device: d, id: row.id, title: row.title))
        case .volume: if let url = row.url { push(.volume(url, title: row.title)) }
        case .top: break
        }
    }

    func back() {
        guard path.count > 1 else { return }
        path.removeLast()
        load()
    }

    private func push(_ place: Place) {
        path.append(place)
        load()
    }

    func reload() { if isTop { search(); refreshVolumes() } else { load() } }

    private func load() {
        loadTask?.cancel()
        rows = []
        message = nil
        switch place {
        case .top:
            isLoading = false
        case .device(let d):
            loadDevice(d, objectID: "0")
        case .folder(let d, let id, _):
            loadDevice(d, objectID: id)
        case .volume(let url, _):
            isLoading = true
            loadTask = Task { [weak self] in
                let listing = await Self.listFolder(url)
                guard !Task.isCancelled, let self else { return }
                self.isLoading = false
                if let listing { self.rows = listing; if listing.isEmpty { self.message = "No folders or media files here." } } else { self.message = "The share did not answer in time." }
            }
        }
    }

    private func loadDevice(_ device: ContentDirectory.Device, objectID: String) {
        isLoading = true
        loadTask = Task { [weak self] in
            do {
                let entries = try await ContentDirectory.browse(device, objectID: objectID)
                guard !Task.isCancelled, let self else { return }
                self.rows = entries.compactMap(Self.row(for:))
                if self.rows.isEmpty { self.message = "This folder has no videos, music or folders." }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.message = error.localizedDescription
            }
            self?.isLoading = false
        }
    }

    static func row(for entry: ContentDirectory.Entry) -> Row? {
        switch entry.kind {
        case .folder:
            return Row(id: entry.id, title: entry.title, caption: entry.childCount.map { "\($0) item\($0 == 1 ? "" : "s")" } ?? "Folder", symbol: "folder", kind: .folder, url: nil, artwork: entry.artwork, duration: nil)
        case .video, .audio:
            guard let url = entry.url else { return nil }
            return Row(id: entry.id, title: entry.title, caption: entry.kind == .video ? "Video" : "Music", symbol: entry.kind == .video ? "film" : "music.note", kind: .playable, url: url, artwork: entry.artwork, duration: entry.duration)
        default:
            return nil
        }
    }

    /// A folder on a mounted share, off the main thread, giving up after `limit` (a share that went away can block a listing for minutes,
    /// and nothing can stop it: it is left to run on its own thread). A folder already being listed is not listed a second time.
    nonisolated static func listFolder(_ url: URL, limit: Double = 10, read: @escaping @Sendable (URL) -> [Row] = { readFolder($0) }) async -> [Row]? {
        await withCheckedContinuation { continuation in
            let once = OnceBox()
            let finish: @Sendable ([Row]?) -> Void = { rows in if once.take() { continuation.resume(returning: rows) } }
            DispatchQueue.global().asyncAfter(deadline: .now() + limit) { finish(nil) }
            FolderListings.shared.list(url, read: read, finish: finish)
        }
    }

    nonisolated static func readFolder(_ url: URL) -> [Row] {
        let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        return items.compactMap { item -> Row? in
            let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            if isDirectory { return Row(id: item.path, title: item.lastPathComponent, caption: "Folder", symbol: "folder", kind: .folder, url: item, artwork: nil, duration: nil) }
            guard MediaTypes.isMedia(item) else { return nil }
            let audio = MediaTypes.audio.contains(item.pathExtension.lowercased())
            return Row(id: item.path, title: item.deletingPathExtension().lastPathComponent, caption: audio ? "Music" : "Video", symbol: audio ? "music.note" : "film", kind: .playable, url: item, artwork: nil, duration: nil)
        }
        .sorted { ($0.kind == .folder ? 0 : 1, $0.title.lowercased()) < ($1.kind == .folder ? 0 : 1, $1.title.lowercased()) }
    }

    /// The listings under way, by folder: whoever asks for one that is running waits for that one.
    final class FolderListings: @unchecked Sendable {
        static let shared = FolderListings()
        private let lock = NSLock()
        private var waiting: [String: [@Sendable ([Row]?) -> Void]] = [:]

        func list(_ url: URL, read: @escaping @Sendable (URL) -> [Row], finish: @escaping @Sendable ([Row]?) -> Void) {
            let key = url.path
            lock.lock()
            if waiting[key] != nil {
                waiting[key]?.append(finish)
                lock.unlock()
                return
            }
            waiting[key] = [finish]
            lock.unlock()
            DispatchQueue.global(qos: .userInitiated).async {
                let rows = read(url)
                self.lock.lock()
                let all = self.waiting.removeValue(forKey: key) ?? []
                self.lock.unlock()
                all.forEach { $0(rows) }
            }
        }
    }

    // MARK: Playing

    func play(_ row: Row) {
        guard let url = row.url else { return }
        if url.isFileURL { WindowManager.shared.open([url]) } else { WindowManager.shared.openStreams([url]) }
    }

    /// Where Play Folder sends its files. Replaced in tests.
    @ObservationIgnored var openFiles: ([URL]) -> Void = { WindowManager.shared.open($0) }
    @ObservationIgnored var openList: ([URL], URL) -> Void = { WindowManager.shared.openStreams($0, startingAt: $1) }

    /// Queues every playable item in this folder (in order) and starts with `first` (or the first one).
    func playFolder(startingAt first: Row? = nil) {
        let all = playableRows.compactMap(\.url)
        guard !all.isEmpty else { return }
        let start = first?.url ?? all[0]
        if all.count == 1, start.isFileURL { openFiles(all) } else { openList(all, start) }
    }

    func connect(_ service: Service) {
        message = "Connecting to \(service.name)…"
        Task { [weak self] in
            guard let (host, port) = await Self.resolve(service.endpoint) else { self?.message = "\(service.name) did not answer."; return }
            let isDefaultPort = [445, 548, 2049, 80, 21, 554].contains(Int(port))
            guard let url = Self.serviceURL(kind: service.kind, host: host, port: isDefaultPort && service.kind != .rtsp ? nil : Int(port)) else {
                self?.message = "\(service.name) answered from an address Reel cannot use."
                return
            }
            if service.kind.playsDirectly {
                WindowManager.shared.openStreams([url])
                self?.message = nil
            } else {
                self?.mountShare(url, name: service.name)
            }
        }
    }

    /// Mounts a share with the system's NetFS (its own sign-in sheet asks for a name and password; Reel never sees them), then shows its folders.
    /// Called only from the Connect button of a share the owner picked: never from a playlist, a stream address or a reel:// link.
    func mountShare(_ address: URL, name: String) {
        guard case .ok(let url, _) = ShareURL.validate(address.absoluteString) else { message = "\(name) has an address Reel will not connect to."; return }
        guard !isMounting else { return }
        isMounting = true
        message = "Connecting to \(name)… The system asks for a sign-in if the server wants one."
        mounter.mount(url) { [weak self] outcome in
            Task { @MainActor in self?.mountFinished(outcome, name: name) }
        }
    }

    func cancelMount() { mounter.cancel(); mountRound += 1; isMounting = false; message = nil }

    func mountFinished(_ outcome: ShareMountOutcome, name: String) {
        if case .mounted(let urls) = outcome, let first = urls.first {
            // Connecting lasts until the list with the share's name is there.
            let round = mountRound
            let show: @MainActor ([Volume]) -> Void = { [weak self] shares in
                guard let self, round == self.mountRound else { return }
                self.mountRound += 1
                self.isMounting = false
                self.message = nil
                self.push(.volume(first, title: shares.first { $0.url.standardizedFileURL == first.standardizedFileURL }?.name ?? name))
            }
            refreshVolumes(then: show)
            // Another share that does not answer must not keep this one: then it opens under the name it was found by.
            Task { try? await Task.sleep(for: .seconds(2)); show([]) }
            return
        }
        isMounting = false
        refreshVolumes()
        switch outcome {
        case .mounted:
            message = nil
        case .cancelled:
            message = "Sign-in to \(name) was canceled."
        case .failed(let why):
            message = "\(name): \(why)."
        }
    }

    /// The host text of a resolved endpoint. A link-local IPv6 address keeps its interface zone ("fe80::1%en0"): without it the address goes nowhere.
    /// An IPv4 address loses it: an address with one is refused.
    nonisolated static func serviceHost(fromDescription text: String) -> String {
        text.contains(":") ? text : String(text.split(separator: "%").first ?? "")
    }

    /// The address for a service found by Bonjour. An IPv6 host goes in brackets (a bare "fd00::1" is not an address at all).
    nonisolated static func serviceURL(kind: Service.Kind, host: String, port: Int?) -> URL? {
        var components = URLComponents()
        components.scheme = kind.scheme
        components.host = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        components.port = port
        components.path = "/"
        return components.url
    }

    /// The address a Bonjour service name stands for, found with one TCP connection the owner asked for (5 s limit).
    nonisolated static func resolve(_ endpoint: NWEndpoint) async -> (String, UInt16)? {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(to: endpoint, using: .tcp)
            let once = OnceBox()
            let finish: @Sendable ((String, UInt16)?) -> Void = { value in
                if once.take() { connection.cancel(); continuation.resume(returning: value) }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                        finish((serviceHost(fromDescription: "\(host)"), port.rawValue))
                    } else { finish(nil) }
                case .failed, .cancelled: finish(nil)
                default: break
                }
            }
            connection.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { finish(nil) }
        }
    }

    final class OnceBox: @unchecked Sendable {
        private let lock = NSLock(); private var done = false
        func take() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }
}

@MainActor
extension WindowManager {
    /// Opens network addresses from the browser or a feed: one address in the reusable window, several as one playlist.
    func openStreams(_ urls: [URL], startingAt first: URL? = nil) {
        guard let start = first ?? urls.first else { return }
        let model = windowForOpening()
        let clean = urls.map { NetworkLogin.adopt($0) }
        if clean.count > 1 { model.open(NetworkLogin.adopt(start), playlist: .explicit(clean)) } else { model.openNetworkStream(clean[0]) }
    }
}

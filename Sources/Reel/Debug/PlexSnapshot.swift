import AppKit
import SwiftUI

#if DEBUG
/// An invented account: it signs in when told to, and asks nobody.
final class PlexFakeAccount: PlexHouseAccount, @unchecked Sendable {
    private let lock = NSLock()
    private var kept = PlexSignInState.signedIn
    private var list: [PlexServerInfo] = [PlexSample.server]
    private var trouble: PlexError?
    private var allowed: [PlexServerKey] = []
    private var out = 0
    private var looks = 0
    /// The sign-in waits in the "browser" until this is true.
    private var claimed = false

    var signInState: PlexSignInState { get { lock.withLock { kept } } set { lock.withLock { kept = newValue } } }
    var serverList: [PlexServerInfo] { get { lock.withLock { list } } set { lock.withLock { list = newValue } } }
    /// What `servers` and `signIn` throw.
    var failure: PlexError? { get { lock.withLock { trouble } } set { lock.withLock { trouble = newValue } } }
    var unencrypted: [PlexServerKey] { lock.withLock { allowed } }
    var signOuts: Int { lock.withLock { out } }
    /// How often the Keychain would have been asked.
    var statesAsked: Int { lock.withLock { looks } }
    func claim() { lock.withLock { claimed = true } }

    static let page = URL(string: "https://app.plex.tv/auth#?clientID=stand-in-client&code=stand-in-code-0001&context%5Bdevice%5D%5Bproduct%5D=Reel")!

    func state() async -> PlexSignInState { lock.withLock { looks += 1; return kept } }
    func beginSignIn() async throws(PlexError) -> PlexPin { PlexPin(id: 1, code: "stand-in-code-0001", page: Self.page) }
    func check(_ pin: PlexPin) async throws(PlexError) -> Bool { lock.withLock { claimed } }
    func servers() async throws(PlexError) -> [PlexServerInfo] {
        if let failure { throw failure }
        return serverList
    }
    func signOut() async { lock.withLock { out += 1; kept = .signedOut } }

    func signIn(open: @Sendable (URL) async -> Void) async throws(PlexError) {
        await open(Self.page)
        while !lock.withLock({ claimed }) {
            if let failure { throw failure }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { throw .canceled }
        }
        signInState = .signedIn
    }

    func allowUnencrypted(_ server: PlexServerKey) async { lock.withLock { allowed.append(server) } }
}

/// What the invented server says: fails with `failure` while one is set.
final class PlexFakeQueries: PlexQuerying, @unchecked Sendable {
    private let lock = NSLock()
    private var trouble: PlexError?
    private var asked = 0
    let answers: PlexSampleQueries

    init(films: Int) { answers = PlexSampleQueries(films: films) }

    var failure: PlexError? { get { lock.withLock { trouble } } set { lock.withLock { trouble = newValue } } }
    var librariesAsked: Int { lock.withLock { asked } }

    private func check() throws(PlexError) { if let failure { throw failure } }

    func libraries() async throws(PlexError) -> [PlexLibrary] { lock.withLock { asked += 1 }; try check(); return try await answers.libraries() }
    func started(limit: Int) async throws(PlexError) -> [PlexDetails] { try check(); return try await answers.started(limit: limit) }
    func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { try check(); return try await answers.newest(in: library, limit: limit) }
    func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails { try check(); return try await answers.details(item) }
    func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { try check(); return try await answers.episodes(of: show) }
    func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { try check(); return try await answers.search(text, in: library) }
}

/// What the check says of the stand-in server.
enum PlexSampleCheck {
    static let text = """
    Reel 2.0, macOS 27.3.0
    Server version: 1.43.6.0
    Reached: at home, encrypted
    File: mkv, hevc main 10, 3840x1600, sound eac3
    Server's decision: 1000 Direct play OK.
    Certificate: macOS accepts it
    Root: ISRG Root X1
    Ranges: yes
    Reel's own reader accepts the certificate: yes
    Opened in 212 ms; jump in the first third 48 ms, in the last third 61 ms
    Codec: hevc; player: Reel's own; this Mac's media engine decodes it: yes
    Markers: yes (2); chapters: 14
    Preview pictures: 320x180, 9120 bytes
    """
}

struct PlexFakeClient: PlexServing {
    let server: PlexServerKey
    var reach = PlexConnection.Reach.home
    var failure: PlexError?

    func send<Answer>(_ request: PlexRequest<Answer>) async throws(PlexError) -> Answer {
        if let failure { throw failure }
        guard Answer.self == PlexNothing.self else { throw .gone }
        return PlexNothing() as! Answer
    }
    func data(path: String, query: [(String, String)], maxBytes: Int, seconds: Double) async throws(PlexError) -> Data { throw .gone }
    func openable(path: String, session: String) async throws(PlexError) -> OpenableMedia { throw .gone }
    func connection() async -> PlexConnection? {
        PlexConnection(uri: URL(string: "https://127.0.0.1:1")!, address: "127.0.0.1", port: 1, reach: reach, isEncrypted: true)
    }
}

/// Light posters, the hardest ground for what lies over them.
final class PlexLightPictures: PlexPictureSource, @unchecked Sendable {
    private let image: CGImage? = {
        let context = CGContext(data: nil, width: 280, height: 420, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)
        context?.setFillColor(red: 0.96, green: 0.95, blue: 0.92, alpha: 1)
        context?.fill(CGRect(x: 0, y: 0, width: 280, height: 420))
        return context?.makeImage()
    }()
    func ready(_ key: PlexPictureKey) -> CGImage? { image }
    func load(_ key: PlexPictureKey, urgency: PlexUrgency) async -> CGImage? { image }
    func leave(_ key: PlexPictureKey) {}
}

/// The services of the window with everything invented.
@MainActor
struct PlexFakeWorld {
    let account = PlexFakeAccount()
    let queries: PlexFakeQueries
    let reports = PlexSampleReports()
    /// Light posters instead of the painted ones.
    var isLight = false
    /// The pages the window sent to the browser.
    final class Pages { var opened: [URL] = [] }
    let pages = Pages()

    init(films: Int = 200, isLight: Bool = false) {
        queries = PlexFakeQueries(films: films)
        self.isLight = isLight
    }

    var services: PlexHouseServices {
        let queries = queries, reports = reports, pages = pages, films = queries.answers.films, isLight = isLight
        return PlexHouseServices(
            account: account,
            client: { server, _ in PlexFakeClient(server: server.id) },
            desk: { server, _ in
                PlexDesk(server: server, queries: queries, pictures: isLight ? PlexLightPictures() : PlexSamplePictures(), reports: reports) { PlexSampleStore(PlexSample.titles(in: $0, films: films)) }
            },
            browse: { pages.opened.append($0) },
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            retryWaits: [60],
            markStays: 60)
    }

    static let second = PlexServerInfo(id: PlexServerKey(machineIdentifier: "stand-in-machine-2"), name: "Attic", isOwned: false, connections: [])
}
#endif

#if DEBUG
/// A library that cannot be read, or has nothing in it.
private actor PlexBareStore: PlexLiveStore {
    let error: PlexError?
    init(_ error: PlexError?) { self.error = error }
    func arranged(_ sort: PlexSort, show: PlexShow) async -> PlexArrangement { .empty }
    func changes() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    func loadAgain() async throws(PlexError) { if let error { throw error } }
    func set(_ watched: PlexWatched, place: Float, of items: [PlexItemID]) async {}
    func check() async {}
    func seen(_ items: [PlexItemID]) async {}
    func taken(_ watched: PlexWatched, of items: [PlexItemID]) async {}
    func takeBack(_ watched: PlexWatched, of items: [PlexItemID]) async {}
    func trouble() async -> PlexError? { error }
}
#endif

extension DebugCommands {
    #if DEBUG
    /// The window without the pages that can be left out (`PlexPage`), and as the trial has it: a page that says that something did not work has its line of detail.
    private static func captureTrial(into dir: URL) async {
        let house = PlexHouse.shared
        func pause(_ seconds: Double = 0.9) async { try? await Task.sleep(for: .seconds(seconds)) }
        func shot(_ name: String, _ window: NSWindow?) async {
            window?.makeKeyAndOrderFront(nil)
            await pause()
            await capture(window, to: dir.appendingPathComponent("plex-trial-\(name).png"))
        }
        func fresh(_ world: PlexFakeWorld, place: PlexPlace = .watch, _ change: (inout PlexHouseServices) -> Void = { _ in }) async -> PlexWindow? {
            house.windows.forEach { $0.close() }
            house.forget()
            while PlexHouse.isLeaving { await pause(0.05) }
            house.services = world.services
            change(&house.services)
            world.account.signInState = .signedIn
            house.show(place)
            await pause(1.4)
            return house.windows.first
        }
        PlexPage.offersAll = false
        PlexPage.off = Set(PlexPage.allCases)
        PlexDetailLine.isForced = true
        defer { PlexDetailLine.isForced = false; PlexPage.off = [] }
        var window = await fresh(PlexFakeWorld(films: 1_204))
        await shot("start", window)
        window?.navigation.go(to: .show(PlexItemID("300000")!))
        await pause(1)
        await shot("episodes", window)
        window?.navigation.searchText = "harbor"
        await shot("episodes-search", window)
        window = await fresh(PlexFakeWorld(films: 3))
        await shot("three-films", window)
        for (name, error) in [("list-fails", PlexError.busy(retryAfter: 2)), ("list-empty", nil)] {
            window = await fresh(PlexFakeWorld()) { services in
                let made = services.desk
                services.desk = { server, client in
                    let desk = made(server, client)
                    return PlexDesk(server: server, queries: desk.queries, pictures: desk.pictures, reports: desk.reports) { _ in PlexBareStore(error) }
                }
            }
            PlexTrace.shared.note(.titles, "status 429")
            await shot(name, window)
        }
        // What the first try could look like when it fails.
        var world = PlexFakeWorld()
        world.queries.failure = .unreachable(server: "Den Server")
        window = await fresh(world)
        PlexTrace.shared.note(.reaching, [PlexTrace.addresses(4, "with encryption", [.timedOut, .timedOut, .lost, .certificate(incomplete: false)]), PlexTrace.addresses(2, "without", [.lost, .lost])].compactMap(\.self).joined(separator: ", "))
        window?.navigation.reset()
        house.tryAgain()
        await pause(1)
        await shot("not-reached", window)
        world = PlexFakeWorld()
        world.account.failure = .notUnderstood(what: "list")
        PlexTrace.shared.note(.servers, "status 200, an answer Reel cannot read (812 bytes)")
        window = await fresh(world)
        PlexTrace.shared.note(.servers, "status 200, an answer Reel cannot read (812 bytes)")
        house.tryAgain()
        await pause(1)
        await shot("list-of-servers-fails", window)
        house.windows.forEach { $0.close() }
        // The check's sheet, alone: it needs a real way to a server.
        for (name, text) in [("check-running", nil), ("check-done", PlexSampleCheck.text as String?)] {
            let check = PlexServerCheck()
            if let text { check.show(text) }
            let page = NSHostingController(rootView: PlexServerCheckView(check: check).preferredColorScheme(.dark).reelA11yEnvironment().reelHDREnvironment())
            let sheet = NSPanel(contentViewController: page)
            sheet.isReleasedWhenClosed = false
            sheet.title = ""
            sheet.setContentSize(PlexServerCheckView.size)
            sheet.appearance = NSAppearance(named: .darkAqua)
            sheet.center()
            await shot(name, sheet)
            sheet.close()
        }
        house.forget()
        while PlexHouse.isLeaving { await pause(0.05) }
    }
    #endif

    /// `Reel --snapshot DIR --plex-only`: every page of the Plex window with invented titles.
    static func capturePlex(into dir: URL) async {
        #if DEBUG
        PlexFeature.forced = true
        let house = PlexHouse.shared
        Preferences.shared.interfaceHDR = .off
        await captureTrial(into: dir)
        // From here on the window with every page.
        PlexPage.offersAll = true

        func pause(_ seconds: Double = 0.9) async { try? await Task.sleep(for: .seconds(seconds)) }
        func shot(_ name: String, _ window: NSWindow?) async {
            window?.makeKeyAndOrderFront(nil)
            await pause()
            await capture(window, to: dir.appendingPathComponent("plex-\(name).png"))
        }
        func fresh(_ world: PlexFakeWorld, place: PlexPlace = .watch) async -> PlexWindow? {
            house.windows.forEach { $0.close() }
            house.forget()
            house.services = world.services
            world.account.signInState = .signedIn
            house.show(place)
            await pause(1.2)
            return house.windows.first
        }

        await capturePlexFind(into: dir)

        // Signed out, waiting, failed.
        var world = PlexFakeWorld()
        world.account.signInState = .signedOut
        house.services = world.services
        house.show()
        await pause(1)
        var window = house.windows.first
        await shot("signin", window)
        house.startSignIn()
        await pause(1.6)
        await shot("waiting", window)
        house.cancelSignIn()
        house.entry = .signIn(.signInExpired)
        await shot("signin-failed", window)

        // Several servers, none, encryption.
        world = PlexFakeWorld()
        world.account.serverList = [PlexSample.server, PlexFakeWorld.second]
        window = await fresh(world)
        await shot("choose", window)
        world = PlexFakeWorld()
        world.queries.failure = .encryptionUnavailable
        window = await fresh(world)
        await shot("unencrypted", window)
        world = PlexFakeWorld()
        world.account.serverList = []
        window = await fresh(world)
        await shot("noserver", window)
        for (name, error) in [("asleep-never-seen", PlexError.unreachable(server: "Den Server")), ("certificate", .certificateRefused)] {
            world = PlexFakeWorld()
            world.queries.failure = error
            window = await fresh(world)
            await shot(name, window)
        }
        // One of several that sleeps: its one button leads to the others.
        world = PlexFakeWorld()
        world.account.serverList = [PlexSample.server, PlexFakeWorld.second]
        world.queries.failure = .unreachable(server: "Den Server")
        house.windows.forEach { $0.close() }
        house.forget()
        Preferences.shared.defaults.set(PlexSample.server.id.raw, forKey: PlexHouse.serverKey)
        house.services = world.services
        house.show()
        await pause(1.2)
        await shot("asleep-of-several", house.windows.first)

        // The notice over light posters, and the page of a library that is gone.
        world = PlexFakeWorld(isLight: true)
        window = await fresh(world, place: .library("1"))
        await pause(1)
        for (name, error) in [("light-lost", PlexError.unreachable(server: "Den Server")), ("light-nonetwork", .noNetwork)] {
            world.queries.failure = error
            await house.refresh()
            await shot(name, window)
        }
        // Behind another window the system makes glass lighter.
        world.queries.failure = nil
        await house.refresh()
        world.queries.failure = .unreachable(server: "Den Server")
        await house.refresh()
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        other.makeKeyAndOrderFront(nil)
        await pause()
        await capture(window, to: dir.appendingPathComponent("plex-light-behind.png"))
        other.close()
        world.queries.failure = nil
        await house.refresh()
        if let desk = house.desk { await house.markFailed(.refused(code: 403, serverSays: nil), of: desk) {} }
        await shot("light-mark", window)
        window?.navigation.go(to: .library("77"))
        house.forgetRefusedMark()
        await shot("library-gone", window)

        // A small library with nothing started in 4K.
        window = await fresh(PlexFakeWorld(films: 3), place: .library("1"))
        window.flatMap(PlexCommands.catalog)?.arrange(.title, show: .inProgress, quality: .uhd)
        await shot("wall-4k-nothing", window)

        // The server's pages.
        world = PlexFakeWorld(films: 1_204)
        window = await fresh(world, place: .library("1"))
        await pause(1.5)
        await shot("wall", window)
        window?.navigation.searchText = "harbor"
        await shot("wall-search", window)
        window?.navigation.searchText = ""
        // Sorted by quality; only what is there in 4K.
        let films = window.flatMap(PlexCommands.catalog)
        films?.arrange(.quality, show: .everything)
        await shot("wall-by-quality", window)
        films?.arrange(.title, show: .unwatched, quality: .uhd)
        await shot("wall-4k", window)
        films?.arrange(.title, show: .everything, quality: nil)
        window?.navigation.go(to: .watch)
        await shot("watch", window)
        window?.navigation.go(to: .library("2"))
        await pause(1)
        await shot("shows", window)
        window?.navigation.go(to: .library("1"))
        await pause(1)
        for (name, error) in [("notice-asleep", PlexError.unreachable(server: "Den Server")), ("notice-signedout", .signInExpired), ("notice-nonetwork", .noNetwork),
                              ("notice-starting", .starting(progress: nil)), ("notice-localnetwork", .localNetworkDenied)] {
            if name == "notice-signedout" { world.account.signInState = .expired }
            world.queries.failure = error
            await house.refresh()
            // Twice for "asleep": the first failure is a lost connection, which is tried again.
            if name == "notice-asleep" { await shot("notice-lost", window); await house.refresh() }
            await shot(name, window)
            world.queries.failure = nil
            world.account.signInState = .signedIn
            await house.refresh()
        }
        window?.toggleSidebar()
        await shot("sidebar-hidden", window)
        window?.toggleSidebar()
        window?.setContentSize(PlexWindow.smallestSize)
        await shot("smallest", window)
        window?.setContentSize(PlexWindow.defaultSize)
        house.show(.library("2"), inNewWindow: true)
        await pause(1.2)
        await shot("second-window", house.windows.last)
        house.windows.last?.close()
        Preferences.shared.interfaceHDR = .bright
        await shot("wall-bright", window)
        Preferences.shared.interfaceHDR = .off
        window?.toggleFullScreen(nil)
        await pause(2.5)
        await shot("fullscreen", window)
        window?.toggleFullScreen(nil)
        await pause(2)

        house.show()
        // (Something to clear: an invented amount, in the folder of this run.)
        let disk = PlexDisk.shared, mine = PlexSample.server.id
        disk.write(Data(count: 11_000_000), mine, "sample", .titles, generation: disk.generation(mine))
        let settings = PlexSettingsPane.self
        settings.open()
        await pause(1.2)
        await shot("settings", SettingsWindow.window)
        SettingsWindow.window?.close()
        // The welcome page of a player window with its way in.
        SettingsWindow.window?.close()
        house.wasSignedIn = true
        let player = PlayerWindowController(model: PlayerModel(preferences: Preferences.shared))
        await shot("welcome", player.window)
        player.window?.close()
        world.account.signInState = .signedOut
        house.windows.forEach { $0.close() }
        house.forget()
        SettingsWindow.lastPane = .plex
        SettingsWindow.show()
        await shot("settings-signedout", SettingsWindow.window)
        SettingsWindow.window?.close()
        await capturePlexFilm(into: dir)
        // (It gives the house services of its own.)
        await capturePlexWatch(into: dir)
        PlexPage.offersAll = false
        #else
        print("--plex-only needs a debug build (the invented server is not part of a release build)")
        #endif
    }
}

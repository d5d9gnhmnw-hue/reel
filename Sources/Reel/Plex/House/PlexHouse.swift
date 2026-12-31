import AppKit
import Observation

/// Signing in and out as the window needs it: the account of `Net/`, or a stand-in in tests.
protocol PlexHouseAccount: PlexAccounting {
    func signIn(open: @Sendable (URL) async -> Void) async throws(PlexError)
    func allowUnencrypted(_ server: PlexServerKey) async
}

extension PlexAccount: PlexHouseAccount {}

/// What the window gets from outside. Tests and captures put their own here, so that nothing of them asks anybody.
struct PlexHouseServices {
    var account: any PlexHouseAccount
    /// The second: the person has just signed in (macOS may be asking about the local network).
    var client: @Sendable (PlexServerInfo, Bool) async -> any PlexServing
    var desk: @MainActor (PlexServerInfo, any PlexServing) -> PlexDesk
    var browse: @MainActor (URL) -> Void
    var now: @MainActor () -> Date = { Date() }
    /// Waits before the tries after a lost connection (design 13.1), then it stops.
    var retryWaits: [Double] = [1, 2, 4, 8, 15]
    /// How long the word about a refused mark stays.
    var markStays = 10.0
    /// After the sign-in in the browser: the window that asked, in front of the browser.
    var comeForward: @MainActor (PlexWindow) -> Void = { window in
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        // macOS may leave the browser active; the window can at least be seen then.
        window.orderFrontRegardless()
    }

    static var app: PlexHouseServices {
        PlexHouseServices(
            account: PlexNet.account,
            client: { server, justSignedIn in await PlexNet.client(for: server, justSignedIn: justSignedIn) },
            desk: { server, client in PlexData.desk(server: server, client: client, reports: PlexReporters.reporter(for: client)) },
            browse: { NSWorkspace.shared.open($0) })
    }
}

/// What the window shows while there is no server to show.
enum PlexEntry: Equatable {
    /// The account has not said yet who is signed in, or the server is asked for the first time: nothing is said for a second, and nobody who is signed in sees "Sign In".
    case opening
    /// Signed out; with what went wrong the last time.
    case signIn(PlexError?)
    /// Waiting for the person in the browser; the page that was opened.
    case waiting(URL?)
    /// Signed in, asking for the servers or for the first answer.
    case looking
    case choosing
    case noServer
    case unencrypted(PlexServerInfo)
    case failed(PlexError)
}

/// What all Plex windows have together: who is signed in, and the server.
@MainActor
@Observable
final class PlexHouse {
    static let shared = PlexHouse()
    static let serverKey = "chosenMediaServer"
    /// Somebody signed in here once. No secret: it only says whether the Keychain is worth asking.
    static let signedInKey = "signedInToMediaServer"
    /// A window that comes to the front asks again after this long.
    static let staleAfter = 60.0
    /// And its wall looks for news after this long.
    static let looksAgainAfter = 5.0

    /// Known without the Keychain, for the welcome page and at launch. The sign-in itself is read when a window or a title of the server is opened.
    var wasSignedIn = Preferences.shared.defaults.bool(forKey: PlexHouse.signedInKey) {
        didSet {
            guard wasSignedIn != oldValue else { return }
            if wasSignedIn { Preferences.shared.defaults.set(true, forKey: Self.signedInKey) } else { Preferences.shared.defaults.removeObject(forKey: Self.signedInKey) }
        }
    }
    var signIn = PlexSignInState.signedOut
    var desk: PlexDesk?
    var libraries: [PlexLibrary] = []
    /// The one notice over a page that stays.
    var error: PlexError?
    var entry = PlexEntry.opening
    private(set) var servers: [PlexServerInfo] = []
    /// What the chooser says under each server's name.
    private(set) var reaches: [PlexServerKey: String] = [:]
    /// How the server in use is reached.
    private(set) var reach = ""
    private(set) var connecting = false
    /// Trying again by itself after a lost connection.
    private(set) var isRetrying = false
    /// The tries after a lost connection are over. It stays so until the server answers, whatever is tried meanwhile.
    private(set) var isAsleep = false
    /// Why signing in again did not work, while what was seen stays.
    private var signInProblem: PlexError?
    /// Sends the marks again that the server did not take.
    private var refusedMark: (@MainActor () -> Void)?
    /// When the server last answered.
    private(set) var seenAt: Date?
    /// Goes up when what the pages show of the server may be old: a title was played, the server has answered anew, the window has come to the front. A page that lists what was
    /// started or what is new asks again then: `.task(id: house.news)`. (The walls look for themselves.)
    private(set) var news = 0
    /// The window in front, for the menu bar. nil: another window is.
    var front: PlexWindow?
    /// The same for the menus all windows share; with the feature off nothing of it is even made.
    static var inFront: PlexWindow? { PlexFeature.isShown ? shared.front : nil }
    private(set) var windows: [PlexWindow] = []

    @ObservationIgnored var services = PlexHouseServices.app
    /// The one thing under way (signing in, looking for a server). A new one replaces it.
    @ObservationIgnored private(set) var job: Task<Void, Never>?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var tries = 0
    /// The one question about the libraries that is under way: whoever asks meanwhile waits for it.
    @ObservationIgnored private var asking: Task<Void, Never>?
    /// Goes up with another server, a sign-in and a sign-out. What was asked before that is for nobody, whether it was answered or failed.
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var markFades: Task<Void, Never>?
    @ObservationIgnored private var client: (any PlexServing)?
    /// The server that was tried last, for Try Again on a page that never got further.
    @ObservationIgnored private var wanted: PlexServerInfo?
    @ObservationIgnored private var watch: PlexChangeWatch?
    @ObservationIgnored private var watchers = 0
    /// (Tests.)
    var isWatching: Bool { watchers > 0 }
    @ObservationIgnored private var askedAt: Date?
    @ObservationIgnored private var lookedAt: Date?
    /// The pages show what was there the last time, or a title was played while no window was open: the server is asked as soon as somebody looks.
    @ObservationIgnored private var isOld = false
    /// The server has not answered since Reel started; what is shown is from disk.
    @ObservationIgnored private var isFromDisk = false
    /// A sign-out that is not quite done: the last reports are on their way, then everything goes.
    @ObservationIgnored private var leaving: Task<Void, Never>?
    /// Counts the sign-outs: only the last one says that all of them are over.
    @ObservationIgnored private var leaves = 0
    private(set) static var isLeaving = false

    /// Once, when Reel has started, with or without a window of it (ReelApp), and before Reel asks whether it needs an empty player window. Reads no Keychain and asks no
    /// server: that is for the first window, and for a title that is opened (`PlexPlayer.way`).
    func launched() {
        if wasSignedIn { PlexPlayer.launched() }
        PlexRestoration.launched()
    }

    /// The way to the server of the desk, the same for the windows and for the player.
    func client(of server: PlexServerKey) -> (any PlexServing)? { desk?.server.id == server ? client : nil }

    /// What the Keychain holds; with a window open, on to the server.
    func restore() async {
        await leaving?.value
        let mine = turn
        let state = await services.account.state()
        guard mine == turn else { return }
        signIn = state
        wasSignedIn = state != .signedOut
        if wasSignedIn { PlexPlayer.launched() }
        guard desk == nil, job == nil else { return }
        switch state {
        case .signedIn:
            if case .signIn = entry { entry = .opening }
            if !windows.isEmpty { connect(quietly: true) }
        case .expired: entry = .signIn(.signInExpired)
        case .signedOut: if case .signIn = entry {} else { entry = .signIn(nil) }
        }
    }

    /// The server's pages are shown. While somebody signs in again they wait beneath the page that says so.
    var showsServer: Bool {
        if case .waiting = entry { return false }
        return desk != nil
    }

    // MARK: Windows

    /// A window of it is there or on its way back: no empty player window beside it.
    var hasWindow: Bool { !windows.isEmpty || PlexRestoration.bringsWindow }

    func show(_ place: PlexPlace = .watch, inNewWindow: Bool = false) {
        guard PlexFeature.isShown else { return }
        if !inNewWindow, let window = front ?? windows.first {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let window = PlexWindow(house: self, place: place)
        if let last = windows.last { window.cascade(from: last) } else { window.takeLastPlace() }
        let tokens = ObserverTokens()
        func observe(_ name: Notification.Name, of sender: AnyObject? = nil, _ body: @escaping @MainActor (PlexHouse, PlexWindow) -> Void) {
            tokens.add(NotificationCenter.default.addObserver(forName: name, object: sender ?? window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated { if let self, let window { body(self, window) } }
            })
        }
        observe(NSWindow.willCloseNotification) { house, window in
            house.closed(window)
            tokens.removeAll()
        }
        observe(NSWindow.didBecomeKeyNotification) { house, window in
            house.front = window
            house.cameToTheFront()
        }
        observe(NSWindow.didResignKeyNotification) { house, window in if house.front === window { house.front = nil } }
        // Quitting closes no window.
        observe(NSApplication.willTerminateNotification, of: NSApp) { house, window in if window === house.front ?? house.windows.last { window.savePlace() } }
        windows.append(window)
        holdWatch()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        guard job == nil else { return }
        if desk == nil { Task { await restore() } } else if error != nil || isOld { tryByItself() }
    }

    private func closed(_ window: PlexWindow) {
        guard windows.contains(where: { $0 === window }) else { return }
        windows.removeAll { $0 === window }
        if front === window { front = nil }
        window.savePlace()
        window.leftItsPlace()
        releaseWatch()
        // Nobody looks: no more tries, and a sign-in that waits in the browser is over.
        guard windows.isEmpty else { return }
        retry?.cancel()
        retry = nil
        isRetrying = false
        if case .unreachable = error { isAsleep = true }
        job?.cancel()
        job = nil
        connecting = false
        entry = resting
    }

    /// The page while nothing is under way. (Behind a server's pages it is not seen.)
    private var resting: PlexEntry {
        if desk != nil { return .opening }
        switch signIn {
        case .signedIn: return .opening
        case .expired: return .signIn(.signInExpired)
        case .signedOut: return entry == .opening ? .opening : .signIn(nil)
        }
    }

    /// One watch of the network and of waking for the whole app: while a window is open, or a title plays (the player takes its own hold).
    func holdWatch() {
        watchers += 1
        guard watchers == 1 else { return }
        if watch == nil {
            watch = PlexChangeWatch { [weak self] in Task { @MainActor in await self?.networkChanged() } }
        }
        watch?.start()
    }

    func releaseWatch() {
        watchers = max(0, watchers - 1)
        if watchers == 0 { watch?.stop() }
    }

    // MARK: Signing in

    /// What was seen stays beneath the waiting page until somebody is signed in: Cancel leads back to it.
    func startSignIn() {
        stopEverything()
        signInProblem = nil
        entry = .waiting(nil)
        let asked = front ?? windows.first
        PlexTrace.shared.forget()
        job = Task { [weak asked] in
            await leaving?.value
            do throws(PlexError) {
                try await services.account.signIn(open: { [weak self] page in await self?.openPage(page) })
                // Who signs in is decided in the browser, and after a sign-in that ran out it may be somebody else of the household: where the one before stood
                // and the server has not heard is not told under the new name, nor where a film of theirs still stands paused. (After Sign Out there is nothing. Also when
                // Cancel came in this moment: the new sign-in is kept already. Not on the main thread: it is a file.)
                PlexPlayer.provider.hush()
                await Task.detached { PlexOutbox.shared.removeAll() }.value
                guard !Task.isCancelled else { return }
                signIn = .signedIn
                wasSignedIn = true
                desk = nil
                libraries = []
                error = nil
                isAsleep = false
                if let window = windows.first(where: { $0 === asked }) ?? windows.first { services.comeForward(window) }
                PlexPlayer.launched()
                await findServers(justSignedIn: true)
            } catch {
                guard !Task.isCancelled else { return }
                if error == .canceled {
                    entry = resting
                } else if desk == nil {
                    entry = .signIn(error)
                } else {
                    signInProblem = error
                    self.error = self.error ?? .signInExpired
                    entry = .opening
                }
            }
            finished()
        }
    }

    private func openPage(_ page: URL) {
        guard !Task.isCancelled, case .waiting = entry else { return }
        entry = .waiting(page)
        services.browse(page)
    }

    func openBrowserAgain() {
        if case .waiting(let page?) = entry { services.browse(page) }
    }

    func cancelSignIn() {
        job?.cancel()
        job = nil
        entry = resting
    }

    /// The code of a sign-in, from the page the browser was sent to.
    static func code(of page: URL) -> String? {
        page.absoluteString.components(separatedBy: CharacterSet(charactersIn: "?&#")).first { $0.hasPrefix("code=") }.map { String($0.dropFirst(5)) }
    }

    // MARK: Finding a server

    /// From the start: the list of servers, and then the one that was chosen before, or the only one. `quietly`: nobody clicked for it, so the page stays as it is until there is
    /// something new to say.
    func connect(justSignedIn: Bool = false, quietly: Bool = false) {
        stopEverything()
        job = Task {
            await findServers(justSignedIn: justSignedIn, quietly: quietly)
            finished()
        }
    }

    private func finished() {
        guard !Task.isCancelled else { return }
        job = nil
        connecting = false
    }

    private func stopEverything() {
        turn += 1
        job?.cancel()
        job = nil
        asking?.cancel()
        asking = nil
        retry?.cancel()
        retry = nil
        isRetrying = false
        connecting = false
        tries = 0
        forgetRefusedMark()
    }

    private func findServers(justSignedIn: Bool, quietly: Bool = false) async {
        if !quietly { entry = .looking }
        wanted = nil
        do throws(PlexError) {
            let found = try await services.account.servers()
            guard !Task.isCancelled else { return }
            servers = found
            let kept = Preferences.shared.defaults.string(forKey: Self.serverKey)
            if let server = found.first(where: { $0.id.raw == kept }) ?? (found.count == 1 ? found.first : nil) {
                await open(server, justSignedIn: justSignedIn, quietly: quietly)
            } else if found.isEmpty {
                entry = .noServer
            } else {
                entry = .choosing
                await probe(found, justSignedIn: justSignedIn)
            }
        } catch {
            await fail(error, turn)
        }
    }

    /// Every server of the list is asked at once how it can be reached; each says so when it knows.
    private func probe(_ found: [PlexServerInfo], justSignedIn: Bool) async {
        reaches = [:]
        let make = services.client
        await withTaskGroup(of: (PlexServerKey, String).self) { group in
            for server in found {
                group.addTask {
                    let client = await make(server, justSignedIn)
                    do {
                        let _: PlexNothing = try await client.send(PlexRequest(path: "/identity"))
                    } catch {
                        return (server.id, "Does not answer")
                    }
                    return (server.id, Self.words(await client.connection()))
                }
            }
            for await (server, words) in group where !Task.isCancelled { reaches[server] = words }
        }
    }

    nonisolated static func words(_ connection: PlexConnection?) -> String {
        guard let connection else { return "Connected" }
        return connection.isEncrypted ? connection.reach.words : connection.reach.words + ", not encrypted"
    }

    /// The person chose this server.
    func use(_ server: PlexServerInfo, justSignedIn: Bool = false) {
        stopEverything()
        if desk?.server.id != server.id {
            desk = nil
            libraries = []
            error = nil
            isAsleep = false
            for window in windows { window.navigation.reset() }
        }
        job = Task {
            await open(server, justSignedIn: justSignedIn)
            finished()
        }
    }

    private func open(_ server: PlexServerInfo, justSignedIn: Bool, quietly: Bool = false) async {
        wanted = server
        if !quietly { entry = .looking }
        connecting = true
        let client = await services.client(server, justSignedIn)
        guard !Task.isCancelled else { return }
        let made = services.desk(server, client)
        // What was there the last time is shown at once, and stays when the server sleeps (design 13.1).
        if desk == nil, let seen = await (made.queries as? any PlexRemembering)?.seenLibraries(), !seen.isEmpty {
            guard !Task.isCancelled else { return }
            self.client = client
            desk = made
            libraries = seen
            (isOld, isFromDisk) = (true, true)
        }
        do throws(PlexError) {
            let found = try await made.queries.libraries()
            let words = Self.words(await client.connection())
            guard !Task.isCancelled else { return }
            // Only a server that has answered is the chosen one: with a sleeping one Reel would lead back to nothing else, also at the next start.
            Preferences.shared.defaults.set(server.id.raw, forKey: Self.serverKey)
            self.client = client
            desk = made
            libraries = found
            reach = words
            answered()
            sendWaiting(besides: server.id)
            watchReach(made, client)
        } catch {
            guard !Task.isCancelled else { return }
            self.client = client
            // Nothing was lost: it does not answer today. Its pages stay all the same, and only the question about encryption needs the whole window.
            if isFromDisk { isAsleep = true }
            if isFromDisk, error == .encryptionUnavailable { desk = nil; libraries = []; isAsleep = false }
            await fail(error, turn)
        }
    }

    /// Marks and places that could not be sent to another server of the account: somebody looks, so they are tried. With nothing unsent no other server is asked anything.
    private func sendWaiting(besides here: PlexServerKey) {
        let unsent = PlexOutbox.shared.servers
        for server in servers where server.id != here && unsent.contains(server.id.raw) {
            Task { await services.desk(server, services.client(server, false)).reports.sendWaiting() }
        }
    }

    /// A better way may be found a moment after the first (PlexConnector): the line in the sidebar follows. Asks nobody.
    private func watchReach(_ desk: PlexDesk, _ client: any PlexServing) {
        Task { [weak self, weak desk] in
            for wait in [3.0, 10, 30] {
                try? await Task.sleep(for: .seconds(wait))
                guard let desk, let self, self.desk === desk else { return }
                let words = Self.words(await client.connection())
                if self.error == nil, self.desk === desk, self.reach != words { self.reach = words }
            }
        }
    }

    private func answered() {
        let wasDown = error != nil
        if signIn == .expired { signIn = .signedIn }
        error = nil
        signInProblem = nil
        isRetrying = false
        isAsleep = false
        tries = 0
        retry?.cancel()
        retry = nil
        seenAt = services.now()
        askedAt = seenAt
        (isOld, isFromDisk) = (false, false)
        // (Pictures that did not come get their turn again.)
        if wasDown { (desk?.pictures as? PlexPictures)?.forgetRests() }
        // What could not be told before is told now. With nothing unsent this asks nobody.
        if let reports = desk?.reports { Task { await reports.sendWaiting() } }
        look()
        if wasDown { NotificationCenter.default.post(name: .plexBack, object: nil) }
    }

    /// The pages look for news: every wall that is shown or lies beneath a page, and whatever follows `news`.
    private func look() {
        lookedAt = services.now()
        news += 1
        for window in windows {
            guard let id = window.navigation.library, let library = libraries.first(where: { $0.id == id }), let catalog = window.catalog(library) else { continue }
            // (One that is being read for the first time is new as it is. One that could not be read is read now.)
            if catalog.version > 0 { catalog.check() } else if catalog.failure != nil { catalog.loadAgain() }
            PlexCommands.wall(in: window.contentView, of: catalog)?.askForMissing()
        }
    }

    /// From the player: this title's mark is another one now, also on a wall that does not show it (In Progress). An episode changes its show's mark.
    func renew(_ item: PlexItemID, isEpisode: Bool, on server: PlexServerKey) {
        guard let desk, desk.server.id == server else { return }
        if !isEpisode {
            for library in libraries where library.kind == .movie { desk.catalog(library).renew(item) }
        } else if libraries.contains(where: { $0.kind == .show && desk.catalog($0).version > 0 }) {
            Task {
                guard let show = try? await desk.queries.details(item).episode?.show, desk === self.desk else { return }
                for library in libraries where library.kind == .show { desk.catalog(library).renew(show) }
            }
        }
    }

    /// From the player: a title of this server was closed or seen to its end.
    func played(on server: PlexServerKey) {
        guard desk?.server.id == server else { return }
        guard !windows.isEmpty else { isOld = true; return }
        Task {
            // (A question that is under way may have been answered before the server knew.)
            await asking?.value
            await refresh()
            // (Watch and the page of a show: what is next is another one now.)
            NotificationCenter.default.post(name: .plexPlayed, object: nil)
        }
    }

    /// From the player: what concerns more than the one title is said in the window too, with its button.
    func playerFailed(_ found: PlexError, on server: PlexServerKey) {
        guard let desk, desk.server.id == server else { return }
        switch found {
        case .notSignedIn, .signInExpired, .noNetwork, .localNetworkDenied, .unreachable, .starting, .certificateRefused, .certificateIncomplete, .encryptionUnavailable: break
        case .busy, .refused, .ended, .gone, .tooLarge, .notUnderstood, .canceled: return
        }
        Task {
            // (A film tries several times, and says so each time. The window is told once.)
            switch (error, found) {
            case (.unreachable, .unreachable), (.starting, .starting): return
            default: if error == found { return }
            }
            await failed(found, of: desk)
        }
    }

    /// After waking or a change of network, and when a window comes to the front after a while: the page stays meanwhile. One question at a time.
    func refresh() async {
        guard let desk, showsServer else { return }
        if let asking { await asking.value; return }
        let task = Task { await ask(desk) }
        asking = task
        await task.value
    }

    private func ask(_ desk: PlexDesk) async {
        let mine = turn
        askedAt = services.now()
        defer { if mine == turn { asking = nil; connecting = false } }
        do throws(PlexError) {
            let found = try await desk.queries.libraries()
            let words = Self.words(await client?.connection())
            guard mine == turn, desk === self.desk else { return }
            libraries = found
            reach = words
            answered()
        } catch {
            guard mine == turn, desk === self.desk else { return }
            await fail(error, mine)
        }
    }

    /// Something a page asked for failed in a way that concerns the whole window. `desk`: the page's. What an old server says is for nobody.
    func failed(_ found: PlexError, of desk: PlexDesk) async {
        guard desk === self.desk, showsServer else { return }
        await fail(found, turn)
    }

    /// A mark did not reach the server. What concerns the whole window says so as always; a refusal is about the mark alone.
    func markFailed(_ found: PlexError, of desk: PlexDesk, again: @escaping @MainActor () -> Void) async {
        guard desk === self.desk, found != .canceled else { return }
        switch found {
        case .refused, .gone, .busy, .tooLarge, .ended, .notUnderstood:
            refusedMark = again
            markFades?.cancel()
            let stays = services.markStays
            markFades = Task {
                try? await Task.sleep(for: .seconds(stays))
                if !Task.isCancelled { refusedMark = nil }
            }
        default: await failed(found, of: desk)
        }
    }

    /// Another mark is on its way, or the server is another one.
    func forgetRefusedMark() {
        markFades?.cancel()
        markFades = nil
        refusedMark = nil
    }

    private func fail(_ found: PlexError, _ mine: Int) async {
        guard found != .canceled, !Task.isCancelled else { return }
        var found = found
        if found == .notSignedIn || found == .signInExpired {
            // Only the account says whether somebody is signed out (PLAN 2.4).
            let state = await services.account.state()
            guard mine == turn else { return }
            signIn = state
            if state == .expired { found = .signInExpired }
        }
        if desk == nil {
            if found == .signInExpired {
                entry = .signIn(found)
            } else if found == .encryptionUnavailable, let wanted {
                entry = .unencrypted(wanted)
            } else {
                entry = .failed(found)
                isRetrying = false
                if case .starting = found { tryAgainLater(endlessly: true) }
            }
            return
        }
        error = found
        switch found {
        case .unreachable:
            // Only a connection that was there can be lost; a server that sleeps goes on sleeping until it answers.
            if !isAsleep, !windows.isEmpty, tries < services.retryWaits.count { tryAgainLater(endlessly: false) } else { isAsleep = true; isRetrying = false }
        case .starting:
            isAsleep = false
            tryAgainLater(endlessly: true)
        default:
            isAsleep = false
            isRetrying = false
        }
    }

    private func tryAgainLater(endlessly: Bool) {
        guard !windows.isEmpty, let wait = services.retryWaits.indices.contains(tries) ? services.retryWaits[tries] : endlessly ? services.retryWaits.last : nil else { return }
        tries += 1
        isRetrying = true
        retry?.cancel()
        retry = Task {
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            if desk != nil {
                await refresh()
            } else if let wanted {
                let mine = turn
                await open(wanted, justSignedIn: false, quietly: true)
                if mine == turn { connecting = false }
            }
        }
    }

    // MARK: The buttons

    /// With several servers, one that sleeps is no dead end: the one button of its page leads to the others, and a click on its row tries it again. (Where macOS or the network is
    /// in the way, no other server would help.)
    private func leadsToTheOthers(_ found: PlexError) -> Bool {
        guard wanted != nil, servers.count > 1 else { return false }
        switch found {
        case .localNetworkDenied, .noNetwork, .notSignedIn, .signInExpired, .canceled: return false
        default: return true
        }
    }

    /// The one button of the page of a server that was never seen.
    func pageButton(_ found: PlexError) -> String? { leadsToTheOthers(found) ? "Choose Another Server" : found.button }

    func actOnPage(_ found: PlexError) { if leadsToTheOthers(found) { chooseAgain() } else { act(on: found) } }

    /// The one button of the notice.
    var noticeButton: String? {
        if let error { return error.button }
        return refusedMark == nil ? nil : "Try Again"
    }

    func actOnNotice() {
        if let error { act(on: error); return }
        let again = refusedMark
        forgetRefusedMark()
        again?()
    }

    func act(on found: PlexError) {
        switch found {
        case .notSignedIn, .signInExpired: startSignIn()
        case .localNetworkDenied:
            if let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") { services.browse(pane) }
        default: tryAgain()
        }
    }

    /// The person asks: the line in the sidebar says that Reel is at it.
    func tryAgain() {
        tries = 0
        retry?.cancel()
        isRetrying = false
        if showsServer {
            connecting = true
            Task { await refresh() }
        } else if let wanted {
            use(wanted)
        } else {
            connect()
        }
    }

    /// Load Again: the list of libraries, and everything of the wall in front.
    func loadAgain(_ window: PlexWindow) {
        if showsServer, let catalog = PlexCommands.catalog(window), catalog.version > 0 { catalog.loadAgain() }
        tryAgain()
    }

    /// The person's yes to a server without encryption (asked once for each).
    func allowUnencrypted(_ server: PlexServerInfo) {
        stopEverything()
        entry = .looking
        job = Task {
            await services.account.allowUnencrypted(server.id)
            await open(server, justSignedIn: false)
            finished()
        }
    }

    /// The person does not want it: back to where a server can be chosen or tried again.
    func declineUnencrypted() {
        if servers.count > 1 { chooseAgain() } else { entry = .failed(.encryptionUnavailable) }
    }

    /// The list of servers again, each asked how it can be reached.
    func chooseAgain() {
        stopEverything()
        reaches = [:]
        entry = .choosing
        job = Task {
            await probe(servers, justSignedIn: false)
            finished()
        }
    }

    private func networkChanged() async {
        let client = client
        await (client as? PlexServerClient)?.networkChanged()
        // (Not waited for: a film that goes on, and reports that are sent, may take their time.)
        let provider = PlexPlayer.provider
        Task { await provider.networkChanged(told: client) }
        // Only a title plays: nobody looks at the pages.
        guard !windows.isEmpty else { isOld = desk != nil; return }
        guard job == nil else { return }
        tries = 0
        tryByItself()
    }

    /// A try that nobody clicked for.
    private func tryByItself() {
        if desk != nil { Task { await refresh() }; return }
        guard case .failed = entry else { return }
        guard let wanted else { connect(quietly: true); return }
        stopEverything()
        job = Task {
            await open(wanted, justSignedIn: false, quietly: true)
            finished()
        }
    }

    private func cameToTheFront() {
        guard job == nil else { return }
        // Perhaps back from the System Settings, where the person has allowed the local network.
        if desk == nil ? entry == .failed(.localNetworkDenied) : error == .localNetworkDenied { tryByItself(); return }
        guard desk != nil else { return }
        // (Windows of last time whose server has never answered: nothing was asked yet, and there is an error.)
        if isOld || askedAt.map({ services.now().timeIntervalSince($0) > Self.staleAfter }) ?? (error != nil) {
            tryByItself()
        } else if error == nil, let lookedAt, services.now().timeIntervalSince(lookedAt) > Self.looksAgainAfter {
            look()
        }
    }

    // MARK: What the page says

    /// The words of the notice: they know the server's name and when it was last seen.
    var notice: String? {
        guard let error else { return refusedMark == nil ? nil : "The server did not take the mark." }
        let name = PlexError.plain(desk?.server.name) ?? "The server"
        switch error {
        case .notSignedIn, .signInExpired: return signInProblem.map { PlexSignInPage.sentence($0) } ?? error.sentence
        case .unreachable where !isAsleep: return "The connection to \(name) was lost."
        case .unreachable:
            guard let seenAt else { return error.sentence }
            return "\(name) does not answer. It may be asleep. You see what was there at \(seenAt.formatted(date: .omitted, time: .shortened))."
        case .starting: return "\(name) is starting up. Reel tries again by itself."
        default: return error.sentence
        }
    }

    /// The page of a server that was never seen: the first two sentences of the notice.
    func pageWords(_ found: PlexError) -> String {
        switch found {
        case .unreachable(let server): "\(PlexError.plain(server) ?? "The server") does not answer. It may be asleep."
        case .starting: "\(PlexError.plain(wanted?.name) ?? "The server") is starting up. Reel tries again by itself."
        default: found.sentence
        }
    }

    /// Asleep or starting: what is shown is old and cannot be played.
    var isStale: Bool {
        switch error {
        case .unreachable: isAsleep
        case .starting: true
        default: false
        }
    }

    /// The line under the server's name in the sidebar: how it is reached, or why it is not.
    var line: String {
        if connecting { return "Connecting…" }
        switch error {
        case nil: return reach
        case .unreachable: return isRetrying ? "Connecting…" : "Does not answer"
        case .starting: return "Starting up"
        case .noNetwork: return "No network"
        case .localNetworkDenied: return "Local network not allowed"
        case .notSignedIn, .signInExpired: return "Signed out"
        case .certificateRefused, .certificateIncomplete: return "Certificate not trusted"
        case .encryptionUnavailable: return "No encryption from here"
        default: return "Not connected"
        }
    }

    // MARK: Signing out

    /// Settings, Network, Forget Saved Logins, and Sign Out: the sign-in, the lists and the pictures on this Mac. What plays from the server ends first, so that
    /// its window can still name the film; then no address of an item opens any more. The windows show it at once. The server still hears where those titles
    /// stood, for two seconds at most; then everything that is unsent, the lists, the pictures and the certificates go, and the account forgets, last.
    func forget() {
        let provider = PlexPlayer.provider
        for window in WindowManager.shared.controllers { window.model.endBySource(PlexError.notSignedIn.sentence) }
        let reports = provider.allLinks.map(\.reports) + [desk?.reports].compactMap { $0 }
        stopEverything()
        PlexWatchPages.forget(servers: desk.map { [$0.server.id] } ?? [])
        PlexShowPages.forget()
        PlexSeen.shared.forget()
        desk = nil
        client = nil
        wanted = nil
        libraries = []
        servers = []
        reaches = [:]
        reach = ""
        error = nil
        isAsleep = false
        signInProblem = nil
        seenAt = nil
        (askedAt, lookedAt, isOld, isFromDisk) = (nil, nil, false, false)
        wasSignedIn = false
        signIn = .signedOut
        entry = .signIn(nil)
        for window in windows { window.navigation.reset() }
        Preferences.shared.forgetEntries(prefix: PlexItemAddress.scheme + "://")
        Preferences.shared.defaults.removeObject(forKey: Self.serverKey)
        // (The windows of last time name the server, what was open and what was searched for.)
        Preferences.shared.defaults.removeObject(forKey: PlexRestoration.key)
        SourceItems.remove()
        provider.forgetAll()
        PlaylistMetadata.shared.forget(scheme: PlexItemAddress.scheme)
        let account = services.account, before = leaving
        Self.isLeaving = true
        leaves += 1
        let mine = leaves
        leaving = Task {
            await before?.value
            await Self.atMost(2) { for one in reports { await one.sendWaiting() } }
            await Task.detached { Self.forgetHere() }.value
            await account.signOut()
            // (Sign Out and Forget Saved Logins a moment apart: the second is still at it, and whoever waits for `hasLeft`, or quits, must know.)
            guard mine == leaves else { return }
            leaving = nil
            Self.isLeaving = false
        }
    }

    /// What lies on this Mac of the account, besides the sign-in. Not for the main thread: there can be thousands of pictures.
    nonisolated private static func forgetHere() {
        PlexOutbox.shared.removeAll()
        PlexReporters.forget()
        PlexSessions.forget()
        PlexContinuing.forget()
        PlexTrace.shared.forget()
        PlexData.forgetAll()
    }

    /// Returns when nothing of a sign-out is under way any more.
    func hasLeft() async { await leaving?.value }

    /// Reel quits a moment after a sign-out: what was still to come is done now.
    static func finishLeaving() {
        guard isLeaving else { return }
        forgetHere()
        PlexNet.secrets.removeAll()
    }

    nonisolated private static func atMost(_ seconds: Double, _ work: @escaping @Sendable () async -> Void) async {
        let (done, end) = AsyncStream.makeStream(of: Void.self)
        Task { await work(); end.finish() }
        let limit = Task { try? await Task.sleep(for: .seconds(seconds)); end.finish() }
        for await _ in done {}
        limit.cancel()
    }
}

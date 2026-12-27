import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane PX-HOUSE, after the independent check: each of these was seen failing without its cure.
final class PlexHouseCureTests: PlexHouseCase {
    /// Libraries answered by a closure, which may be slow.
    private final class Queries: PlexQuerying, @unchecked Sendable {
        let answers = PlexSampleQueries(films: 60)
        let reply: @Sendable () async throws(PlexError) -> [PlexLibrary]
        init(_ reply: @escaping @Sendable () async throws(PlexError) -> [PlexLibrary]) { self.reply = reply }
        func libraries() async throws(PlexError) -> [PlexLibrary] { try await reply() }
        func started(limit: Int) async throws(PlexError) -> [PlexDetails] { try await answers.started(limit: limit) }
        func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { try await answers.newest(in: library, limit: limit) }
        func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails { try await answers.details(item) }
        func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { try await answers.episodes(of: show) }
        func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { try await answers.search(text, in: library) }
    }

    /// Marks that fail with `trouble`, or are counted.
    private final class Reports: PlexReporting, @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        private var trouble: PlexError?
        var slow = 0.0
        init(_ trouble: PlexError?) { self.trouble = trouble }
        var marks: Int { lock.withLock { asked } }
        var failure: PlexError? { get { lock.withLock { trouble } } set { lock.withLock { trouble = newValue } } }
        func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {}
        func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) {
            lock.withLock { asked += 1 }
            let answer = failure
            if slow > 0 { try? await Task.sleep(for: .seconds(slow)) }
            if let answer { throw answer }
        }
        func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) {}
        func sendWaiting() async {}
        func waiting() async -> Int { 0 }
    }

    private func services(reports: any PlexReporting = PlexSampleReports(), _ queries: @escaping @Sendable (PlexServerKey) -> Queries = { _ in Queries { () async throws(PlexError) -> [PlexLibrary] in PlexSample.libraries } }) {
        house.services.desk = { server, _ in
            PlexDesk(server: server, queries: queries(server.id), pictures: PlexSamplePictures(), reports: reports) { PlexSampleStore(PlexSample.titles(in: $0, films: 60)) }
        }
    }

    private var isWaiting: Bool { if case .waiting = house.entry { true } else { false } }
    private func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                       characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    // MARK: 1. One list, several windows

    func testTwoWindowsThatSearchTheSameLibraryComeToRest() async throws {
        let first = try await open(.library("1"))
        house.show(.library("1"), inNewWindow: true)
        await pause()
        let second = try XCTUnwrap(house.windows.last)
        let catalog = try XCTUnwrap(PlexCommands.catalog(first)), other = try XCTUnwrap(PlexCommands.catalog(second))
        XCTAssertFalse(catalog === other, "each window has its own list")
        await wait({ catalog.count == 60 && other.count == 60 }, "the walls")
        first.bar.typed("harbor")
        await wait({ catalog.count < 60 }, "the first one's search")
        XCTAssertGreaterThan(catalog.count, 0)
        XCTAssertEqual(other.count, 60, "nobody typed in the second one")
        second.bar.typed("bridge")
        await wait({ other.count < 60 }, "the second one's")
        await pause(0.3)
        let from = (catalog.version, other.version), harbors = catalog.count
        await pause(0.6)
        XCTAssertEqual(catalog.version, from.0, "nobody types, and the list is made again")
        XCTAssertEqual(other.version, from.1)
        second.bar.typed("")
        await wait({ other.count == 60 }, "the whole list")
        XCTAssertEqual(catalog.count, harbors, "the first window still searches")
        // Order and Show are each window's own too, and a mark is on both walls.
        other.arrange(.year, show: .everything)
        await wait({ other.version > from.1 + 1 }, "the order")
        XCTAssertEqual(catalog.sort, .title)
        let film = try XCTUnwrap(catalog.title(at: 0))
        let desk = try XCTUnwrap(house.desk)
        PlexCommands.send([film.id], watched: film.watched != .yes, to: desk, catalog, house)
        await wait({ catalog.title(at: 0)?.watched != film.watched }, "the mark")
        await wait({ (0..<60).compactMap(other.title(at:)).first { $0.id == film.id }?.watched == catalog.title(at: 0)?.watched }, "the same mark in the other window")
        // The list of a window that has closed is whole for the next one.
        first.close()
        await wait({ catalog.count == 60 }, "the whole list again")
        house.show(.library("1"), inNewWindow: true)
        let third = try XCTUnwrap(house.windows.last)
        await wait({ PlexCommands.catalog(third)?.count == 60 }, "the third window's wall")
        XCTAssertFalse(PlexCommands.catalog(third) === other)
    }

    // MARK: 2. Late answers

    func testALateFailureOfTheOldServerIsNotTheNewOnes() async throws {
        let slow = PXNet.Switch(false), first = PlexSample.server.id
        services { id in Queries { () async throws(PlexError) -> [PlexLibrary] in
            if id == first, slow.value { try? await Task.sleep(for: .milliseconds(400)); throw .unreachable(server: "Den Server") }
            return PlexSample.libraries
        } }
        world.account.serverList = [PlexSample.server, PlexFakeWorld.second]
        Preferences.shared.defaults.set(first.raw, forKey: PlexHouse.serverKey)
        _ = try await open()
        slow.value = true
        let old = Task { await house.refresh() }
        await pause(0.1)
        house.use(PlexFakeWorld.second)
        await wait({ house.desk?.server.id == PlexFakeWorld.second.id }, "the second")
        await old.value
        await pause(0.5)
        XCTAssertNil(house.error)
        XCTAssertFalse(house.isRetrying)
        // What a page of the old server says afterward is for nobody either.
        let gone = PlexDesk(server: PlexSample.server, queries: world.queries, pictures: PlexSamplePictures(), reports: PlexSampleReports()) { PlexSampleStore(PlexSample.titles(in: $0, films: 1)) }
        await house.failed(.unreachable(server: "Den Server"), of: gone)
        XCTAssertNil(house.error)
    }

    func testALateGoodAnswerOfTheOldServerIsNotTheNewOnes() async throws {
        let slow = PXNet.Switch(false), first = PlexSample.server.id
        services { id in Queries { () async throws(PlexError) -> [PlexLibrary] in
            guard id == first else { return PlexSample.libraries }
            // (Answers late also when nobody waits for it any more.)
            if slow.value { await Task.detached { try? await Task.sleep(for: .milliseconds(600)) }.value }
            return [PlexSample.shows]
        } }
        world.account.serverList = [PlexSample.server, PlexFakeWorld.second]
        Preferences.shared.defaults.set(first.raw, forKey: PlexHouse.serverKey)
        _ = try await open()
        XCTAssertEqual(house.libraries.count, 1)
        slow.value = true
        let old = Task { await house.refresh() }
        await pause(0.1)
        house.use(PlexFakeWorld.second)
        await wait({ house.desk?.server.id == PlexFakeWorld.second.id }, "the second")
        await old.value
        await pause(0.9)
        XCTAssertEqual(house.libraries.count, PlexSample.libraries.count, "the old server's libraries under the new one's name")
    }

    func testALateFailureAfterSigningOutOrWhileSigningIn() async throws {
        let slow = PXNet.Switch(false)
        services { _ in Queries { () async throws(PlexError) -> [PlexLibrary] in
            if slow.value { try? await Task.sleep(for: .milliseconds(350)); throw .unreachable(server: "Den Server") }
            return PlexSample.libraries
        } }
        _ = try await open()
        slow.value = true
        _ = Task { await house.refresh() }
        await pause(0.1)
        house.startSignIn()
        await pause(0.6)
        XCTAssertTrue(isWaiting, "\(house.entry)")
        XCTAssertNil(house.error)
        house.cancelSignIn()

        slow.value = false
        await house.refresh()
        slow.value = true
        _ = Task { await house.refresh() }
        await pause(0.1)
        house.forget()
        await pause(0.6)
        XCTAssertEqual(house.entry, .signIn(nil))
    }

    func testALateFailureOfAMarkIsNotTheNewServers() async throws {
        let reports = Reports(.unreachable(server: "Den Server"))
        reports.slow = 0.4
        services(reports: reports)
        world.account.serverList = [PlexSample.server, PlexFakeWorld.second]
        Preferences.shared.defaults.set(PlexSample.server.id.raw, forKey: PlexHouse.serverKey)
        let window = try await open(.library("1"))
        let catalog = try XCTUnwrap(PlexCommands.catalog(window))
        await wait({ catalog.count == 60 }, "the wall")
        PlexCommands.mark(window, watched: true, titles: [try XCTUnwrap(catalog.title(at: 0))])
        await pause(0.1)
        house.use(PlexFakeWorld.second)
        await wait({ house.desk?.server.id == PlexFakeWorld.second.id }, "the second")
        await pause(0.6)
        XCTAssertEqual(reports.marks, 1)
        XCTAssertNil(house.error)
        XCTAssertNil(house.notice)
    }

    // MARK: 3. Several servers

    func testAChosenServerThatSleepsIsNoDeadEnd() async throws {
        let attic = PlexFakeWorld.second.id
        let awake = PXNet.Switch(false)
        services { id in Queries { () async throws(PlexError) -> [PlexLibrary] in
            if id == attic, !awake.value { throw .unreachable(server: "Attic") }
            return PlexSample.libraries
        } }
        world.account.serverList = [PlexSample.server, PlexFakeWorld.second]
        house.show()
        await wait({ house.entry == .choosing }, "the chooser")
        house.use(PlexFakeWorld.second)
        let asleep = PlexError.unreachable(server: "Attic")
        await wait({ house.entry == .failed(asleep) && house.job == nil }, "asleep")
        XCTAssertNil(Preferences.shared.defaults.string(forKey: PlexHouse.serverKey), "only a server that has answered is remembered")
        XCTAssertEqual(house.pageButton(asleep), "Choose Another Server")
        XCTAssertEqual(house.pageWords(asleep), "Attic does not answer. It may be asleep.")
        house.actOnPage(asleep)
        XCTAssertEqual(house.entry, .choosing)
        XCTAssertNotNil(house.job, "the asking can be ended")
        await wait({ house.reaches.count == 2 && house.job == nil }, "how each is reached")

        // Another start of Reel asks which one.
        let next = PlexHouse()
        next.services = house.services
        next.show()
        await wait({ next.entry == .choosing }, "the chooser at the next start")
        next.windows.forEach { $0.close() }

        // One that had answered and sleeps at the next start: its page leads to the others too.
        awake.value = true
        house.use(PlexFakeWorld.second)
        await wait({ house.desk != nil }, "Attic")
        XCTAssertEqual(Preferences.shared.defaults.string(forKey: PlexHouse.serverKey), attic.raw)
        awake.value = false
        let third = PlexHouse()
        third.services = house.services
        third.show()
        await wait({ third.entry == .failed(asleep) }, "asleep at the next start")
        XCTAssertEqual(third.pageButton(asleep), "Choose Another Server")
        third.windows.forEach { $0.close() }
    }

    func testTheOnlyServerHasTryAgain() async throws {
        world.queries.failure = .unreachable(server: "Den Server")
        house.connect()
        await wait({ house.entry == .failed(.unreachable(server: "Den Server")) }, "the page")
        XCTAssertEqual(house.pageButton(.unreachable(server: "Den Server")), "Try Again")
        XCTAssertEqual(house.pageButton(.localNetworkDenied), "Open Settings")
    }

    // MARK: 4. The notice over light posters

    /// The ground of the notice as Core Animation draws it (without what the glass itself adds): white words on it keep 4.5 to 1.
    func testTheNoticeCanBeReadOverLightPosters() async throws {
        world = PlexFakeWorld(films: 60, isLight: true)
        house.services = world.services
        let window = try await open(.library("1"))
        await wait({ PlexCommands.catalog(window)?.count == 60 }, "the wall")
        world.queries.failure = .noNetwork
        await house.refresh()
        await pause(1)
        let frame = try XCTUnwrap(window.contentView).frame
        let side = window.split.splitView.arrangedSubviews[0].frame.width
        let picture = try HDR1Light.read(window)
        HDR1Light.save(picture, "px-house-notice-light", peak: 1)
        // A column through the page: what the posters are, and the darkest long run in the notice's height.
        let y = Int(frame.height - 20 - 6), xs = Int(side + (frame.width - side) / 2 - 60)..<Int(side + (frame.width - side) / 2 + 60)
        let ground = xs.map { picture.top(y * picture.width + $0) }.sorted()[60]
        let posters = (0..<picture.width * picture.height).filter { picture.top($0) > 0.8 }.count
        XCTAssertGreaterThan(posters, 100_000, "the posters are light")
        print("PX-HOUSE notice ground \(ground), white on it \(1.05 / (ground + 0.05))")
        XCTAssertGreaterThanOrEqual(1.05 / (ground + 0.05), 4.5)
        window.close()
    }

    // MARK: 5. Back to the wall

    func testBackFindsTheWallAsItWas() async throws {
        let window = try await open(.library("1"))
        await wait({ PlexCommands.catalog(window)?.count == 60 }, "the wall")
        await pause(0.4)
        let grid = try XCTUnwrap(PlexCommands.wall(in: window.contentView))
        window.makeKeyAndOrderFront(nil)
        grid.scroll(to: 900)
        grid.select(12)
        await pause()
        let before = grid.offset, chosen = grid.selection.ids
        XCTAssertGreaterThan(before, 100)
        XCTAssertTrue(window.firstResponder === grid)
        window.navigation.go(to: .film(PlexSample.id(1_020)))
        await pause(0.4)
        // Beneath the page it draws nothing and gets no keys.
        XCTAssertTrue(grid.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(window.firstResponder === grid)
        XCTAssertEqual(PlexCommands.selected(window).count, 0, "the menu bar works on what is seen")
        window.navigation.back()
        await pause(0.5)
        let after = try XCTUnwrap(PlexCommands.wall(in: window.contentView))
        XCTAssertTrue(after === grid)
        XCTAssertFalse(grid.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(after.offset, before, accuracy: 1)
        XCTAssertEqual(after.selection.ids, chosen)
        XCTAssertTrue(window.firstResponder === grid, "the arrow keys go on")
        // Another library is another wall, and Watch has none.
        window.navigation.go(to: .library("2"))
        await pause(0.4)
        XCTAssertFalse(PlexCommands.wall(in: window.contentView) === grid)
        window.navigation.go(to: .watch)
        await pause(0.4)
        XCTAssertNil(PlexCommands.wall(in: window.contentView))
    }

    func testBackFindsTheSearchOfTheWallToo() async throws {
        let window = try await open(.library("1"))
        let catalog = try XCTUnwrap(PlexCommands.catalog(window))
        await wait({ catalog.count == 60 }, "the wall")
        window.bar.typed("harbor")
        await wait({ catalog.count < 60 }, "narrowed")
        let few = catalog.count
        window.navigation.go(to: .film(PlexSample.id(1_020)))
        await pause()
        XCTAssertEqual(window.navigation.searchText, "", "the field of a film's page")
        XCTAssertEqual(catalog.count, few)
        window.navigation.back()
        await pause()
        XCTAssertEqual(window.navigation.searchText, "harbor")
        XCTAssertEqual(window.bar.search?.searchField.stringValue, "harbor")
        XCTAssertEqual(catalog.count, few)
        window.navigation.go(to: .library("2"))
        await wait({ catalog.count == 60 }, "wide again")
        window.navigation.back()
        await pause()
        XCTAssertEqual(window.navigation.searchText, "")
    }

    // MARK: 6, 7. Opening, and back from the browser

    func testSomebodyWhoIsSignedInNeverSeesSignIn() async throws {
        await house.restore()
        XCTAssertEqual(house.signIn, .signedIn)
        var seen: [PlexEntry] = [house.entry]
        house.show()
        seen.append(house.entry)
        for _ in 0..<40 { if seen.last != house.entry { seen.append(house.entry) }; try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(house.desk)
        XCTAssertFalse(seen.contains { if case .signIn = $0 { true } else { false } }, "\(seen)")
        // Also before the account has said anything, and at the second opening.
        house.windows.first?.close()
        let next = PlexHouse()
        next.services = house.services
        next.show()
        XCTAssertEqual(next.entry, .opening)
        await wait({ next.desk != nil }, "the server")
        next.windows.forEach { $0.close() }
    }

    func testSomebodyWhoIsSignedOutSeesSignInOnceTheAccountHasSaidSo() async throws {
        world.account.signInState = .signedOut
        house.show()
        await wait({ house.entry == .signIn(nil) }, "the first page")
        world.account.signInState = .expired
        let next = PlexHouse()
        next.services = house.services
        next.show()
        await wait({ next.entry == .signIn(.signInExpired) }, "the first page")
        XCTAssertEqual(next.signIn, .expired)
        XCTAssertEqual(PlexSignInPage.sentence(.signInExpired, isExpired: true), "You need to sign in again. Your settings are kept.")
        next.windows.forEach { $0.close() }
    }

    func testAfterTheBrowserTheWindowThatAskedComesForward() async throws {
        world.account.signInState = .signedOut
        var came: [PlexWindow] = []
        house.services.comeForward = { came.append($0) }
        house.show()
        await wait({ house.entry == .signIn(nil) }, "the first page")
        house.startSignIn()
        await wait({ house.entry == .waiting(PlexFakeAccount.page) }, "waiting")
        XCTAssertEqual(came.count, 0)
        world.account.claim()
        await wait({ house.desk != nil }, "the server")
        XCTAssertEqual(came.count, 1)
        XCTAssertTrue(came.first === house.windows.first)
    }

    // MARK: 8. Try Again

    func testTryAgainAsksOnceAndSaysSo() async throws {
        let down = PXNet.Switch(false), at = PXNet.Switch(0), most = PXNet.Switch(0), asked = PXNet.Switch(0)
        services { _ in Queries { () async throws(PlexError) -> [PlexLibrary] in
            guard down.value else { return PlexSample.libraries }
            asked.change { $0 += 1 }
            at.change { $0 += 1 }
            most.value = max(most.value, at.value)
            try? await Task.sleep(for: .milliseconds(500))
            at.change { $0 -= 1 }
            throw .unreachable(server: "Den Server")
        } }
        house.services.retryWaits = []
        _ = try await open()
        down.value = true
        await house.refresh()
        XCTAssertEqual(house.line, "Does not answer")
        XCTAssertTrue(house.isStale)
        for _ in 0..<4 { house.tryAgain(); await pause(0.05) }
        XCTAssertEqual(house.line, "Connecting…")
        XCTAssertTrue(house.connecting, "the button rests meanwhile")
        XCTAssertTrue(house.isStale, "nothing lights up before the server is there")
        await pause(0.7)
        XCTAssertEqual(most.value, 1)
        XCTAssertEqual(asked.value, 2, "the refresh and one for four clicks")
        XCTAssertEqual(house.line, "Does not answer")
        XCTAssertFalse(house.connecting)
    }

    func testAServerThatSleepsGoesOnSleepingWhileItIsTried() async throws {
        house.services.retryWaits = [0.05]
        _ = try await open()
        world.queries.failure = .unreachable(server: "Den Server")
        await house.refresh()
        await wait({ house.isAsleep }, "asleep")
        let asked = world.queries.librariesAsked
        var seen: Set<String> = []
        house.tryAgain()
        for _ in 0..<40 { seen.insert("\(house.isStale) \(house.notice?.contains("lost") == true)"); try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(seen, ["true false"], "it does not fall back to a lost connection")
        XCTAssertEqual(world.queries.librariesAsked - asked, 1)
    }

    /// The last window was closed while the connection was lost: nobody tried meanwhile, so the next one asks at once.
    func testAWindowOpenedAfterALostConnectionAsksAtOnce() async throws {
        let window = try await open()
        world.queries.failure = .unreachable(server: "Den Server")
        await house.refresh()
        XCTAssertTrue(house.isRetrying)
        window.close()
        XCTAssertFalse(house.isRetrying)
        XCTAssertTrue(house.isStale)
        world.queries.failure = nil
        house.show()
        await wait({ house.error == nil }, "the answer")
        XCTAssertNotNil(house.desk)
    }

    // MARK: 9, 10. Tries of its own

    func testBackFromTheSystemSettingsReelAsksAgain() async throws {
        world.queries.failure = .localNetworkDenied
        house.show()
        await wait({ house.entry == .failed(.localNetworkDenied) && house.job == nil }, "the page")
        world.queries.failure = nil
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: house.windows[0])
        await wait({ house.desk != nil }, "the server")
        world.queries.failure = .localNetworkDenied
        await house.refresh()
        XCTAssertEqual(house.error, .localNetworkDenied)
        world.queries.failure = nil
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: house.windows[0])
        await wait({ house.error == nil }, "the notice is gone")
    }

    func testAServerThatStartsLeavesItsPageAlone() async throws {
        let left = PXNet.Switch(4)
        services { _ in Queries { () async throws(PlexError) -> [PlexLibrary] in
            try? await Task.sleep(for: .milliseconds(60))
            left.change { $0 -= 1 }
            if left.value > 0 { throw .starting(progress: nil) }
            return PlexSample.libraries
        } }
        house.services.retryWaits = [0.1]
        house.show()
        var seen: [PlexEntry] = []
        for _ in 0..<300 where house.desk == nil { if seen.last != house.entry { seen.append(house.entry) }; try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(house.desk)
        XCTAssertEqual(seen, [.opening, .failed(.starting(progress: nil))])
        XCTAssertEqual(house.pageWords(.starting(progress: nil)), "Den Server is starting up. Reel tries again by itself.")
        XCTAssertFalse(house.connecting)
        XCTAssertEqual(house.line, "At home")
    }

    // MARK: 11. Cancel

    func testCancelLeadsBackToWhatWasSeen() async throws {
        let window = try await open(.library("1"))
        world.account.signInState = .expired
        world.queries.failure = .signInExpired
        await house.refresh()
        let desk = house.desk
        for escape in [false, true] {
            house.act(on: .signInExpired)
            await wait({ house.entry == .waiting(PlexFakeAccount.page) }, "waiting")
            await wait({ window.sidebar.isCollapsed && window.title == "Xelp Streaming" }, "the page of the sign-in alone")
            window.navigation.go(to: .library("1"))
            if escape { window.sendEvent(try key("\u{1b}", 53, in: window)) } else { house.cancelSignIn() }
            XCTAssertNotNil(desk)
            XCTAssertTrue(house.desk === desk)
            XCTAssertTrue(house.showsServer)
            XCTAssertEqual(house.notice, "You need to sign in again. Your settings are kept.")
            await wait({ window.title == "Movies" }, "the wall")
        }
        // It did not work: the wall stays, and the notice says why.
        world.account.failure = .noNetwork
        house.act(on: .signInExpired)
        await wait({ house.job == nil }, "the failure")
        XCTAssertTrue(house.desk === desk)
        XCTAssertEqual(house.notice, PlexSignInPage.sentence(.noNetwork))
        XCTAssertEqual(house.noticeButton, "Sign In…")
        // It worked.
        world.account.failure = nil
        world.queries.failure = nil
        world.account.claim()
        house.act(on: .signInExpired)
        await wait({ house.desk != nil && house.desk !== desk }, "the server")
        XCTAssertNil(house.notice)
        XCTAssertEqual(window.navigation.place, .library("1"))
    }

    // MARK: 12. The View menu

    func testTheStatisticsItemFollowsTheWindowInFront() async throws {
        let window = try await open(.library("1"))
        PlexHouse.shared.front = window
        defer { PlexHouse.shared.front = nil }
        let item = NSHostingView(rootView: StatisticsMenuItem(model: nil, keys: false).reelHDREnvironment())
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = item
        host.orderFront(nil)
        defer { host.close() }
        await pause(0.2)
        window.makeKeyAndOrderFront(nil)
        await pause(0.2)
        let shut = item.fittingSize.width
        window.sendEvent(try key("1", 18, .command, in: window))
        if !window.showsStatistics { XCTAssertTrue(window.performKeyEquivalent(with: try key("1", 18, .command, in: window))) }
        XCTAssertTrue(window.showsStatistics)
        await pause()
        XCTAssertNotEqual(item.fittingSize.width, shut, "Show and Hide are of different length")
    }

    func testTheMenuBarHearsOfWhatChangesInTheWindow() async throws {
        let window = try await open(.library("1"))
        await wait({ PlexCommands.catalog(window)?.count == 60 }, "the wall")
        await pause()
        let grid = try XCTUnwrap(PlexCommands.wall(in: window.contentView))
        XCTAssertTrue(window.facts.showsSidebar)
        XCTAssertEqual(window.facts.selection, [])
        final class Heard: @unchecked Sendable { var count = 0 }
        let heard = Heard()
        withObservationTracking { _ = PlexMenuState(window) } onChange: { heard.count += 1 }
        grid.select(3)
        window.update()
        XCTAssertEqual(heard.count, 1)
        XCTAssertEqual(window.facts.selection.count, 1)
        window.toggleSidebar()
        await wait({ !window.facts.showsSidebar }, "the sidebar")
        XCTAssertTrue(window.sidebar.isCollapsed)
        window.navigation.go(to: .watch)
        await wait({ window.facts.selection.isEmpty }, "nothing is selected on another page")
    }

    // MARK: 13. The menu of the feature

    func testTheItemsAreOffWithAReason() async throws {
        XCTAssertEqual(PlexMenuState(nil).open, MenuReasons.noPlexWindow)
        world.account.signInState = .signedOut
        house.show()
        await wait({ house.entry == .signIn(nil) }, "the first page")
        let window = try XCTUnwrap(house.windows.first)
        var state = PlexMenuState(window)
        for why in [state.server, state.loadAgain, state.open, state.newWindow, state.play, state.mark, state.arrange] { XCTAssertEqual(why, "Sign in first") }

        world.account.signInState = .signedIn
        await house.restore()
        await wait({ house.desk != nil }, "the server")
        state = PlexMenuState(window)
        XCTAssertNil(state.server)
        XCTAssertNil(state.loadAgain)
        XCTAssertEqual(state.arrange, "Open a library first")
        window.navigation.go(to: .library("1"))
        await wait({ PlexCommands.catalog(window)?.count == 60 }, "the wall")
        await pause()
        state = PlexMenuState(window)
        XCTAssertNil(state.arrange)
        for why in [state.open, state.newWindow, state.play, state.mark] { XCTAssertEqual(why, "Select a film or show first") }

        let grid = try XCTUnwrap(PlexCommands.wall(in: window.contentView))
        grid.select(3)
        window.update()
        state = PlexMenuState(window)
        for why in [state.open, state.newWindow, state.play, state.mark] { XCTAssertNil(why) }

        // Asleep: what was seen can still be looked at.
        house.services.retryWaits = []
        world.queries.failure = .unreachable(server: "Den Server")
        await house.refresh()
        state = PlexMenuState(window)
        XCTAssertNil(state.open)
        XCTAssertEqual(state.play, "Your server does not answer")
        XCTAssertEqual(state.mark, "Your server does not answer")
        let menu = try XCTUnwrap(PlexCommands.contextMenu(window, for: grid.selection.ids))
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem && $0.isEnabled }.map(\.title), ["Open", "Open in New Window"])
        XCTAssertFalse(menu.autoenablesItems)
        world.queries.failure = nil
        await house.refresh()

        // The selected title, not the page behind it; on a title's page that title.
        let chosen = try XCTUnwrap(PlexCommands.selected(window).first)
        PlexCommands.openInNewWindow(window)
        XCTAssertEqual(house.windows.last?.navigation.place, .film(chosen.id))
        XCTAssertEqual(house.windows.count, 2)
        window.navigation.go(to: .film(PlexSample.id(1_020)))
        await pause()
        XCTAssertNil(PlexMenuState(window).newWindow)
        PlexCommands.openInNewWindow(window)
        XCTAssertEqual(house.windows.last?.navigation.place, .film(PlexSample.id(1_020)))
    }

    // MARK: 14, 15. Words

    func testAMarkTheServerRefusesSaysSoAndTryAgainSendsIt() async throws {
        let reports = Reports(.refused(code: 403, serverSays: nil))
        services(reports: reports)
        let window = try await open(.library("1"))
        let catalog = try XCTUnwrap(PlexCommands.catalog(window))
        await wait({ catalog.count == 60 }, "the wall")
        PlexCommands.mark(window, watched: true, titles: [try XCTUnwrap(catalog.title(at: 0))])
        await wait({ house.notice != nil }, "the notice")
        XCTAssertEqual(house.notice, "The server did not take the mark.")
        XCTAssertEqual(house.noticeButton, "Try Again")
        XCTAssertNil(house.error, "nothing is wrong with the server")
        house.actOnNotice()
        await wait({ reports.marks == 2 && house.notice != nil }, "the mark again")
        reports.failure = nil
        house.actOnNotice()
        await wait({ reports.marks == 3 }, "and again")
        await pause(0.1)
        XCTAssertNil(house.notice)
        // It goes away by itself.
        house.services.markStays = 0.1
        reports.failure = .busy(retryAfter: nil)
        PlexCommands.mark(window, watched: true, titles: [try XCTUnwrap(catalog.title(at: 0))])
        await wait({ house.notice != nil }, "the notice")
        await wait({ house.notice == nil }, "it fades")
        // What concerns the whole window is said as always.
        reports.failure = .noNetwork
        PlexCommands.mark(window, watched: true, titles: [try XCTUnwrap(catalog.title(at: 0))])
        await wait({ house.error == .noNetwork }, "no network")
    }

    func testTheLineSaysAtHomeOnlyWhenTheServerIsReached() async throws {
        _ = try await open()
        XCTAssertEqual(house.line, "At home")
        var lines: Set<String> = []
        for failure in [PlexError.noNetwork, .localNetworkDenied, .starting(progress: nil), .busy(retryAfter: nil), .signInExpired, .certificateRefused, .encryptionUnavailable] {
            world.queries.failure = failure
            world.account.signInState = failure == .signInExpired ? .expired : .signedIn
            await house.refresh()
            XCTAssertNotEqual(house.line, "At home", "\(failure)")
            XCTAssertFalse(house.line.isEmpty, "\(failure)")
            lines.insert(house.line)
        }
        XCTAssertEqual(lines.count, 7)
        world.queries.failure = nil
        await house.refresh()
        XCTAssertEqual(house.line, "At home")
    }

    // MARK: 16, 17. Looks

    func testTheSidebarAndArrangeAreCircles() async throws {
        let window = try await open(.library("1"))
        for id in [PlexToolbar.sidebar, PlexToolbar.arrange] {
            let view = try XCTUnwrap(window.toolbar?.items.first { $0.itemIdentifier == id }?.view)
            XCTAssertEqual(view.fittingSize.width, 36, id.rawValue)
        }
    }

    /// How wide the words of each row are and how much of them there is, whatever their color: a bold row has a third more.
    func testARowKeepsItsWeightWhenItIsChosen() async throws {
        house.connect()
        await wait({ house.desk != nil }, "the server")
        func ink(_ place: PlexPlace) async throws -> [(width: Int, amount: Float)] {
            let host = NSHostingView(rootView: PlexSidebar(house: house, navigation: PlexNavigation(place)).preferredColorScheme(.dark).reelHDREnvironment())
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            await pause(0.6)
            var queue: [NSView] = [host], table: NSTableView?
            while table == nil, !queue.isEmpty { let view = queue.removeFirst(); table = view as? NSTableView; queue += view.subviews }
            let list = try XCTUnwrap(table)
            let rows = [0, 2, 3].map { row in
                let rect = host.convert(list.convert(list.rect(ofRow: row), to: nil), from: nil)
                return host.isFlipped ? rect : CGRect(x: rect.minX, y: host.bounds.height - rect.maxY, width: rect.width, height: rect.height)
            }
            let picture = try HDR1Light.read(window)
            window.close()
            return rows.map { rect in
                let xs = Int(rect.minX) + 40..<Int(rect.maxX) - 20, ys = Int(rect.midY) - 8..<Int(rect.midY) + 8
                let ground = picture.top(Int(rect.midY) * picture.width + xs.upperBound)
                func light(_ x: Int, _ y: Int) -> Float { abs(picture.top(y * picture.width + x) - ground) }
                let most = xs.flatMap { x in ys.map { light(x, $0) } }.max() ?? 0
                let marked = xs.filter { x in ys.contains { light(x, $0) > most * 0.3 } }
                return ((marked.last ?? 0) - (marked.first ?? 0), xs.reduce(0) { sum, x in ys.reduce(sum) { $0 + light(x, $1) } } / max(most, 0.001))
            }
        }
        let watch = try await ink(.watch), movies = try await ink(.library("1")), shows = try await ink(.library("2"))
        for (row, words) in watch.enumerated() {
            XCTAssertGreaterThan(words.width, 20)
            for other in [movies[row], shows[row]] {
                XCTAssertEqual(other.width, words.width, "row \(row)")
                XCTAssertEqual(other.amount / words.amount, 1, accuracy: 0.1, "row \(row)")
            }
        }
    }

    func testTheQuietLinesAreAsBrightAsTheOthers() throws {
        func light(_ quiet: Bool) throws -> UInt8 {
            let renderer = ImageRenderer(content: PlexText("HHHHHHHH", quiet: quiet).padding(8).background(.black).environment(\.colorScheme, .dark))   // HDR-exempt: a picture of one line
            renderer.scale = 4
            let image = try XCTUnwrap(renderer.cgImage), w = image.width, h = image.height
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            let context = try XCTUnwrap(CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return stride(from: 0, to: bytes.count, by: 4).reduce(0) { max($0, bytes[$1]) }
        }
        let quiet = try light(true), plain = try light(false)
        XCTAssertGreaterThan(plain, 100)
        XCTAssertEqual(Double(quiet), Double(plain), accuracy: 3)
    }

    // MARK: 18. Size and place

    func testSizePlaceAndSidebarAreRemembered() async throws {
        let store = Preferences.shared.defaults, remembers = Preferences.shared.rememberWindow
        func clear() { store.removeObject(forKey: PlexWindow.frameKey); store.removeObject(forKey: PlexWindow.sidebarKey) }
        clear()
        defer { clear(); Preferences.shared.rememberWindow = remembers }
        Preferences.shared.rememberWindow = true
        let window = try await open()
        let wanted = NSRect(x: 60, y: 90, width: 1000, height: 640)
        await pause(PlexWindow.slideIn + 0.3)   // (the sidebar slides open: a place given meanwhile would not last)
        window.setFrame(wanted, display: true)
        window.split.splitView.setPosition(280, ofDividerAt: 0)
        await pause()
        window.close()
        let next = try await open()
        XCTAssertEqual(next.frame, wanted)
        XCTAssertEqual(next.split.splitView.arrangedSubviews[0].frame.width, 280, accuracy: 1)
        // The second one stands beside it and is as wide in the sidebar.
        house.show(.library("2"), inNewWindow: true)
        await pause()
        let second = try XCTUnwrap(house.windows.last)
        XCTAssertEqual(second.frame.size, wanted.size)
        XCTAssertNotEqual(second.frame.origin, wanted.origin)
        XCTAssertEqual(second.split.splitView.arrangedSubviews[0].frame.width, 280, accuracy: 1)
        second.close()
        // Quitting closes no window.
        next.setFrame(NSRect(x: 80, y: 100, width: 900, height: 600), display: true)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        XCTAssertEqual(store.string(forKey: PlexWindow.frameKey).map(NSRectFromString)?.width, 900)
        next.close()
        // On a screen that is not there any more: the main one.
        store.set(NSStringFromRect(NSRect(x: 40_000, y: 40_000, width: 1000, height: 640)), forKey: PlexWindow.frameKey)
        let third = try await open()
        XCTAssertTrue(NSScreen.screens.contains { $0.frame.intersects(third.frame) })
        third.close()
        Preferences.shared.rememberWindow = false
        store.set(NSStringFromRect(wanted), forKey: PlexWindow.frameKey)
        let fourth = try await open()
        XCTAssertNotEqual(fourth.frame, wanted, "the setting is off")
    }

    // MARK: 19. Lines nothing guarded

    func testClosingTheLastWindowEndsTheAskingOfASignIn() async throws {
        let number = PXNet.Switch(0)
        let stub = PXNetStub { request, _ in
            if request.httpMethod == "POST" { number.change { $0 += 1 }; return .json("{\"id\":\(number.value),\"code\":\"stand-in-code-\(number.value)\"}") }
            return .json("{\"id\":1,\"code\":\"stand-in-code-1\"}")
        }
        house.services.account = PlexAccount(transport: stub, secrets: PlexMemorySecrets(), sleep: { _ in try await Task.sleep(for: .milliseconds(15)) })
        house.show()
        await wait({ house.entry == .signIn(nil) }, "the first page")
        house.startSignIn()
        await wait({ stub.requests.count > 6 }, "asking")
        house.windows.first?.close()
        await pause(0.1)
        let then = stub.requests.count
        await pause(0.4)
        XCTAssertEqual(stub.requests.count, then)
        XCTAssertEqual(house.entry, .signIn(nil))
        XCTAssertNil(house.job)
    }

    func testAWindowThatIsOpenHearsOfWakingAndAClosedOneDoesNot() async throws {
        let window = try await open()
        let asked = world.queries.librariesAsked
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await wait({ world.queries.librariesAsked > asked }, "asked after waking")
        window.close()
        await pause(0.1)
        let closed = world.queries.librariesAsked
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await pause(0.4)
        XCTAssertEqual(world.queries.librariesAsked, closed)
    }

    func testAtTheFrontItAsksAgainAfterAMinute() async throws {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        house.services.now = { clock }
        let window = try await open()
        let asked = world.queries.librariesAsked
        clock = clock.addingTimeInterval(50)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await pause(0.2)
        XCTAssertEqual(world.queries.librariesAsked, asked)
        clock = clock.addingTimeInterval(20)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await wait({ world.queries.librariesAsked == asked + 1 }, "asked again")
    }

    func testSigningOutForgetsWhatWasChosenForItsTitles() throws {
        let store = Preferences.shared.defaults, table = "trackChoices", old = store.dictionary(forKey: table)
        defer { store.set(old, forKey: table) }
        let film = PlexItemAddress.scheme + "://stand-in-machine-1/1020"
        store.set([film: ["audio": "eng"], "/Movies/another.mkv": ["audio": "deu"]], forKey: table)
        house.forget()
        XCTAssertEqual(store.dictionary(forKey: table)?.keys.sorted(), ["/Movies/another.mkv"])
    }

    /// The whole page at 45 percent, as one layer.
    func testThePageOfAServerThatSleepsIsDim() async throws {
        world = PlexFakeWorld(films: 60, isLight: true)
        var measured: [Float] = []
        for sleeps in [false, true] {
            house.windows.forEach { $0.close() }
            house.forget()
            house.services = world.services
            house.services.retryWaits = []
            await pause(0.2)
            world.account.signInState = .signedIn
            world.queries.failure = nil
            let window = try await open(.library("1"))
            await wait({ PlexCommands.catalog(window)?.count == 60 }, "the wall")
            if sleeps { world.queries.failure = .unreachable(server: "Den Server"); await house.refresh() }
            await pause(1)
            let picture = try HDR1Light.read(window)
            measured.append(HDRMath.linearToSRGB(picture, x: 480, y: 200))
            window.close()
        }
        // The posters are 0.96, the window behind them about 0.12.
        XCTAssertGreaterThan(measured[0], 0.9)
        XCTAssertLessThan(measured[1], 0.6)
        XCTAssertGreaterThan(measured[1], 0.4)
    }

    func testTheWelcomePageHasTheWayInOnlyForSomebodyWhoIsSignedIn() async throws {
        let shared = PlexHouse.shared, old = shared.wasSignedIn
        defer { shared.wasSignedIn = old }
        func width(_ wasSignedIn: Bool) async -> CGFloat {
            shared.wasSignedIn = wasSignedIn
            let host = NSHostingView(rootView: WelcomeView(model: PlayerModel(preferences: Preferences.shared)).reelHDREnvironment().frame(width: 1200, height: 700))
            host.frame = NSRect(x: 0, y: 0, width: 1200, height: 700)
            host.layoutSubtreeIfNeeded()
            await pause(0.2)
            var words = 0
            func walk(_ view: NSView) { words += 1; view.subviews.forEach(walk) }
            walk(host)
            return CGFloat(words)
        }
        let out = await width(false), signedIn = await width(true), again = await width(false)
        XCTAssertEqual(out, again)
        XCTAssertNotEqual(out, signedIn)
    }
}

private extension HDRMath {
    static func linearToSRGB(_ picture: HDR1Picture, x: Int, y: Int) -> Float {
        let light = picture.top(y * picture.width + x)
        return light <= 0.0031308 ? light * 12.92 : 1.055 * pow(light, 1 / 2.4) - 0.055
    }
}

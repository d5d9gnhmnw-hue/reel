import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane PX-HOUSE: the window around the pages. An invented account and invented titles: nobody is asked.
@MainActor
class PlexHouseCase: XCTestCase {
    var world: PlexFakeWorld!
    var house: PlexHouse!
    private var savedHDR = InterfaceHDRStrength.off

    override func setUp() async throws {
        _ = NSApplication.shared
        PlexFeature.forced = true
        // (The window with all its pages. What a window without them does: PlexJoinPagesTests.)
        PlexPage.offersAll = true
        savedHDR = Preferences.shared.interfaceHDR
        Preferences.shared.interfaceHDR = .off
        for key in [PlexHouse.serverKey, PlexHouse.signedInKey] { Preferences.shared.defaults.removeObject(forKey: key) }
        world = PlexFakeWorld(films: 60)
        house = PlexHouse()
        house.services = world.services
    }

    override func tearDown() async throws {
        house.windows.forEach { $0.close() }
        house.forget()
        house = nil
        (PlexPage.offersAll, PlexPage.off) = (false, [])
        Preferences.shared.defaults.removeObject(forKey: PlexHouse.serverKey)
        Preferences.shared.interfaceHDR = savedHDR
        HDRInterface.simulatedHeadroom = nil
        PlexFeature.forced = nil
        SettingsWindow.window?.close()
    }

    /// Waits on the main loop, never longer than `seconds`.
    @discardableResult
    func wait(_ done: () -> Bool, _ what: String = "", seconds: Double = 8, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), "waited for \(what)", file: file, line: line)
        return done()
    }

    func pause(_ seconds: Double = 0.3) async { try? await Task.sleep(for: .seconds(seconds)) }

    /// A window that is signed in and shows the server.
    func open(_ place: PlexPlace = .watch) async throws -> PlexWindow {
        house.show(place)
        await wait({ house.desk != nil }, "the server")
        await pause()
        return try XCTUnwrap(house.windows.last)
    }
}

final class PlexHousePagesTests: PlexHouseCase {
    // MARK: Signing in

    func testSignInFromTheFirstPageToTheServer() async throws {
        world.account.signInState = .signedOut
        await house.restore()
        XCTAssertEqual(house.entry, .signIn(nil))
        house.startSignIn()
        await wait({ house.entry == .waiting(PlexFakeAccount.page) }, "the waiting page")
        XCTAssertEqual(world.pages.opened, [PlexFakeAccount.page])
        XCTAssertEqual(PlexHouse.code(of: PlexFakeAccount.page), "stand-in-code-0001")
        house.openBrowserAgain()
        XCTAssertEqual(world.pages.opened.count, 2)
        world.account.claim()
        await wait({ house.desk != nil }, "the server")
        XCTAssertEqual(house.signIn, .signedIn)
        XCTAssertEqual(house.libraries.count, 2)
        XCTAssertEqual(house.reach, "At home")
        XCTAssertEqual(house.line, "At home")
        XCTAssertEqual(Preferences.shared.defaults.string(forKey: PlexHouse.serverKey), PlexSample.server.id.raw)
    }

    func testCancelGoesBackToTheFirstPageAndSignsNothingOut() async throws {
        world.account.signInState = .signedOut
        house.startSignIn()
        await wait({ house.entry == .waiting(PlexFakeAccount.page) }, "the waiting page")
        let job = house.job
        house.cancelSignIn()
        await job?.value
        XCTAssertEqual(house.entry, .signIn(nil))
        XCTAssertNil(house.job)
        XCTAssertNil(house.desk)
        XCTAssertEqual(world.account.signOuts, 0)
    }

    func testEveryFailureOfSigningInIsOneSentenceOnTheFirstPage() async throws {
        let failures: [PlexError] = [.signInExpired, .busy(retryAfter: nil), .noNetwork, .unreachable(server: "Den Server"), .certificateRefused, .localNetworkDenied]
        for failure in failures {
            world.account.signInState = .signedOut
            world.account.failure = failure
            house.startSignIn()
            await wait({ house.entry == .signIn(failure) }, "\(failure)")
            let sentence = PlexSignInPage.sentence(failure)
            XCTAssertFalse(sentence.isEmpty, "\(failure)")
            XCTAssertFalse(sentence.contains("\n"), sentence)
            XCTAssertNil(house.desk)
        }
        XCTAssertEqual(PlexSignInPage.sentence(.signInExpired), "Signing in was not finished in time.")
    }

    func testTheFirstPageSaysWhatIsNeeded() {
        XCTAssertEqual(PlexSignInPage.needs, "You need a Plex Media Server, yours or a friend's.")
        XCTAssertTrue(PlexSignInPage.how.contains("Your browser opens plex.tv."))
        XCTAssertEqual(PlexSignInPage.independent, "Reel is independent and not made or supported by Plex.")
    }

    // MARK: Choosing a server

    func testSeveralServersAreOfferedAndTheChosenOneIsUsed() async throws {
        world.account.serverList = [PlexSample.server, PlexFakeWorld.second]
        house.connect()
        await wait({ house.entry == .choosing && house.reaches.count == 2 }, "the chooser")
        XCTAssertNil(house.desk)
        XCTAssertEqual(Set(house.reaches.values), ["At home"])
        house.use(PlexFakeWorld.second)
        await wait({ house.desk != nil }, "the second server")
        XCTAssertEqual(house.desk?.server.id, PlexFakeWorld.second.id)
        XCTAssertEqual(Preferences.shared.defaults.string(forKey: PlexHouse.serverKey), PlexFakeWorld.second.id.raw)
        // The next time it is used without asking.
        house.connect()
        await wait({ house.job == nil && house.desk != nil }, "the kept one")
        XCTAssertEqual(house.desk?.server.id, PlexFakeWorld.second.id)
    }

    func testAnAccountWithoutAServerSaysSo() async throws {
        world.account.serverList = []
        house.connect()
        await wait({ house.entry == .noServer }, "no server")
    }

    func testAnUnencryptedConnectionIsAskedForAndOnlyTheYesAllowsIt() async throws {
        world.queries.failure = .encryptionUnavailable
        house.connect()
        await wait({ house.entry == .unencrypted(PlexSample.server) }, "the question")
        XCTAssertEqual(world.account.unencrypted, [])
        house.declineUnencrypted()
        XCTAssertEqual(house.entry, .failed(.encryptionUnavailable))
        XCTAssertEqual(world.account.unencrypted, [])
        world.queries.failure = nil
        house.allowUnencrypted(PlexSample.server)
        await wait({ house.desk != nil }, "the server")
        XCTAssertEqual(world.account.unencrypted, [PlexSample.server.id])
        XCTAssertTrue(PlexSignInPage.unencrypted("Den Server").contains("Anyone on this network could then read your access"))
    }

    // MARK: The states of a server

    func testAServerThatNeverAnsweredIsAPageOfItsOwn() async throws {
        world.queries.failure = .unreachable(server: "Den Server")
        house.connect()
        await wait({ house.entry == .failed(.unreachable(server: "Den Server")) }, "the page")
        XCTAssertNil(house.desk)
        world.queries.failure = nil
        house.tryAgain()
        await wait({ house.desk != nil }, "the server")
    }

    func testTheNoticeOverAPageThatStays() async throws {
        house.services.retryWaits = []
        house.connect()
        await wait({ house.desk != nil }, "the server")
        XCTAssertNil(house.notice)

        world.queries.failure = .unreachable(server: "Den Server")
        await house.refresh()
        XCTAssertNotNil(house.desk, "the page stays")
        XCTAssertTrue(house.isStale)
        XCTAssertEqual(house.line, "Does not answer")
        XCTAssertTrue(house.notice?.hasPrefix("Den Server does not answer. It may be asleep. You see what was there at ") == true, house.notice ?? "")

        world.queries.failure = .starting(progress: nil)
        await house.refresh()
        XCTAssertEqual(house.notice, "Den Server is starting up. Reel tries again by itself.")
        XCTAssertTrue(house.isStale)

        for failure in [PlexError.noNetwork, .localNetworkDenied] {
            world.queries.failure = failure
            await house.refresh()
            XCTAssertEqual(house.notice, failure.sentence)
            XCTAssertFalse(house.isStale)
        }
        house.act(on: .localNetworkDenied)
        XCTAssertEqual(world.pages.opened.last?.scheme, "x-apple.systempreferences")

        world.account.signInState = .expired
        world.queries.failure = .signInExpired
        await house.refresh()
        XCTAssertEqual(house.signIn, .expired)
        XCTAssertEqual(house.error, .signInExpired)
        XCTAssertEqual(house.error?.button, "Sign In…")

        world.account.signInState = .signedIn
        world.queries.failure = nil
        await house.refresh()
        XCTAssertNil(house.error)
        XCTAssertEqual(house.signIn, .signedIn)
        XCTAssertFalse(house.isStale)
    }

    /// Only the account says whether somebody is signed out.
    func testOneRefusedRequestSignsNobodyOut() async throws {
        house.connect()
        await wait({ house.desk != nil }, "the server")
        world.queries.failure = .signInExpired
        await house.refresh()
        XCTAssertEqual(house.signIn, .signedIn)
    }

    func testALostConnectionIsTriedAgainAFewTimesAndThenNoMore() async throws {
        house.services.retryWaits = [0.02, 0.02]
        _ = try await open()
        world.queries.failure = .unreachable(server: "Den Server")
        let before = world.queries.librariesAsked
        await house.refresh()
        XCTAssertEqual(house.notice, "The connection to Den Server was lost.")
        XCTAssertFalse(house.isStale)
        XCTAssertEqual(house.line, "Connecting…")
        await wait({ !house.isRetrying }, "the last try")
        await pause(0.2)
        XCTAssertEqual(world.queries.librariesAsked - before, 3, "the refresh and two tries")
        XCTAssertTrue(house.isStale)

        world.queries.failure = nil
        house.tryAgain()
        await wait({ house.error == nil }, "the answer")
    }

    // MARK: Launch, windows, signing out

    /// The Keychain is asked when a window opens, not at every launch: whether somebody signed in once is a plain setting.
    func testAtLaunchNeitherTheAccountNorTheServerIsAsked() async throws {
        SourceItems.remove()
        house.launched()
        await pause(0.2)
        XCTAssertNil(SourceItems.provider(for: PXSeam.film), "nobody has signed in here")
        house.show()
        await wait({ house.desk != nil }, "the server")
        XCTAssertTrue(Preferences.shared.defaults.bool(forKey: PlexHouse.signedInKey))
        XCTAssertNotNil(SourceItems.provider(for: PXSeam.film))
        house.windows.forEach { $0.close() }
        // (What the start page was asking for still comes.)
        await pause()
        // The next start.
        SourceItems.remove()
        house = PlexHouse()
        house.services = world.services
        let (accountAsked, serverAsked) = (world.account.statesAsked, world.queries.librariesAsked)
        house.launched()
        await pause(0.3)
        XCTAssertTrue(house.wasSignedIn)
        XCTAssertNotNil(SourceItems.provider(for: PXSeam.film), "a title can be opened")
        XCTAssertEqual(world.account.statesAsked, accountAsked)
        XCTAssertEqual(world.queries.librariesAsked, serverAsked)
        XCTAssertNil(house.desk)
        XCTAssertNil(house.job)
    }

    func testTheWindowOfSomebodyWhoIsNotSignedIn() async throws {
        world.account.signInState = .signedOut
        house.show()
        await pause()
        let window = try XCTUnwrap(house.windows.first)
        XCTAssertEqual(window.title, "Xelp Streaming")
        XCTAssertEqual(window.subtitle, "")
        XCTAssertTrue(window.sidebar.isCollapsed)
        XCTAssertTrue(window.toolbar?.items.filter { $0.itemIdentifier != .sidebarTrackingSeparator && $0.itemIdentifier != .flexibleSpace }.allSatisfy(\.isHidden) == true)
        XCTAssertEqual(window.contentMinSize, NSSize(width: 860, height: 560))
        XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua, "like Library it is always dark")
    }

    func testTitleCountAndSearchOfAWall() async throws {
        let window = try await open()
        XCTAssertEqual(window.title, "Watch")
        XCTAssertFalse(window.sidebar.isCollapsed)
        window.navigation.go(to: .library("1"))
        await wait({ window.subtitle == "60 films" }, "the count, was \(window.subtitle)")
        XCTAssertEqual(window.title, "Movies")
        window.bar.typed("harbor")
        let catalog = try XCTUnwrap(PlexCommands.catalog(window))
        await wait({ catalog.count < 60 && window.subtitle == "\(catalog.count) films" }, "the narrowed count, was \(window.subtitle)")
        XCTAssertGreaterThan(catalog.count, 0)
        window.navigation.go(to: .library("2"))
        await wait({ window.title == "TV Shows" }, "the shows")
        await wait({ catalog.count == 60 }, "what one window narrowed is wide again")
    }

    func testTheCountsAreSaidInWords() {
        XCTAssertEqual(PlexWindow.count(1_204, kind: .movie, show: .everything), "1,204 films")
        XCTAssertEqual(PlexWindow.count(312, kind: .movie, show: .unwatched), "312 unwatched films")
        XCTAssertEqual(PlexWindow.count(1, kind: .show, show: .everything), "1 show")
        XCTAssertEqual(PlexWindow.count(2, kind: .show, show: .inProgress), "2 started shows")
    }

    func testBackAndForward() {
        let navigation = PlexNavigation()
        navigation.go(to: .library("1"))
        navigation.go(to: .film(PlexItemID("1001")!))
        navigation.back()
        XCTAssertEqual(navigation.place, .library("1"))
        navigation.back()
        XCTAssertEqual(navigation.place, .watch)
        navigation.back()
        XCTAssertEqual(navigation.place, .watch)
        navigation.forward()
        XCTAssertEqual(navigation.place, .library("1"))
        navigation.go(to: .library("2"))
        XCTAssertEqual(navigation.ahead, [])
        navigation.search("ha")
        navigation.search("harbor")
        XCTAssertEqual(navigation.place, .search("harbor"))
        navigation.search("")
        XCTAssertEqual(navigation.place, .library("2"), "one step for the whole search")
    }

    func testASecondWindowHasAPlaceOfItsOwnAndTheSameServer() async throws {
        let first = try await open()
        house.show(.library("2"), inNewWindow: true)
        await wait({ house.windows.count == 2 }, "two windows")
        let second = try XCTUnwrap(house.windows.last)
        XCTAssertEqual(first.navigation.place, .watch)
        XCTAssertEqual(second.navigation.place, .library("2"))
        XCTAssertNotEqual(first.frame.origin, second.frame.origin)
        house.show()
        XCTAssertEqual(house.windows.count, 2, "Show only brings one forward")
        second.close()
        first.close()
        XCTAssertFalse(house.hasWindow)
    }

    func testSigningOutForgetsEverythingAndTheAccountLast() async throws {
        let window = try await open(.library("1"))
        window.navigation.go(to: .library("2"))
        SourceItems.register(PlexSampleProvider())
        XCTAssertNotNil(SourceItems.provider(for: PXSeam.film))
        house.forget()
        XCTAssertNil(house.desk)
        XCTAssertEqual(house.libraries, [])
        XCTAssertEqual(house.signIn, .signedOut)
        XCTAssertEqual(house.entry, .signIn(nil))
        XCTAssertEqual(window.navigation.place, .watch)
        XCTAssertEqual(window.navigation.behind, [])
        XCTAssertNil(Preferences.shared.defaults.string(forKey: PlexHouse.serverKey))
        XCTAssertNil(SourceItems.provider(for: PXSeam.film), "no address of an item opens any more")
        await wait({ world.account.signOuts > 0 }, "the account")
        await wait({ window.title == "Xelp Streaming" && window.sidebar.isCollapsed }, "the window")
    }

    func testTheQuestionBeforeSigningOutSaysWhatGoes() {
        XCTAssertEqual(PlexSettingsPane.question(waiting: 0), "Reel forgets the sign-in, the lists and the pictures on this Mac. Nothing changes on your server.")
        XCTAssertTrue(PlexSettingsPane.question(waiting: 1).hasSuffix(" 1 watched mark has not reached your server yet and is thrown away."))
        XCTAssertTrue(PlexSettingsPane.question(waiting: 3).hasSuffix(" 3 watched marks have not reached your server yet and are thrown away."))
    }

    // MARK: Menus

    func testTheMenuOfAPosterMarksAndAsksFirstAboveTen() async throws {
        let window = try await open(.library("1"))
        let catalog = try XCTUnwrap(PlexCommands.catalog(window))
        await wait({ catalog.count == 60 }, "the wall")
        let one = try XCTUnwrap(catalog.title(at: 0))
        let menu = try XCTUnwrap(PlexCommands.contextMenu(window, for: [one.id]))
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title), ["Open", "Open in New Window", "Play", "Start from Beginning", "Mark as Watched", "Mark as Unwatched"])
        menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == "Mark as Watched" }))
        await wait({ !world.reports.told.isEmpty }, "the mark")
        let told = world.reports.told.count

        let many = (0..<11).compactMap { catalog.title(at: $0) }
        PlexCommands.mark(window, watched: false, titles: many)
        await wait({ window.attachedSheet != nil }, "the question")
        XCTAssertEqual(world.reports.told.count, told, "nothing is sent before the yes")
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertSecondButtonReturn)
        await pause(0.2)
        XCTAssertEqual(world.reports.told.count, told)

        menu.performActionForItem(at: 0)
        XCTAssertEqual(window.navigation.place, .film(one.id))
    }

    // MARK: Brightness and size

    /// The rectangle of one toolbar item in a picture of the title bar.
    private func rect(_ id: NSToolbarItem.Identifier, in window: PlexWindow) throws -> CGRect {
        let view = try XCTUnwrap(window.toolbar?.items.first { $0.itemIdentifier == id }?.view)
        let bar = try XCTUnwrap(window.standardWindowButton(.closeButton)?.superview?.superview)
        let found = view.convert(view.bounds, to: bar)
        return bar.isFlipped ? found : CGRect(x: found.minX, y: bar.bounds.height - found.maxY, width: found.width, height: found.height)
    }

    private func peak(_ picture: HDR1Picture, in rect: CGRect) -> Float {
        var best: Float = 0
        for y in max(0, Int(rect.minY))..<min(picture.height, Int(rect.maxY)) {
            for x in max(0, Int(rect.minX))..<min(picture.width, Int(rect.maxX)) { best = max(best, picture.top(y * picture.width + x)) }
        }
        return best
    }

    /// The words Reel draws over the title and the count are where the system's own are, also after the sidebar slid in and Back appeared.
    private func assertCoversLieOnTheirWords(_ window: PlexWindow) throws {
        let bar = try XCTUnwrap(window.standardWindowButton(.closeButton)?.superview)
        var covers: [CGRect] = [], fields: [String: CGRect] = [:], queue: [NSView] = [bar]
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if String(describing: type(of: view)) == "HDRTitleCover" { covers += view.subviews.map { view.convert($0.frame, to: bar) }; continue }
            if let field = view as? NSTextField, !field.isHiddenOrHasHiddenAncestor { fields[field.stringValue] = field.convert(field.bounds, to: bar) }
            queue += view.subviews
        }
        XCTAssertEqual(covers.count, 2, "title and count")
        let words = [window.title, window.subtitle].compactMap { fields[$0] }
        for found in words {
            XCTAssertTrue(covers.contains { abs($0.minX - found.minX) <= 1 && abs($0.minY - found.minY) <= 1 }, "no cover at \(found), covers \(covers)")
        }
        XCTAssertEqual(words.count, 2)
    }

    func testTheToolbarAndTheSubtitleFollowTheBrightness() async throws {
        HDRInterface.simulatedHeadroom = 4
        for strength in [InterfaceHDRStrength.off, .bright] {
            Preferences.shared.interfaceHDR = strength
            world.account.signInState = .signedIn
            let window = try await open(.library("1"))
            window.navigation.go(to: .library("2"))
            window.navigation.go(to: .library("1"))
            window.makeKeyAndOrderFront(nil)
            await wait({ window.subtitle == "60 films" && (strength == .off) == (window.light.hdr == .off) }, "the light")
            await pause(0.8)
            if strength != .off { try assertCoversLieOnTheirWords(window) }
            let places = try rect(PlexToolbar.places, in: window), arrange = try rect(PlexToolbar.arrange, in: window), side = try rect(PlexToolbar.sidebar, in: window)
            let picture = try HDR1Light.readTitleBar(window)
            let measured = [peak(picture, in: places), peak(picture, in: arrange), peak(picture, in: side), picture.peak(except: [HDR1Light.buttons(window)])]
            HDR1Light.note("PX-HOUSE title bar \(strength): back/forward \(measured[0]), arrange \(measured[1]), sidebar \(measured[2]), all \(measured[3])")
            print("PX-HOUSE title bar \(strength): \(measured)")
            HDR1Light.save(picture, "px-house-bar-\(strength)", peak: strength == .off ? 1 : 2.5)
            for value in measured.prefix(3) {
                if strength == .off { XCTAssertLessThanOrEqual(value, 1.05) } else { XCTAssertGreaterThan(value, 1.6) }
                XCTAssertGreaterThan(value, 0.15, "nothing was drawn there")
            }
            if strength == .bright { XCTAssertLessThanOrEqual(picture.peak, 2.5 * 1.05) }
            window.close()
            let before = world.account.signOuts
            house.forget()
            // The account signs out behind it; the next round signs in again.
            await wait({ world.account.signOuts > before }, "signed out")
        }
    }

    func testNothingInTheToolbarChangesItsSize() async throws {
        let window = try await open()
        func sizes() -> [CGSize] { window.toolbar?.items.compactMap(\.view).map(\.frame.size) ?? [] }
        let before = sizes()
        XCTAssertEqual(before.count, 3)
        window.navigation.go(to: .library("1"))
        await pause()
        window.navigation.back()
        await pause()
        XCTAssertEqual(sizes(), before)
    }
}

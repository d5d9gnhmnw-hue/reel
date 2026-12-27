import AppKit
import XCTest
@testable import Reel

/// Hardening lane FH3: what lives longer than one window, and signing out at every moment.
final class HuntFH3LifeTests: PlexHouseCase {
    /// An account whose second sign-out takes until the test lets it go (10 s at most), as the Keychain's can take its time; and, with `isLate`, a sign-in that is
    /// through although Cancel came at that moment.
    private final class SlowLeaving: PlexHouseAccount, @unchecked Sendable {
        let inner: PlexFakeAccount
        private let lock = NSLock()
        private var begun = 0, isFree = false
        let isLate: Bool
        func letGo() { lock.withLock { isFree = true } }
        init(_ inner: PlexFakeAccount, isLate: Bool = false) { (self.inner, self.isLate) = (inner, isLate) }
        private func untilLetGo() async {
            for _ in 0..<1_000 where !lock.withLock({ isFree }) { await Task.detached { try? await Task.sleep(for: .milliseconds(10)) }.value }
        }
        func state() async -> PlexSignInState { await inner.state() }
        func beginSignIn() async throws(PlexError) -> PlexPin { try await inner.beginSignIn() }
        func check(_ pin: PlexPin) async throws(PlexError) -> Bool { try await inner.check(pin) }
        func servers() async throws(PlexError) -> [PlexServerInfo] { try await inner.servers() }
        func signOut() async {
            let number = lock.withLock { begun += 1; return begun }
            if number == 2 { await untilLetGo() }
            await inner.signOut()
        }
        func signIn(open: @Sendable (URL) async -> Void) async throws(PlexError) {
            guard isLate else { return try await inner.signIn(open: open) }
            await open(PlexFakeAccount.page)
            await untilLetGo()
        }
        func allowUnencrypted(_ server: PlexServerKey) async { await inner.allowUnencrypted(server) }
    }

    /// A window that was closed is gone, with its wall: nothing of it listens, draws or holds pictures for the rest of the evening.
    func testAClosedWindowAndItsWallGoAway() async throws {
        weak var window: PlexWindow?
        weak var wall: PlexWallGrid?
        weak var navigation: PlexNavigation?
        do {
            let opened = try await open(.library("1"))
            await wait({ PlexCommands.catalog(opened)?.count == 60 }, "the wall")
            await wait({ opened.wall != nil }, "the grid")
            (window, wall, navigation) = (opened, opened.wall, opened.navigation)
            opened.close()
        }
        XCTAssertTrue(house.windows.isEmpty)
        XCTAssertFalse(house.isWatching, "nobody looks: no watch of the network")
        for _ in 0..<40 where window != nil || wall != nil { await pause(0.05) }
        XCTAssertNil(wall, "the wall of a closed window")
        XCTAssertNil(navigation, "the places of a closed window")
        XCTAssertNil(window, "a closed window")
    }

    /// Sign Out, and Forget Saved Logins a moment later: the sign-out is over when both are, not when the first is.
    func testTwoSignOutsAreOverWhenBothAre() async throws {
        let account = world.account, slow = SlowLeaving(account)
        house.services.account = slow
        _ = try await open()
        house.forget()
        house.forget()
        await wait({ account.signOuts == 1 }, "the first")
        await pause(0.1)
        XCTAssertTrue(PlexHouse.isLeaving, "the second sign-out is still under way")
        slow.letGo()
        await house.hasLeft()
        XCTAssertEqual(account.signOuts, 2, "hasLeft returns when nothing of a sign-out is under way")
        XCTAssertFalse(PlexHouse.isLeaving)
    }

    /// Signing out while a server that starts up is asked again and again: the asking ends.
    func testSigningOutEndsTheTriesOfAServerThatStarts() async throws {
        house.services.retryWaits = [0.05]
        world.queries.failure = .starting(progress: nil)
        house.show()
        await wait({ world.queries.librariesAsked > 3 }, "tries")
        house.forget()
        await house.hasLeft()
        let then = world.queries.librariesAsked
        await pause(0.5)
        XCTAssertEqual(world.queries.librariesAsked, then)
        XCTAssertEqual(house.entry, .signIn(nil))
        XCTAssertFalse(house.isRetrying)
    }

    /// The sign-in ran out while a film played, and it is somebody else of the household who signs in again in the browser: where the first person stood is not told
    /// to the server under the second one's name.
    func testASignInAfterAnExpiredOneTellsTheServerNothingOfBefore() async throws {
        let outbox = PlexOutbox.shared
        outbox.removeAll()
        defer { outbox.removeAll() }
        outbox.put(server: PlexSample.server.id.raw, item: "1020", session: "stand-in-session-1", state: "stopped", place: 600, length: 6_000, when: Date(), ended: false, continuing: false)
        XCTAssertEqual(outbox.all.count, 1)
        world.account.signInState = .expired
        house.show()
        await wait({ house.entry == .signIn(.signInExpired) }, "the page that asks to sign in again")
        XCTAssertEqual(outbox.all.count, 1, "nothing is thrown away before somebody has signed in")
        house.startSignIn()
        world.account.claim()
        await wait({ house.desk != nil }, "the server")
        XCTAssertEqual(outbox.all.map(\.item), [], "what was unsent under the old sign-in")
    }

    /// The other door to the same fault: the first person's film still stands paused in its window, and the player says every ten seconds, and when it is closed, where it stands.
    /// Under the next sign-in it says nothing until somebody plays it. One that plays goes on being told.
    func testAFilmThatStandsPausedIsNotToldUnderTheNextSignIn() async throws {
        let provider = PlexProvider(), heard = PlexSampleReports(), server = PlexSample.server.id
        provider.watch = ({}, {})
        provider.wasPlayed = { _ in }
        PlexPlayer.provider = provider
        defer { PlexPlayer.provider = .shared; SourceItems.remove() }
        provider.connect(PlexLink(server: server, client: Task { PlexFakeClient(server: server) }, queries: world.queries, pictures: PlexLightPictures(), reports: heard))
        let films = try ["1", "2", "3"].map { PlexItemAddress(server: server, item: try XCTUnwrap(PlexItemID($0)), part: 0) }
        let players = films.map { _ in PlayerModel(preferences: K6.preferences()) }
        for (film, player) in zip(films, players) {
            provider.add(PlexProvider.Entry(address: film, name: "Film \(film.item.raw)"))
            provider.note(.playing, of: film.url, in: player)
        }
        for n in 0..<2 { provider.note(.paused, of: films[n].url, in: players[n]) }
        XCTAssertEqual(heard.told.count, 5)

        world.account.signInState = .expired
        house.show()
        await wait({ house.entry == .signIn(.signInExpired) }, "the page that asks to sign in again")
        provider.note(.moved(700), of: films[0].url, in: players[0])
        XCTAssertEqual(heard.told.count, 6, "until then everything is as it was")
        house.startSignIn()
        world.account.claim()
        await wait({ house.desk != nil }, "the server")

        provider.note(.moved(800), of: films[0].url, in: players[0])
        provider.note(.closed(800), of: films[0].url, in: players[0])
        XCTAssertEqual(heard.told.count, 6, "paused since the sign-in before: \(heard.told)")
        provider.note(.playing, of: films[1].url, in: players[1])
        provider.note(.closed(60), of: films[1].url, in: players[1])
        XCTAssertEqual(heard.told.suffix(2), ["playing 2", "closed(Optional(60.0)) 2"], "played again")
        provider.note(.place(50), of: films[2].url, in: players[2])
        provider.note(.closed(50), of: films[2].url, in: players[2])
        XCTAssertEqual(heard.told.count, 10, "one that plays: \(heard.told)")
    }

    /// Cancel in the moment in which the browser's yes has arrived: the new sign-in is kept already, so what was unsent under the old one goes all the same.
    func testACancelThatComesTooLateLeavesNothingUnsentEither() async throws {
        let outbox = PlexOutbox.shared, account = SlowLeaving(world.account, isLate: true)
        outbox.removeAll()
        defer { outbox.removeAll() }
        outbox.put(server: PlexSample.server.id.raw, item: "1020", session: "stand-in-session-1", state: "stopped", place: 600, length: 6_000, when: Date(), ended: false, continuing: false)
        house.services.account = account
        world.account.signInState = .expired
        house.show()
        await wait({ house.entry == .signIn(.signInExpired) }, "the page that asks to sign in again")
        house.startSignIn()
        await wait({ house.entry == .waiting(PlexFakeAccount.page) }, "the waiting page")
        let job = house.job
        house.cancelSignIn()
        account.letGo()
        await job?.value
        XCTAssertEqual(outbox.all.map(\.item), [])
        XCTAssertNil(house.desk, "canceled")
    }
}

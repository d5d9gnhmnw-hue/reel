import AppKit
import XCTest
@testable import Reel

/// Services that take their time (the Keychain while macOS asks the person, the clipboard, mounted shares): the window does not stand still for them.
@MainActor
final class HuntW9CureTests: XCTestCase {
    private static let slow = 1.5

    /// Who asked, and from where.
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var all = 0, main = 0
        var count: Int { lock.withLock { all } }
        var onMain: Int { lock.withLock { main } }
        func note() { lock.withLock { all += 1; if Thread.isMainThread { main += 1 } } }
    }

    private final class SlowTokens: TokenStore, @unchecked Sendable {
        let inner = MemoryTokenStore(), reads = Asked(), writes = Asked()
        /// The person said no.
        nonisolated(unsafe) var refuses = false
        /// The answer is what was stored when the question was asked.
        func read(account: String) -> [String: String] { let found = refuses ? [:] : inner.read(account: account); reads.note(); Thread.sleep(forTimeInterval: HuntW9CureTests.slow); return found }
        func write(_ values: [String: String], account: String) { writes.note(); inner.write(values, account: account) }
        func remove(account: String) { inner.remove(account: account) }
        func removeAll() { inner.removeAll() }
    }

    private final class SlowSecrets: CredentialVault.Persistent, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: NetworkSource.Credentials] = [:]
        let reads = Asked()
        func read(origin: String) -> NetworkSource.Credentials? { reads.note(); Thread.sleep(forTimeInterval: HuntW9CureTests.slow); return lock.withLock { items[origin] } }
        func write(_ c: NetworkSource.Credentials, origin: String) { lock.withLock { items[origin] = c } }
        func remove(origin: String) { lock.withLock { items[origin] = nil } }
        func removeAll() { lock.withLock { items = [:] } }
    }

    private func held(_ action: () -> Void) -> Double {
        let start = Date()
        action()
        return Date().timeIntervalSince(start)
    }

    private func wait(_ seconds: Double = 8, until condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func onMain(after seconds: Double, _ go: @escaping @MainActor () -> Void) {
        RunLoop.main.add(Timer(timeInterval: seconds, repeats: false) { _ in MainActor.assumeIsolated { go() } }, forMode: .common)
    }

    private func player() throws -> (PlayerWindowController, NSWindow) {
        let controller = PlayerWindowController(model: PlayerModel(preferences: Preferences(defaults: MemoryDefaults())))
        let window = try XCTUnwrap(controller.window)
        window.orderFrontRegardless()
        return (controller, window)
    }

    private func box(in window: NSWindow) -> NSComboBox? {
        var queue = [window.contentView].compactMap { $0 }
        while let view = queue.popLast() {
            if let found = view as? NSComboBox { return found }
            queue += view.subviews
        }
        return nil
    }

    // MARK: A recent stream with a hidden token

    private static let address = "https://example.com/live.m3u8?token=abc123"

    /// The list as it is after Reel was started again: nothing is known from this run.
    private func oldHistory() throws -> (StreamHistory, SlowTokens) {
        let defaults = MemoryDefaults(), tokens = SlowTokens()
        StreamHistory(defaults: defaults, secrets: tokens.inner).note(try XCTUnwrap(URL(string: Self.address)))
        return (StreamHistory(defaults: defaults, secrets: tokens), tokens)
    }

    /// The same, and the answers come at once. `answers` false: nothing is stored for the entry.
    private func oldHistory(answers: Bool) throws -> (StreamHistory, MemoryTokenStore) {
        let defaults = MemoryDefaults(), tokens = MemoryTokenStore()
        StreamHistory(defaults: defaults, secrets: answers ? tokens : MemoryTokenStore()).note(try XCTUnwrap(URL(string: Self.address)))
        return (StreamHistory(defaults: defaults, secrets: tokens), tokens)
    }

    /// Opens the sheet and chooses the first entry of the list.
    private func chooseRecent(_ history: StreamHistory, _ controller: PlayerWindowController, _ window: NSWindow, then: @escaping ((url: URL, record: Bool)) -> Void) async throws -> NSWindow {
        OpenStreamSheet.ask(history: history, model: controller.model, then: then)
        let sheet = try XCTUnwrap(window.attachedSheet)
        await wait { self.box(in: sheet) != nil }
        try XCTUnwrap(box(in: sheet)).selectItem(at: 0)
        try await Task.sleep(for: .milliseconds(300))
        return sheet
    }

    func testChoosingARecentStreamAndCancelAskNothing() async throws {
        let (history, tokens) = try oldHistory()
        let (controller, window) = try player()
        defer { controller.model.shutdown(); window.close() }
        let sheet = try await chooseRecent(history, controller, window) { _ in XCTFail("canceled") }
        window.endSheet(sheet, returnCode: .alertThirdButtonReturn)
        await wait { window.attachedSheet == nil }
        XCTAssertEqual(tokens.reads.count, 0)
    }

    func testOpenReadsOnceInTheBackgroundAndOpensTheFullAddress() async throws {
        let (history, tokens) = try oldHistory()
        let (controller, window) = try player()
        defer { controller.model.shutdown(); window.close() }
        var opened: [String] = []
        let sheet = try await chooseRecent(history, controller, window) { opened.append($0.url.absoluteString) }
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        await wait { !opened.isEmpty }
        XCTAssertEqual(opened, [Self.address])
        XCTAssertEqual(tokens.reads.count, 1)
        XCTAssertEqual(tokens.reads.onMain, 0, "the window waited for the Keychain")
        history.note(try XCTUnwrap(URL(string: Self.address)))
        XCTAssertEqual(tokens.writes.count, 0, "what was just read is not written again")
    }

    func testAfterARefusalTheSheetComesBackAndSaysWhatIsMissing() async throws {
        let (history, tokens) = try oldHistory()
        tokens.refuses = true
        let (controller, window) = try player()
        defer { controller.model.shutdown(); window.close() }
        let sheet = try await chooseRecent(history, controller, window) { _ in XCTFail("nothing to open") }
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        await wait { window.attachedSheet != nil && window.attachedSheet !== sheet }
        let again = try XCTUnwrap(window.attachedSheet)
        await wait { self.box(in: again) != nil }
        XCTAssertEqual(box(in: again)?.stringValue, history.entries.first)
        let field = try XCTUnwrap(box(in: again))
        _ = field.delegate?.control?(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(window.attachedSheet === again, "Open is on although the hidden part is missing")
        XCTAssertEqual(tokens.reads.count, 1)
        XCTAssertEqual(tokens.reads.onMain, 0)
        window.endSheet(again, returnCode: .alertThirdButtonReturn)
        await wait { window.attachedSheet == nil }
        XCTAssertEqual(tokens.reads.count, 1, "Cancel asked")
    }

    func testAnAnswerThatComesAfterSomethingElseWasAskedForIsDropped() async throws {
        let (history, tokens) = try oldHistory()
        let (controller, window) = try player()
        defer { controller.model.shutdown(); window.close() }
        var opened = 0
        let sheet = try await chooseRecent(history, controller, window) { _ in opened += 1 }
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        await wait { tokens.reads.count == 1 }
        _ = controller.model.newOpenRequest()
        try await Task.sleep(for: .seconds(Self.slow + 0.5))
        XCTAssertEqual(opened, 0)
    }

    /// Without a window for a sheet (the Mini Video Player, another window in use) the question is a window of its own that waits for its answer.
    func testTheQuestionThatComesBackDoesNotStopTheMainQueue() throws {
        let (history, _) = try oldHistory(answers: false)
        var there = false, queue = false, task = false
        func look(after seconds: Double, _ answer: NSApplication.ModalResponse) {
            onMain(after: seconds) { there = NSApp.modalWindow != nil; DispatchQueue.main.async { queue = true }; Task { @MainActor in task = true } }
            onMain(after: seconds + 0.6) {
                guard NSApp.modalWindow != nil else { return }
                NSApp.stopModal(withCode: answer)
                if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) { NSApp.postEvent(wake, atStart: false) }
            }
        }
        // A question that comes later than expected is ended here: the test fails then, and does not hold the run.
        let limit = Timer(timeInterval: 10, repeats: true) { _ in MainActor.assumeIsolated { if NSApp.modalWindow != nil { NSApp.abortModal() } } }
        RunLoop.main.add(limit, forMode: .common)
        defer { limit.invalidate() }
        look(after: 0.5, .alertFirstButtonReturn)
        OpenStreamSheet.ask(pasteboardText: history.entries[0], history: history, model: nil) { _ in XCTFail("nothing to open") }
        XCTAssertTrue(there && queue && task, "the first question")
        (there, queue, task) = (false, false, false)
        look(after: 1, .alertThirdButtonReturn)
        var before: (there: Bool, queue: Bool, task: Bool)?
        onMain(after: 1.5) { before = (there, queue, task) }
        RunLoop.main.run(until: Date().addingTimeInterval(2.5))
        XCTAssertEqual(before?.there, true, "the question did not come back")
        XCTAssertEqual(before?.queue, true, "the main queue stands still while the question is there")
        XCTAssertEqual(before?.task, true, "main-actor tasks stand still while the question is there")
    }

    /// Clear Stream History while macOS still asks: what it hands out then is not remembered.
    func testAnAnswerAfterTheListWasClearedIsNotRemembered() async throws {
        let (history, tokens) = try oldHistory()
        let entry = history.entries[0]
        async let answer = history.reading(entry)
        await wait { tokens.reads.count == 1 }
        history.clear()
        let full = await answer
        XCTAssertEqual(full, Self.address, "the choice itself still opens")
        XCTAssertNil(history.remembered(entry), "remembered although the list was cleared")
    }

    // MARK: A private podcast

    func testAPrivatePodcastIsReadInTheBackgroundAndOnlyOnce() async throws {
        let secrets = SlowSecrets(), defaults = MemoryDefaults()
        let feed = try XCTUnwrap(URL(string: "https://example.com/feed.xml?token=abc123"))
        let entry = PodcastStore(defaults: defaults, secrets: secrets).subscribe(to: feed, title: "Private")
        let store = PodcastStore(defaults: defaults, secrets: secrets)   // Reel started again
        var fetched: [URL] = []
        let xml = Data(#"<?xml version="1.0"?><rss version="2.0"><channel><title>T</title><item><title>One</title><guid>a</guid><enclosure url="https://example.com/a.mp3" type="audio/mpeg"/></item></channel></rss>"#.utf8)
        let model = PodcastModel(store: store, fetch: { url in fetched.append(url); return xml })
        XCTAssertLessThan(held { model.select(entry.id) }, 0.5, "the window waited for the Keychain")
        XCTAssertTrue(model.isLoading)
        await wait { secrets.reads.count == 1 }
        XCTAssertLessThan(held { _ = store.subscriptions }, 0.5, "the list waited for the Keychain")
        await wait { model.feed != nil }
        XCTAssertEqual(fetched, [feed])
        XCTAssertEqual(secrets.reads.onMain, 0)
        XCTAssertFalse(model.isLoading)
        model.select(entry.id)
        await wait { model.feed != nil }
        model.refresh()
        await wait { fetched.count == 3 }
        XCTAssertEqual(secrets.reads.count, 1, "asked again")
        store.unsubscribe(entry.id)
        XCTAssertNil(store.knownAddress(of: entry), "a forgotten address was still known")
    }

    // MARK: A refused sign-in

    func testTheSignInQuestionDoesNotAskTheKeychain() async throws {
        let secrets = SlowSecrets(), before = PlayerModel.logins
        PlayerModel.logins = CredentialVault(persistent: secrets)
        NetworkLoginSheet.testAnswer = { _, _ in nil }
        defer { PlayerModel.logins = before; NetworkLoginSheet.testAnswer = nil }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        model.askForLogin(url: try XCTUnwrap(URL(string: "http://127.0.0.1:9/a.mp4")))
        XCTAssertEqual(secrets.reads.count, 0)
        try await Task.sleep(for: .milliseconds(100))
    }

    // MARK: The clipboard

    func testOpenURLShowsBeforeTheClipboardAnswersAndKeepsWhatWasTyped() async throws {
        for typed in [false, true] {
            let asked = Asked()
            let (controller, window) = try player()
            defer { controller.model.shutdown(); window.close() }
            let took = held {
                OpenStreamSheet.ask(clipboard: { asked.note(); Thread.sleep(forTimeInterval: Self.slow); return " https://example.com/from-phone.mp4\n" }, model: controller.model) { _ in XCTFail("canceled") }
            }
            XCTAssertLessThan(took, 1.0, "the sheet waited for the clipboard")
            let sheet = try XCTUnwrap(window.attachedSheet)
            await wait { self.box(in: sheet)?.currentEditor() != nil }
            XCTAssertEqual(box(in: sheet)?.stringValue, "")
            if typed { (box(in: sheet)?.currentEditor() as? NSTextView)?.insertText("rtsp://mine", replacementRange: NSRange(location: NSNotFound, length: 0)) }
            try await Task.sleep(for: .seconds(Self.slow + 0.4))
            XCTAssertEqual(box(in: sheet)?.stringValue, typed ? "rtsp://mine" : "https://example.com/from-phone.mp4")
            XCTAssertEqual(asked.onMain, 0)
            window.endSheet(sheet, returnCode: .alertThirdButtonReturn)
            await wait { window.attachedSheet == nil }
        }
    }

    /// A clipboard that answers at once is in the box when the question shows: nothing else runs while it is read. (Five tries: a busy Mac may miss one.)
    func testAFastClipboardIsInTheBoxFromTheStart() async throws {
        let (controller, window) = try player(), address = "https://example.com/b.mp4"
        defer { controller.model.shutdown(); window.close() }
        var found: String?
        for _ in 0..<5 where found != address {
            OpenStreamSheet.ask(clipboard: { address }, history: StreamHistory(defaults: MemoryDefaults()), model: controller.model) { _ in XCTFail("canceled") }
            let sheet = try XCTUnwrap(window.attachedSheet)
            found = box(in: sheet)?.stringValue
            window.endSheet(sheet, returnCode: .alertThirdButtonReturn)
            await wait { window.attachedSheet == nil }
        }
        XCTAssertEqual(found, address, "what is in the box when the question shows")
    }

    func testFromClipboardDoesNotWaitAndTheNewerChoiceWins() async throws {
        let manager = WindowManager.shared, asked = Asked()
        defer { manager.controllers.forEach { $0.window?.close() } }
        let first: @Sendable () -> String? = { asked.note(); Thread.sleep(forTimeInterval: Self.slow); return "not an address" }
        XCTAssertLessThan(held { manager.openFromClipboard(reading: first) }, 0.5, "the window waited for the clipboard")
        XCTAssertLessThan(held { manager.openFromClipboard(reading: { asked.note(); return "ftp://example.com/x" }) }, 2.5)
        await wait { asked.count == 2 }
        try await Task.sleep(for: .seconds(0.5))
        XCTAssertEqual(asked.onMain, 0)
        XCTAssertEqual(manager.current?.hud?.text, "That kind of address is opened with File ▸ Open URL…", "the second choice's answer")
    }

    func testFromClipboardOpensTheFileWhenTheTextComesLate() async throws {
        let manager = WindowManager.shared, film = X5.fixture("pattern-h264-aac.mp4")
        defer { manager.controllers.forEach { $0.window?.close() } }
        XCTAssertLessThan(held { manager.openFromClipboard(reading: { Thread.sleep(forTimeInterval: Self.slow); return film.path }) }, 0.5)
        await wait(15) { manager.current?.url?.lastPathComponent == film.lastPathComponent }
        XCTAssertEqual(manager.current?.url?.lastPathComponent, film.lastPathComponent)
    }

    // MARK: From Clipboard with a window

    private static func late(_ text: String, _ seconds: Double = 0.8) -> @Sendable () -> String? { { Thread.sleep(forTimeInterval: seconds); return text } }
    private let film = X5.fixture("pattern-h264-aac.mp4"), other = X5.fixture("bands-sdr.mp4")
    /// What the windows show, in the order they were opened.
    private var shown: [String?] { WindowManager.shared.controllers.map { $0.model.url?.lastPathComponent } }

    func testAFilmOpenedWhileTheClipboardIsReadStays() async throws {
        let manager = WindowManager.shared, model = manager.newWindow().model
        defer { manager.controllers.forEach { $0.window?.close() } }
        manager.openFromClipboard(reading: Self.late(other.path))
        XCTAssertEqual(model.hud?.text, "Reading the clipboard…")
        model.open(film)
        try await Task.sleep(for: .seconds(1.8))
        XCTAssertEqual(shown, [film.lastPathComponent])
        XCTAssertNotEqual(model.hud?.text, "Reading the clipboard…")
    }

    func testAWindowClosedWhileTheClipboardIsReadOpensNothing() async throws {
        let manager = WindowManager.shared, controller = manager.newWindow()
        defer { manager.controllers.forEach { $0.window?.close() } }
        manager.openFromClipboard(reading: Self.late(other.path))
        controller.window?.close()
        try await Task.sleep(for: .seconds(1.8))
        XCTAssertEqual(shown, [])
    }

    func testBesideAFilmTheClipboardOpensInAnotherWindow() async throws {
        let manager = WindowManager.shared, model = manager.newWindow().model
        defer { manager.controllers.forEach { $0.window?.close() } }
        model.open(film)
        await wait { model.status == .ready }
        manager.openFromClipboard(reading: Self.late(other.path))
        await wait { self.shown.count == 2 && self.shown.last != nil }
        XCTAssertEqual(shown, [film.lastPathComponent, other.lastPathComponent])
        XCTAssertNotEqual(model.hud?.text, "Reading the clipboard…")
    }

    func testASecondFromClipboardReplacesTheOneThatStillWaits() async throws {
        let manager = WindowManager.shared
        _ = manager.newWindow()
        defer { manager.controllers.forEach { $0.window?.close() } }
        manager.openFromClipboard(reading: Self.late(film.path))
        manager.openFromClipboard(reading: Self.late(other.path, 0.3))
        await wait { self.shown.contains { $0 != nil } }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(shown, [other.lastPathComponent])
    }

    func testTheMessageOfAReplacedChoiceGoesFromItsWindow() async throws {
        let manager = WindowManager.shared, first = manager.newWindow().model
        defer { manager.controllers.forEach { $0.window?.close() } }
        manager.openFromClipboard(reading: Self.late("not an address"))
        XCTAssertEqual(first.hud?.text, "Reading the clipboard…")
        let second = manager.newWindow()
        manager.current = second.model
        manager.openFromClipboard(reading: Self.late("not an address", 0.3))
        XCTAssertNil(first.hud, "it stays for a minute, and nothing is read for it any more")
        try await Task.sleep(for: .seconds(1.5))
    }

    // MARK: What was asked for before a choice that waits

    /// The front window reads a station's playlist for `seconds`. Gives whether the station's stream was asked for in the end.
    private func station(takes seconds: Double, _ meanwhile: () async throws -> Void) async throws -> Bool {
        let server = try StubServer(), stream = Asked()
        defer { server.stop() }
        server.route("/slow.pls") { [server] _, conn in
            Thread.sleep(forTimeInterval: seconds)
            server.respond(conn, type: "audio/x-scpls", text: "[playlist]\nFile1=\(server.base("/stream.mp3").absoluteString)\n")
        }
        server.route("/stream.mp3") { [server] _, conn in stream.note(); server.respond(conn, status: "404 Not Found", type: "text/plain", text: "") }
        let manager = WindowManager.shared, model = manager.newWindow().model
        defer { manager.controllers.forEach { $0.window?.close() } }
        model.openNetworkStream(server.base("/slow.pls"))
        try await Task.sleep(for: .milliseconds(200))
        try await meanwhile()
        await wait { stream.count > 0 }
        return stream.count > 0
    }

    func testAStationIsStillWantedWhenTheClipboardHoldsNothingToOpen() async throws {
        let opened = try await station(takes: 2) { WindowManager.shared.openFromClipboard(reading: Self.late("not an address")) }
        XCTAssertTrue(opened, "the station that was asked for never opened")
    }

    /// The station was asked for first: that it opens while the clipboard is read does not call off the newer choice.
    func testTheClipboardOpensAlthoughAnEarlierStationOpenedMeanwhile() async throws {
        let opened = try await station(takes: 0.5) {
            WindowManager.shared.openFromClipboard(reading: Self.late(self.film.path, 1.5))
            await self.wait(5) { self.shown.contains(self.film.lastPathComponent) }
            XCTAssertTrue(self.shown.contains(self.film.lastPathComponent), "what was on the clipboard never opened")
        }
        XCTAssertTrue(opened)
    }

    /// The front window reads a playlist file (what `openPlaylistFile` does first). Gives whether the list still opens there afterward.
    private func listBeingRead(_ meanwhile: (PlayerModel) async throws -> Void) async throws -> Bool {
        let manager = WindowManager.shared, model = manager.newWindow().model
        defer { manager.controllers.forEach { $0.window?.close() } }
        let list = model.newOpenRequest()
        model.networkPlayback.isAwaitingList = true
        try await meanwhile(model)
        return model.claimOpenRequest(list)
    }

    func testAPlaylistBeingReadKeepsItsWindowWhenTheClipboardIsSlow() async throws {
        let opens = try await listBeingRead { _ in
            WindowManager.shared.openFromClipboard(reading: Self.late(self.film.path))
            await self.wait { self.shown.contains(self.film.lastPathComponent) }
            XCTAssertEqual(self.shown, [nil, self.film.lastPathComponent])
        }
        XCTAssertTrue(opens, "the playlist that was asked for never opens")
    }

    func testAPlaylistBeingReadIsStillWantedWhenARecentStreamIsChosen() async throws {
        let (history, _) = try oldHistory(answers: true)
        var chosen: [String] = []
        let opens = try await listBeingRead { model in
            let window = try XCTUnwrap(model.windowController?.window)
            window.orderFrontRegardless()
            OpenStreamSheet.ask(pasteboardText: history.entries[0], history: history, model: model) { chosen.append($0.url.absoluteString) }
            window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertFirstButtonReturn)
            await self.wait { !chosen.isEmpty }
        }
        XCTAssertEqual(chosen, [Self.address])
        XCTAssertTrue(opens, "the playlist that was asked for never opens")
    }

    // MARK: Mounted shares

    private func slowModel(_ asked: Asked, share: URL) -> NetworkBrowserModel {
        let model = NetworkBrowserModel()
        model.usesBonjour = false
        model.discover = { _ in [] }
        model.listVolumes = { asked.note(); Thread.sleep(forTimeInterval: Self.slow); return [NetworkBrowserModel.Volume(url: share, name: "Films on NAS")] }
        return model
    }

    func testBrowseNetworkDoesNotWaitForTheVolumes() async {
        let asked = Asked(), share = FileManager.default.temporaryDirectory
        let model = slowModel(asked, share: share)
        let was = model.explained
        model.explained = true
        defer { model.explained = was; model.stop() }
        XCTAssertLessThan(held { model.start() }, 0.5, "the window waited for a volume")
        XCTAssertLessThan(held { model.reload() }, 0.5)
        XCTAssertFalse(model.hasListedVolumes, "says that there are no shares before anybody knows")
        await wait { !model.volumes.isEmpty && model.message == nil }
        XCTAssertEqual(model.volumes.map(\.name), ["Films on NAS"])
        XCTAssertTrue(model.hasListedVolumes)
        XCTAssertNil(model.message, "nothing found, beside a share")
        XCTAssertEqual(asked.onMain, 0)
    }

    func testAMountedShareOpensWithItsNameOnceTheListIsThere() async {
        let asked = Asked(), share = FileManager.default.temporaryDirectory
        let model = slowModel(asked, share: share)
        XCTAssertLessThan(held { model.mountFinished(.mounted([share]), name: "NAS") }, 0.5)
        await wait { !model.isTop }
        XCTAssertEqual(model.title, "Films on NAS")
        XCTAssertFalse(model.isMounting)
        XCTAssertEqual(asked.onMain, 0)

        let canceled = slowModel(asked, share: share)
        canceled.mountFinished(.mounted([share]), name: "NAS")
        canceled.cancelMount()
        try? await Task.sleep(for: .seconds(Self.slow + 0.5))
        XCTAssertTrue(canceled.isTop, "canceled")
    }

    func testAMountedShareOpensAlthoughAnotherOneDoesNotAnswer() async {
        let share = FileManager.default.temporaryDirectory, gate = DispatchSemaphore(value: 0)
        let model = NetworkBrowserModel()
        model.usesBonjour = false
        model.discover = { _ in [] }
        model.listVolumes = { _ = gate.wait(timeout: .now() + 15); return [NetworkBrowserModel.Volume(url: share, name: "Films on NAS")] }
        defer { model.stop() }
        model.mountFinished(.mounted([share]), name: "NAS")
        await wait(5) { !model.isTop }
        XCTAssertEqual(model.title, "NAS", "mounted, but not shown after 5 s")
        XCTAssertFalse(model.isMounting, "Connect does nothing on any other share")
        gate.signal()
        await wait { !model.volumes.isEmpty }
        XCTAssertEqual(model.volumes.map(\.name), ["Films on NAS"])
        XCTAssertEqual(model.path.count, 2, "opened a second time when the list came")
    }
}

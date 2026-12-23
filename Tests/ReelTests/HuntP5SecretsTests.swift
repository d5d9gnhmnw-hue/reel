import Security
import SwiftUI
import XCTest
@testable import Reel

/// Lane P5: after an update macOS asks the person before it hands a saved secret to the new build. Reel must not cause that question by just
/// building a menu, and must not wait for the answer on the main thread. No test here touches a Keychain: every one has a stand-in.
@MainActor
final class HuntP5SecretsTests: XCTestCase {
    /// Keeps count of who reads what, and can refuse like a person who presses Deny.
    private final class SpyStore: SecretStore, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: String]
        private(set) var reads: [String] = []
        private(set) var readsOnMain = 0
        private(set) var written: [String] = []
        var refuses = false
        init(_ values: [String: String]) { self.values = values }
        func has(_ account: String) -> Bool { lock.withLock { values[account] != nil } }
        func read(_ account: String) -> String? {
            lock.withLock {
                reads.append(account)
                if Thread.isMainThread { readsOnMain += 1 }
                return refuses ? nil : values[account]
            }
        }
        func write(_ value: String?, for account: String) -> Bool { lock.withLock { written.append(account); values[account] = value; return true } }
        func saved(_ account: String) -> String? { lock.withLock { values[account] } }
    }

    private let all = ["api-key": "K", "username": "u", "password": "p"]

    private func model(_ store: SpyStore) -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.onlineEnv.credentials = OpenSubtitlesCredentials(store: store)
        model.onlineEnv.store = OnlineSubtitleStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("p5-online-\(UUID().uuidString)"))
        model.onlineEnv.makeClient = { OpenSubtitlesClient(apiKey: $0, session: OpenSubtitlesClient.makeSession(protocolClasses: [StubSubtitleProtocol.self]), userAgent: "Reel v9.9") }
        model.online.query = OnlineSubtitleQuery(title: "Movie")
        return model
    }

    private func spin(_ seconds: Double, until: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private let nothingFound: (URLRequest) -> (status: Int, headers: [String: String], body: Data) = { _ in
        (200, [:], try! JSONSerialization.data(withJSONObject: ["data": []]))
    }
    private let result = OnlineSubtitleResult(fileID: 1, fileName: "", language: "en", release: "", downloadCount: 0, hearingImpaired: false, fromTrusted: false, hashMatch: false)

    func testAskingWhetherSomethingIsSavedNeverAsksForTheSecret() {
        let asked = P5Box(0)
        let items = KeychainItems(copy: { query, out in
            let q = query as! [String: Any]
            guard q[kSecReturnData as String] == nil else { asked.set(asked.get() + 1); return errSecAuthFailed }
            out.pointee = [kSecAttrAccount as String: q[kSecAttrAccount as String]!] as CFDictionary
            return errSecSuccess
        }, delete: { _ in errSecSuccess })
        let credentials = OpenSubtitlesCredentials(store: KeychainSecretStore(service: "local.reel.test.none", items: items))
        XCTAssertTrue(credentials.isOn)
        XCTAssertTrue(credentials.canDownload)
        _ = OnlineSubtitlesSettingsSection(credentials: credentials)
        XCTAssertEqual(asked.get(), 0, "each of these is a question by macOS after an update")
    }

    func testTestsAndDebugRunsHaveNoKeychain() {
        let store = Mirror(reflecting: OpenSubtitlesCredentials.shared).children.first { $0.label == "store" }?.value
        XCTAssertTrue(store is MemorySecretStore, "\(String(describing: store))")
    }

    func testASearchReadsTheKeyOnceAndAwayFromTheMainThread() {
        let store = SpyStore(all), model = model(store)
        StubSubtitleProtocol.reset(nothingFound)
        for _ in 0..<2 {
            model.runOnlineSearch()
            spin(5) { model.online.phase == .results }
            XCTAssertEqual(model.online.phase, .results, model.online.message ?? "")
        }
        XCTAssertEqual(store.reads, ["api-key"], "the second search asks nobody")
        XCTAssertEqual(store.readsOnMain, 0, "the picture would stand still behind the question")
    }

    /// The changelog and README promise it: one question per saved entry, so three for somebody who searches and downloads.
    func testADownloadReadsTheAccountTooEachEntryOnce() {
        let store = SpyStore(all), model = model(store)
        StubSubtitleProtocol.reset(nothingFound)
        XCTAssertEqual(store.reads, [])
        model.runOnlineSearch()
        spin(5) { model.online.phase == .results }
        XCTAssertEqual(store.reads, ["api-key"])
        for _ in 0..<2 {
            model.online.message = nil
            model.downloadOnlineSubtitle(result)
            spin(5) { model.online.phase == .results && model.online.message != nil }   // the stand-in answers nothing useful; only the reads count here
            XCTAssertEqual(store.reads, ["api-key", "username", "password"])
        }
        XCTAssertEqual(store.readsOnMain, 0)
    }

    func testARefusalIsSaidAndTheNextSearchAsksAgain() {
        let store = SpyStore(all), model = model(store)
        StubSubtitleProtocol.reset(nothingFound)
        store.refuses = true
        model.runOnlineSearch()
        spin(5) { model.online.phase == .failed }
        XCTAssertEqual(model.online.message, OnlineSubtitleError.secretsNotRead.errorDescription)
        XCTAssertTrue(StubSubtitleProtocol.recorded.isEmpty)
        store.refuses = false
        model.runOnlineSearch()
        spin(5) { model.online.phase == .results }
        XCTAssertEqual(model.online.phase, .results, "a slip does not switch the search off")

        store.refuses = true
        model.downloadOnlineSubtitle(result)
        spin(5) { model.online.phase == .results && model.online.message != nil }
        XCTAssertEqual(model.online.message, OnlineSubtitleError.secretsNotRead.errorDescription)
        XCTAssertEqual(store.readsOnMain, 0)
    }

    func testClosingTheSheetWhileMacOSAsksSendsNothing() {
        let store = SpyStore(all), model = model(store)
        StubSubtitleProtocol.reset(nothingFound)
        model.runOnlineSearch()
        model.closeOnlineSearch()
        spin(0.5) { false }
        XCTAssertTrue(StubSubtitleProtocol.recorded.isEmpty)
        XCTAssertEqual(model.online.phase, .idle)
    }

    /// "Deny", then a new password typed into Settings: the key that could not be read was deleted, and the pane said "Saved".
    func testSavingOnePartLeavesTheOthersAloneAndUnread() {
        let store = SpyStore(all)
        store.refuses = true
        let credentials = OpenSubtitlesCredentials(store: store)
        XCTAssertTrue(credentials.saveTyped(apiKey: "", username: "", password: " new "))
        XCTAssertEqual(store.saved("api-key"), "K")
        XCTAssertEqual(store.saved("username"), "u")
        XCTAssertEqual(store.saved("password"), "new")
        XCTAssertEqual(store.written, ["password"])
        XCTAssertEqual(store.reads, [])
        XCTAssertFalse(credentials.saveTyped(apiKey: "   ", username: "", password: ""), "nothing that could be saved is not \"Saved\"")
        XCTAssertEqual(store.saved("api-key"), "K")
    }

    func testSettingsSavesOnlyWhatWasTyped() throws {
        let source = try String(contentsOf: HuntPUBCase.root.appendingPathComponent("Sources/Reel/Views/OnlineSubtitlesSettings.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("credentials.saveTyped(apiKey: apiKey, username: username, password: password)"))
    }

    func testWhatIsKeptForTheRunFollowsSaveAndRemove() {
        let store = SpyStore(all), credentials = OpenSubtitlesCredentials(store: store)
        XCTAssertEqual(credentials.apiKey, "K")
        XCTAssertEqual(credentials.apiKey, "K")
        XCTAssertEqual(store.reads, ["api-key"])
        XCTAssertTrue(credentials.saveTyped(apiKey: "K2", username: "", password: ""))
        XCTAssertEqual(credentials.apiKey, "K2")
        credentials.removeAll()
        XCTAssertNil(credentials.apiKey)
        XCTAssertFalse(credentials.isOn)
    }

    // MARK: Recent stream addresses

    private final class CountingTokens: TokenStore, @unchecked Sendable {
        private let inner = MemoryTokenStore(), lock = NSLock()
        private var count = 0
        var reads: Int { lock.withLock { count } }
        func read(account: String) -> [String: String] { lock.withLock { count += 1 }; return inner.read(account: account) }
        func write(_ values: [String: String], account: String) { inner.write(values, account: account) }
        func remove(account: String) { inner.remove(account: account) }
        func removeAll() { inner.removeAll() }
    }

    func testChoosingAnOldAddressAndOpeningItAsksOnce() {
        let defaults = MemoryDefaults(), tokens = CountingTokens()
        StreamHistory(defaults: defaults, secrets: tokens).note(URL(string: "https://cdn.test/a.m3u8?token=abc")!)
        // The next start of Reel.
        let history = StreamHistory(defaults: defaults, secrets: tokens)
        let entry = history.entries[0]
        for _ in 0..<4 { XCTAssertEqual(history.resolved(entry), "https://cdn.test/a.m3u8?token=abc") }
        XCTAssertEqual(tokens.reads, 1)
        // A newer token replaces the one that was kept, and a cleared list keeps none.
        history.note(URL(string: "https://cdn.test/a.m3u8?token=def")!)
        XCTAssertEqual(history.resolved(entry), "https://cdn.test/a.m3u8?token=def")
        history.clear()
        XCTAssertEqual(history.resolved(entry), entry)
    }
}

/// A value two threads look at.
private final class P5Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ new: T) { lock.withLock { value = new } }
    func get() -> T { lock.withLock { value } }
}

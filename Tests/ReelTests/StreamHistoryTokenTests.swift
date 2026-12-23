import XCTest
@testable import Reel

/// The last 20 network addresses: the list never holds a secret, the Keychain side does, and an entry opens again without retyping the token.
final class StreamHistoryTokenTests: XCTestCase {
    func testASecretNeverReachesTheListOrThePreferencesButComesBackWhenOpened() {
        let defaults = MemoryDefaults()
        let store = MemoryTokenStore()
        let history = StreamHistory(defaults: defaults, secrets: store)
        history.note(URL(string: "https://cdn.test/live/index.m3u8?token=s3cr3t-value&quality=hd")!)
        let entry = history.entries[0]
        XCTAssertEqual(entry, "https://cdn.test/live/index.m3u8?token=hidden&quality=hd")
        XCTAssertFalse(StreamHistory.isComplete(entry), "the list shows the hidden part")
        XCTAssertFalse(String(describing: defaults.dictionaryRepresentation()).contains("s3cr3t-value"), "the preferences never hold the secret")
        XCTAssertFalse(history.entries.joined().contains("s3cr3t-value"))
        XCTAssertEqual(store.count, 1)
        let opened = history.resolved(entry)
        XCTAssertEqual(opened, "https://cdn.test/live/index.m3u8?token=s3cr3t-value&quality=hd", "the secret comes back from the store when the entry is opened")
        XCTAssertTrue(StreamHistory.isComplete(opened))
    }

    func testAnEntryWhoseSecretIsGoneStillAsksToBeCompleted() {
        let history = StreamHistory(defaults: MemoryDefaults(), secrets: MemoryTokenStore())
        history.note(URL(string: "https://cdn.test/a.m3u8?sig=abc123")!)
        let other = StreamHistory(defaults: MemoryDefaults(), secrets: MemoryTokenStore())
        XCTAssertEqual(other.resolved("https://cdn.test/a.m3u8?sig=hidden"), "https://cdn.test/a.m3u8?sig=hidden")
        XCTAssertFalse(StreamHistory.isComplete(other.resolved("https://cdn.test/a.m3u8?sig=hidden")))
    }

    func testSecretsLeaveTheStoreWithTheirEntryAndWhenTheListIsCleared() {
        let store = MemoryTokenStore()
        let history = StreamHistory(defaults: MemoryDefaults(), secrets: store)
        for i in 0..<25 { history.note(URL(string: "https://cdn.test/\(i).m3u8?token=t\(i)")!) }
        XCTAssertEqual(history.entries.count, 20)
        XCTAssertEqual(store.count, 20, "the five oldest entries took their secrets with them")
        history.clear()
        XCTAssertEqual(history.entries.count, 0)
        XCTAssertEqual(store.count, 0)
    }

    func testANewAddressWithoutASecretDoesNotKeepAnOldOne() {
        let store = MemoryTokenStore()
        let history = StreamHistory(defaults: MemoryDefaults(), secrets: store)
        history.note(URL(string: "https://cdn.test/a.m3u8?token=first")!)
        history.note(URL(string: "https://cdn.test/a.m3u8?token=hidden")!)
        XCTAssertEqual(history.resolved("https://cdn.test/a.m3u8?token=hidden"), "https://cdn.test/a.m3u8?token=hidden")
    }

    func testTheKeychainStoreRoundTripsAndForgets() throws {
        let store = KeychainTokenStore()
        let account = "https://keychain-test.invalid/\(UUID().uuidString)?token=hidden"
        store.write(["token": "abc"], account: account)
        let back = store.read(account: account)
        try reelSkipIf(back.isEmpty, "the Keychain is not available to this test run")
        XCTAssertEqual(back, ["token": "abc"])
        store.remove(account: account)
        XCTAssertTrue(store.read(account: account).isEmpty)
    }
}

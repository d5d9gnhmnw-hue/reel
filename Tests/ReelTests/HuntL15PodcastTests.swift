import XCTest
@testable import Reel

/// Lane L15: an episode finished after a relaunch.
final class HuntL15PodcastTests: XCTestCase {
    private let feed = URL(string: "https://feeds.example.com/public.xml")!
    private func episode(_ n: Int) -> URL { URL(string: "https://cdn.example.com/ep\(n).mp3")! }

    func testAnEpisodeFinishedAfterARelaunchIsMarkedPlayed() {
        let defaults = MemoryDefaults()
        let first = PodcastStore(defaults: defaults, secrets: nil)
        let show = first.subscribe(to: feed, title: "Show")
        first.notePlaying(stream: episode(1), subscription: show.id, episode: "ep-1")
        let second = PodcastStore(defaults: defaults, secrets: nil)
        second.markFinished(streamURL: episode(1))
        XCTAssertEqual(second.subscriptions.first?.played, ["ep-1"])
    }

    func testTheSixtyFourStartedLastAreRemembered() {
        let defaults = MemoryDefaults()
        let first = PodcastStore(defaults: defaults, secrets: nil)
        let show = first.subscribe(to: feed, title: "Show")
        for n in 1...70 { first.notePlaying(stream: episode(n), subscription: show.id, episode: "ep-\(n)") }
        let second = PodcastStore(defaults: defaults, secrets: nil)
        for n in [70, 10, 1] { second.markFinished(streamURL: episode(n)) }
        XCTAssertEqual(second.subscriptions.first?.played, ["ep-70", "ep-10"])
    }

    /// Without a guid an episode is named by its whole address, token and all: starting it writes none of that down.
    func testAStartedEpisodeKeepsItsTokenOutOfTheDefaults() {
        let defaults = MemoryDefaults()
        let first = PodcastStore(defaults: defaults, secrets: nil)
        let show = first.subscribe(to: feed, title: "Show")
        let audio = URL(string: "https://cdn.example.com/paid.mp3?token=SECRETTOKEN")!
        first.notePlaying(stream: audio, subscription: show.id, episode: audio.absoluteString)
        let written = defaults.data(forKey: "podcastPlaying")
        XCTAssertNotNil(written)
        XCTAssertFalse(String(decoding: written ?? Data(), as: UTF8.self).contains("SECRETTOKEN"))
        let second = PodcastStore(defaults: defaults, secrets: nil)
        second.markFinished(streamURL: audio)
        XCTAssertEqual(second.subscriptions.first?.played, [audio.absoluteString])
    }

    /// A guid is often a link with a part after "#", a space or an accent: that is a name, not a secret.
    func testAGuidThatIsAnOrdinaryLinkIsMarkedAfterARelaunch() {
        for guid in ["https://example.com/entry/one#When:17:00:00Z", "https://example.com/\u{e9}pisode-1", "https://example.com/my episode", "https://example.com/?p=123"] {
            let defaults = MemoryDefaults()
            let first = PodcastStore(defaults: defaults, secrets: nil)
            let show = first.subscribe(to: feed, title: "Show")
            first.notePlaying(stream: episode(1), subscription: show.id, episode: guid)
            let second = PodcastStore(defaults: defaults, secrets: nil)
            second.markFinished(streamURL: episode(1))
            XCTAssertEqual(second.subscriptions.first?.played, [guid])
        }
    }

    /// A guid that holds a secret is not written, and the sound file's address is not put in its place: that is another episode's name
    /// or nobody's, and may carry a token of its own.
    func testASecretGuidWritesNeitherItselfNorTheSoundFilesToken() {
        let defaults = MemoryDefaults()
        let first = PodcastStore(defaults: defaults, secrets: nil)
        let show = first.subscribe(to: feed, title: "Show")
        let audio = URL(string: "https://cdn.example.com/paid.mp3?token=SECRETTOKEN")!
        first.notePlaying(stream: audio, subscription: show.id, episode: "https://example.com/e?key=GUIDSECRET")
        let second = PodcastStore(defaults: defaults, secrets: nil)
        second.markFinished(streamURL: audio)
        XCTAssertEqual(second.subscriptions.first?.played, [])
        for name in ["podcastPlaying", "podcastSubscriptions"] {
            let written = String(decoding: defaults.data(forKey: name) ?? Data(), as: UTF8.self)
            XCTAssertFalse(written.contains("SECRETTOKEN") || written.contains("GUIDSECRET"), name)
        }
    }

    func testUnsubscribingForgetsWhatWasStarted() {
        let defaults = MemoryDefaults()
        let store = PodcastStore(defaults: defaults, secrets: nil)
        let show = store.subscribe(to: feed, title: "Show")
        store.notePlaying(stream: episode(1), subscription: show.id, episode: "ep-1")
        store.unsubscribe(show.id)
        XCTAssertFalse(String(decoding: defaults.data(forKey: "podcastPlaying") ?? Data(), as: UTF8.self).contains("ep-1"))
    }
}

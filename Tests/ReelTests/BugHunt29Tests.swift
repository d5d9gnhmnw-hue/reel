import SwiftUI
import Translation
import XCTest
@testable import Reel

// Round 29: a hunt over 0.1.32 (the center-message dwell, the Continue Watching edge fade, the translation retry).
// Each bug below was proven with a failing test on the unfixed code first.

// MARK: - Center message

@MainActor
final class BugHunt29MessageTests: XCTestCase {
    private func makeModel() -> PlayerModel { PlayerModel(preferences: Preferences(defaults: MemoryDefaults())) }

    private func pump(_ seconds: Double, mode: RunLoop.Mode = .default) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.current.run(mode: mode, before: Date().addingTimeInterval(0.01)) }
    }

    /// A held volume key repeats about thirty times a second. The message always shows the real value at once, and VoiceOver is not handed one
    /// announcement per step (they queue up and keep talking for seconds after the key is released); it hears the first and the last value.
    func testAHeldVolumeKeyShowsTheRealValueAndAnnouncesOnlyTheFirstAndTheLast() {
        let model = makeModel()
        defer { model.shutdown() }
        Announcer.recordsOnly = true
        defer { Announcer.recordsOnly = false }
        Announcer.resetLog()
        model.volume = 1
        for _ in 0..<40 {
            model.adjustVolume(by: -0.01)
            XCTAssertEqual(model.hud?.text, PlayerModel.volumeText(model.volume), "the message never lags behind the real value")
        }
        XCTAssertLessThanOrEqual(Announcer.log.count, 2, "forty key repeats made \(Announcer.log.count) announcements")
        pump(0.8)
        XCTAssertEqual(Announcer.log.last, PlayerModel.volumeText(model.volume), "the last value is the one that gets spoken")
        XCTAssertLessThanOrEqual(Announcer.log.count, 2)
    }

    /// Different messages are never merged: Paused, Playing, Loop on and Loop off in a row each get their own announcement.
    func testSeparateMessagesStayIndividuallyAnnounced() {
        let model = makeModel()
        defer { model.shutdown() }
        Announcer.recordsOnly = true
        defer { Announcer.recordsOnly = false }
        Announcer.resetLog()
        model.toggleLoop(); model.toggleLoop()
        model.flash(symbol: "pause.fill")
        model.flash(symbol: "play.fill")
        XCTAssertEqual(Announcer.log, ["Loop on", "Loop off", "Paused", "Playing"])
    }

    /// A message must go away even while the run loop is in an event-tracking mode (a menu open, a control being dragged).
    func testAMessageLeavesWhileAMenuIsTracking() {
        // The event-tracking mode is a common mode once AppKit runs; add it by hand so the test does not start an application.
        CFRunLoopAddCommonMode(CFRunLoopGetMain(), CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
        let model = makeModel()
        defer { model.shutdown() }
        model.flash(symbol: "speaker.wave.2.fill", text: "50%", duration: 0.2)
        pump(0.8, mode: .eventTracking)
        XCTAssertNil(model.hud, "the message stayed on screen while a menu was open")
    }

    func testALongMessageReplacedByAShortOneGoesWithTheShortOnesTime() {
        let model = makeModel()
        defer { model.shutdown() }
        model.flash(symbol: "captions.bubble", text: String(repeating: "word ", count: 24), duration: 0.9)
        model.flash(symbol: "speaker.wave.2.fill", text: "40%", duration: 0.3)
        pump(0.7)
        XCTAssertNil(model.hud, "the long message's reading time must not outlive the message that replaced it")
    }

    func testAShortMessageReplacedByALongOneStaysForTheLongOnesTime() {
        let model = makeModel()
        defer { model.shutdown() }
        model.flash(symbol: "speaker.wave.2.fill", text: "40%", duration: 0.2)
        model.flash(symbol: "captions.bubble", text: String(repeating: "word ", count: 24), duration: 0.2)
        pump(0.7)
        XCTAssertEqual(model.hud?.symbol, "captions.bubble")
    }

    /// The sleep timer's messages and volume keys pressed during its fade: the newest message is the one on screen, one timer runs.
    func testAVolumeKeyDuringTheSleepFadeShowsTheVolumeThenGoesAway() {
        let model = makeModel()
        defer { model.shutdown() }
        model.flash(symbol: "moon.zzz.fill", text: "Sleep timer: the video will pause in 30 seconds", duration: 4)
        model.sleepFade = 0.5
        model.adjustVolume(by: -0.05)
        XCTAssertEqual(model.hud?.text, PlayerModel.volumeText(model.volume), "the volume key shows the volume, not the old sleep message")
        pump(1.4)
        XCTAssertNil(model.hud, "the sleep message's longer time must not keep the volume message up")
        XCTAssertEqual(model.sleepFade, 0.5)
    }

    private func size<V: View>(_ view: V, in container: CGSize) -> CGSize {
        NSHostingController(rootView: view).sizeThatFits(in: container)
    }

    /// At the smallest window (320 x 200) every kind of text keeps inside the window with room at both edges and does not grow taller than it.
    func testTheMessageFitsTheSmallestWindowForLongWordsCJKAndRightToLeftText() {
        let window = CGSize(width: 320, height: 200)
        let samples: [(String, String)] = [
            ("one long word", String(repeating: "x", count: 90)),
            ("a long path-like word", "/Volumes/Backup/Movies/Very-Long-Folder-Name-With-No-Spaces/Another-Long-Name-Here-And-More.mkv"),
            ("Japanese", "音声認識がオフになっています。システム設定のプライバシーとセキュリティで許可してから、もう一度お試しください。"),
            ("Arabic", "التعرف على الكلام متوقف لهذا التطبيق. اسمح به في إعدادات النظام ثم حاول مرة أخرى بعد قليل من الوقت."),
            ("Hebrew", "זיהוי הדיבור כבוי עבור האפליקציה. אפשר אותו בהגדרות המערכת ואז נסה שוב בעוד רגע קצר."),
            ("short", "160%"),
        ]
        for (name, text) in samples {
            let s = size(HUDView(message: .init(symbol: "exclamationmark.triangle", text: text), windowWidth: window.width), in: window)
            XCTAssertLessThanOrEqual(s.width, window.width - 24, "\(name): \(s.width) points wide")
            XCTAssertLessThanOrEqual(s.height, window.height - 24, "\(name): \(s.height) points tall")
        }
    }

    func testMessageTimeForCJKAndLongWords() {
        // Characters, not words: a long unbroken word and a CJK sentence still get a time in the same bounds.
        for text in [String(repeating: "x", count: 90), String(repeating: "音", count: 60), String(repeating: "ع", count: 60)] {
            let seconds = PlayerModel.hudDwell(for: text, requested: 0.9)
            XCTAssertGreaterThanOrEqual(seconds, 0.9)
            XCTAssertLessThanOrEqual(seconds, 12)
        }
    }
}

// MARK: - Continue Watching edge fade

final class BugHunt29FadeTests: XCTestCase {
    private typealias Edges = ContinueWatchingSection.ScrollEdges
    private func contentWidth(cards: Int) -> CGFloat {
        CGFloat(cards) * ContinueWatchingSection.cardWidth + CGFloat(max(0, cards - 1)) * ContinueWatchingSection.spacing + 8
    }

    func testOneCardNeverFades() {
        for container in [CGFloat(100), 176, 300, 740] {
            let edges = Edges.make(offset: 0, container: container, content: contentWidth(cards: 1))
            if container >= contentWidth(cards: 1) { XCTAssertEqual(edges, Edges(leading: false, trailing: false), "container \(container)") }
        }
    }

    /// The row's own 4-point padding at each end is not a card: when only the padding is past the edge nothing is clipped and nothing fades.
    func testNothingFadesWhenOnlyTheRowsPaddingIsPastTheEdge() {
        let content = contentWidth(cards: 4)
        for overflow in [CGFloat(0), 0.5, 1, 2, 3, 4] {
            XCTAssertEqual(Edges.make(offset: 0, container: content - overflow, content: content), Edges(leading: false, trailing: false),
                           "\(overflow) points of padding past the end is not a clipped card")
        }
        for offset in [CGFloat(0), 1, 2, 3, 4] {
            XCTAssertFalse(Edges.make(offset: offset, container: content - 4, content: content).leading, "scrolled \(offset) points: only the padding moved out")
        }
    }

    func testAClippedCardFadesOnTheSideItIsClippedOn() {
        let content = contentWidth(cards: 5)
        XCTAssertEqual(Edges.make(offset: 0, container: content - 40, content: content), Edges(leading: false, trailing: true))
        XCTAssertEqual(Edges.make(offset: 40, container: content - 40, content: content), Edges(leading: true, trailing: false))
        XCTAssertEqual(Edges.make(offset: 20, container: content - 40, content: content), Edges(leading: true, trailing: true))
        XCTAssertEqual(Edges.make(offset: 0, container: content, content: content), Edges(leading: false, trailing: false), "exactly fits")
        XCTAssertEqual(Edges.make(offset: 0, container: content + 200, content: content), Edges(leading: false, trailing: false), "roomy")
    }
}

// MARK: - Translation retry

final class BugHunt29RetryTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var calls = 0, drops = 0
        func call() -> Int { lock.lock(); defer { lock.unlock() }; calls += 1; return calls }
        func drop() { lock.lock(); drops += 1; lock.unlock() }
    }

    func testASessionCancelledByAnotherRunIsRetriedOnceAndGivesOneResult() async throws {
        let counter = Counter()
        let result = try await SystemSubtitleTranslator.retryingOnce(dropSession: { counter.drop() }) { () -> String in
            if counter.call() == 1 { throw TranslationError.alreadyCancelled }
            return "done"
        }
        XCTAssertEqual(result, "done")
        XCTAssertEqual(counter.calls, 2)
        XCTAssertEqual(counter.drops, 1)
    }

    /// The framework's own "internal error" (seen once in a two-windows test under load) gets one more try on a fresh session; a second one is shown.
    func testAnInternalErrorIsRetriedOnceOnAFreshSession() async throws {
        let counter = Counter()
        let result = try await SystemSubtitleTranslator.retryingOnce(dropSession: { counter.drop() }) { () -> String in
            if counter.call() == 1 { throw TranslationError.internalError }
            return "done"
        }
        XCTAssertEqual(result, "done")
        XCTAssertEqual(counter.drops, 1)
        let twice = Counter()
        do {
            _ = try await SystemSubtitleTranslator.retryingOnce(dropSession: { twice.drop() }) { () -> String in _ = twice.call(); throw TranslationError.internalError }
            XCTFail("a second internal error is shown")
        } catch {}
        XCTAssertEqual(twice.calls, 2)
    }

    /// If the fresh session is cancelled too, Reel stops after that one retry, and says so in words instead of showing the framework's own error.
    func testASecondCancelledSessionStopsTheRetryWithAPlainMessage() async {
        let counter = Counter()
        do {
            _ = try await SystemSubtitleTranslator.retryingOnce(dropSession: { counter.drop() }) { () -> String in
                _ = counter.call()
                throw TranslationError.alreadyCancelled
            }
            XCTFail("it should have failed")
        } catch let error as SubtitleTranslationError {
            XCTAssertFalse(error.message.isEmpty)
            XCTAssertFalse(error.message.contains("TranslationError"))
        } catch {
            XCTFail("the user would see the framework's own error: \(error)")
        }
        XCTAssertEqual(counter.calls, 2, "one try and one retry, never more")
    }

    func testACancelledRunIsNotRetried() async {
        let counter = Counter()
        let task = Task { () -> String in
            try await SystemSubtitleTranslator.retryingOnce(dropSession: { counter.drop() }) { () -> String in
                _ = counter.call()
                try await Task.sleep(for: .milliseconds(200))
                throw TranslationError.alreadyCancelled
            }
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("cancelled") } catch {}
        XCTAssertLessThanOrEqual(counter.calls, 1)
    }
}

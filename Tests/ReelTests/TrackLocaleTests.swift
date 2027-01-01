import AVFoundation
import XCTest
@testable import Reel

/// Language codes of native (AVPlayer) tracks, the shared normalizer, and Subtitles ▸ Off in the native engine.
/// Fixture: Fixtures/subs-movtext.mp4 has audio eng + ger and mov_text subtitles eng, ger (default), fre (forced).
@MainActor
final class TrackLocaleTests: XCTestCase {
    private static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/subs-movtext.mp4")

    private func makePrefs() -> Preferences {
        let name = "reel.locale.\(UUID().uuidString)"
        let defaults = MemoryDefaults()
        defaults.removePersistentDomain(forName: name)
        return Preferences(defaults: defaults)
    }

    private final class Probe: PlaybackEngineDelegate {
        var changes = 0
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, didFail error: Error) {}
        func engineTracksDidChange(_ engine: PlaybackEngine) { changes += 1 }
    }

    /// With the file's own facts, as the player opens a file: the mark "forced" of a track is one the system player does not read.
    private func loadedEngine(_ probe: Probe, withInfo: Bool = true) async throws -> NativeEngine {
        let engine = NativeEngine(url: Self.fixture, info: withInfo ? try Demuxer(url: Self.fixture).info : nil)
        engine.delegate = probe
        engine.load()
        try await waitUntil { !engine.subtitleTracks.isEmpty && !engine.audioTracks.isEmpty }
        return engine
    }

    private func waitUntil(timeout: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { XCTFail("timed out"); return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func openedModel(_ prefs: Preferences) async throws -> PlayerModel {
        let model = PlayerModel(preferences: prefs)
        model.open(Self.fixture, autoplay: false)
        try await waitUntil { model.status == .ready && !model.embeddedSubtitleTracks.isEmpty }
        // Let the choices apply and any late automatic selection settle.
        try await Task.sleep(for: .milliseconds(800))
        return model
    }

    // MARK: Shared normalizer

    func testNormalizeCodes() {
        let cases: [(String, String?)] = [
            ("en", "en"), ("eng", "en"), ("EN-us", "en"), ("en_GB", "en"),
            ("de", "de"), ("ger", "de"), ("deu", "de"), ("de-AT", "de"),
            ("fr", "fr"), ("fre", "fr"), ("fra", "fr"), ("es", "es"), ("spa", "es"),
            ("zh-Hans", "zh"), ("chi", "zh"), ("zho", "zh"), ("cmn", "zh"),
            ("cze", "cs"), ("ces", "cs"), ("gre", "el"), ("rum", "ro"), ("per", "fa"), ("dut", "nl"),
            ("nob", "no"), ("nb", "no"), ("iw", "he"), ("heb", "he"), ("jpn", "ja"), ("kor", "ko"),
            ("und", nil), ("zxx", nil), ("mul", nil), ("", nil), ("  ", nil), ("-US", nil),
            ("tlh", "tlh"),
        ]
        for (raw, expected) in cases { XCTAssertEqual(LanguageCodes.normalize(raw), expected, raw) }
        XCTAssertNil(LanguageCodes.normalize(nil as String?))
        // The old entry point forwards to the same table.
        XCTAssertEqual(TrackMatching.normalizeLanguage("ger"), "de")
        // Equivalent spellings compare equal after normalizing.
        for group in [["en", "eng", "en-US"], ["de", "ger", "deu"], ["fr", "fre", "fra"]] {
            XCTAssertEqual(Set(group.compactMap { LanguageCodes.normalize($0) }).count, 1, "\(group)")
        }
    }

    func testExtendedTagWinsOverLocale() {
        XCTAssertEqual(LanguageCodes.normalize(extendedTag: "pt-BR", locale: Locale(identifier: "en")), "pt")
        XCTAssertEqual(LanguageCodes.normalize(extendedTag: "und", locale: Locale(identifier: "fr_CA")), "fr")
        XCTAssertEqual(LanguageCodes.normalize(extendedTag: nil, locale: nil, code: "ger"), "de")
        XCTAssertNil(LanguageCodes.normalize(extendedTag: nil, locale: nil))
    }

    // MARK: Native track language

    func testNativeTracksCarryLanguageCodes() async throws {
        let probe = Probe()
        let engine = try await loadedEngine(probe)
        defer { engine.shutdown() }
        XCTAssertEqual(engine.audioTracks.map(\.language), ["en", "de"])
        let subs = engine.subtitleTracks
        let languages = Set(subs.compactMap(\.language))
        XCTAssertEqual(languages, ["en", "de", "fr"], "\(subs)")
        XCTAssertNil(subs.first { $0.language == nil }, "every subtitle option has a language: \(subs)")
        XCTAssertFalse(subs.filter { $0.language == "fr" }.allSatisfy { !$0.isForced }, "the forced French track is flagged: \(subs)")
        XCTAssertTrue(subs.filter { $0.language == "de" && !$0.isForced }.count >= 1)
    }

    /// Without them: the same languages, each track once, and none is called forced that nobody can know to be.
    func testNativeTracksWithoutTheFilesFacts() async throws {
        let probe = Probe()
        let engine = try await loadedEngine(probe, withInfo: false)
        defer { engine.shutdown() }
        XCTAssertEqual(engine.audioTracks.map(\.language), ["en", "de"])
        let subs = engine.subtitleTracks
        XCTAssertEqual(subs.compactMap(\.language).sorted(), ["de", "en", "fr"], "\(subs)")
        XCTAssertTrue(subs.allSatisfy { !$0.isForced && !$0.title.contains("Forced") }, "\(subs)")
    }

    func testPreferredAudioLanguageMatchesNativeLocale() async throws {
        let prefs = makePrefs()
        prefs.preferredAudioLanguage = "ger"   // a spelling the file's locale never uses
        let model = try await openedModel(prefs)
        XCTAssertEqual(model.engineKind, .native)
        XCTAssertEqual(model.selectedAudioTrackID, "a:1")
    }

    func testRememberedAudioMatchesOnLanguage() async throws {
        let prefs = makePrefs()
        // Stored by an older build with a different id and title; only the language can match it.
        prefs.updateRememberedTracks(for: Self.fixture) { $0.audio = TrackChoice(kind: .track, id: "s:9", language: "ger", title: "Deutsch · AAC") }
        let model = try await openedModel(prefs)
        XCTAssertEqual(model.selectedAudioTrackID, "a:1")
    }

    // MARK: Subtitles ▸ Off

    func testOffHoldsAfterAudioSwitchInEngine() async throws {
        let probe = Probe()
        let engine = try await loadedEngine(probe)
        defer { engine.shutdown() }
        engine.selectSubtitleTrack(nil)
        XCTAssertNil(engine.selectedSubtitleTrackID)
        engine.selectAudioTrack("a:1")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(engine.selectedSubtitleTrackID, "a new audio track must not bring subtitles back")
        engine.selectAudioTrack("a:0")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(engine.selectedSubtitleTrackID)
    }

    func testPreferenceOffTurnsOffSubtitleAVPlayerEnabled() async throws {
        let prefs = makePrefs()
        prefs.preferredSubtitleLanguage = "off"
        let model = try await openedModel(prefs)
        XCTAssertNil(model.selectedSubtitleTrackID)
        XCTAssertNil(model.engine?.selectedSubtitleTrackID, "the menu and the engine agree")
    }

    func testRememberedOffSurvivesReopen() async throws {
        let prefs = makePrefs()
        let first = try await openedModel(prefs)
        first.selectSubtitleTrack(first.embeddedSubtitleTracks.first { $0.language == "de" && !$0.isForced }?.id)
        XCTAssertNotNil(first.selectedSubtitleTrackID)
        first.selectSubtitleTrack(nil)
        XCTAssertNil(first.selectedSubtitleTrackID)
        XCTAssertNil(first.engine?.selectedSubtitleTrackID)
        first.shutdown()
        let second = try await openedModel(prefs)
        XCTAssertNil(second.selectedSubtitleTrackID)
        XCTAssertNil(second.engine?.selectedSubtitleTrackID)
        second.shutdown()
    }

    func testMenuFollowsSelectionChangesAVPlayerMakes() async throws {
        let probe = Probe()
        let engine = try await loadedEngine(probe)
        defer { engine.shutdown() }
        try await Task.sleep(for: .milliseconds(500))
        let before = probe.changes
        // Another party (system settings, a new audio track) changes the selection: the delegate hears about it.
        let item = try XCTUnwrap(engine.player.currentItem)
        let loaded = try await item.asset.loadMediaSelectionGroup(for: .legible)
        let group = try XCTUnwrap(loaded)
        let german = group.options.first { NativeEngine.language(of: $0) == "de" && !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
        XCTAssertNotNil(german)
        item.select(german, in: group)
        try await waitUntil { probe.changes > before }
        XCTAssertNotNil(engine.selectedSubtitleTrackID)
    }
}

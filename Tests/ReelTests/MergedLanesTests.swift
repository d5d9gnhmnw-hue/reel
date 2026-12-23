import XCTest
@testable import Reel

/// Things that only break when the audio and the subtitle/playlist changes are in one build.
final class MergedLanesTests: XCTestCase {
    /// A per-video record written before the second subtitle track and the loudness reading existed still reads, and one with both keeps both.
    func testPerVideoMemoryKeepsTheSecondSubtitleAndTheLoudnessAndOldRecordsStillDecode() throws {
        let old = #"{"audio":{"kind":"track","id":"a0","language":"eng"},"subtitleDelay":0.5}"#
        let decoded = try JSONDecoder().decode(RememberedTracks.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.audio?.id, "a0")
        XCTAssertEqual(decoded.subtitleDelay, 0.5)
        XCTAssertNil(decoded.secondSubtitle)
        XCTAssertNil(decoded.loudness)
        var both = decoded
        both.secondSubtitle = TrackChoice(kind: .track, id: "s1", language: "deu", title: nil)
        both.loudness = -21.5
        let again = try JSONDecoder().decode(RememberedTracks.self, from: try JSONEncoder().encode(both))
        XCTAssertEqual(again, both)
        XCTAssertEqual(again.secondSubtitle?.language, "deu")
        XCTAssertEqual(again.loudness, -21.5)
    }

    /// One per-video record with every lane's field and the Video menu's, and the records of both earlier shapes: all still decode, and none of
    /// the fields spills into another.
    func testPerVideoMemoryCarriesEveryFieldAndBothOlderShapesStillDecode() throws {
        var look = VideoLook()
        look.picture.brightness = 0.2
        look.geometry.turns = 1
        look.geometry.flipHorizontal = true
        look.geometry.crop = CropChoice(preset: .square)
        look.deinterlace.mode = .on
        var all = RememberedTracks()
        all.audio = TrackChoice(kind: .track, id: "a0", language: "eng", title: nil)
        all.subtitle = TrackChoice(kind: .track, id: "s0", language: "eng", title: nil)
        all.secondSubtitle = TrackChoice(kind: .track, id: "s1", language: "deu", title: nil)
        all.subtitleDelay = 0.4; all.audioDelay = -0.1; all.loudness = -19.5
        all.framing = Framing()
        all.video = look
        all.resetFields = ["framing"]
        let again = try JSONDecoder().decode(RememberedTracks.self, from: try JSONEncoder().encode(all))
        XCTAssertEqual(again, all)
        XCTAssertEqual(again.video?.geometry.turns, 1)
        XCTAssertEqual(again.secondSubtitle?.language, "deu")
        XCTAssertEqual(again.loudness, -19.5)
        // The 0.1.40 shape (audio and a delay only) and the shape with only the Video menu's field.
        let v40 = try JSONDecoder().decode(RememberedTracks.self, from: Data(#"{"audio":{"kind":"track","id":"a1","language":"jpn"},"audioDelay":0.25}"#.utf8))
        XCTAssertEqual(v40.audio?.language, "jpn"); XCTAssertNil(v40.video); XCTAssertNil(v40.secondSubtitle); XCTAssertNil(v40.loudness)
        let json = try JSONEncoder().encode(all.video)
        let videoOnly = try JSONDecoder().decode(RememberedTracks.self, from: Data(#"{"video":"#.utf8) + json + Data("}".utf8))
        XCTAssertEqual(videoOnly.video, look); XCTAssertNil(videoOnly.secondSubtitle); XCTAssertNil(videoOnly.loudness)
    }

    /// Every Settings pane is in the window's sidebar exactly once, in groups; eleven panes do not fit a row of tabs.
    func testSettingsListsEveryPaneOnceInTheSidebar() {
        let panes = SettingsView.Pane.allCases.map(\.rawValue)
        XCTAssertEqual(panes, ["playback", "window", "gestures", "audio", "music", "video", "subtitles", "style", "network", "online", "export"])
        let grouped = SettingsView.groups.flatMap(\.panes).map(\.rawValue)
        XCTAssertEqual(grouped.sorted(), panes.sorted(), "every pane is in exactly one sidebar group")
        XCTAssertEqual(Set(grouped).count, grouped.count)
        XCTAssertEqual(Set(SettingsView.Pane.allCases.map(\.title)).count, panes.count, "no two panes share a name")
    }

    /// The preferences object carries the audio settings and the shared defaults the subtitle and playlist stores write to.
    @MainActor func testPreferencesShareOneDefaultsStoreAcrossBothChanges() {
        let defaults = MemoryDefaults()
        let prefs = Preferences(defaults: defaults)
        prefs.audio.normalizeVolume = true
        XCTAssertTrue(Preferences(defaults: defaults).audio.normalizeVolume, "the audio settings persist in the same store")
        XCTAssertTrue(prefs.defaults === defaults)
    }
}

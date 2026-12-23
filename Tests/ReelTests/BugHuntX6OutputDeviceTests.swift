import XCTest
@testable import Reel

/// Hunt X6, area 6c: the sound output changes while the next song is already prepared (gapless or crossfade). The prepared engine is
/// the one that plays next, so it must follow the change before it makes a sound. The coordinator's device list is the seam
/// (`deviceList`), so no real device has to appear or disappear.
@MainActor
final class BugHuntX6OutputDeviceTests: XCTestCase {
    private let first = AudioOutputDevice(uid: "x6-device-one", name: "One", transport: "USB", channels: 2, sampleRate: 48000, isDefault: true)
    private let second = AudioOutputDevice(uid: "x6-device-two", name: "Two", transport: "HDMI", channels: 2, sampleRate: 48000)

    private func prepared(model: PlayerModel, url: URL, kind: EngineKind) throws -> GaplessSlot.Prepared {
        let opened = try MediaProbe.open(url, interrupt: IOInterruptToken())
        let engine: any PlaybackEngine = kind == .extended
            ? HybridEngine(demuxer: opened.demuxer, options: model.preferences.engineOptions, info: opened.info)
            : NativeEngine(url: url, info: opened.info)
        model.audioStage.carry(to: engine)
        return GaplessSlot.Prepared(url: url, info: opened.info, demuxer: opened.demuxer, engine: engine, kind: kind, resumedAt: nil)
    }

    private func deviceID(of engine: any PlaybackEngine) -> String? {
        (engine as? HybridEngine)?.audioRenderer.audioOutputDeviceUniqueID ?? (engine as? NativeEngine)?.player.audioOutputDeviceUniqueID
    }

    private func check(kind: EngineKind) throws {
        let tone = try ProjectionDetectionTests.fixture("tone.flac")
        let prefs = Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: prefs); defer { model.shutdown() }
        model.audioStage.deviceList = { [first, second] in [first, second] }
        model.open(tone, autoplay: false)
        let end = Date().addingTimeInterval(15)
        while model.status != .ready, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        let slot = model.music.gapless
        slot.prepared = try prepared(model: model, url: tone, kind: kind)
        defer { slot.prepared?.engine.delegate = nil; slot.prepared?.engine.shutdown(); slot.prepared = nil }
        let next = try XCTUnwrap(slot.prepared).engine
        // The viewer picks the second device while the next song waits.
        prefs.audio.outputDeviceUID = second.uid
        model.audioStage.apply()
        XCTAssertEqual(deviceID(of: model.engine!), second.uid, "the playing engine follows")
        XCTAssertEqual(deviceID(of: next), second.uid, "the prepared \(kind) engine follows too, before it makes a sound")
        // And it disappears: back to the default; a scheduled engine must not stay on the vanished device.
        model.audioStage.deviceList = { [first] in [first] }
        model.audioStage.apply()
        XCTAssertNotEqual(deviceID(of: next), second.uid, "a vanished device is left on the prepared engine (\(kind))")
        // The carry-over used by a freshly prepared song reads the same device list as the coordinator, so the seam covers it as well.
        prefs.audio.outputDeviceUID = first.uid
        let late = try prepared(model: model, url: tone, kind: kind)
        defer { late.engine.delegate = nil; late.engine.shutdown() }
        model.audioStage.deviceList = { [first, second] in [first, second] }
        prefs.audio.outputDeviceUID = second.uid
        let again = try prepared(model: model, url: tone, kind: kind)
        defer { again.engine.delegate = nil; again.engine.shutdown() }
        XCTAssertEqual(deviceID(of: again.engine), second.uid, "carry(to:) uses the coordinator's device list")
    }

    func testAnOutputChangeReachesTheNextSongOnTheExtendedEngine() throws { try check(kind: .extended) }
    func testAnOutputChangeReachesTheNextSongOnTheNativeEngine() throws { try check(kind: .native) }
}

import XCTest
@testable import Reel

/// Lane Z1, point 2: pause when headphones disconnect.
final class HuntZ1HeadphoneWatchTests: XCTestCase {
    private func device(_ uid: String, _ transport: String) -> AudioOutputDevice {
        var d = AudioOutputDevice(uid: uid, name: uid)
        d.transport = transport
        return d
    }
    private var speakers: AudioOutputDevice { device("BuiltInSpeakerDevice", "built-in") }
    private var jack: AudioOutputDevice { device("BuiltInHeadphoneOutputDevice", "built-in") }
    private var pods: AudioOutputDevice { device("pods", "Bluetooth") }
    private var tv: AudioOutputDevice { device("tv", "HDMI") }
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func run(_ steps: [(AudioOutputDevice?, [AudioOutputDevice], Double)], chosen: Bool = false) -> Int {
        var watch = HeadphoneWatch(), count = 0
        for (current, list, at) in steps where watch.heard(current, devices: list, chosen: chosen, now: start.addingTimeInterval(at)) { count += 1 }
        return count
    }

    func testLosingBluetoothOrTheJackInEitherOrderOfEventsCountsOnce() {
        for phones in [pods, jack] {
            let both = [phones, speakers]
            XCTAssertEqual(run([(phones, both, 0), (speakers, [speakers], 1)]), 1, "both at once")
            XCTAssertEqual(run([(phones, both, 0), (speakers, both, 1), (speakers, [speakers], 1.4), (speakers, [speakers], 1.5)]), 1, "default first")
            XCTAssertEqual(run([(phones, both, 0), (nil, [speakers], 1), (speakers, [speakers], 1.4)]), 1, "list first")
        }
    }

    func testChoosingAnotherOutputNeverCounts() {
        let all = [pods, speakers, tv]
        XCTAssertEqual(run([(pods, all, 0), (speakers, all, 1), (speakers, all, 60), (speakers, [speakers, tv], 90)]), 0, "speakers chosen, unplugged later")
        XCTAssertEqual(run([(pods, all, 0), (speakers, all, 1), (speakers, [speakers, tv], 1.5)], chosen: true), 0, "chosen in Reel")
        XCTAssertEqual(run([(pods, all, 0), (tv, [tv, speakers], 1)]), 0, "the sound does not move to the speakers")
        XCTAssertEqual(run([(tv, all, 0), (speakers, [speakers], 1)]), 0, "a television switched off is no headphone")
        XCTAssertEqual(run([(speakers, all, 0), (speakers, [speakers], 1)]), 0, "headphones that were not playing")
    }
}

@MainActor
final class HuntZ1HeadphoneModelTests: HuntZ1Case {
    private func unplug(_ model: PlayerModel) {
        var speakers = AudioOutputDevice(uid: "BuiltInSpeakerDevice", name: "Speakers")
        speakers.transport = "built-in"
        var pods = AudioOutputDevice(uid: "pods", name: "Headphones")
        pods.transport = "Bluetooth"
        pods.isDefault = true
        var list = [pods, speakers]
        model.audioStage.deviceList = { list }
        model.audioStage.apply()
        speakers.isDefault = true
        list = [speakers]
        model.audioStage.apply()
    }

    func testAFilmAndASongPauseAndSayWhy() throws {
        for url in [try film("mkv"), try film("mp4"), try song()] {
            let model = playing(url)
            unplug(model)
            spin { !model.isPlaying }
            XCTAssertFalse(model.isPlaying, url.pathExtension)
            XCTAssertEqual(model.hud?.text, "Paused: headphones disconnected", url.pathExtension)
            model.shutdown()
        }
    }

    /// The device picked in Reel's own menu is pulled while the system's default is the speakers already.
    func testLosingTheDeviceChosenInReelPausesToo() throws {
        let preferences = Preferences(defaults: MemoryDefaults())
        let model = playing(try film(), preferences)
        // The chosen device stands for a real one of this Mac, so that the engine can be sent to it.
        let real = try XCTUnwrap(AudioDeviceReader.outputDevices().first(where: \.isDefault), "no output device")
        var speakers = AudioOutputDevice(uid: "BuiltInSpeakerDevice-test", name: "Speakers")
        speakers.transport = "built-in"
        speakers.isDefault = true
        var pods = AudioOutputDevice(uid: real.uid, name: "Headphones")
        pods.transport = "Bluetooth"
        var list = [pods, speakers]
        model.audioStage.deviceList = { list }
        preferences.audio.outputDeviceUID = real.uid
        model.audioStage.apply()
        list = [speakers]
        model.audioStage.apply()
        spin { !model.isPlaying }
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.hud?.text, "Paused: headphones disconnected")
    }

    func testAPausedFilmSaysNothing() throws {
        let model = playing(try film())
        model.pause()
        spin { !model.isPlaying }
        unplug(model)
        XCTAssertNotEqual(model.hud?.text, "Paused: headphones disconnected")
    }
}

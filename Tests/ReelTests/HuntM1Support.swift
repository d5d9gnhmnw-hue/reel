import AVFoundation
import XCTest
@testable import Reel

/// Shared by the hand-over tests (lane M1): counting every engine that is opened and closed, music fixtures, a quiet player.
@MainActor
final class EngineLedger {
    private(set) var engines: [AnyObject] = []
    private(set) var closings: [ObjectIdentifier: Int] = [:]

    func start() {
        EngineCensus.watch = { [weak self] engine, closed in
            guard let self else { return }
            if closed { self.closings[ObjectIdentifier(engine), default: 0] += 1 } else { self.engines.append(engine) }
        }
    }

    func stop() { EngineCensus.watch = nil }

    func closed(_ engine: AnyObject) -> Int { closings[ObjectIdentifier(engine)] ?? 0 }
    /// Engines that were opened and have not been closed.
    var stillOpen: [AnyObject] { engines.filter { closed($0) == 0 } }
    var countsText: String { engines.map { "\(closed($0))" }.joined(separator: ",") }
}

@MainActor
class HuntM1Case: XCTestCase {
    let ledger = EngineLedger()
    private var savedMusic = (gapless: true, crossfade: 0.0)

    override func setUp() async throws {
        savedMusic = (MusicPreferences.shared.gapless, MusicPreferences.shared.crossfade)
        ledger.start()
    }

    override func tearDown() async throws {
        MusicPreferences.shared.gapless = savedMusic.gapless
        MusicPreferences.shared.crossfade = savedMusic.crossfade
        SleepTimer.shared.cancel()
        ledger.stop()
    }

    func handOver(gapless: Bool = true, crossfade: Double = 0) {
        MusicPreferences.shared.gapless = gapless
        MusicPreferences.shared.crossfade = crossfade
    }

    func spin(_ seconds: Double, until: @escaping () -> Bool = { false }) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func makeModel() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.autoAdvance = true
        let model = PlayerModel(preferences: prefs)
        model.volume = 0.5
        model.isMuted = true
        return model
    }

    func tone(_ name: String, seconds: Double, codec: [String] = ["-c:a", "flac"]) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent("m1-" + name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=\(300 + 37 * name.count):sample_rate=48000:duration=\(seconds)", "-ac", "2"] + codec + [url.path]
        try process.run()
        process.waitUntilExit()
        try reelSkipUnless(process.terminationStatus == 0, "ffmpeg could not build \(name)")
        return url
    }

    /// Opens the songs as a playlist, playing, and waits until the first one is really under way.
    func play(_ songs: [URL], in model: PlayerModel) async {
        model.open(songs[0], playlist: .explicit(songs), autoplay: true)
        await spin(15) { model.isPlaying && model.currentTime > 0.2 }
    }
}

import AppKit
import XCTest
@testable import Reel

/// A disk of its own (an image made here) that can be pulled out and put back, at the same place or another.
final class H8Disk: @unchecked Sendable {
    let folder: URL, image: URL, mount: URL
    private let lock = NSLock()
    private var at: URL?

    init(megabytes: Int = 60, label: String) throws {
        folder = try X5.scratch("h8a-\(label)")
        image = folder.appendingPathComponent("\(label).dmg")
        mount = folder.appendingPathComponent("vol", isDirectory: true)
        let made = X5SmallVolume.run("/usr/bin/hdiutil", ["create", "-size", "\(megabytes)m", "-fs", "APFS", "-volname", "H8\(label)", "-quiet", image.path])
        try reelSkipUnless(made == 0, "no disk image")
        try reelSkipUnless(plug(), "the disk image does not attach")
    }

    @discardableResult
    func plug(at other: URL? = nil) -> Bool {
        let place = other ?? mount
        try? FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        for _ in 0..<5 {
            if X5SmallVolume.run("/usr/bin/hdiutil", ["attach", image.path, "-mountpoint", place.path, "-nobrowse", "-quiet"]) == 0 {
                lock.lock(); at = place; lock.unlock()
                Self.tell(NSWorkspace.didMountNotification, place)
                return true
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
        return false
    }

    func pull() {
        lock.lock(); let place = at; at = nil; lock.unlock()
        guard let place else { return }
        for _ in 0..<5 where X5SmallVolume.run("/usr/bin/hdiutil", ["detach", place.path, "-force", "-quiet"]) != 0 { Thread.sleep(forTimeInterval: 0.3) }
        Self.tell(NSWorkspace.didUnmountNotification, place)
    }

    /// Checker: the system's notice about a disk, given by hand (an image attached with -nobrowse may not get one). Only this process hears it.
    nonisolated(unsafe) static var tells = true
    static func tell(_ name: Notification.Name, _ place: URL) {
        guard tells else { return }
        DispatchQueue.main.async { NSWorkspace.shared.notificationCenter.post(name: name, object: NSWorkspace.shared, userInfo: [NSWorkspace.volumeURLUserInfoKey: place, "byHand": true]) }
    }

    /// Goes at the nth read, whoever makes it (the film in the window reads too), and nobody reads until it is gone: else another reader finishes the whole
    /// film in the two seconds that takes, and the list it makes IS complete (seen in a release run of Dec 26 2026).
    func pull(atRead n: Int, then after: @escaping @Sendable () -> Void = {}) {
        let gate = NSLock()
        nonisolated(unsafe) var reads = 0
        Demuxer.beforeRead = { gate.withLock { reads += 1; if reads == n { self.pull(); after() } } }
    }

    func away() { pull(); try? FileManager.default.removeItem(at: folder) }

    func put(_ file: URL, as name: String) throws -> URL {
        let to = mount.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: file, to: to)
        return to
    }
}

@MainActor
class Hunt8ACase: XCTestCase {
    var disk: H8Disk!
    var models: [PlayerModel] = []

    override func tearDown() async throws {
        Demuxer.beforeRead = nil
        Demuxer.beforeSeek = nil
        models.forEach { $0.shutdown() }
        models = []
        await wait(0.3)
        if let disk { await off { disk.away() } }
        disk = nil
    }

    func off(_ work: @escaping @Sendable () -> Void) async { await Task.detached { work() }.value }

    func wait(_ seconds: Double, until: @escaping () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
    }

    func model(_ change: (Preferences) -> Void = { _ in }) -> PlayerModel {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.autoLoadSubtitles = false
        preferences.queueNextEpisodes = false
        change(preferences)
        let model = PlayerModel(preferences: preferences)
        model.isMuted = true
        models.append(model)
        return model
    }

    func clip(_ ext: String, seconds: Double = 90) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("h8a-\(Int(seconds)).\(ext)", E1Containers.video, seconds: seconds)
    }

    func isFailed(_ model: PlayerModel) -> Bool { if case .failed = model.status { true } else { false } }

    func say(_ what: String, _ model: PlayerModel) {
        h8Note("H8A \(what): status \(model.status) at \(String(format: "%.1f", model.currentTime)) playing \(model.isPlaying) engine \(String(describing: model.engineKind)) url \(model.url?.lastPathComponent ?? "-") end \(model.reachedEnd) hud \(model.hud?.text ?? "-")")
    }
}

/// Said on the console.
func h8Note(_ text: String) {
    print(text)
}

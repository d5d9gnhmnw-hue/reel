import XCTest
@testable import Reel

/// Shared by the HuntP4 tests: waiting with a limit, scratch folders, a short clip.
@MainActor
class HuntP4Case: XCTestCase {
    func wait(_ timeout: Double = 15, _ condition: @escaping @MainActor () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !condition() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func scratch() throws -> URL {
        let folder = try X5.scratch("p4")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func clip(seconds: Double = 8) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("p4-clip-\(Int(seconds)).mkv", E1Containers.video, seconds: seconds)
    }

    func preferences() -> Preferences {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        return prefs
    }


    func closeWindows() {
        WindowManager.shared.controllers.map { $0 }.forEach { $0.window?.close() }
    }
}

@MainActor
func isFailed(_ model: PlayerModel) -> Bool { if case .failed = model.status { true } else { false } }

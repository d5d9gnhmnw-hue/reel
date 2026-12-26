import XCTest
@testable import Reel

// A folder that answered late: its files can be played while it is being read (Opus recheck of lane I1, Dec 21 2026).

private func work(_ label: String) -> URL {
    let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let url = project.appendingPathComponent(".build/hunt-i1-late/\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    ScratchFiles.removeAtExit(url)
    return url.resolvingSymlinksInPath()
}

private func touch(_ url: URL) { FileManager.default.createFile(atPath: url.path, contents: Data([1])) }

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock(); private var v: T
    init(_ v: T) { self.v = v }
    var value: T { get { lock.lock(); defer { lock.unlock() }; return v } set { lock.lock(); v = newValue; lock.unlock() } }
    func change(_ f: (inout T) -> Void) { lock.lock(); f(&v); lock.unlock() }
}

@MainActor
final class HuntI1LateFolderTests: XCTestCase {
    func makeModel(support: URL? = nil) -> LibraryModel {
        LibraryModel(store: LibraryStore(directory: support ?? work("support")), history: LibraryHistory(directory: work("hist")), durations: LibraryDurations(directory: work("dur")),
                     posters: LibraryPosters(directory: work("posters")), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                     facts: LibraryFactsStore(directory: work("facts")), smartFolders: SmartFolderStore(directory: work("smart")), exclusions: LibraryExclusions(directory: work("excl")))
    }
    func settle(_ model: LibraryModel, seconds: Double = 15, until done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { await model.deriveNow(); if done() { await model.deriveNow(); return }; try? await Task.sleep(for: .milliseconds(20)) }
    }
    func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    func testPlayWhileAFolderThatAnsweredLateIsBeingRead() async {
        let root = work("late"), other = work("other"); for i in 0..<200 { touch(root.appendingPathComponent("f\(i).mkv")) }; touch(other.appendingPathComponent("o.mkv"))
        let slow = Box(false), asked = Box([String: Int]())
        let model = makeModel()
        model.probe.answerLimit = 0.3
        let slowPath = root.path
        model.probe.isOnline = { f in asked.change { $0[f.path, default: 0] += 1 }; if slow.value, f.path == slowPath { Thread.sleep(forTimeInterval: 1) }; return true }
        model.open(); model.addFolder(root); model.addFolder(other)
        await settle(model) { model.totalFiles == 201 && !model.isScanning }
        slow.value = true; asked.value = [:]
        model.rescan(); await pause(0.05)
        await settle(model, seconds: 3) { !model.isScanning && !model.offlineFolderIDs.isEmpty }
        model.scanControl.pause()      // a long scan: held where it is
        await settle(model, seconds: 3) { model.isScanning && model.scanControl.found >= 60 }
        let id = root.appendingPathComponent("f3.mkv").path
        let present = await model.existing([id])
        await model.deriveNow()
        XCTAssertEqual(present, [id], "the folder has answered and is being read")
        // One file arrives meanwhile.
        slow.value = false; asked.value = [:]
        touch(root.appendingPathComponent("arrives.mkv"))
        await pause(2.5)
        XCTAssertEqual(asked.value[other.path] ?? 0, 0, "the other folder is read again")
        model.resumeScan(); model.close()
    }
}

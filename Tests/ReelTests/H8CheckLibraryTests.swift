import AppKit
import XCTest
@testable import Reel

/// Findings 6 and 7. As in /Volumes: the folder a disk is mounted on comes with the disk and goes with it (in the hunter's tests it stays).
@MainActor
final class H8CheckLibraryTests: Hunt8ACase {
    private var scratch: [URL] = []
    private func folder(_ label: String) throws -> URL { let url = try X5.scratch("h8l-\(label)"); scratch.append(url); return url }

    override func tearDown() async throws {
        H8Disk.tells = true
        for folder in scratch { try? FileManager.default.removeItem(at: folder) }
        scratch = []
        try await super.tearDown()
    }

    private func library(_ support: URL) throws -> LibraryModel {
        LibraryModel(store: LibraryStore(directory: support), history: LibraryHistory(directory: try folder("hist")), durations: LibraryDurations(directory: try folder("dur")),
                     posters: LibraryPosters(directory: try folder("posters")), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                     facts: LibraryFactsStore(directory: try folder("facts")), smartFolders: SmartFolderStore(directory: try folder("smart")), exclusions: LibraryExclusions(directory: try folder("excl")))
    }

    private func settle(_ library: LibraryModel, seconds: Double, until done: @escaping () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { await library.deriveNow(); if done() { return }; try? await Task.sleep(for: .milliseconds(100)) }
    }

    private func missing(_ library: LibraryModel) -> Int { library.groups.flatMap(\.items).filter(\.isMissing).count }
    private func line(_ library: LibraryModel) -> String {
        "\(library.totalFiles) files, \(missing(library)) marked missing, not reachable \(!library.offlineFolderIDs.isEmpty), says \"\(library.statusMessage)\""
    }

    private func prepare(top: Bool, films: Int, label: String) throws -> URL {
        disk = try H8Disk(label: label)
        let root = top ? disk.mount : disk.mount.appendingPathComponent("Films", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for n in 0..<films { FileManager.default.createFile(atPath: root.appendingPathComponent(String(format: "film%04d.mkv", n)).path, contents: Data([1])) }
        return root.resolvingSymlinksInPath()
    }

    private func pull() async {
        let disk = disk!, mount = disk.mount
        // Never what is on a disk that did not come off: only an empty folder is removed.
        await off { disk.pull(); rmdir(mount.path) }
    }

    private func story(top: Bool) async throws {
        let root = try prepare(top: top, films: 3, label: "v\(top ? 1 : 0)"), support = try folder("support"), store = LibraryStore(directory: support), disk = disk!
        store.save([store.makeFolder(for: root)])
        let what = "CHECK 6 library, folder \(top ? "is the disk" : "on the disk")"
        let first = try library(support)
        first.open()
        await settle(first, seconds: 10) { first.totalFiles == 3 && !first.isScanning }
        XCTAssertEqual(first.totalFiles, 3)
        await wait(1.5)
        await pull()
        await settle(first, seconds: 6) { !first.offlineFolderIDs.isEmpty }
        h8Note("\(what), open, pulled: \(line(first))")
        await off { disk.plug() }
        await settle(first, seconds: 10) { first.offlineFolderIDs.isEmpty && self.missing(first) == 0 }
        h8Note("\(what), back: \(line(first))")
        XCTAssertEqual(missing(first), 0, "films that are there are marked missing")
        first.close()
        await pull()
        let second = try library(support)
        second.open()
        await settle(second, seconds: 8) { !second.offlineFolderIDs.isEmpty && !second.isScanning }
        h8Note("\(what), opened without the disk: \(line(second))")
        await off { disk.plug() }
        await settle(second, seconds: 12) { second.totalFiles == 3 }
        h8Note("\(what), then plugged in: \(line(second))")
        XCTAssertEqual(second.totalFiles, 3, "the films do not appear when the disk is plugged in")
        second.close()
    }
    func testFolderOnTheDisk() async throws { try await story(top: false) }
    func testFolderIsTheDisk() async throws { try await story(top: true) }

    /// No notice reaches the window: Play asks the disk all the same, and the marks go away.
    func testPlayAsksTheDriveAlthoughTheFolderWasNotReachable() async throws {
        H8Disk.tells = false
        let root = try prepare(top: false, films: 3, label: "pl"), support = try folder("support"), store = LibraryStore(directory: support), disk = disk!
        store.save([store.makeFolder(for: root)])
        let library = try library(support)
        library.open()
        await settle(library, seconds: 10) { library.totalFiles == 3 && !library.isScanning }
        let film = try XCTUnwrap(library.groups.first?.items.first?.id)
        await pull()
        library.rescan()
        await settle(library, seconds: 8) { !library.offlineFolderIDs.isEmpty && !library.isScanning }
        XCTAssertFalse(library.offlineFolderIDs.isEmpty)
        let without = await library.existing([film])
        XCTAssertEqual(without.count, 0, "the disk is not there")
        await off { disk.plug() }
        await wait(1)
        let opened = await library.existing([film])
        await settle(library, seconds: 8) { library.offlineFolderIDs.isEmpty && self.missing(library) == 0 }
        h8Note("CHECK 6 Play when the disk is back: opens \(opened.count); \(line(library))")
        XCTAssertEqual(opened.count, 1, "a film that is there is called missing")
        XCTAssertEqual(missing(library), 0, "the others stay marked missing")
        library.close()
    }

    /// A folder without folders in it: the disk goes in the middle of the scan.
    func testPulledDuringAScanOfAFlatFolder() async throws {
        let root = try prepare(top: false, films: 1500, label: "flat"), library = try library(try folder("support")), disk = disk!
        library.open()
        library.addFolder(root)
        await settle(library, seconds: 20) { library.totalFiles == 1500 && !library.isScanning }
        XCTAssertEqual(library.totalFiles, 1500)
        library.rescan()
        library.pauseScan()
        await wait(1)
        try reelSkipUnless(library.isScanPaused && library.scanFound < 1500, "the scan was over before it could be held")
        await pull()
        library.resumeScan()
        await settle(library, seconds: 10) { !library.isScanning }
        await settle(library, seconds: 1)
        let left = library.totalFiles
        h8Note("CHECK 7 flat folder, pulled in the middle: \(line(library)), unreadable \(library.unreadableFolders)")
        XCTAssertEqual(left, 1500, "a drive pulled during a scan takes films off the list")
        XCTAssertFalse(library.offlineFolderIDs.isEmpty, "nothing says that the folder is not reachable")
        await off { disk.plug() }
        library.close()
    }
}

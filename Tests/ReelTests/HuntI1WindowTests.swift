import XCTest
@testable import Reel

/// Bug hunt over the Library window: the keyboard in the grid, and a file that changes while it is shown.
@MainActor
final class HuntI1WindowTests: XCTestCase {
    private func tempDir(_ label: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-i1w-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(url)
        return url.resolvingSymlinksInPath()
    }

    private func model(with names: [String]) async -> LibraryModel {
        let root = tempDir("media")
        for name in names {
            let url = root.appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: Data([1]))
        }
        let cache = tempDir("cache")
        let model = LibraryModel(store: LibraryStore(directory: tempDir("support")), history: LibraryHistory(directory: tempDir("hist")), durations: LibraryDurations(directory: cache),
                                 posters: LibraryPosters(directory: cache.appendingPathComponent("Posters")), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                                 facts: LibraryFactsStore(directory: tempDir("facts")), smartFolders: SmartFolderStore(directory: tempDir("smart")), exclusions: LibraryExclusions(directory: tempDir("excl")))
        model.open()
        model.addFolder(root)
        for _ in 0..<400 {
            await model.deriveNow()
            if model.totalFiles == names.count, !model.isScanning { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return model
    }

    private func names(_ model: LibraryModel) -> [String] { model.flatIDs.filter { model.selection.contains($0) }.map { ($0 as NSString).lastPathComponent } }

    func testShiftArrowKeepsGrowingTheSelection() async {
        let m = await model(with: ["a.mkv", "b.mkv", "c.mkv", "d.mkv"])
        m.select(m.flatIDs[0], extend: false, toggle: false)
        m.move(by: 1, extend: true)
        m.move(by: 1, extend: true)
        XCTAssertEqual(names(m), ["a.mkv", "b.mkv", "c.mkv"])
        m.move(by: -1, extend: true)
        XCTAssertEqual(names(m), ["a.mkv", "b.mkv"])
        m.move(by: 1, extend: false)
        XCTAssertEqual(names(m), ["c.mkv"], "a plain arrow goes on from the end that was moved")
        m.close()
    }

    func testDownAndUpStayInTheColumnAcrossGroups() async {
        // Four columns: group one is a b c d / e, group two is f g h i.
        let m = await model(with: ["a.mkv", "b.mkv", "c.mkv", "d.mkv", "e.mkv", "Z/f.mkv", "Z/g.mkv", "Z/h.mkv", "Z/i.mkv"])
        m.viewportWidth = 4 * (LibraryLayout.cellWidth + LibraryLayout.cellSpacing) + 2 * LibraryLayout.horizontalPadding
        XCTAssertEqual(m.layout.columns, 4)
        func at() -> String { (m.cursor.map { ($0 as NSString).lastPathComponent }) ?? "" }
        m.select(m.flatIDs[2], extend: false, toggle: false)    // c
        m.move(by: 4, extend: false)
        XCTAssertEqual(at(), "e.mkv", "the short row below: its last file")
        m.select(m.flatIDs[4], extend: false, toggle: false)    // e, first column
        m.move(by: 4, extend: false)
        XCTAssertEqual(at(), "f.mkv")
        m.move(by: -4, extend: false)
        XCTAssertEqual(at(), "e.mkv")
        m.select(m.flatIDs[7], extend: false, toggle: false)    // h, third column
        m.move(by: -4, extend: false)
        XCTAssertEqual(at(), "e.mkv")
        m.move(by: -4, extend: false)
        XCTAssertEqual(at(), "a.mkv")
        m.close()
    }

    func testAChangeInsideADiscsVideoFolderDoesNotListItAsASecondDisc() {
        let root = tempDir("disc")
        for name in ["Disc/VIDEO_TS/VIDEO_TS.IFO", "Disc/VIDEO_TS/VTS_01_1.VOB"] {
            let url = root.appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: Data([1]))
        }
        let folder = LibraryStore(directory: tempDir("support")).makeFolder(for: root)
        let listed = LibraryScanner.scan(folder)
        XCTAssertEqual(listed.map(\.name), ["Disc"])
        // What the watcher reports while a disc is copied in: the inner folder and the files in it.
        for changed in ["Disc/VIDEO_TS", "Disc/VIDEO_TS/VIDEO_TS.IFO"] {
            let after = LibraryScanner.apply(LibraryScanner.changes(for: [folder.path + "/" + changed], in: folder), to: listed)
            XCTAssertEqual(after.map(\.name), ["Disc"], changed)
        }
        // A disc whose list was taken before its VIDEO_TS.IFO arrived is found when it does.
        let late = LibraryScanner.apply(LibraryScanner.changes(for: [folder.path + "/Disc/VIDEO_TS/VIDEO_TS.IFO"], in: folder), to: [])
        XCTAssertEqual(late.map(\.name), ["Disc"])
        try? FileManager.default.removeItem(at: root.appendingPathComponent("Disc/VIDEO_TS"))
        XCTAssertEqual(LibraryScanner.apply(LibraryScanner.changes(for: [folder.path + "/Disc/VIDEO_TS"], in: folder), to: listed).map(\.name), [])
    }

    func testAFileThatChangedGetsItsPictureAgain() {
        func file(size: Int64, modified: Double) -> LibraryFile {
            LibraryFile(path: "/L/a.mp4", folderID: UUID(), relativeDirectory: "", name: "a.mp4", size: size, modified: Date(timeIntervalSince1970: modified), added: Date(timeIntervalSince1970: 0))
        }
        // The cell asks for its picture again only when this changes.
        XCTAssertNotEqual(LibraryCell.pictureID(file(size: 10, modified: 1)), LibraryCell.pictureID(file(size: 2000, modified: 2)))
        XCTAssertEqual(LibraryCell.pictureID(file(size: 10, modified: 1)), LibraryCell.pictureID(file(size: 10, modified: 1)))
    }
}

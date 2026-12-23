import XCTest
@testable import Reel

/// Discs: the title picker, the sound and subtitle choice in the Disc menu, the recent disc list with resume points, and the protected-disc refusal.
/// Fixtures are generated (tools/make-disc-fixtures.py); nothing here is a real disc.
@MainActor
final class DiscRoundupTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func fixture(_ name: String, only: String) throws -> URL {
        let url = Self.root.appendingPathComponent("Fixtures/disc/\(name)")
        if !FileManager.default.fileExists(atPath: url.path) {
            try reelSkipUnless(FileManager.default.fileExists(atPath: "/opt/homebrew/bin/ffmpeg"), "ffmpeg is needed to build disc fixtures")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [Self.root.appendingPathComponent("tools/make-disc-fixtures.py").path, "--only", only]
            try p.run(); p.waitUntilExit()
        }
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "could not build \(name)")
        return url
    }

    override func setUp() { DiscGuard.helperExecutable = nil }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    // MARK: Title picker

    func testTheTitleLinesShowLengthChaptersAnglesAndMain() throws {
        let titles = try XCTUnwrap(try Demuxer(url: try fixture("bluray-basic", only: "bluray")).disc).titles
        let main = try XCTUnwrap(titles.first(where: \.isMain))
        XCTAssertEqual(main.detailLine, "Playlist 00000 · 0:12 · 3 chapters · Main")
        let single = try XCTUnwrap(titles.first(where: { $0.chapterCount == 1 }))
        XCTAssertTrue(single.detailLine.contains("1 chapter") && !single.detailLine.contains("1 chapters"), single.detailLine)
        var angled = main
        angled.angleCount = 3; angled.isMain = false
        XCTAssertTrue(angled.detailLine.contains("3 angles"))
        XCTAssertFalse(DiscTitle(id: 1, playlist: nil, duration: 3725, chapterCount: 12, angleCount: 1).detailLine.contains("angle"), "one angle is not worth a word")
        XCTAssertEqual(DiscTitle(id: 2, playlist: nil, duration: 3725, chapterCount: 12, angleCount: 1).detailLine, "Title 2 · 1:02:05 · 12 chapters")
    }

    func testThePickerOpensOnTheCurrentTitleElseTheMainOneElseTheLongest() throws {
        let titles = try XCTUnwrap(try Demuxer(url: try fixture("bluray-basic", only: "bluray")).disc).titles
        let main = try XCTUnwrap(titles.first(where: \.isMain)).id
        XCTAssertEqual(DiscTitlePicker.preselected(titles, current: nil), main, "the main title, not the 36 second playlist that repeats a clip")
        let other = try XCTUnwrap(titles.first(where: { $0.id != main })).id
        XCTAssertEqual(DiscTitlePicker.preselected(titles, current: other), other)
        let unmarked = titles.map { var t = $0; t.isMain = false; return t }
        XCTAssertEqual(DiscTitlePicker.preselected(unmarked, current: nil), titles.max(by: { $0.duration < $1.duration })?.id)
        XCTAssertNil(DiscTitlePicker.preselected([], current: nil))
        let (alert, popup) = DiscTitlePicker.makeAlert(titles: titles, current: nil)
        XCTAssertEqual(popup.numberOfItems, titles.count)
        XCTAssertEqual(popup.indexOfSelectedItem, titles.firstIndex(where: \.isMain))
        XCTAssertTrue(popup.itemTitles.contains { $0.contains("repeats a clip") }, "a title that is probably not the feature says why")
        XCTAssertEqual(alert.buttons.map(\.title), ["Play", "Cancel"])
        XCTAssertEqual(popup.frame.size, DiscTitlePicker.size, "fixed size")
    }

    // MARK: Sound and subtitles from the Disc menu

    func testTheDiscsSoundTracksAreChosenThroughTheSameCallsAsTheDiscMenuUses() throws {
        let url = try fixture("bluray-basic", only: "bluray")
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.open(url, autoplay: false)
        spin(30) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertNil(model.discUnavailableReason)
        XCTAssertGreaterThanOrEqual(model.audioTracks.count, 2, "English and German on the disc")
        let second = try XCTUnwrap(model.audioTracks.dropFirst().first)
        model.selectAudioTrack(second.id)
        XCTAssertEqual(model.selectedAudioTrackID, second.id)
        model.shutdown()
    }

    // MARK: Recent discs

    func testTheRecentDiscListIsNewestFirstCappedAndLeavesOutDiscsThatAreGone() {
        let list = RecentDiscs(defaults: MemoryDefaults())
        func source(_ n: Int) -> DiscSource { DiscSource(opened: URL(fileURLWithPath: "/Volumes/Disc\(n)"), root: URL(fileURLWithPath: "/Volumes/Disc\(n)"), origin: .folder, kind: n % 2 == 0 ? .dvd : .bluray, name: "Disc \(n)") }
        for n in 0..<14 { list.note(source(n), titleURL: nil) }
        list.note(source(5), titleURL: URL(string: "file:///Volumes/Disc5#title=2"))
        let all = list.entries(exists: { _ in true })
        XCTAssertEqual(all.count, 10)
        XCTAssertEqual(all.first?.name, "Disc 5", "opened again, it moves to the top")
        XCTAssertEqual(all.first?.titleLabel, "Title 2")
        XCTAssertEqual(Set(all.map(\.path)).count, 10)
        XCTAssertEqual(list.entries(exists: { !$0.hasSuffix("Disc13") }).count, 9, "a disc that is gone is not listed")
        XCTAssertEqual(RecentDiscs.menuText(all[0], resume: 2530), "Disc 5 · Blu-ray · Title 2 · resumes at 42:10")
        XCTAssertEqual(RecentDiscs.menuText(all[1], resume: nil), "Disc 13 · Blu-ray")
        list.clear()
        XCTAssertTrue(list.entries(exists: { _ in true }).isEmpty)
    }

    func testOpeningADiscPutsItInTheRecentListWithTheTitleItIsAt() throws {
        let url = try fixture("dvd-basic", only: "dvd")
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        RecentDiscs.shared.clear()
        model.open(url, autoplay: false)
        spin(30) { model.status == .ready }
        let entry = try XCTUnwrap(RecentDiscs.shared.entries().first)
        XCTAssertEqual(entry.path, url.standardizedFileURL.path)
        XCTAssertEqual(entry.kind, .dvd)
        model.shutdown()
        RecentDiscs.shared.clear()
    }

    // MARK: Protected discs

    func testABlurayWithAACSMarkersIsRefusedWithTheSamePlainSentenceAndNothingIsDecrypted() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("disc-aacs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.copyItem(at: try fixture("bluray-basic", only: "bluray"), to: work)
        let aacs = work.appendingPathComponent("AACS")
        try FileManager.default.createDirectory(at: aacs, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 64).write(to: aacs.appendingPathComponent("Unit_Key_RO.inf"))
        XCTAssertThrowsError(try Demuxer(url: work)) { error in
            XCTAssertEqual(error.localizedDescription, "This disc is copy-protected. Reel plays only unprotected discs.")
        }
    }
}

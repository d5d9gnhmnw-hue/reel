import CFFmpeg
import XCTest
@testable import Reel

/// Audio CDs and Video CDs opened as albums, built from generated folders shaped like mounted discs. No real disc was used for any of this.
@MainActor
final class OpticalMediaTests: XCTestCase {
    private var scratch: URL!
    private static var aiffTrack: URL?

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-optical-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        OpticalTitles.shared.removeAll()
    }

    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    // MARK: Fixtures

    /// One short AIFF track from ffmpeg (made once per process).
    private func trackSource() throws -> URL {
        if let url = Self.aiffTrack, FileManager.default.fileExists(atPath: url.path) { return url }
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try Fixtures.make("cd-track.aiff", ["-map", "1:a", "-c:a", "pcm_s16be", "-ar", "44100", "-ac", "2", "-f", "aiff"], seconds: 1)
        Self.aiffTrack = url
        return url
    }

    /// A folder shaped like a mounted Audio CD: AIFF tracks named by `names`, and a `.TOC.plist` listing them (75 blocks a second).
    @discardableResult
    private func makeCD(_ names: [String], toc: Bool = true, tocNames: [Int: String] = [:]) throws -> URL {
        let folder = scratch.appendingPathComponent("Audio CD", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = try trackSource()
        for name in names { try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent(name)) }
        if toc {
            var tracks: [[String: Any]] = []
            for i in 0..<names.count {
                var t: [String: Any] = ["Point": i + 1, "Start Block": i * 225, "Data": false, "Channels": 2, "Session Number": 1]
                if let n = tocNames[i + 1] { t["Name"] = n }
                tracks.append(t)
            }
            let plist: [String: Any] = ["Sessions": [["First Track": 1, "Last Track": names.count, "Leadout Block": names.count * 225, "Session Number": 1, "Track Array": tracks]]]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: folder.appendingPathComponent(".TOC.plist"))
        }
        return folder
    }

    // MARK: Audio CD

    func testAnAudioCDOpensAsAnAlbumInTrackOrderWithNumericSorting() throws {
        // Written out of order and with a track 10: "10" must come after "9", not after "1".
        let names = (1...11).reversed().map { "\($0) Audio Track.aiff" }
        let folder = try makeCD(names)
        let disc = try XCTUnwrap(OpticalMedia.detect(folder))
        XCTAssertEqual(disc.kind, .audioCD)
        XCTAssertEqual(disc.tracks.map(\.number), Array(1...11))
        XCTAssertEqual(disc.tracks.map(\.url.lastPathComponent), (1...11).map { "\($0) Audio Track.aiff" })
        XCTAssertEqual(disc.tracks[3].title, "Track 4", "a disc that gives no titles shows numbered tracks")
        XCTAssertEqual(try XCTUnwrap(disc.tracks[0].seconds), 3.0, accuracy: 0.01, "225 blocks at 75 a second, from the table of contents")
        XCTAssertTrue(disc.titleSource.contains("numbered"))
    }

    func testTitlesComeFromTheTableOfContentsFirstThenFromFileNames() throws {
        let folder = try makeCD(["1 Audio Track.aiff", "2 Audio Track.aiff", "03 Third Song.aiff"], tocNames: [1: "Opening Theme", 2: "2 Audio Track"])
        let disc = try XCTUnwrap(OpticalMedia.detect(folder))
        XCTAssertEqual(disc.tracks.map(\.title), ["Opening Theme", "Track 2", "Third Song"])
        XCTAssertTrue(disc.titleSource.contains("table of contents"))
        let named = try makeCDNamed()
        XCTAssertEqual(named.tracks.map(\.title), ["First Light", "Second Wind"])
        XCTAssertTrue(named.titleSource.contains("file names"))
    }

    private func makeCDNamed() throws -> OpticalDisc {
        let other = scratch.appendingPathComponent("Named", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let source = try trackSource()
        for name in ["01 - First Light.aiff", "02 - Second Wind.aiff"] { try FileManager.default.copyItem(at: source, to: other.appendingPathComponent(name)) }
        try Data("<plist version=\"1.0\"><dict><key>Sessions</key><array><dict><key>Track Array</key><array><dict><key>Point</key><integer>1</integer></dict><dict><key>Point</key><integer>2</integer></dict></array></dict></array></dict></plist>".utf8)
            .write(to: other.appendingPathComponent(".TOC.plist"))
        return try XCTUnwrap(OpticalMedia.detect(other))
    }

    func testAFolderOfAIFFFilesIsNotAnAudioCDWithoutTheDiscsOwnMark() throws {
        let folder = try makeCD(["1 Song.aiff", "2 Song.aiff"], toc: false)
        XCTAssertNil(OpticalMedia.detect(folder), "an ordinary music folder keeps opening the ordinary way")
        let empty = scratch.appendingPathComponent("Empty CD", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try Data("<plist version=\"1.0\"><dict><key>Sessions</key><array><dict><key>Track Array</key><array><dict><key>Point</key><integer>1</integer></dict></array></dict></array></dict></plist>".utf8).write(to: empty.appendingPathComponent(".TOC.plist"))
        XCTAssertNil(OpticalMedia.detect(empty), "a table of contents with no tracks is not a disc")
    }

    func testHostileNamesLinksAndTablesOfContentsAreHarmless() throws {
        let folder = try makeCD(["1 Audio Track.aiff", "2 Audio Track.aiff", "3\u{202E}gnp.exe\n\u{0007}Evil Song.aiff"])
        // A link on a "disc" must never be offered as a track (it could point anywhere on this Mac).
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("4 Audio Track.aiff"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        let disc = try XCTUnwrap(OpticalMedia.detect(folder))
        XCTAssertEqual(disc.tracks.count, 3)
        XCTAssertFalse(disc.tracks.contains { $0.url.lastPathComponent.hasPrefix("4 ") })
        for t in disc.tracks {
            XCTAssertFalse(t.title.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0 == "\u{202E}" }, "no control or reordering characters in a title: \(t.title.debugDescription)")
            XCTAssertLessThanOrEqual(t.title.count, 120)
        }
        // A table of contents that is garbage, huge or typed wrongly gives nothing, and no crash.
        let toc = folder.appendingPathComponent(".TOC.plist")
        for junk in [Data(count: 100), Data("not a plist".utf8), Data(repeating: 0x62, count: 3_000_000),
                     Data("<plist version=\"1.0\"><dict><key>Sessions</key><string>x</string></dict></plist>".utf8),
                     Data("<plist version=\"1.0\"><dict><key>Sessions</key><array><integer>1</integer></array></dict></plist>".utf8),
                     Data("<plist version=\"1.0\"><dict><key>Sessions</key><array><dict><key>Track Array</key><array><dict><key>Point</key><integer>-5</integer><key>Start Block</key><integer>-9</integer></dict><dict><key>Point</key><integer>9999999999</integer></dict></array></dict></array></dict></plist>".utf8)] {
            try junk.write(to: toc)
            XCTAssertNil(AudioCD.parseTOC(toc))
        }
        // Too many files: a CD has at most 99 tracks.
        let many = scratch.appendingPathComponent("Many", isDirectory: true)
        try FileManager.default.createDirectory(at: many, withIntermediateDirectories: true)
        let source = try trackSource()
        for i in 1...130 { try FileManager.default.linkItem(at: source, to: many.appendingPathComponent("\(i) Audio Track.aiff")) }
        try FileManager.default.copyItem(at: folder.appendingPathComponent("1 Audio Track.aiff"), to: many.appendingPathComponent("x.aiff"))
        try Data("<plist version=\"1.0\"><dict><key>Sessions</key><array><dict><key>Track Array</key><array><dict><key>Point</key><integer>1</integer></dict></array></dict></array></dict></plist>".utf8).write(to: many.appendingPathComponent(".TOC.plist"))
        XCTAssertEqual(try XCTUnwrap(OpticalMedia.detect(many)).tracks.count, 99)
    }

    func testTheAlbumPlaysTrackByTrackWithTheDiscsTitles() throws {
        let folder = try makeCD(["1 Audio Track.aiff", "2 Audio Track.aiff", "03 Third Song.aiff"], tocNames: [1: "Opening Theme"])
        let disc = try XCTUnwrap(OpticalMedia.detect(folder))
        OpticalTitles.shared.set(disc)
        OpticalDiscs.shared.note(disc)
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(disc.tracks[0].url, playlist: .explicit(disc.tracks.map(\.url)))
        func spin(_ s: Double, until: () -> Bool = { false }) { let end = Date().addingTimeInterval(s); while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
        spin(20) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.title, "Opening Theme")
        XCTAssertEqual(model.opticalDisc?.tracks.count, 3)
        XCTAssertEqual(model.opticalTrackNumber, 1)
        XCTAssertEqual(PlaylistRow.title(for: disc.tracks[2].url), "Third Song")
        XCTAssertTrue(model.opticalStatisticsRows.first?.value.contains("Audio CD · track 1 of 3") == true)
        model.openNext()
        spin(20) { model.opticalTrackNumber == 2 && model.status == .ready }
        XCTAssertEqual(model.opticalTrackNumber, 2)
        XCTAssertEqual(model.title, "Track 2")
        model.playOpticalTrack(disc.tracks[2])
        spin(20) { model.opticalTrackNumber == 3 && model.status == .ready }
        XCTAssertEqual(model.title, "Third Song")
        model.shutdown()
    }

    func testMenuLineShowsNumberTitleAndLength() {
        let track = OpticalDisc.Track(number: 4, title: "Four", url: URL(fileURLWithPath: "/x"), seconds: 125)
        XCTAssertEqual(OpticalTracksMenu.line(track), "4. Four · 2:05")
    }
}

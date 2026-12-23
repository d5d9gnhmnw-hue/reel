import XCTest
@testable import Reel

/// Lane L (Media Info, Edit Details, the log, the Library) with lane P (closed captions and broadcast subtitles) and lanes G and N.
final class IntegrationLPTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
    }

    private func report(_ name: String) throws -> String {
        let url = fixture(name)
        let info = try MediaProbe.probe(url)
        return MediaInfoText.make(info: info, details: MediaDetails.load(url, captions: true), engine: nil, decoding: nil, hardware: nil, speed: nil)
    }

    func testMediaInfoListsTheClosedCaptionChannelsTheSubtitlesMenuNames() throws {
        let text = try report("cc-h264.ts")
        XCTAssertTrue(text.contains("Subtitles · Closed Captions (CC1)"), text)
        XCTAssertTrue(text.contains("Subtitles menu: Closed Captions (CC1)"), text)
        XCTAssertTrue(text.contains("CEA-608 closed captions"), text)
        // The names are the engine's own, not a second spelling.
        XCTAssertEqual(CaptionChannel.cc1.menuTitle, "Closed Captions (CC1)")
        XCTAssertFalse(try report("pattern-h264-aac.mkv").contains("Closed Captions"), "a file without captions lists none")
        XCTAssertTrue(try report("cc-none.ts").contains("Subtitles · Closed Captions (CC1)"), "the menu lists CC1 for a stream that only pads field 1, and so does Media Info")
        let details = try XCTUnwrap(MediaDetails.load(fixture("cc-h264.ts")))
        XCTAssertEqual(details.captionTitles, [], "the plain load (Edit Details, Library) does not read the video for captions")
    }

    /// Lane Q decodes Teletext itself: the stream is a normal, selectable subtitle stream in the menu and in Media Info.
    func testMediaInfoNamesATeletextStreamLikeTheMenuAndItIsAvailable() throws {
        let url = fixture("cc-teletext.ts")
        let info = try MediaProbe.probe(url)
        let stream = try XCTUnwrap(info.subtitleStreams.first)
        XCTAssertNil(stream.subtitleUnavailableReason)
        XCTAssertFalse(stream.subtitleMenuTitle.hasSuffix(" · not supported"), stream.subtitleMenuTitle)
        let text = try report("cc-teletext.ts")
        XCTAssertTrue(text.contains("Subtitles menu: \(stream.subtitleMenuTitle)"), text)
        XCTAssertFalse(text.contains("Unavailable:"), text)
    }

    // MARK: Lane G's damage tolerance with lane P's caption reader

    /// An Annex B H.264 SEI NAL unit with an ATSC caption message: `pairs` triplets present, the header announcing `announced`.
    private func captionPacket(pairs: Int, announced: Int, cutAt: Int? = nil) -> [UInt8] {
        var payload: [UInt8] = [0xB5, 0x00, 0x31, 0x47, 0x41, 0x39, 0x34, 0x03, 0x40 | UInt8(announced), 0xFF]
        for k in 0..<pairs { payload += [0xFC, UInt8(0x41 + k), UInt8(0x42 + k)] }
        var bytes: [UInt8] = [0, 0, 0, 1, 0x06, 0x04, UInt8(payload.count)] + payload + [0x80]
        bytes += [0, 0, 1, 0x65, 0x88, 0x84]                                  // the start of a slice
        if let cutAt { bytes = Array(bytes.prefix(cutAt)) }
        return bytes
    }

    private func read(_ bytes: [UInt8]) -> (triplets: Int, malformed: Int) {
        var out: [UInt8] = []
        let tally = CaptionDamageTally()
        let added = bytes.withUnsafeBufferPointer { CaptionBitstream.appendTriplets(from: $0, carrier: .h264(nalLengthSize: nil), to: &out, damage: tally) }
        return (added, tally.malformed)
    }

    func testCaptionDataThatIsCutOrOverAnnouncedIsCountedNotThrown() {
        XCTAssertEqual(read(captionPacket(pairs: 2, announced: 2)).malformed, 0, "a sound packet counts nothing")
        XCTAssertEqual(read(captionPacket(pairs: 2, announced: 2)).triplets, 2)
        let over = read(captionPacket(pairs: 2, announced: 31))
        XCTAssertEqual(over.triplets, 2, "what is there is kept")
        XCTAssertEqual(over.malformed, 1, "announcing 31 pairs in a packet that holds two is damage")
        let cut = read(captionPacket(pairs: 5, announced: 5, cutAt: 14))
        XCTAssertGreaterThanOrEqual(cut.malformed, 1, "a message cut inside its payload is damage")
        // Every cut length of a good packet and every single flipped byte: no crash, no unbounded count.
        let good = captionPacket(pairs: 4, announced: 4)
        for length in 0...good.count { XCTAssertLessThanOrEqual(read(Array(good.prefix(length))).malformed, 2) }
        for index in 0..<good.count { var bytes = good; bytes[index] ^= 0xFF; XCTAssertLessThanOrEqual(read(bytes).malformed, 2) }
    }

    func testDamagedCaptionPacketsAreSummarizedAndLoggedLikeOtherDamage() {
        let store = LogStore(capacity: 50)
        let damage = DamageCounter(log: store, gate: DamageLogGate())
        damage.addVideo(2)
        damage.addCaptions()
        damage.addCaptions(4)
        XCTAssertEqual(damage.summary, "2 damaged pictures, 5 damaged caption packets skipped")
        XCTAssertEqual(damage.total, 7)
        let lines = store.snapshot().map(\.message)
        XCTAssertTrue(lines.contains("Skipped damaged closed-caption data (1 so far)"), "\(lines)")
    }

    /// The caption fixtures put through the same kind of damage lane G's corpus uses: cut files, flipped bytes, and caption payloads overwritten.
    func testCaptionFixturesWithDamagedCaptionDataAreReadToTheEndAndCounted() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-lp-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        var generator = SystemRandomNumberGenerator()
        var anyCounted = false
        for name in ["cc-h264.ts", "cc-mpeg2.ts", "cc-hevc.mp4", "cc-h264.mp4", "cc-rollup.ts"] {
            let original = try Data(contentsOf: fixture(name))
            var variants: [(String, Data)] = [("cut-30", original.prefix(original.count * 3 / 10)), ("cut-70", original.prefix(original.count * 7 / 10))]
            var randomized = original, huge = original, flipped = original
            var search = randomized.startIndex
            while let found = randomized.range(of: Data("GA94".utf8), in: search..<randomized.endIndex) {
                for k in 0..<24 where found.upperBound + 1 + k < randomized.endIndex { randomized[found.upperBound + 1 + k] = UInt8.random(in: 0...255, using: &generator) }
                if found.upperBound + 1 < huge.endIndex { huge[found.upperBound + 1] = 0xFF }
                search = found.upperBound
            }
            for _ in 0..<200 { flipped[Int.random(in: (original.count * 3 / 10)..<(original.count * 9 / 10), using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
            variants += [("random", randomized), ("huge-count", huge), ("flipped", flipped)]
            for (label, data) in variants {
                let url = folder.appendingPathComponent("\(label)-\(name)")
                try data.write(to: url)
                let started = Date()
                // Opening may be refused (a cut file without its index); reading must never crash or hang, and a result must be sane.
                if let result = try? CaptionReader.read(url: url, field: 0) {
                    // Damage can make the parser merge many pictures into one packet; one packet never yields more than the unit limit of notices.
                    XCTAssertLessThanOrEqual(result.statistics.malformed, result.statistics.packets * CaptionBitstream.maximumNALUnits, "\(label)-\(name)")
                    if label == "huge-count" { anyCounted = anyCounted || result.statistics.malformed > 0 }
                }
                XCTAssertLessThan(Date().timeIntervalSince(started), 20, "\(label)-\(name) took too long")
            }
        }
        XCTAssertTrue(anyCounted, "caption data announcing 31 pairs in small packets is counted as damage")
    }

    /// Reading the captions must not move the decoder: with CC1 chosen, a hardware-decodable caption fixture is still decoded by VideoToolbox,
    /// with the pictures in the decoder's own buffers. (Needs the screen unlocked and a hardware decoder; a Mac without one skips.)
    func testChoosingClosedCaptionsKeepsHardwareDecodeAndZeroCopy() throws {
        for name in ["cc-h264.ts", "cc-rollup.ts"] {   // MPEG-TS plays on the extended engine, which is the one that reads the captions
            let (status, output) = try IntegrationLNTests.runReel(["--hardware-one", fixture(name).path, "--seconds", "4", "--label", name], timeout: 90)
            let line = try XCTUnwrap(output.split(separator: "\n").last { $0.hasPrefix("HARDWARE ") }, output)
            XCTAssertEqual(status, 0)
            guard line.contains("probe=hardware") else { throw reelSkip("this Mac has no hardware decoder for \(name)") }
            XCTAssertTrue(line.contains("captions=\"Closed Captions (CC1)\""), "the captions were chosen: \(line)")
            XCTAssertTrue(line.contains("path=\"VideoToolbox (hardware)\""), "\(name): \(line)")
            XCTAssertTrue(line.contains("zerocopy=yes"), "\(name): \(line)")
        }
    }

    // MARK: Lane N's shortcut editor with lane P's caption tracks

    /// Caption choices come and go with the open video: they are menu items only, never rows of the editor (a shortcut for "CC1" would
    /// mean nothing on the next file). A Teletext stream that is switched off is the same.
    @MainActor
    func testCaptionChoicesAreMenuItemsOnlyAndNeverRowsOfTheShortcutEditor() throws {
        final class Target: NSObject { @objc func run(_ sender: Any?) {} }
        let target = Target()
        let menu = NSMenu(title: "Main")
        let subtitles = NSMenu(title: "Subtitles")
        for title in ["Off", "Closed Captions (CC1)", "Closed Captions (CC3)", "Teletext 888", "Next Subtitle Track"] {
            let item = NSMenuItem(title: title, action: #selector(Target.run(_:)), keyEquivalent: title == "Next Subtitle Track" ? "s" : "")
            item.target = target
            subtitles.addItem(item)
        }
        let top = NSMenuItem(title: "Subtitles", action: nil, keyEquivalent: "")
        top.submenu = subtitles
        menu.addItem(top)
        let dynamic: Set<String> = ["Off", "Closed Captions (CC1)", "Closed Captions (CC3)", "Teletext 888"]
        let rows = ShortcutEditing.build(menu: menu, store: ShortcutOverrides(defaults: MemoryDefaults()), dynamicTitles: dynamic)
        XCTAssertEqual(rows.filter { $0.scope == "menu" }.map(\.action), ["Next Subtitle Track"], "only the fixed command is editable")
        // And the live menu list takes its dynamic titles from the model's own track list, which includes the captions.
        let source = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Shortcuts/ShortcutEditing.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("model.subtitleTracks.map(\\.title)"), "dynamicMenuTitles must keep using the model's subtitle track list (captions included)")
    }
}

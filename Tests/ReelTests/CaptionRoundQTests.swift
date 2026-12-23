import CFFmpeg
import XCTest
@testable import Reel

/// Lane Q: CEA-708 services, the other 608 channels, XDS, the DVD / SCTE 20 / AV1 / VVC carriers, caption export, keeping captions in converted files,
/// the caption style and Reel's own Teletext decoder. Fixtures come from tools/make-caption-fixtures-708.py and tools/make-teletext-fixture.py.
@MainActor
final class CaptionRoundQTests: CaptionCase {
    // MARK: Helpers

    /// A DTVCC packet as cc_data triplets: the header byte (sequence, size code) and the service blocks, two bytes per triplet.
    static func dtvcc(_ blocks: [(Int, [UInt8])], sequence: Int = 0) -> [UInt8] {
        var body: [UInt8] = []
        for (service, bytes) in blocks { body += [UInt8(service << 5 | bytes.count)] + bytes }
        if (1 + body.count) % 2 == 1 { body.append(0) }
        let size = (1 + body.count) / 2
        let packet = [UInt8(sequence << 6 | (size & 63))] + body
        var out: [UInt8] = []
        for i in stride(from: 0, to: packet.count, by: 2) {
            out += [i == 0 ? 0xFF : 0xFE, packet[i], i + 1 < packet.count ? packet[i + 1] : 0]
        }
        return out
    }

    static func text(_ s: String) -> [UInt8] { Array(s.utf8) }
    static let defineHidden: [UInt8] = [0x98, 0x18, 0xDA, 0x32, 0x71, 0x1F, 0x09, 0x80]       // DF0: hidden window, row/column anchored; CW0
    static func defineRollUp(_ window: Int = 1) -> [UInt8] { [0x98 + UInt8(window), 0x38, 0xDA, 0x32, 0x72, 0x1F, 0x21, 0x80 + UInt8(window)] }   // visible, style 4 (roll-up)

    func run(_ decoder: CaptionTripletDecoder, _ steps: [(Double, [UInt8])], finishAt: Double? = nil) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        for (time, triplets) in steps { cues += decoder.decode(triplets: triplets, at: time) }
        if let finishAt { cues += decoder.finish(at: finishAt) }
        return cues
    }

    func texts(_ cues: [SubtitleCue]) -> [String] { cues.filter { !$0.isClear }.compactMap(\.text) }

    func read(_ name: String, _ channel: CaptionChannel, own608: Bool = false) throws -> [SubtitleCue] {
        try CaptionReader.read(url: fixture(name), channel: channel, forceOwn608: own608).cues
    }

    func expectJSON(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture(name))) as? [String: Any])
    }

    // MARK: CEA-708: windows, pens, characters

    func testPopOnWindowShowsWhenDisplayedAndHidesWhenHidden() {
        let decoder = Cea708Decoder(service: 1, latencyMilliseconds: 0)
        let cues = run(decoder, [
            (1.0, Self.dtvcc([(1, Self.defineHidden + Self.text("HI THERE"))], sequence: 0)),
            (2.0, Self.dtvcc([(1, [0x89, 0x01])], sequence: 1)),                    // DSW window 0
            (4.0, Self.dtvcc([(1, [0x8A, 0x01])], sequence: 2)),                    // HDW
        ])
        XCTAssertEqual(texts(cues), ["HI THERE"])
        XCTAssertEqual(cues.first { !$0.isClear }?.start ?? -1, 2.0, accuracy: 0.001, "shown when DSW arrived, not when the text was typed")
        XCTAssertTrue(cues.contains { $0.isClear && abs($0.start - 4.0) < 0.001 })
    }

    func testRollUpWindowScrollsAndKeepsThreeRows() {
        let decoder = Cea708Decoder(service: 1, latencyMilliseconds: 0)
        let cues = run(decoder, [
            (1.0, Self.dtvcc([(1, Self.defineRollUp() + Self.text("ONE"))], sequence: 0)),
            (2.0, Self.dtvcc([(1, [0x0D] + Self.text("TWO"))], sequence: 1)),
            (3.0, Self.dtvcc([(1, [0x0D] + Self.text("THREE"))], sequence: 2)),
            (4.0, Self.dtvcc([(1, [0x0D] + Self.text("FOUR"))], sequence: 3)),
        ], finishAt: 5)
        XCTAssertEqual(texts(cues).last, "TWO\nTHREE\nFOUR", "a three-row roll-up window drops the oldest line")
        XCTAssertTrue(texts(cues).contains("ONE\nTWO"))
    }

    func testSpecialCharactersFromTheExtendedSets() {
        let decoder = Cea708Decoder(service: 1, latencyMilliseconds: 0)
        // G2: 0x33 and 0x34 are curly double quotes, 0x25 is an ellipsis; G0 0x7F is the music note; G1 0xE9 is e-acute.
        let bytes = Self.defineRollUp() + [0x10, 0x33] + Self.text("A") + [0x10, 0x34, 0x10, 0x25, 0x7F, 0xE9]
        let cues = run(decoder, [(1.0, Self.dtvcc([(1, bytes)]))], finishAt: 3)
        XCTAssertEqual(texts(cues).last, "\u{201C}A\u{201D}\u{2026}\u{266A}\u{E9}")
    }

    func testPenColorItalicAndUnderlineBecomeRuns() throws {
        let decoder = Cea708Decoder(service: 1, latencyMilliseconds: 0)
        let bytes = Self.defineRollUp() + [0x91, 0x30, 0x00, 0x00, 0x90, 0x01, 0xC0] + Self.text("RED") + [0x90, 0x01, 0x00, 0x91, 0x3F, 0x00, 0x00] + Self.text(" PLAIN")
        let cues = run(decoder, [(1.0, Self.dtvcc([(1, bytes)]))], finishAt: 3)
        let cue = try XCTUnwrap(cues.last { !$0.isClear })
        XCTAssertEqual(cue.text, "RED PLAIN")
        let runs = try XCTUnwrap(cue.runs)
        XCTAssertEqual(runs.first?.text, "RED")
        XCTAssertEqual(runs.first?.color, .red)
        XCTAssertTrue(runs.first?.italic == true && runs.first?.underline == true)
        XCTAssertTrue(runs.last?.isPlain == true, "\(runs)")
    }

    func testDelayHoldsLaterCommandsAndCancelDelayReleasesThem() {
        // Window 0 is visible and rolls up; "B" is sent behind a one second delay.
        let delayed = Cea708Decoder(service: 1, latencyMilliseconds: 0)
        let a = run(delayed, [
            (1.0, Self.dtvcc([(1, Self.defineRollUp() + Self.text("A") + [0x8D, 10] + Self.text("B"))], sequence: 0)),
            (1.4, []), (1.9, []), (2.2, []),
        ], finishAt: 3)
        _ = a
        var shown: [(Double, String)] = []
        let probe = Cea708Decoder(service: 1, latencyMilliseconds: 0)
        for (t, trip) in [(1.0, Self.dtvcc([(1, Self.defineRollUp() + Self.text("A") + [0x8D, 10] + Self.text("B"))])), (1.5, []), (2.2, [])] {
            for cue in probe.decode(triplets: trip, at: t) where !cue.isClear { shown.append((t, cue.text ?? "")) }
        }
        XCTAssertTrue(shown.contains { $0.1 == "A" }, "\(shown)")
        let b = shown.first { $0.1 == "AB" }
        XCTAssertNotNil(b, "B appears after the delay: \(shown)")
        XCTAssertGreaterThanOrEqual(b?.0 ?? 0, 2.0, "not before the delay is over: \(shown)")
        // DLC cancels a delay.
        let cancelled = Cea708Decoder(service: 1, latencyMilliseconds: 0)
        var early: [String] = []
        for (t, trip) in [(1.0, Self.dtvcc([(1, Self.defineRollUp() + Self.text("A") + [0x8D, 50] + Self.text("B"))])), (1.2, Self.dtvcc([(1, [0x8E])], sequence: 1))] {
            early += texts(cancelled.decode(triplets: trip, at: t))
        }
        XCTAssertEqual(early.last, "AB", "a cancelled delay lets the held text through at once: \(early)")
    }

    func testDamagedPacketsAreCountedAndTheNextOneStillShows() {
        let decoder = Cea708Decoder(service: 1, latencyMilliseconds: 0)
        // A packet that announces 6 triplets and ends after one; one block that claims more bytes than the packet holds; a packet out of sequence.
        let truncated: [UInt8] = [0xFF, 0x06 | 0x00, 0x21]
        let longBlock = Self.dtvcc([(1, [0x01])], sequence: 3).prefix(3).map { $0 }
        _ = longBlock
        var cues: [SubtitleCue] = []
        cues += decoder.decode(triplets: truncated, at: 1.0)
        cues += decoder.decode(triplets: [0xFF, 0x41, 0x3F] + [0xFE, 0x01, 0x02], at: 1.1)                  // block header claims 31 bytes
        cues += decoder.decode(triplets: Self.dtvcc([(1, Self.defineRollUp() + Self.text("OK"))], sequence: 2), at: 2.0)     // sequence jumps
        cues += decoder.finish(at: 4)
        XCTAssertEqual(texts(cues).last, "OK")
        XCTAssertGreaterThanOrEqual(decoder.takeDamage(), 2)
        XCTAssertEqual(decoder.takeDamage(), 0, "damage is handed out once")
    }

    func testADelayDoesNotSurviveASeek() {
        let decoder = Cea708Decoder(service: 1, latencyMilliseconds: 0)
        _ = decoder.decode(triplets: Self.dtvcc([(1, Self.defineRollUp() + [0x8D, 250] + Self.text("HELD"))]), at: 1.0)         // a 25 s delay
        decoder.flush()
        let cues = run(decoder, [(30.0, Self.dtvcc([(1, Self.defineRollUp() + Self.text("NOW"))]))], finishAt: 31)
        XCTAssertEqual(texts(cues), ["NOW"], "the delay of the old position must not hold the new one back")
    }

    func testMediaInfoListsEveryServiceWithItsLanguage() throws {
        let details = try XCTUnwrap(MediaDetails.load(fixture("cc-708.ts"), captions: true))
        XCTAssertEqual(details.captionTitles, ["Closed Captions (Service 1, English)", "Closed Captions (Service 2, Spanish)", "Closed Captions (Service 3, French)", "Closed Captions (CC1)"])
    }

    func testTwoServicesInOnePacketStaySeparate() {
        let s1 = Cea708Decoder(service: 1, latencyMilliseconds: 0), s2 = Cea708Decoder(service: 2, latencyMilliseconds: 0)
        let packet = Self.dtvcc([(1, Self.defineRollUp() + Self.text("ENGLISH")), (2, Self.defineRollUp() + Self.text("ESPANOL"))])
        XCTAssertEqual(texts(run(s1, [(1.0, packet)], finishAt: 2)).last, "ENGLISH")
        XCTAssertEqual(texts(run(s2, [(1.0, packet)], finishAt: 2)).last, "ESPANOL")
    }

    func testSeekFlushDropsAHalfReceivedPacketAndTheWindows() {
        let decoder = Cea708Decoder(service: 1, latencyMilliseconds: 0)
        let first = Array(Self.dtvcc([(1, Self.defineRollUp() + Self.text("BEFORE THE SEEK"))]).prefix(6))     // two triplets of a longer packet
        _ = decoder.decode(triplets: first, at: 1.0)
        decoder.flush()
        let cues = run(decoder, [(9.0, Self.dtvcc([(1, Self.defineRollUp() + Self.text("AFTER"))]))], finishAt: 10)
        XCTAssertEqual(texts(cues), ["AFTER"])
    }

    /// Bug Q3: the service kept its clock across a flush, so after a seek back every cue got the old, later time (found by the seek storm test below).
    func testCuesAfterASeekBackKeepTheirOwnTimes() {
        let decoder = Cea708Decoder(service: 1, latencyMilliseconds: 0)
        _ = run(decoder, [(9.0, Self.dtvcc([(1, Self.defineRollUp() + Self.text("LATE"))]))], finishAt: 10)
        decoder.flush()
        let cues = run(decoder, [(1.0, Self.dtvcc([(1, Self.defineRollUp() + Self.text("EARLY"))]))], finishAt: 2)
        XCTAssertEqual(cues.first { !$0.isClear }?.start ?? -1, 1.0, accuracy: 0.001)
    }

    func testOwn608DecoderAlsoRestartsItsClockAfterAFlush() throws {
        let decoder = Cea608Decoder(field: 0, channel: 1, text: true, latencyMilliseconds: 200)
        func pairs(_ s: String) -> [UInt8] { var out: [UInt8] = []; for c in Array(s.utf8) { out += [0xFC, CaptionCase.parity(c), 0x80] }; return out }
        _ = decoder.decode(triplets: [0xFC, CaptionCase.parity(0x14), CaptionCase.parity(0x2A)], at: 20.0)
        _ = decoder.decode(triplets: pairs("LATER"), at: 20.1)
        decoder.flush()
        _ = decoder.decode(triplets: [0xFC, CaptionCase.parity(0x14), CaptionCase.parity(0x2A)], at: 1.0)
        let cues = decoder.decode(triplets: pairs("EARLY"), at: 1.1) + decoder.finish(at: 3.0)
        XCTAssertEqual(texts(cues).last, "EARLY", "text shows at once after a seek back, not after the old clock catches up")
    }

    // MARK: 608 channels and XDS

    func testCC2CC4AndTextChannelsFromTheFixture() throws {
        let cc2 = try read("cc-608-more.ts", .cc(2))
        XCTAssertEqual(texts(cc2), ["SEGUNDO CANAL"])
        XCTAssertEqual(texts(try read("cc-608-more.ts", .cc(3))), ["THIRD CHANNEL"])
        XCTAssertEqual(texts(try read("cc-608-more.ts", .cc(4))), ["FOURTH CHANNEL"])
        let t1 = texts(try read("cc-608-more.ts", .text(1)))
        XCTAssertTrue(t1.contains("TEXT SERVICE LINE ONE\nLINE TWO OF TEXT"), "\(t1)")
    }

    /// Bug Q1: FFmpeg's decoder ignores the channel bit, so CC2 text came out as CC1.
    func testCC2DoesNotLeakIntoCC1() throws {
        XCTAssertEqual(texts(try read("cc-608-more.ts", .cc(1))), ["HELLO POP ON\nSECOND LINE", "AFTER A GAP"])
    }

    func testOwnDecoderAgreesWithFFmpegsOnCC1() throws {
        for name in ["cc-h264.ts", "cc-rollup.ts", "cc-mpeg2.ts"] {
            let ffmpeg = try read(name, .cc(1)).filter { !$0.isClear }
            let own = try read(name, .cc(1), own608: true).filter { !$0.isClear }
            if name == "cc-rollup.ts" {
                // Roll-up shows lines a few letters at a time and the two decoders cut the typing at different letters; the finished lines must agree, and
                // ours also shows the last scroll (the oldest line leaving).
                let ownTexts = Set(own.compactMap(\.text))
                for finished in ["ROLL ONE", "ROLL ONE\nROLL TWO", "ROLL ONE\nROLL TWO\nROLL THREE"] { XCTAssertTrue(ownTexts.contains(finished), "\(finished) in \(ownTexts)") }
                continue
            }
            XCTAssertEqual(own.compactMap(\.text), ffmpeg.compactMap(\.text), name)
            for (a, b) in zip(own, ffmpeg) { XCTAssertEqual(a.start, b.start, accuracy: 0.12, name) }
        }
    }

    func testXDSNeverBreaksCaptionsAndNeverListsAChannel() throws {
        // CC3 captions sit between XDS packets on field 2 in cc-608-more.ts and arrive whole.
        XCTAssertEqual(texts(try read("cc-608-more.ts", .cc(3))), ["THIRD CHANNEL"])
        var filter = XDSFilter()
        // A packet: start, type, data, end; a caption control code in the middle interrupts it.
        XCTAssertTrue(filter.consumes(0x01, 0x03)); XCTAssertTrue(filter.consumes(0x41, 0x42))
        XCTAssertFalse(filter.consumes(0x14, 0x2C), "a caption control code is a caption, not XDS")
        XCTAssertFalse(filter.consumes(0x41, 0x42), "after the interruption text is text again")
    }

    /// Bug Q2: the start-up scan read pairs in decode order, so an XDS packet leaked through a B-frame stream as field 2 data and listed CC3.
    func testXDSAloneNeverListsCC3EvenWithBFrames() throws {
        let presence = try XCTUnwrap(CaptionDetector.scan(url: fixture("cc-xds-only.ts")))
        XCTAssertEqual(presence.channels, [.cc(1)])
    }

    func testChannelsAreListedInMenuOrderAndOnlyWhenTheyCarryData() throws {
        XCTAssertEqual(try XCTUnwrap(CaptionDetector.scan(url: fixture("cc-608-more.ts"))).channels, [.cc(1), .cc(2), .cc(3), .cc(4), .text(1)])
        XCTAssertEqual(try XCTUnwrap(CaptionDetector.scan(url: fixture("cc-708.ts"))).channels, [.service(1), .service(2), .service(3), .cc(1)])
        XCTAssertEqual(try XCTUnwrap(CaptionDetector.scan(url: fixture("cc-h264.ts"))).channels, [.cc(1)])
    }

    func testChannelIdsRoundTripAndStartWithCC() {
        for channel in [CaptionChannel.cc(1), .cc(4), .text(2), .service(1), .service(6)] {
            XCTAssertTrue(channel.id.hasPrefix("cc:"))
            XCTAssertEqual(CaptionChannel(id: channel.id), channel)
        }
        XCTAssertNil(CaptionChannel(id: "cc:9")); XCTAssertNil(CaptionChannel(id: "s:2")); XCTAssertNil(CaptionChannel(id: "cc:t7"))
        XCTAssertEqual(CaptionChannel.cc(1).menuTitle, "Closed Captions (CC1)")
        XCTAssertEqual(CaptionChannel.service(1).menuTitle(language: "eng"), "Closed Captions (Service 1, English)")
        XCTAssertEqual(CaptionChannel.text(1).menuTitle, "Caption Text (T1)")
    }

    // MARK: Services in a real stream

    func testServicesFromTheFixtureMatchTheScript() throws {
        let expected = try expectJSON("cc-708-expected.json")
        let services = try XCTUnwrap(expected["services"] as? [String: Any])
        let fps = try XCTUnwrap(expected["fps"] as? Double)
        let first = try firstPictureTime("cc-708.ts")
        func time(_ frame: Int) -> Double { first + Double(frame) / fps }
        let s1 = try XCTUnwrap(services["1"] as? [String: Any])
        let popOn = try XCTUnwrap(s1["popOn"] as? [[String: Any]])
        let cues = try read("cc-708.ts", .service(1))
        let shown = cues.filter { !$0.isClear }
        XCTAssertEqual(shown.count, 7, "\(texts(cues))")
        for (i, item) in popOn.enumerated() {
            XCTAssertEqual(shown[i].text, item["text"] as? String)
            // The fixture's packer spreads a command over several pictures: shown within about 0.4 s after the picture that finished its last byte.
            XCTAssertEqual(shown[i].start, time(item["showFrame"] as! Int), accuracy: 0.4, "pop-on \(i)")
            XCTAssertEqual(shown[i].end, time(item["hideFrame"] as! Int), accuracy: 0.4, "pop-on \(i) end")
        }
        XCTAssertEqual(shown.dropFirst(2).prefix(3).compactMap(\.text), ["ROLL ONE", "ROLL ONE\nROLL TWO", "ROLL ONE\nROLL TWO\nROLL THREE"])
        XCTAssertEqual(shown[5].text, "RED ITALIC AND PLAIN")
        XCTAssertEqual(shown[5].runs?.first?.color, .red)
        XCTAssertEqual(shown[5].runs?.first?.italic, true)
        XCTAssertEqual(shown[6].text, "CAF\u{E9} \u{201C}QUOTE\u{201D} \u{266A}")
        XCTAssertEqual(texts(try read("cc-708.ts", .service(2))), ["HOLA SERVICIO DOS"])
        let french = try read("cc-708.ts", .service(3)).filter { !$0.isClear }
        XCTAssertEqual(french.compactMap(\.text), ["AVANT LE DELAI", "APRES LE DELAI"])
        XCTAssertGreaterThan(french[1].start - french[0].start, 0.8, "the one second delay held the second text back")
    }

    func testServiceOneAndCC1CarryTheirOwnTextInTheSameStream() throws {
        XCTAssertEqual(texts(try read("cc-708.ts", .cc(1))), ["HELLO POP ON\nSECOND LINE", "AFTER A GAP"])
        XCTAssertEqual(texts(try read("cc-708.ts", .service(1))).first, "HELLO 708 POP ON\nSECOND LINE")
    }

    func testServiceLanguagesComeFromTheProgramMap() throws {
        XCTAssertEqual(CaptionDescriptors.serviceLanguages(url: fixture("cc-708.ts")), [1: "eng", 2: "spa", 3: "fra"])
        XCTAssertEqual(CaptionDescriptors.serviceLanguages(url: fixture("cc-h264.ts")), [:])
        XCTAssertEqual(CaptionDescriptors.serviceLanguages(url: fixture("cc-av1.mkv")), [:], "only transport streams have the descriptor")
        var presence = try XCTUnwrap(CaptionDetector.scan(url: fixture("cc-708.ts")))
        presence.serviceLanguages = CaptionDescriptors.serviceLanguages(url: fixture("cc-708.ts"))
        let engineCaptions = EngineCaptions()
        _ = engineCaptions
        XCTAssertEqual(CaptionChannel.service(2).menuTitle(language: presence.serviceLanguages[2]), "Closed Captions (Service 2, Spanish)")
        // Garbage descriptors never crash.
        _ = CaptionDescriptors.parseDescriptors([0x86, 0xFF, 1, 2, 3])
        _ = CaptionDescriptors.parseDescriptors([0x86, 0x00])
        XCTAssertEqual(CaptionDescriptors.parseDescriptors([0x86, 0x07, 0xE1, 0x65, 0x6E, 0x67, 0xC1, 0x7F, 0xFF]), [1: "eng"])
    }

    func testDefaultChoiceIsServiceOneOverCC1ButBothAreListed() throws {
        let engine = try openEngine("cc-708.ts")
        defer { engine.shutdown() }
        spin(6) { engine.subtitleTracks.contains { $0.id == "cc:s1" } }
        let ids = engine.subtitleTracks.map(\.id).filter { $0.hasPrefix("cc:") }
        XCTAssertEqual(ids, ["cc:s1", "cc:s2", "cc:s3", "cc:1"])
        XCTAssertEqual(engine.captions.preferredDefaultID, "cc:s1")
        XCTAssertEqual(engine.subtitleTracks.first { $0.id == "cc:s1" }?.title, "Closed Captions (Service 1, English)")
    }

    func testMenuChoiceShowsServiceTextAndSwitchingMidRollUpDoesNotMixServices() throws {
        let engine = try openEngine("cc-708.ts")
        defer { engine.shutdown() }
        spin(6) { engine.subtitleTracks.contains { $0.id == "cc:s1" } }
        engine.selectSubtitleTrack("cc:s1")
        engine.seek(to: 4.7)                                  // just before the roll-up starts
        engine.play()
        let store = try XCTUnwrap(engine.embeddedSubtitles)
        spin(5) { store.cues(at: 5.8).first?.text?.contains("ROLL TWO") == true || engine.currentTime > 6.5 }
        engine.selectSubtitleTrack("cc:s2")                    // another service in the middle of the roll-up
        engine.seek(to: 0.2)
        spin(6) { store.cues(at: 1.5).contains { $0.text == "HOLA SERVICIO DOS" } }
        let showing = store.cues(at: 1.5).compactMap(\.text)
        XCTAssertEqual(showing, ["HOLA SERVICIO DOS"], "service 2 shows service 2 only: \(showing)")
        XCTAssertFalse(store.all.contains { $0.text?.contains("ROLL") == true }, "no leftover of service 1")
        engine.selectSubtitleTrack(nil)
        engine.shutdown()
    }

    func testSeekStormKeepsCaptionsConsistent() throws {
        let engine = try openEngine("cc-708.ts")
        defer { engine.shutdown() }
        spin(6) { engine.subtitleTracks.contains { $0.id == "cc:s1" } }
        engine.selectSubtitleTrack("cc:s1")
        engine.play()
        for i in 0..<40 { engine.seek(to: Double((i * 7) % 11) + 0.2); spin(0.02) }
        engine.seek(to: 1.0)
        let store = try XCTUnwrap(engine.embeddedSubtitles)
        spin(8) { store.cues(at: 1.5).contains { $0.text?.hasPrefix("HELLO 708") == true } }
        XCTAssertEqual(store.cues(at: 1.5).compactMap(\.text), ["HELLO 708 POP ON\nSECOND LINE"], "after the storm the right caption shows once, not stacked")
    }

    func openEngine(_ name: String) throws -> HybridEngine {
        let engine = try HybridEngine(url: fixture(name), options: EngineOptions())
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        return engine
    }

    /// Time is carried by the picture timestamps, so the same stream at twice the frame rate shows every caption twice as early (23.976, 29.97 and 59.94 differ only in that).
    func testHalvedTimestampsHalveEveryCaptionTime() throws {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpeg), "Homebrew ffmpeg needed to retime a fixture")
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("reel-q-fast-\(UUID().uuidString).ts")
        defer { try? FileManager.default.removeItem(at: out) }
        let p = Process(); p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-hide_banner", "-v", "error", "-y", "-i", fixture("cc-708.ts").path, "-map", "0:v", "-c", "copy", "-bsf:v", "setts=pts=PTS/2:dts=DTS/2", "-f", "mpegts", out.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        try reelSkipUnless(p.terminationStatus == 0, "ffmpeg could not retime the fixture")
        for channel in [CaptionChannel.service(1), .cc(1)] {
            let slow = try read("cc-708.ts", channel).filter { !$0.isClear }
            let fast = try CaptionReader.read(url: out, channel: channel).cues.filter { !$0.isClear }
            XCTAssertEqual(fast.compactMap(\.text), slow.compactMap(\.text), channel.name)
            let offset = try firstPictureTime("cc-708.ts")
            for (a, b) in zip(fast, slow) { XCTAssertEqual(a.start, (b.start - offset) / 2 + offset / 2, accuracy: 0.25, "\(channel.name) \(b.text ?? "")") }
        }
    }

    /// Random and mutated bytes into every parser and decoder: nothing crashes, the queues stay bounded.
    func testMutatedAndRandomBytesNeverCrashOrGrowWithoutBound() throws {
        var seed: UInt64 = 0xC0FFEE
        func next() -> UInt8 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: seed >> 33) }
        let decoders: [CaptionTripletDecoder] = [Cea708Decoder(service: 1, latencyMilliseconds: 0), Cea708Decoder(service: 2), Cea608Decoder(field: 0, channel: 2, text: false), Cea608Decoder(field: 1, channel: 1, text: true)]
        let good = Self.dtvcc([(1, Self.defineRollUp() + Self.text("SEED TEXT") + [0x91, 0x30, 0, 0, 0x8D, 5, 0x0D] + Self.text("MORE"))])
        for round in 0..<6000 {
            var triplets = round % 2 == 0 ? good : (0..<(3 * (1 + Int(next()) % 20))).map { _ in next() }
            if round % 2 == 0 { for _ in 0..<(1 + Int(next()) % 4) { triplets[Int(next()) % triplets.count] = next() } }
            for i in stride(from: 0, to: triplets.count, by: 3) where round % 3 != 0 { triplets[i] = [0xFC, 0xFD, 0xFE, 0xFF][Int(next()) % 4] }
            for d in decoders { _ = d.decode(triplets: triplets, at: Double(round) / 30) }
            if round % 997 == 0 { decoders.forEach { $0.flush() } }
        }
        for d in decoders { _ = d.finish(at: 1000) }
        var scanner = DTVCCServiceScanner(); var presence = CaptionPresence()
        for _ in 0..<2000 { let t = (0..<(3 * (1 + Int(next()) % 10))).map { _ in next() }; scanner.add(triplets: t); presence.add(triplets: t) }
        for carrier in [CaptionCarrier.av1, .vvc(nalLengthSize: 4), .mpeg2, .h264(nalLengthSize: nil), .hevc(nalLengthSize: 4)] {
            for _ in 0..<500 {
                let data = (0..<(1 + Int(next()) * 3)).map { _ in next() }
                var out: [UInt8] = []
                _ = data.withUnsafeBufferPointer { CaptionBitstream.appendTriplets(from: $0, carrier: carrier, to: &out) }
                XCTAssertLessThanOrEqual(out.count, 3 * 64 * 31)
            }
        }
        for _ in 0..<500 { _ = CaptionDescriptors.parseDescriptors((0..<Int(next())).map { _ in next() }) }
    }

    // MARK: Carriers

    func testDVDAndSCTE20UserDataGiveTheSameCaptionsAsATSC() throws {
        let reference = try read("cc-mpeg2.ts", .cc(1)).filter { !$0.isClear }
        XCTAssertEqual(reference.count, 2)
        for name in ["cc-dvd.ts", "cc-scte20.ts"] {
            let cues = try read(name, .cc(1)).filter { !$0.isClear }
            XCTAssertEqual(cues.compactMap(\.text), reference.compactMap(\.text), name)
            for (a, b) in zip(cues, reference) { XCTAssertEqual(a.start, b.start, accuracy: 0.05, name) }
        }
    }

    func testSCTE20FieldOrderFollowsTopFieldFirst() {
        // field 1 in time = first field; with top_field_first = 0 the first field is the bottom one, which is field 2.
        func bits(_ entries: [(Int, UInt8, UInt8)]) -> [UInt8] {
            func rev(_ b: UInt8) -> UInt8 { (0..<8).reduce(0) { $0 | (b >> UInt8($1) & 1) << UInt8(7 - $1) } }
            var s = String(entries.count, radix: 2).leftPad(5)
            for (field, a, b) in entries { s += "11" + String(field, radix: 2).leftPad(2) + "10101" + String(rev(a), radix: 2).leftPad(8) + String(rev(b), radix: 2).leftPad(8) + "1" }
            s += String(repeating: "1", count: (8 - s.count % 8) % 8)
            return stride(from: 0, to: s.count, by: 8).map { UInt8(s.dropFirst($0).prefix(8), radix: 2)! }
        }
        let payload = [0x03, 0x01] + bits([(1, 0x41, 0x42)])
        func parse(topFieldFirst: Bool) -> [UInt8] {
            // user data after a picture header and a picture coding extension carrying the top_field_first bit, then a slice
            let ext: [UInt8] = [0, 0, 1, 0xB5, 0x8F, 0xFF, 0xFF, topFieldFirst ? 0x80 : 0x00, 0x00, 0x00]
            let data: [UInt8] = [0, 0, 1, 0x00, 0, 0, 0, 0] + ext + [0, 0, 1, 0xB2] + payload + [0, 0, 1, 0x01, 0xFF]
            var out: [UInt8] = []
            _ = data.withUnsafeBufferPointer { CaptionBitstream.appendTriplets(from: $0, carrier: .mpeg2, to: &out) }
            return out
        }
        XCTAssertEqual(parse(topFieldFirst: true).first.map { $0 & 3 }, 0)
        XCTAssertEqual(parse(topFieldFirst: false).first.map { $0 & 3 }, 1)
    }

    func testAV1MetadataOBUCarriesCaptionsAndGarbageIsHarmless() throws {
        let cues = try read("cc-av1.mkv", .cc(1)).filter { !$0.isClear }
        XCTAssertEqual(cues.compactMap(\.text), ["HELLO POP ON\nSECOND LINE", "AFTER A GAP"])
        XCTAssertEqual(texts(try read("cc-av1.mkv", .service(1))).first, "HELLO 708 POP ON\nSECOND LINE")
        // Synthetic OBUs: a metadata OBU of type 4 with a T.35 payload, a truncated one, an OBU without a size field.
        let triplets: [UInt8] = [0xFC, 0x41, 0x42]
        let t35: [UInt8] = [0xB5, 0x00, 0x31, 0x47, 0x41, 0x39, 0x34, 0x03, 0x41, 0xFF] + triplets + [0xFF]
        let body: [UInt8] = [4] + t35 + [0x80]
        let good: [UInt8] = [0x2A, UInt8(body.count)] + body                                      // type 5, has_size
        var out: [UInt8] = []
        XCTAssertEqual(good.withUnsafeBufferPointer { CaptionBitstream.appendTriplets(from: $0, carrier: .av1, to: &out) }, 1)
        XCTAssertEqual(out, triplets)
        for broken in [Array(good.prefix(5)), [0x28, 0x03, 4, 0xB5], [0xFF, 0xFF, 0xFF], [0x2A, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F]] as [[UInt8]] {
            var sink: [UInt8] = []
            _ = broken.withUnsafeBufferPointer { CaptionBitstream.appendTriplets(from: $0, carrier: .av1, to: &sink) }
            XCTAssertTrue(sink.isEmpty, "\(broken)")
        }
    }

    func testVVCSEIHoldsCaptionsInPrefixAndSuffixNALUnits() {
        let triplets: [UInt8] = [0xFC, 0x41, 0x42]
        let t35: [UInt8] = [0xB5, 0x00, 0x31, 0x47, 0x41, 0x39, 0x34, 0x03, 0x41, 0xFF] + triplets + [0xFF]
        let sei: [UInt8] = [4, UInt8(t35.count)] + t35 + [0x80]
        for nalType in [23, 24] {                            // prefix SEI, suffix SEI
            let nal: [UInt8] = [0x00, UInt8(nalType << 3) | 1] + Self.escaped(sei)
            for lengthSize in [nil, 4] as [Int?] {
                let data: [UInt8] = lengthSize == nil ? [0, 0, 0, 1] + nal : [0, 0, 0, UInt8(nal.count)] + nal
                var out: [UInt8] = []
                let count = data.withUnsafeBufferPointer { CaptionBitstream.appendTriplets(from: $0, carrier: .vvc(nalLengthSize: lengthSize), to: &out) }
                XCTAssertEqual(count, 1, "type \(nalType) length \(String(describing: lengthSize))")
                XCTAssertEqual(out, triplets)
            }
        }
        // A VVC slice NAL (type 1) is not a caption carrier.
        var none: [UInt8] = []
        let slice: [UInt8] = [0, 0, 0, 1, 0x00, 0x08, 0xAA, 0xBB]
        XCTAssertEqual(slice.withUnsafeBufferPointer { CaptionBitstream.appendTriplets(from: $0, carrier: .vvc(nalLengthSize: nil), to: &none) }, 0)
    }

    func testNetworkStreamsListAndShowCaptionsOverLoopback() throws {
        let site = FileManager.default.temporaryDirectory.appendingPathComponent("reel-q-site-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: site) }
        try FileManager.default.copyItem(at: fixture("cc-708.ts"), to: site.appendingPathComponent("seg.ts"))
        let port = 19_000 + Int.random(in: 0..<900)
        try "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:13\n#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:12.0,\nhttp://127.0.0.1:\(port)/seg.ts\n#EXT-X-ENDLIST\n"
            .write(to: site.appendingPathComponent("live.m3u8"), atomically: true, encoding: .utf8)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-m", "http.server", "\(port)", "--bind", "127.0.0.1", "--directory", site.path]
        server.standardOutput = FileHandle.nullDevice; server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate() }
        for path in ["seg.ts", "live.m3u8"] {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/\(path)"))
            var presence: CaptionPresence?
            for _ in 0..<20 where presence == nil {
                presence = CaptionDetector.scan(url: url, interrupt: nil)
                if presence == nil { usleep(250_000) }
            }
            XCTAssertEqual(presence?.channels, [.service(1), .service(2), .service(3), .cc(1)], path)
            let cues = try CaptionReader.read(url: url, channel: .service(1)).cues.filter { !$0.isClear }
            XCTAssertEqual(cues.first?.text, "HELLO 708 POP ON\nSECOND LINE", path)
        }
    }

    // MARK: Hardware path and cost

    /// Choosing a 708 service keeps the video on VideoToolbox with zero-copy buffers (first captions option is Service 1 here).
    func testChoosingServiceOneKeepsHardwareDecodeAndZeroCopy() throws {
        let (status, output) = try IntegrationLNTests.runReel(["--hardware-one", fixture("cc-708.ts").path, "--seconds", "4", "--label", "cc-708.ts"], timeout: 90)
        let line = try XCTUnwrap(output.split(separator: "\n").last { $0.hasPrefix("HARDWARE ") }, output)
        XCTAssertEqual(status, 0)
        guard line.contains("probe=hardware") else { throw reelSkip("this Mac has no hardware decoder for cc-708.ts") }
        XCTAssertTrue(line.contains("captions=\"Closed Captions (Service 1, English)\""), String(line))
        XCTAssertTrue(line.contains("path=\"VideoToolbox (hardware)\""), String(line))
        XCTAssertTrue(line.contains("zerocopy=yes"), String(line))
    }

    /// The reader's cost per picture with 708 chosen, measured on the whole fixture (debug build, so generous).
    func testReadingServiceOneCostsMicrosecondsPerPicture() throws {
        let result = try CaptionReader.read(url: fixture("cc-708.ts"), channel: .service(1))
        XCTAssertEqual(result.statistics.packets, 360)
        XCTAssertLessThan(result.statistics.microsecondsPerPacket, 400, "debug build: \(result.statistics.microsecondsPerPacket) µs per picture")
    }

    func testReadingNeverTouchesTheVideoDecoderSources() throws {
        // The caption code lives beside the engines and calls nothing of the video decoders or the display layer.
        let folder = HDRWholeInterfaceTests.sources.appendingPathComponent("Captions")
        for name in ["Cea708.swift", "Cea608.swift", "Teletext.swift", "CaptionExport.swift", "CaptionCarrying.swift", "CaptionText.swift"] {
            let text = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            for forbidden in ["VideoDecoder", "VTDecompressionSession", "AVSampleBufferDisplayLayer", "preferredDynamicRange", "CVPixelBuffer"] {
                XCTAssertFalse(text.contains(forbidden), "\(name) mentions \(forbidden)")
            }
        }
    }
}

private extension String {
    func leftPad(_ n: Int) -> String { String(repeating: "0", count: max(0, n - count)) + self }
}

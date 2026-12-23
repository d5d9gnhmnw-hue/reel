import CFFmpeg
import XCTest
@testable import Reel

/// Video CD and Super Video CD: the sector wrapper (a RIFF "CDXA" file or raw 2352-byte sectors) is stripped to the MPEG stream, with a fuzzed parser.
/// The disc folder is generated: an MPEG-1 stream made by ffmpeg's own Video CD profile, wrapped in sectors by the helper below. No real disc was used.
@MainActor
final class VideoCDTests: XCTestCase {
    private var scratch: URL!
    private static var mpeg: Data?

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-vcd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    // MARK: Fixture helpers

    /// 3 s of Video CD MPEG (352×288, MPEG-1 video + MP2 sound, 2324-byte packs), straight from ffmpeg.
    static func vcdStream() throws -> Data {
        if let mpeg { return mpeg }
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let out = Fixtures.dir.appendingPathComponent("vcd-source-\(UUID().uuidString.prefix(6)).mpg")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=352x288:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100", "-t", "3", "-target", "pal-vcd", out.path]
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0, let data = try? Data(contentsOf: out) else { throw reelSkip("ffmpeg could not make the Video CD stream") }
        try? FileManager.default.removeItem(at: out)
        mpeg = data
        return data
    }

    /// The disc's own file shape: every 2324 bytes of MPEG data in a CD-XA Mode 2 Form 2 sector (sync, header, two sub-header copies, data, EDC).
    static func sectors(_ mpeg: Data) -> Data {
        var out = Data(capacity: (mpeg.count / 2324 + 1) * 2352)
        var n = 0
        var offset = 0
        while offset < mpeg.count {
            let end = min(mpeg.count, offset + 2324)
            var sector = Data([0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])
            let frame = n % 75, second = (n / 75) % 60, minute = n / 4500
            func bcd(_ v: Int) -> UInt8 { UInt8((v / 10) << 4 | (v % 10)) }
            sector += [bcd(minute), bcd(second), bcd(frame), 0x02]
            let submode: UInt8 = (n % 3 == 0) ? 0x62 : 0x64          // video / audio, Form 2, real time
            let sub: [UInt8] = [0x01, 0x01, submode | 0x20, 0x0F]
            sector += sub + sub
            sector += mpeg[offset..<end]
            sector += Data(count: 2324 - (end - offset))
            sector += Data(count: 4)
            out += sector
            offset = end
            n += 1
        }
        return out
    }

    /// The RIFF "CDXA" wrapper macOS puts around a Video CD track file.
    static func riff(_ sectors: Data) -> Data {
        func le(_ v: Int) -> Data { Data([UInt8(v & 255), UInt8((v >> 8) & 255), UInt8((v >> 16) & 255), UInt8((v >> 24) & 255)]) }
        var d = Data("RIFF".utf8)
        d += le(4 + 8 + 16 + 8 + sectors.count) + Data("CDXA".utf8) + Data("fmt ".utf8) + le(16) + Data(count: 16) + Data("data".utf8) + le(sectors.count)
        return d + sectors
    }

    private func writeDisc(variant: VideoCDVariant = .vcd, tracks: Int = 2) throws -> URL {
        let root = scratch.appendingPathComponent(variant == .vcd ? "VIDEOCD" : "SVIDEOCD", isDirectory: true)
        let dir = root.appendingPathComponent(variant.folder, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = Self.riff(Self.sectors(try Self.vcdStream()))
        for i in 1...tracks { try data.write(to: dir.appendingPathComponent(String(format: "AVSEQ%02d.", i) + (variant == .vcd ? "DAT" : "MPG"))) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(variant == .vcd ? "VCD" : "SVCD"), withIntermediateDirectories: true)
        try Data("VIDEO_CD".utf8).write(to: root.appendingPathComponent(variant == .vcd ? "VCD" : "SVCD").appendingPathComponent(variant == .vcd ? "INFO.VCD" : "INFO.SVD"))
        return root
    }

    // MARK: The sector parser

    func testLayoutRecognizesTheWrapperTheRawSectorsAndPlainMPEG() throws {
        let stream = try Self.vcdStream()
        let sectors = Self.sectors(stream)
        let riff = Self.riff(sectors)
        if case .sectors(let offset, let count) = VCDSectors.layout(head: Array(riff.prefix(64)), fileSize: Int64(riff.count)) {
            XCTAssertEqual(offset, 44)
            XCTAssertEqual(count, Int64(sectors.count / 2352))
        } else { XCTFail("RIFF CDXA not recognized") }
        XCTAssertEqual(VCDSectors.layout(head: Array(sectors.prefix(64)), fileSize: Int64(sectors.count)), .sectors(offset: 0, count: Int64(sectors.count / 2352)))
        XCTAssertEqual(VCDSectors.layout(head: Array(stream.prefix(64)), fileSize: Int64(stream.count)), .plain)
        XCTAssertEqual(VCDSectors.layout(head: [1, 2, 3], fileSize: 3), .unknown)
        XCTAssertEqual(VCDSectors.layout(head: [], fileSize: 0), .unknown)
        // A RIFF header that lies about its size: the sector count follows the real file.
        var lying = Array(riff.prefix(64)); lying[40] = 0xFF; lying[41] = 0xFF; lying[42] = 0xFF; lying[43] = 0x7F
        if case .sectors(_, let count) = VCDSectors.layout(head: lying, fileSize: Int64(riff.count)) { XCTAssertEqual(count, Int64(sectors.count / 2352)) } else { XCTFail("lying size") }
    }

    func testExtractTakesTheDataOfGoodSectorsAndRefusesDamagedOnes() {
        func buffer(_ edit: (inout [UInt8]) -> Void) -> [UInt8] {
            var s = [UInt8](repeating: 0, count: 2352)
            s.replaceSubrange(0..<12, with: VCDSectors.syncPattern)
            s[15] = 2; for i in 16..<20 { s[i] = [1, 1, 0x62, 0x0F][i - 16]; s[i + 4] = s[i] }
            edit(&s)
            return s
        }
        func check(_ s: [UInt8]) -> VCDSectors.Extracted { s.withUnsafeBufferPointer { VCDSectors.extract($0) } }
        XCTAssertEqual(check(buffer { _ in }), .data(24..<2348))
        XCTAssertEqual(check(buffer { $0[18] = 0x42; $0[22] = 0x42 }), .data(24..<2072), "Form 1 carries 2048 bytes")
        XCTAssertEqual(check(buffer { $0[15] = 1 }), .data(16..<2064), "Mode 1")
        XCTAssertEqual(check(buffer { $0[0] = 1 }), .damaged)
        XCTAssertEqual(check(buffer { $0[5] = 0 }), .damaged)
        XCTAssertEqual(check(buffer { $0[15] = 0 }), .damaged)
        XCTAssertEqual(check(buffer { $0[15] = 7 }), .damaged)
        XCTAssertEqual(check(buffer { $0[21] = 0 }), .damaged, "the two sub-header copies must agree")
        XCTAssertEqual(check(Array(buffer { _ in }.prefix(2000))), .damaged, "a short buffer is never read past its end")
        XCTAssertEqual(check([]), .damaged)
    }

    func testTheStrippedStreamIsExactlyTheOriginalMPEGData() throws {
        let stream = try Self.vcdStream()
        let file = scratch.appendingPathComponent("AVSEQ01.DAT")
        try Self.riff(Self.sectors(stream)).write(to: file)
        let source = try XCTUnwrap(VCDSectorSource(url: file, interrupt: IOInterruptToken()))
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 5000)
        while true {
            let n = buffer.withUnsafeMutableBufferPointer { source.read(into: $0.baseAddress!, capacity: $0.count) }
            if n <= 0 { break }
            out.append(contentsOf: buffer[0..<n])
        }
        XCTAssertEqual(out, stream, "the data of every sector, in order, with nothing added")
        XCTAssertEqual(source.damagedSectors, 0)
        XCTAssertEqual(source.seek(offset: 0, whence: 0x10000), Int64(stream.count))
        XCTAssertEqual(source.seek(offset: 2324 * 10 + 5, whence: 0), 2324 * 10 + 5)
        var one = [UInt8](repeating: 0, count: 8)
        XCTAssertEqual(one.withUnsafeMutableBufferPointer { source.read(into: $0.baseAddress!, capacity: 8) }, 8)
        XCTAssertEqual(Data(one), stream[(2324 * 10 + 5)..<(2324 * 10 + 13)])
    }

    // MARK: Discs

    func testAVideoCDFolderIsATitleListInOrder() throws {
        let root = try writeDisc(tracks: 3)
        let disc = try XCTUnwrap(OpticalMedia.detect(root))
        XCTAssertEqual(disc.kind, .videoCD(.vcd))
        XCTAssertEqual(disc.tracks.map(\.number), [1, 2, 3])
        XCTAssertEqual(disc.tracks.map(\.title), ["Track 1", "Track 2", "Track 3"])
        XCTAssertEqual(try XCTUnwrap(disc.tracks[0].seconds), 3.1, accuracy: 0.6, "75 sectors a second")
        // The MPEGAV folder opened by itself counts as well.
        XCTAssertEqual(OpticalMedia.detect(root.appendingPathComponent("MPEGAV"))?.tracks.count, 3)
        let svcd = try writeDisc(variant: .svcd, tracks: 1)
        XCTAssertEqual(OpticalMedia.detect(svcd)?.kind, .videoCD(.svcd))
    }

    func testNamesThatAreNotTracksOrAreHostileAreLeftOut() throws {
        let root = try writeDisc(tracks: 1)
        let dir = root.appendingPathComponent("MPEGAV")
        let data = try Data(contentsOf: dir.appendingPathComponent("AVSEQ01.DAT"))
        for name in ["AVSEQ00.DAT", "AVSEQ12345.DAT", "AVSEQ.DAT", "avseq02.dat", "AVSEQ03.TXT", "OTHER.DAT", "AVSEQ04\n.DAT"] { try data.write(to: dir.appendingPathComponent(name)) }
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("AVSEQ05.DAT"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        let disc = try XCTUnwrap(OpticalMedia.detect(root))
        XCTAssertEqual(disc.tracks.map(\.number), [1, 2], "AVSEQ02 in any case counts; zero, five digits, no number, other extensions, other names and links do not")
    }

    func testATrackPlaysThroughTheEngineAndSeeks() throws {
        let root = try writeDisc(tracks: 1)
        let url = root.appendingPathComponent("MPEGAV/AVSEQ01.DAT")
        let demuxer = try Demuxer(url: url)
        XCTAssertNotNil(demuxer.sectorSource, "the DAT file was read through the sector layer")
        XCTAssertEqual(demuxer.info.primaryVideo?.codecName, "mpeg1video")
        XCTAssertEqual(demuxer.info.audioStreams.first?.codecName, "mp2")
        XCTAssertEqual(demuxer.info.duration, 3, accuracy: 0.3)
        var packets = 0
        loop: while true { switch demuxer.readPacket() { case .packet: packets += 1; case .endOfStream: break loop; case .failure: break loop } }
        XCTAssertGreaterThan(packets, 100)
        XCTAssertEqual(demuxer.sectorSource?.damagedSectors, 0)
        try demuxer.seek(to: 1.5)
        guard case .packet = demuxer.readPacket() else { return XCTFail("nothing after the seek") }

        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(url, autoplay: true)
        let end = Date().addingTimeInterval(30)
        while !(model.status == .ready && model.displayTime > 1), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(model.status, .ready)
        XCTAssertGreaterThan(model.displayTime, 0.8)
        XCTAssertTrue(model.engine?.sourceStatisticsRows.contains { $0.label == "CD sectors" } == true)
        model.shutdown()
    }

    func testDamagedAndCutSectorsDoNotStopTheDiscOrCrashTheReader() throws {
        let sectors = Self.sectors(try Self.vcdStream())
        var damaged = sectors
        for i in stride(from: 5, to: sectors.count / 2352, by: 9) { damaged[i * 2352 + 3] = 0x55 }          // spoil the sync of every ninth sector
        let file = scratch.appendingPathComponent("AVSEQ01.DAT")
        try Self.riff(damaged).write(to: file)
        let demuxer = try Demuxer(url: file)
        var packets = 0
        loop: while true { switch demuxer.readPacket() { case .packet: packets += 1; case .endOfStream: break loop; case .failure: break loop } }
        XCTAssertGreaterThan(packets, 50, "most of the track still plays")
        XCTAssertGreaterThan(demuxer.sectorSource?.damagedSectors ?? 0, 10)
        // Cut in the middle of a sector: the end is clean.
        try Self.riff(sectors).prefix(44 + 2352 * 50 + 1000).write(to: file)
        let cut = try Demuxer(url: file)
        loop: while true { switch cut.readPacket() { case .packet: continue; case .endOfStream: break loop; case .failure: break loop } }
        XCTAssertEqual(cut.sectorSource?.sectorCount, 50, "a half sector at the end is dropped, not read past")
    }

    func testFuzzingTheWrapperParserNeverCrashesOrHangs() throws {
        let sectors = Self.sectors(try Self.vcdStream())
        let base = Self.riff(Data(sectors.prefix(2352 * 40)))
        var rng = SeededGenerator(seed: 0xC0FFEE)
        let started = Date()
        var decoded = 0
        for round in 0..<3000 {
            var data = base
            switch round % 6 {
            case 0: for _ in 0..<(1 + Int(rng.next() % 40)) { data[Int(rng.next() % UInt64(data.count))] = UInt8(truncatingIfNeeded: rng.next()) }
            case 1: data = Data(data.prefix(Int(rng.next() % UInt64(data.count))))
            case 2: data = Data((0..<Int(rng.next() % 200)).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
            case 3: for i in 4..<8 { data[i] = UInt8(truncatingIfNeeded: rng.next()) }; for i in 40..<44 { data[i] = UInt8(truncatingIfNeeded: rng.next()) }
            case 4: data.replaceSubrange(12..<min(data.count, 44), with: Data((0..<32).map { _ in UInt8(truncatingIfNeeded: rng.next()) }).prefix(max(0, min(data.count, 44) - 12)))
            default: data = Data(repeating: UInt8(truncatingIfNeeded: rng.next()), count: Int(rng.next() % 5000))
            }
            let head = Array(data.prefix(64))
            _ = VCDSectors.layout(head: head, fileSize: Int64(data.count))
            _ = VCDSectors.layout(head: head, fileSize: Int64.max)
            _ = VCDSectors.layout(head: head, fileSize: -4)
            let file = scratch.appendingPathComponent("fuzz\(round % 4).DAT")
            try data.write(to: file)
            if let source = VCDSectorSource(url: file, interrupt: IOInterruptToken()) {
                var buffer = [UInt8](repeating: 0, count: 3000)
                var total: Int64 = 0
                while total <= source.totalBytes + 10 {
                    let n = buffer.withUnsafeMutableBufferPointer { source.read(into: $0.baseAddress!, capacity: $0.count) }
                    if n <= 0 { break }
                    total += Int64(n)
                }
                XCTAssertLessThanOrEqual(total, source.totalBytes, "never more data than the sectors that exist")
                _ = source.seek(offset: Int64(truncatingIfNeeded: rng.next()), whence: Int32(rng.next() % 3))
                decoded += 1
            }
            if round % 50 == 0 { sectors.withUnsafeBytes { raw in
                let o = Int(rng.next() % UInt64(max(1, sectors.count - 2352)))
                _ = VCDSectors.extract(UnsafeBufferPointer(start: raw.baseAddress!.assumingMemoryBound(to: UInt8.self).advanced(by: o), count: 2352))
            } }
        }
        XCTAssertGreaterThan(decoded, 100, "enough of the mutated files were still sector files to exercise the reader")
        XCTAssertLessThan(Date().timeIntervalSince(started), 60)
    }
}

/// A repeatable random source for the fuzz rounds.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

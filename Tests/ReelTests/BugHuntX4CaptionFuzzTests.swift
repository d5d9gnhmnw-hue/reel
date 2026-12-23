import XCTest
@testable import Reel

/// Round X4: hostile bytes through the Reel-written caption decoders (708, 608, Teletext). A trap here would crash the player.
@MainActor
final class BugHuntX4CaptionFuzzTests: XCTestCase {
    struct RNG: RandomNumberGenerator {
        var s: UInt64
        mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) }
    }

    static let times: [Double] = [0, 0.04, 1, 1.5, -3, 1e9, .nan, .infinity, -.infinity, 5, 0.5, 2]

    func randomTriplets(_ g: inout RNG, count: Int) -> [UInt8] {
        var out: [UInt8] = []
        for _ in 0..<count {
            let kind = Int.random(in: 0..<10, using: &g)
            let type: UInt8 = kind < 4 ? 3 : (kind < 8 ? 2 : UInt8.random(in: 0...255, using: &g))
            out += [type | (UInt8.random(in: 0...1, using: &g) == 0 ? 0xFC : 0xF8), UInt8.random(in: 0...255, using: &g), UInt8.random(in: 0...255, using: &g)]
        }
        return out
    }

    func commandSoup(_ g: inout RNG) -> [UInt8] {
        // Bias toward the interesting C1 commands so windows exist.
        var bytes: [UInt8] = []
        for _ in 0..<Int.random(in: 1...40, using: &g) {
            switch Int.random(in: 0..<8, using: &g) {
            case 0: bytes += [0x98 + UInt8.random(in: 0...7, using: &g)] + (0..<6).map { _ in UInt8.random(in: 0...255, using: &g) }
            case 1: bytes += [0x80 + UInt8.random(in: 0...7, using: &g)]
            case 2: bytes += [UInt8.random(in: 0x88...0x8F, using: &g), UInt8.random(in: 0...255, using: &g)]
            case 3: bytes += [0x10, UInt8.random(in: 0...255, using: &g), UInt8.random(in: 0...255, using: &g), UInt8.random(in: 0...255, using: &g)]
            default: bytes.append(UInt8.random(in: 0...255, using: &g))
            }
        }
        return bytes
    }

    func testDTVCCSurvivesRandomAndStructuredBytes() {
        var g = RNG(s: 4401)
        for round in 0..<1500 {
            let services = [1, 2, 3, 6]
            let decoders = services.map { Cea708Decoder(service: $0) }
            var scan = DTVCCServiceScanner()
            for step in 0..<20 {
                let t = Self.times[(round + step) % Self.times.count]
                var triplets: [UInt8]
                if step % 2 == 0 {
                    triplets = randomTriplets(&g, count: Int.random(in: 0...12, using: &g))
                } else {
                    let svc = services.randomElement(using: &g)!
                    triplets = CaptionRoundQTests.dtvcc([(svc, Array(commandSoup(&g).prefix(31)))], sequence: step & 3)
                }
                for d in decoders { _ = d.decode(triplets: triplets, at: t) }
                scan.add(triplets: triplets)
                if step % 7 == 6 { decoders.forEach { $0.flush() } }
            }
            for d in decoders { _ = d.finish(at: 99); _ = d.takeDamage() }
        }
    }

    func testCea608SurvivesRandomBytes() {
        var g = RNG(s: 4402)
        for round in 0..<1500 {
            let ds = [Cea608Decoder(field: 0, channel: 1, text: false), Cea608Decoder(field: 1, channel: 2, text: true),
                      Cea608Decoder(field: 0, channel: 2, text: true), Cea608Decoder(field: 1, channel: 2, text: false)]
            for step in 0..<30 {
                var triplets = randomTriplets(&g, count: Int.random(in: 1...8, using: &g))
                if step % 3 == 0 { // valid-parity control pairs
                    triplets = []
                    for _ in 0..<4 { triplets += [UInt8.random(in: 0...1, using: &g) == 0 ? 0xFC : 0xFD, Self.parity(UInt8.random(in: 0x10...0x1F, using: &g)), Self.parity(UInt8.random(in: 0x20...0x7F, using: &g))] }
                }
                for d in ds { _ = d.decode(triplets: triplets, at: Self.times[(round + step) % Self.times.count]) }
                if step % 11 == 10 { ds.forEach { $0.flush() } }
            }
            for d in ds { _ = d.finish(at: 50) }
        }
    }

    static func parity(_ b: UInt8) -> UInt8 { b.nonzeroBitCount % 2 == 1 ? b : b | 0x80 }

    func testTeletextSurvivesRandomAndMutatedPackets() {
        var g = RNG(s: 4403)
        func unit(_ payload: [UInt8]) -> [UInt8] { [0x03, 44, 0xC0, 0xE4] + payload }
        for round in 0..<3000 {
            let d = TeletextDecoder(page: round % 2 == 0 ? nil : TeletextPageSelection(magazine: 1, page: 0x88))
            for step in 0..<20 {
                var packet: [UInt8] = [0x10]
                for _ in 0..<Int.random(in: 0...4, using: &g) {
                    switch Int.random(in: 0..<4, using: &g) {
                    case 0: packet += unit((0..<42).map { _ in UInt8.random(in: 0...255, using: &g) })
                    case 1: packet += [UInt8.random(in: 0...255, using: &g), UInt8.random(in: 0...255, using: &g)] + (0..<Int.random(in: 0...60, using: &g)).map { _ in UInt8.random(in: 0...255, using: &g) }
                    default:
                        // plausible: Hamming-coded address bytes, wire order reversed
                        let r = TeletextHamming.reversed
                        let table: [UInt8] = [0x15, 0x02, 0x49, 0x5E, 0x64, 0x73, 0x38, 0x2F, 0xD0, 0xC7, 0x8C, 0x9B, 0xA1, 0xB6, 0xFD, 0xEA]
                        let mag = UInt8.random(in: 0...7, using: &g), row = UInt8.random(in: 0...31, using: &g)
                        let a1 = table[Int(mag | ((row & 1) << 3))], a2 = table[Int(row >> 1)]
                        var body: [UInt8] = [r[Int(a1)], r[Int(a2)]]
                        for _ in 0..<40 { body.append(r[Int(UInt8.random(in: 0...255, using: &g))]) }
                        if row == 0 { for k in 0..<8 { body[2 + k] = r[Int(table[Int.random(in: 0..<16, using: &g)])] } }
                        packet += unit(body)
                    }
                }
                if Int.random(in: 0..<10, using: &g) == 0 { packet = Array(packet.prefix(Int.random(in: 0...packet.count, using: &g))) }
                let t = Self.times[(round + step) % Self.times.count]
                packet.withUnsafeBufferPointer { _ = d.decode(packet: $0, at: t) }
                if step % 9 == 8 { d.flush() }
            }
            _ = d.finish(at: 40)
        }
    }
}

/// Teletext: rows that follow a damaged header must not be taken for the wanted page.
@MainActor
final class BugHuntX4TeletextTests: XCTestCase {
    static func hamming(_ d: Int) -> UInt8 {
        let d1 = d & 1, d2 = (d >> 1) & 1, d3 = (d >> 2) & 1, d4 = (d >> 3) & 1
        let p1 = 1 ^ d1 ^ d3 ^ d4, p2 = 1 ^ d1 ^ d2 ^ d4, p3 = 1 ^ d1 ^ d2 ^ d3
        let p4 = 1 ^ p1 ^ d1 ^ p2 ^ d2 ^ p3 ^ d3 ^ d4
        return UInt8([p1, d1, p2, d2, p3, d3, p4, d4].enumerated().reduce(0) { $0 | ($1.element << $1.offset) })
    }
    static func odd(_ b: UInt8) -> UInt8 { b.nonzeroBitCount % 2 == 1 ? b : b | 0x80 }

    /// One EN 301 775 data unit (id 3, length 44) for magazine 1...8 and row; `payload` is 40 bytes in natural bit order.
    static func unit(magazine: Int, row: Int, payload: [UInt8]) -> [UInt8] {
        let r = TeletextHamming.reversed
        let a1 = hamming((magazine & 7) | ((row & 1) << 3)), a2 = hamming(row >> 1)
        return [0x03, 44, 0xC0, 0xE4] + [r[Int(a1)], r[Int(a2)]] + payload.map { r[Int($0)] }
    }
    static func header(magazine: Int, page: Int, subtitle: Bool = true, damage: Bool = false) -> [UInt8] {
        var p: [UInt8] = [hamming(page & 15), hamming(page >> 4), hamming(0), hamming(0), hamming(0), hamming(subtitle ? 8 : 0), hamming(0), hamming(0)]
        if damage { p[0] ^= 0b0000_0011 }                  // two wrong bits: not correctable
        return p + [UInt8](repeating: odd(0x20), count: 32)
    }
    static func text(_ s: String) -> [UInt8] {
        var out = s.utf8.map { odd($0) }
        out += [UInt8](repeating: odd(0x20), count: 40 - out.count)
        return out
    }

    func testRowsAfterADamagedHeaderDoNotJoinTheWantedPage() {
        let decoder = TeletextDecoder(page: TeletextPageSelection(magazine: 8, page: 0x88))
        var cues: [SubtitleCue] = []
        func feed(_ bytes: [UInt8], _ t: Double) { cues += ([0x10] + bytes).withUnsafeBufferPointer { decoder.decode(packet: $0, at: t) } }
        feed(Self.unit(magazine: 8, row: 0, payload: Self.header(magazine: 8, page: 0x88)), 1)
        feed(Self.unit(magazine: 8, row: 20, payload: Self.text("WANTED")), 1.04)
        // The next page of the same magazine, whose header is damaged beyond repair, then its rows.
        feed(Self.unit(magazine: 8, row: 0, payload: Self.header(magazine: 8, page: 0x77, damage: true)), 2)
        feed(Self.unit(magazine: 8, row: 21, payload: Self.text("OTHER PAGE")), 2.04)
        feed(Self.unit(magazine: 8, row: 0, payload: Self.header(magazine: 8, page: 0x99)), 3)
        cues += decoder.finish(at: 4)
        let shown = cues.filter { !$0.isClear }.compactMap(\.text)
        XCTAssertEqual(shown, ["WANTED"], "rows of a page whose header was lost must not be added to the wanted page: \(shown)")
    }
}

/// A timestamp discontinuity (an ad splice, a joined recording, a counter that wrapped) moves the picture clock back without a seek.
@MainActor
final class BugHuntX4DiscontinuityTests: XCTestCase {
    func testCaptionsAfterTheClockJumpsBackAreTimedOnTheNewClock() {
        let decoder = Cea708Decoder(service: 1)
        var cues: [SubtitleCue] = []
        let open = CaptionRoundQTests.defineRollUp(1)
        cues += decoder.decode(triplets: CaptionRoundQTests.dtvcc([(1, open + CaptionRoundQTests.text("FIRST") + [0x0D])], sequence: 0), at: 100)
        cues += decoder.decode(triplets: CaptionRoundQTests.dtvcc([(1, CaptionRoundQTests.text("SECOND") + [0x0D])], sequence: 1), at: 5)
        cues += decoder.decode(triplets: [], at: 6)
        cues += decoder.finish(at: 7)
        let second = cues.first { !$0.isClear && ($0.text ?? "").contains("SECOND") }
        XCTAssertNotNil(second, "\(cues)")
        XCTAssertLessThan(second?.start ?? 1e9, 10, "the caption belongs to the new clock (about 5 s), not the old one (100 s)")
    }

    func testTypedTextInThe608DecoderIsNotHeldBackAfterTheClockJumpsBack() {
        let decoder = Cea608Decoder(field: 0, channel: 1, text: false)
        func pair(_ a: UInt8, _ b: UInt8) -> [UInt8] { [0xFC, BugHuntX4CaptionFuzzTests.parity(a), BugHuntX4CaptionFuzzTests.parity(b)] }
        var cues: [SubtitleCue] = []
        cues += decoder.decode(triplets: pair(0x14, 0x25) + pair(0x14, 0x70), at: 100)          // roll-up 2 rows, row 15 white
        cues += decoder.decode(triplets: pair(0x48, 0x49), at: 100.1)                           // "HI"
        cues += decoder.decode(triplets: pair(0x59, 0x4F), at: 5)                               // "YO" after the clock went back
        cues += decoder.decode(triplets: pair(0x80, 0x80), at: 5.3)
        cues += decoder.decode(triplets: pair(0x80, 0x80), at: 5.6)
        let yo = cues.first { ($0.text ?? "").contains("YO") }
        XCTAssertNotNil(yo, "\(cues)")
        XCTAssertLessThan(yo?.start ?? 1e9, 10)
    }
}

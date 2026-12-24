import XCTest
import zlib
@testable import Reel

/// Security pass, lane SEC2 (check): the cover picture inside a song or film. However large a picture claims to be, Media Info, Edit Details and the
/// Library must not unpack it at full size: the file is small, the unpacked picture could be gigabytes.
final class HuntSEC2CoverSizeTests: XCTestCase {
    /// A black-and-white PNG of `side` x `side` pixels.
    static func png(side: Int) -> Data {
        func chunk(_ type: String, _ body: Data) -> Data {
            var out = Data()
            withUnsafeBytes(of: UInt32(body.count).bigEndian) { out.append(contentsOf: $0) }
            let typed = Data(type.utf8) + body
            out.append(typed)
            let sum = typed.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(typed.count)) }
            withUnsafeBytes(of: UInt32(truncatingIfNeeded: sum).bigEndian) { out.append(contentsOf: $0) }
            return out
        }
        var header = Data()
        for value in [UInt32(side), UInt32(side)] { withUnsafeBytes(of: value.bigEndian) { header.append(contentsOf: $0) } }
        header.append(contentsOf: [1, 0, 0, 0, 0])   // one bit per pixel, grayscale
        let raw = Data(count: side * (1 + (side + 7) / 8))
        var length = uLong(compressBound(uLong(raw.count)))
        var packed = Data(count: Int(length))
        let result = packed.withUnsafeMutableBytes { out in
            raw.withUnsafeBytes { compress2(out.bindMemory(to: UInt8.self).baseAddress, &length, $0.bindMemory(to: UInt8.self).baseAddress, uLong(raw.count), 9) }
        }
        precondition(result == Z_OK)
        packed.count = Int(length)
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + chunk("IHDR", header) + chunk("IDAT", packed) + chunk("IEND", Data())
    }

    /// An MP3 with `cover` as its front cover (ID3v2.3).
    static func song(cover: Data, sound: Data) -> Data {
        let body = Data([0]) + Data("image/png".utf8) + Data([0, 3, 0]) + cover
        var frame = Data("APIC".utf8)
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { frame.append(contentsOf: $0) }
        frame += Data([0, 0]) + body
        let size = frame.count
        return Data("ID3".utf8) + Data([3, 0, 0, UInt8(size >> 21 & 127), UInt8(size >> 14 & 127), UInt8(size >> 7 & 127), UInt8(size & 127)]) + frame + sound
    }

    private func cover(side: Int, wrap: (Data) -> Data = { $0 }) throws -> (details: MediaDetails?, sent: Data) {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let sound = try Data(contentsOf: try Fixtures.make("sec2-cover-tone.mp3", ["-map", "1:a", "-c:a", "libmp3lame", "-id3v2_version", "0"], seconds: 1))
        let picture = wrap(Self.png(side: side))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("reel-sec2-cover-\(UUID().uuidString).mp3")
        try Self.song(cover: picture, sound: sound).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return (MediaDetails.load(file), picture)
    }

    func testACoverClaimingHundredsOfMegapixelsIsNotHandedOut() throws {
        let huge = try cover(side: 20_000)
        XCTAssertNotNil(huge.details, "the song itself is read as always")
        XCTAssertNil(huge.details?.coverArt, "nobody who shows the cover gets a picture that unpacks to hundreds of megapixels")
    }

    /// The same picture inside an icon file, which another part of the system reads.
    func testTheLimitHoldsForAPictureInsideAnIconFile() throws {
        func icon(_ picture: Data) -> Data {
            func size(_ n: Int) -> Data { withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) } }
            return Data("icns".utf8) + size(16 + picture.count) + Data("ic07".utf8) + size(8 + picture.count) + picture
        }
        let huge = try cover(side: 20_000, wrap: icon)
        XCTAssertNotNil(huge.details)
        XCTAssertNil(huge.details?.coverArt)
    }

    func testAnOrdinaryCoverIsStillShown() throws {
        let ordinary = try cover(side: 3000)
        XCTAssertEqual(ordinary.details?.coverArt, ordinary.sent)
        XCTAssertNotNil(ordinary.details?.coverDescription)
    }
}

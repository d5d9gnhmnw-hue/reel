import AppKit
import XCTest
import zlib
@testable import Reel

/// Security pass, lane SEC2: a picture that a device on the network hands to Browse Network is shown as a small thumbnail. However large the
/// picture claims to be, Reel must not unpack it at full size: the file is small, the unpacked picture could be gigabytes.
@MainActor
final class HuntSEC2ArtworkTests: XCTestCase {
    private var server: StubServer!

    override func setUpWithError() throws { server = try StubServer() }
    override func tearDown() { server?.stop() }

    /// A black-and-white PNG of `side` x `side` pixels: a few kilobytes of file for hundreds of megapixels.
    private static func png(side: Int) -> Data {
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

    private func pixels(_ image: NSImage?) -> Int {
        (image?.representations ?? []).map { max($0.pixelsWide, $0.pixelsHigh) }.max() ?? 0
    }

    func testAPictureClaimingHundredsOfMegapixelsIsRefusedNotUnpacked() async throws {
        let huge = Self.png(side: 20_000)
        XCTAssertLessThan(huge.count, 524_288, "small enough to pass the download limit")
        server.route("/huge.png") { _, conn in self.server.respond(conn, type: "image/png", body: huge) }
        let image = await ArtworkLoader.shared.image(for: server.base("/huge.png"))
        XCTAssertNil(image, "a 400-megapixel picture for a 64-point row is not kept (it had \(pixels(image)) pixels across)")
    }

    func testAnOrdinaryPictureComesBackAsASmallThumbnail() async throws {
        let ordinary = Self.png(side: 1200)
        server.route("/cover.png") { _, conn in self.server.respond(conn, type: "image/png", body: ordinary) }
        let image = await ArtworkLoader.shared.image(for: server.base("/cover.png"))
        XCTAssertNotNil(image)
        XCTAssertGreaterThan(pixels(image), 0)
        XCTAssertLessThanOrEqual(pixels(image), ArtworkLoader.thumbnailSide, "only what the row can show is kept in memory")
        let again = await ArtworkLoader.shared.image(for: server.base("/cover.png"))
        XCTAssertTrue(image === again, "the second row with the same picture gets the kept one")
    }

    func testTheLimitIsOnThePictureNotOnTheFile() {
        XCTAssertNil(ArtworkLoader.decode(Self.png(side: 6000)), "36 megapixels: over the limit")
        XCTAssertNotNil(ArtworkLoader.decode(Self.png(side: 3000)), "9 megapixels: a large cover, still shown")
        XCTAssertNil(ArtworkLoader.decode(Data("<html>not a picture</html>".utf8)))
        XCTAssertNil(ArtworkLoader.decode(Data()))
    }
}

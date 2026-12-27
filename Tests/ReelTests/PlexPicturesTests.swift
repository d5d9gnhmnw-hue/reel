import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Reel

final class PlexPicturesTests: XCTestCase {
    static func png(_ width: Int, _ height: Int, red: CGFloat = 1) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        context.setFillColor(CGColor(srgbRed: red, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let out = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(out, context.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(out))
        return data as Data
    }

    private func server(_ data: Data = png(760, 1_140)) -> PXData {
        let server = PXData()
        server.reply = { _ in data }
        return server
    }

    private func key(_ number: Int, _ size: PlexPictureSize = .standard, server: PlexServerKey = PlexServerKey(machineIdentifier: "stand-in-machine-1")) -> PlexPictureKey {
        PlexPictureKey(server: server, path: "/library/metadata/\(number)/thumb/1", size: size)
    }

    func testAskedInTheSizeThatIsNeededAndUnpackedInTheScreensForm() async throws {
        let server = server(), grounds = PXNet.Switch<[UInt32]>([]), disk = PXData.disk(self)
        let pictures = PlexPictures(client: server, disk: disk) { color, _ in grounds.change { $0.append(color) } }
        XCTAssertNil(pictures.ready(key(1)))
        let image = await pictures.load(key(1), urgency: .inView)
        XCTAssertEqual(image?.width, 380)
        XCTAssertEqual(image?.height, 570)
        XCTAssertEqual(image.map { $0.bitmapInfo.rawValue }, CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        XCTAssertTrue(pictures.ready(key(1)) === image)
        let asked = try XCTUnwrap(server.asked.first)
        XCTAssertEqual(asked.path, "/photo/:/transcode")
        XCTAssertEqual(asked.query, ["url": "/library/metadata/1/thumb/1", "width": "380", "height": "570", "minSize": "1", "format": "jpg"])
        XCTAssertEqual(pictures.counts, .init(fetched: 1, fromDisk: 0, decoded: 1, decodedOnMain: 0))
        XCTAssertEqual(grounds.value.first.map { $0 >> 16 }.map { $0 > 240 }, true, "red")
        _ = await pictures.load(key(1), urgency: .inView)
        XCTAssertEqual(server.asked.count, 1)
        XCTAssertEqual(disk.onMainThread, 0)
    }

    func testMemoryStaysUnderItsLimit() async {
        let server = server(), limit = 4 * 380 * 4 * 570
        let pictures = PlexPictures(client: server, disk: PXData.disk(self), memoryLimit: limit)
        for number in 0..<12 {
            _ = await pictures.load(key(number), urgency: .inView)
            XCTAssertLessThanOrEqual(pictures.bytesHeld, limit)
        }
        XCTAssertNil(pictures.ready(key(0)), "the oldest went")
        XCTAssertNotNil(pictures.ready(key(11)))
    }

    func testTheDiskKeepsWhatWasSeenLastWithinItsLimit() async throws {
        let data = Self.png(380, 570), disk = PXData.disk(self, pictures: data.count * 5)
        let server = server(data), pictures = PlexPictures(client: server, disk: disk)
        for number in 0..<20 {
            _ = await pictures.load(key(number), urgency: .inView)
            XCTAssertLessThanOrEqual(disk.bytes(.picture), data.count * 5)
        }
        XCTAssertGreaterThan(disk.bytes(.picture), 0)
        // Without a server: what was seen is there.
        let asleep = PXData()
        asleep.reply = { _ in throw PlexError.unreachable(server: "Den") }
        let later = PlexPictures(client: asleep, disk: disk)
        let kept = await later.load(key(19), urgency: .inView)
        XCTAssertNotNil(kept)
        XCTAssertEqual(asleep.asked.count, 0)
        XCTAssertEqual(later.counts, .init(fetched: 0, fromDisk: 1, decoded: 1, decodedOnMain: 0))
        // And nothing in a file or its name says whose it is.
        let names = try FileManager.default.subpathsOfDirectory(atPath: disk.root.path)
        XCTAssertFalse(names.contains { $0.contains("library") || $0.contains("metadata") || $0.contains("thumb") })
    }

    /// A page asks on the main thread, and nothing of the way from the file to the picture is on it.
    @MainActor func testPicturesAreReadAndUnpackedAwayFromTheMainThread() async {
        let server = server(), disk = PXData.disk(self)
        _ = await PlexPictures(client: server, disk: disk).load(key(1), urgency: .inView)
        let later = PlexPictures(client: server, disk: disk), wall = PlexPictures(client: server, disk: disk)
        let image = await later.load(key(1), urgency: .inView), flying = await wall.kept(key(1))
        XCTAssertNotNil(image)
        XCTAssertNotNil(flying)
        XCTAssertEqual(server.asked.count, 1)
        XCTAssertEqual(later.counts.decodedOnMain + wall.counts.decodedOnMain, 0)
        XCTAssertEqual(disk.onMainThread, 0)
    }

    /// Looked at again counts as seen again: a favorite stays when newer pictures go.
    func testWhatWasSeenLastStaysNotWhatWasWrittenLast() async throws {
        let data = Self.png(380, 570), disk = PXData.disk(self, pictures: data.count * 5), server = server(data)
        let first = PlexPictures(client: server, disk: disk)
        for number in 0..<5 {
            _ = await first.load(key(number), urgency: .inView)
            // (Written days ago, the first one first.)
            let file = disk.url(server.server, PlexPictures.fileName(key(number)), .picture)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(number - 10) * 86_400)], ofItemAtPath: file.path)
        }
        _ = await PlexPictures(client: server, disk: disk).load(key(0), urgency: .inView)
        _ = await first.load(key(5), urgency: .inView)
        func isKept(_ number: Int) -> Bool { FileManager.default.fileExists(atPath: disk.url(server.server, PlexPictures.fileName(key(number)), .picture).path) }
        XCTAssertTrue(isKept(0), "the oldest, and seen a moment ago")
        XCTAssertFalse(isKept(1))
        XCTAssertTrue(isKept(5))
    }

    /// 25 million real pixels, a file of a few kilobytes: refused before it is unpacked.
    func testAPictureWithTooManyPixelsIsNotUnpacked() async {
        let bomb = Self.png(5_000, 5_000), server = server(bomb), disk = PXData.disk(self), pictures = PlexPictures(client: server, disk: disk)
        XCTAssertLessThan(bomb.count, 4 << 20)
        let image = await pictures.load(key(1), urgency: .inView)
        XCTAssertNil(image)
        XCTAssertEqual(pictures.counts, .init(fetched: 1, fromDisk: 0, decoded: 0, decodedOnMain: 0))
        XCTAssertEqual(disk.bytes(.picture), 0)
        XCTAssertNotNil(PlexPictures.pixels(Self.png(4_000, 5_000)), "a large one is a picture")
    }

    func testForAWallThatFliesOnlyWhatIsHereIsShown() async {
        let server = server(), disk = PXData.disk(self)
        let first = PlexPictures(client: server, disk: disk)
        var image = await first.kept(key(1))
        XCTAssertNil(image)
        XCTAssertEqual(server.asked.count, 0)
        _ = await first.load(key(1), urgency: .inView)
        let later = PlexPictures(client: server, disk: disk)
        image = await later.kept(key(1))
        XCTAssertNotNil(image)
        XCTAssertTrue(later.ready(key(1)) === image)
        XCTAssertEqual(server.asked.count, 1)
    }

    func testADamagedFileIsThrownAwayAndAskedForAgain() async {
        let server = server(), disk = PXData.disk(self)
        _ = await PlexPictures(client: server, disk: disk).load(key(1), urgency: .inView)
        let name = PlexDisk.name([key(1).server.raw, key(1).path, "380x570"])
        XCTAssertNotNil(disk.read(key(1).server, name, .picture, limit: 1 << 20))
        disk.write(Data("damaged".utf8), key(1).server, name, .picture, generation: disk.generation(PXNet.key))
        let again = await PlexPictures(client: server, disk: disk).load(key(1), urgency: .inView)
        XCTAssertNotNil(again)
        XCTAssertEqual(server.asked.count, 2)
    }

    func testAFewAtOnceAndWhatIsInViewGoesFirst() async {
        let first = PXData.Door(), rest = PXData.Door(), server = PXData(), data = Self.png(38, 57)
        server.reply = { one in
            try await (one.query["url"]!.contains("/0/") ? first : rest).pass()
            return data
        }
        let pictures = PlexPictures(client: server, disk: PXData.disk(self))
        var tasks = (0..<4).map { number in Task { await pictures.load(self.key(number), urgency: .ahead) } }
        var ok = await PXData.until { server.asked.count == 4 }
        XCTAssertTrue(ok)
        tasks += (10..<13).map { number in Task { await pictures.load(self.key(number), urgency: .ahead) } }
        ok = await PXData.until { pictures.waitingForServer == 3 }
        XCTAssertTrue(ok)
        tasks.append(Task { await pictures.load(self.key(20), urgency: .inView) })
        ok = await PXData.until { pictures.waitingForServer == 4 }
        XCTAssertTrue(ok)
        XCTAssertEqual(server.asked.count, 4)
        // One turn comes free: the one in view gets it, though it asked last.
        first.isOpen = true
        ok = await PXData.until { server.asked.count == 5 }
        XCTAssertTrue(ok)
        XCTAssertEqual(server.asked.last?.query["url"], "/library/metadata/20/thumb/1")
        rest.isOpen = true
        for task in tasks { _ = await task.value }
        XCTAssertEqual(server.asked.count, 8)
        XCTAssertEqual(server.peak, 4)
    }

    func testWhatNobodyWaitsForIsGivenUpAndWhatSomebodyStillWantsIsNot() async {
        let door = PXData.Door(), server = PXData(), data = Self.png(38, 57)
        server.reply = { _ in try await door.pass(); return data }
        let pictures = PlexPictures(client: server, disk: PXData.disk(self))
        let gone = Task { await pictures.load(self.key(1), urgency: .inView) }
        let one = Task { await pictures.load(self.key(2), urgency: .inView) }
        let other = Task { await pictures.load(self.key(2), urgency: .inView) }
        var ok = await PXData.until { server.asked.count == 2 }
        XCTAssertTrue(ok)
        try? await Task.sleep(for: .milliseconds(50))
        // As the wall does it: the task first, then the word.
        gone.cancel(); pictures.leave(key(1))
        one.cancel(); pictures.leave(key(2))
        ok = await PXData.until { server.canceled == 1 }
        XCTAssertTrue(ok)
        door.isOpen = true
        let image = await other.value
        XCTAssertNotNil(image)
        XCTAssertEqual(server.canceled, 1)
    }

    func testWhatIsNoPictureLeavesNothingAndIsNotAskedForAgain() async {
        for (what, data) in [("html", Data("<!doctype html><p>Sign in".utf8)), ("empty", Data()), ("giant", Self.png(1, 1).replacingSize(20_000, 20_000))] {
            let server = server(data), disk = PXData.disk(self), pictures = PlexPictures(client: server, disk: disk)
            for _ in 0..<3 {
                let image = await pictures.load(key(1), urgency: .inView)
                XCTAssertNil(image, what)
            }
            XCTAssertEqual(server.asked.count, 1, what)
            XCTAssertEqual(disk.bytes(.picture), 0, what)
        }
        // A server that sleeps is asked again later.
        let asleep = PXData()
        asleep.reply = { _ in throw PlexError.unreachable(server: "Den") }
        let pictures = PlexPictures(client: asleep, disk: PXData.disk(self))
        _ = await pictures.load(key(1), urgency: .inView)
        _ = await pictures.load(key(1), urgency: .inView)
        XCTAssertEqual(asleep.asked.count, 2)
    }
}

private extension Data {
    /// A PNG that claims another size (its header rewritten, the header's checksum with it).
    func replacingSize(_ width: UInt32, _ height: UInt32) -> Data {
        var bytes = [UInt8](self)
        for (at, value) in [(16, width), (20, height)] { for i in 0..<4 { bytes[at + i] = UInt8(truncatingIfNeeded: value >> (8 * (3 - i))) } }
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes[12..<29] {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        crc ^= 0xFFFF_FFFF
        for i in 0..<4 { bytes[29 + i] = UInt8(truncatingIfNeeded: crc >> (8 * (3 - i))) }
        return Data(bytes)
    }
}

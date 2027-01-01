import CFFmpeg
import XCTest
@testable import Reel

/// A jump in a recording without an index that runs out of time or meets a damaged place: it may not wait for a key picture that never comes, and a newer
/// jump may not wait for it (check of the cure in 2.0.10, Jan 1 2027).
final class HuntCK210Tests: XCTestCase {
    private typealias Read = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32
    nonisolated(unsafe) private static var read: Read?
    nonisolated(unsafe) private static var io: UnsafeMutablePointer<AVIOContext>?
    nonisolated(unsafe) private static var bad: Range<Int64> = 0..<0
    /// A disk that cannot be read in some bytes of the film.
    private static let hook: Read = { opaque, buffer, size in
        let at = HuntCK210Tests.io!.pointee.pos
        return HuntCK210Tests.bad.overlaps(at..<at + Int64(size)) ? -EIO : HuntCK210Tests.read!(opaque, buffer, size)
    }
    private var servers: [K207CheckServer] = []
    override func tearDown() { Demuxer.beforeReadOf = nil; servers.forEach { $0.stop() }; servers = []; super.tearDown() }

    private func film(_ name: String, every pictures: Int, _ seconds: Double) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-sc_threshold", "0", "-g", "\(pictures)", "-keyint_min", "\(pictures)", "-r", "25", "-c:a", "aac"], seconds: seconds)
    }
    private func serve(_ url: URL, rtt: Double) throws -> URL {
        let s = try K207CheckServer(try Data(contentsOf: url), seed: 5) { $0.rtt = rtt }
        servers.append(s)
        return s.url
    }
    /// The first picture that comes out after a jump (nil: none to the end of the film).
    private func landing(_ d: Demuxer, _ seconds: Double) throws -> Double? {
        try d.seek(to: seconds)
        var failed = 0
        while failed < 20 {
            switch d.readPacket() {
            case .packet(let p): if p.streamIndex == 0 { return Double(p.pointer.pointee.pts) / 90_000 - d.startOffsetSeconds }
            case .failure: failed += 1; d.readAgainAfterFailure()
            case .endOfStream: return nil
            }
        }
        return nil
    }

    func testOneKeyPictureBeforeADamagedPlace() throws {
        let file = try film("ck210-one.ts", every: 99_999, 180), d = try Demuxer(url: file)
        let size = Double(try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)), io = try XCTUnwrap(d.context.pointee.pb)
        Self.io = io; Self.read = io.pointee.read_packet; Self.bad = Int64(size * 100 / 180)..<Int64(size * 101 / 180)
        io.pointee.read_packet = Self.hook
        XCTAssertEqual(try XCTUnwrap(try landing(d, 150), "no picture to the end of the film"), 0, accuracy: 0.1)
    }

    func testOneKeyPictureOnASlowDisk() throws {
        let d = try Demuxer(url: try film("ck210-one.ts", every: 99_999, 180))
        Demuxer.beforeReadOf = { _ in usleep(300) }
        XCTAssertEqual(try XCTUnwrap(try landing(d, 170), "no picture to the end of the film"), 0, accuracy: 0.1)
    }

    /// An ordinary film (a key picture every ten seconds), behind its last key picture, on a very slow line.
    func testTheLastSecondsOnAVerySlowLine() throws {
        let d = try Demuxer(url: try serve(try film("ck210-gop10.ts", every: 250, 180), rtt: 2))
        XCTAssertNotNil(try landing(d, 177), "no picture to the end of the film")
    }

}

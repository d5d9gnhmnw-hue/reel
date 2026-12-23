import XCTest
@testable import Reel

/// Audit finding 19: AVI files with "rec " lists, and files whose data is all zeros.
final class HuntI1AVITests: XCTestCase {
    private func le(_ v: Int) -> Data { var x = UInt32(v).littleEndian; return withUnsafeBytes(of: &x) { Data($0) } }
    private func tag(_ s: String) -> Data { Data(s.utf8) }
    private func chunk(_ id: String, _ body: Data) -> Data { tag(id) + le(body.count) + body }

    private func write(_ data: Data, _ name: String) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-i1-avi-\(UUID().uuidString.prefix(8))", isDirectory: true)
        ScratchFiles.removeAtExit(dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    /// Sound and picture grouped in "rec " lists, with an index entry for each list as well as for each chunk.
    private func groupedAVI() -> Data {
        var movi = tag("movi")
        var index = Data()
        for n in 0..<8 {
            let picture = chunk("00dc", Data(repeating: UInt8(n), count: 8)), sound = chunk("01wb", Data(repeating: UInt8(n), count: 8))
            let group = tag("rec ") + picture + sound
            let at = movi.count
            movi += tag("LIST") + le(group.count) + group
            index += tag("rec ") + le(1) + le(at) + le(group.count)
            index += tag("00dc") + le(16) + le(at + 12) + le(8)
            index += tag("01wb") + le(16) + le(at + 28) + le(8)
        }
        let body = tag("AVI ") + tag("LIST") + le(movi.count) + movi + chunk("idx1", index)
        return tag("RIFF") + le(body.count) + body
    }

    func testAFileWithRecListsIsNotCalledDamaged() throws {
        let verdict = AVIIndexCheck.check(try write(groupedAVI(), "grouped.avi"))
        XCTAssertGreaterThanOrEqual(verdict.checked, 16)
        XCTAssertEqual(verdict.mismatched, 0)
        XCTAssertNil(verdict.cutAt)
    }

    func testAFileOfZerosAfterTheHeaderIsGivenUpAtOnce() throws {
        let url = try write(tag("RIFF") + le(0) + tag("AVI "), "zeros.avi")
        XCTAssertEqual(truncate(url.path, 64 * 1024 * 1024), 0)
        let started = Date()
        XCTAssertEqual(AVIIndexCheck.check(url), AVIIndexCheck.Verdict())
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }
}

import XCTest
@testable import Reel

/// `--plex-bench`: who it talks to, and how it judges a number. (The numbers themselves come from a release build.)
final class PlexBenchTests: XCTestCase {
    private func address(_ text: String) -> URL? { PlexBench.address(in: ["Reel", "--plex-bench", text]) }

    func testOnlyTheStandInOnThisMacIsTaken() {
        XCTAssertNotNil(address("http://127.0.0.1:52114"))
        for other in ["http://127.0.0.1:32400", "http://127.0.0.1:32412", "http://127.0.0.1:32469", "http://127.0.0.1", "http://localhost:52114",
                      "http://192.168.1.2:52114", "http://example.com:52114", "http://name@127.0.0.1:52114", "file:///tmp/x", ""] {
            XCTAssertNil(address(other), other)
        }
        XCTAssertNil(PlexBench.address(in: ["Reel", "--plex-bench"]))
    }

    func testAMissedTargetIsSaidAndCounted() {
        let made = PlexBench.report(["B1": .init(value: 4), "B3": .init(value: 16), "C2": .init(value: 12, note: "why"), "B4": .init(value: 0)])
        XCTAssertEqual(made.missed, ["B1, 4 ms", "C2, 12 MB"], "99 of 100 must be under 4 ms; a standstill may be 16")
        XCTAssertEqual(made.lines.count, 23)
        XCTAssertTrue(made.lines.first { $0.hasPrefix("B3") }!.contains("ok"))
        XCTAssertTrue(made.lines.first { $0.hasPrefix("C2") }!.hasSuffix("MISSED  why"))
        XCTAssertTrue(made.lines.first { $0.hasPrefix("A1") }!.hasSuffix("not built yet"))
        XCTAssertEqual(made.lines.filter { $0.hasSuffix("not built yet") }.count, 19)
    }

    /// B1 is measured in the standard window and with 14 columns; the one nearer to its limit counts.
    func testTheWorseOfTheTwoWindowsIsJudged() {
        let standard = PlexBench.Scrolled(columns: 7, percentile99: 2, worst: 5), wide = PlexBench.Scrolled(columns: 14, percentile99: 4.1, worst: 5)
        XCTAssertEqual(PlexBench.Scrolled.worse(standard, wide).columns, 14)
        XCTAssertEqual(PlexBench.Scrolled.worse(wide, standard).columns, 14)
        let standstill = PlexBench.Scrolled(columns: 7, percentile99: 1, worst: 8.5)
        XCTAssertEqual(PlexBench.Scrolled.worse(standstill, wide).columns, 7, "one long frame counts as well")
        XCTAssertTrue(standard.passes)
        XCTAssertFalse(wide.passes)
        XCTAssertFalse(standstill.passes)
        XCTAssertFalse(PlexBench.Scrolled(percentile99: 4, worst: 5).passes, "under 4, not 4")
    }

    /// C1 has to see the unpacked pictures, wherever the system keeps them.
    func testPicturesInMemoryAreCounted() throws {
        let row = PlexBench.held(try (0..<3).map { _ in
            try XCTUnwrap(CGContext(data: nil, width: 300, height: 450, bitsPerComponent: 8, bytesPerRow: 1_216, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)?.makeImage())
        })
        XCTAssertEqual(row, 3 * 1_216 * 450 / 1_048_576, accuracy: 0.001)
    }

    /// The same pictures cost the same, however much of them macOS charges to the app just then: here 64 MB that are mapped and filled, and not one page of them is charged, as with pictures on
    /// the screen. (C1 jumped between 270 and 600 MB by it: the footprint already had what the bench added.)
    @MainActor func testPicturesThatAreNotChargedAreCountedOnce() throws {
        let size = mach_vm_size_t(64 << 20), tag = Int32(bitPattern: UInt32(VM_MEMORY_COREGRAPHICS_DATA) << 24)
        _ = PlexBench.takePixels()
        let before = LibraryDebug.footprintMegabytes()
        var first: mach_vm_address_t = 0, second: mach_vm_address_t = 0
        XCTAssertEqual(mach_vm_allocate(mach_task_self_, &first, size, VM_FLAGS_ANYWHERE | tag), KERN_SUCCESS)
        memset(UnsafeMutableRawPointer(bitPattern: UInt(first)), 7, Int(size))
        // The same memory at another address, and the first one gone: nobody has touched it there.
        var entry: mach_port_t = 0, length = size
        XCTAssertEqual(mach_make_memory_entry_64(mach_task_self_, &length, first, VM_PROT_READ | VM_PROT_WRITE, &entry, 0), KERN_SUCCESS)
        XCTAssertEqual(mach_vm_map(mach_task_self_, &second, size, 0, VM_FLAGS_ANYWHERE | tag, entry, 0, 0, VM_PROT_READ | VM_PROT_WRITE, VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE), KERN_SUCCESS)
        mach_vm_deallocate(mach_task_self_, first, size)
        mach_port_deallocate(mach_task_self_, entry)
        XCTAssertLessThan(LibraryDebug.footprintMegabytes() - before, 16, "the case itself: mapped and not charged")
        let taken = PlexBench.takePixels()
        XCTAssertGreaterThanOrEqual(taken.mapped, 64)
        XCTAssertEqual(taken.unread, 0)
        XCTAssertEqual(LibraryDebug.footprintMegabytes() - before, 64, accuracy: 6, "read: all of it")
        _ = PlexBench.takePixels()
        XCTAssertEqual(LibraryDebug.footprintMegabytes() - before, 64, accuracy: 6, "and not twice")
        mach_vm_deallocate(mach_task_self_, second, size)
        XCTAssertLessThan(LibraryDebug.footprintMegabytes() - before, 6)
    }

    /// Real pictures are found where they are looked for, and are gone when they are let go.
    func testThePixelsOfPicturesAreFound() throws {
        let before = PlexBench.takePixels().mapped
        var row: [CGImage]? = try (0..<8).map { _ in
            let context = try XCTUnwrap(CGContext(data: nil, width: 1_024, height: 2_048, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 1_024, height: 2_048))
            return try XCTUnwrap(context.makeImage())
        }
        XCTAssertEqual(PlexBench.takePixels().mapped - before, 64, accuracy: 4)
        XCTAssertEqual(row?.count, 8)
        row = nil
        XCTAssertLessThan(PlexBench.takePixels().mapped - before, 4)
    }

    func testAStandInTitleIsRead() {
        let title = PlexBenchStand.title(["ratingKey": "100001", "title": "A Film", "year": 1999, "duration": 6_000_000, "viewOffset": 3_000_000, "thumb": "/library/metadata/100001/thumb/1"])
        XCTAssertEqual(title?.duration, 6_000)
        XCTAssertEqual(title?.place, 3_000)
        XCTAssertEqual(title?.watched, .partly(left: 0))
        XCTAssertNil(PlexBenchStand.title(["title": "no key"]))
    }
}

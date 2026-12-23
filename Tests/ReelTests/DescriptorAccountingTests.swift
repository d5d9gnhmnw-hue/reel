import XCTest
@testable import Reel

/// Descriptor accounting for the soak (Dec 19 2026): several soaks failed "descriptors trending up". The cause was one lazy step
/// (Core Image / Metal shader libraries and caches, about 12 to 16 descriptors, opened once on the first picture rendered through
/// Core Image) that landed in the last quarter of a run. These tests pin the accounting and the rule.
final class DescriptorAccountingTests: XCTestCase {
    private let cache = [
        "vnode /System/Library/Frameworks/CoreImage.framework/Versions/A/Resources/ci_filters.metallib",
        "vnode /System/Library/Frameworks/CoreImage.framework/Versions/A/Resources/ci_stdlib.metallib",
        "vnode /private/var/folders/xx/C/com.apple.metal/1_2/functions1.data",
        "vnode /private/var/folders/xx/C/com.apple.metal/1_2/functions1.list",
        "netpolicy",
    ]

    private func table(_ values: [String]) -> [Int32: String] {
        var t: [Int32: String] = [:]
        for (i, v) in values.enumerated() { t[Int32(i)] = v }
        return t
    }

    func testSnapshotSeesAPipeAndAFileAndTheDiffNamesThem() throws {
        let before = DescriptorAccounting.snapshot()
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        let file = open("/dev/null", O_RDONLY)
        defer { close(fds[0]); close(fds[1]); close(file) }
        let after = DescriptorAccounting.snapshot()
        XCTAssertEqual(after.count, before.count + 3)
        let diff = DescriptorAccounting.diff(before, after)
        XCTAssertTrue(diff.added.contains { $0.contains("2× pipe") }, "\(diff.added)")
        XCTAssertTrue(diff.added.contains { $0.contains("vnode /dev/null") }, "\(diff.added)")
        XCTAssertTrue(diff.removed.isEmpty)
    }

    func testLazySystemCachesAreNotCountedButEveryOtherDescriptorIs() {
        let own = ["pipe", "vnode /tmp/some-file", "socket family=2 type=1 proto=6", "kqueue"]
        XCTAssertEqual(DescriptorAccounting.leakRelevantCount(table(cache + own)), own.count)
        XCTAssertEqual(DescriptorAccounting.leakRelevantCount(table(own)), own.count)
        // The same system file opened a second time is a leak, not a cache.
        XCTAssertEqual(DescriptorAccounting.leakRelevantCount(table(cache + [cache[0]] + own)), own.count + 1)
        // Two pipes are two pipes.
        XCTAssertEqual(DescriptorAccounting.leakRelevantCount(table(["pipe", "pipe"])), 2)
    }

    /// The failing seed 5120 shape: 24 samples (a 120 s soak), 4 own descriptors, and the 16-descriptor Core Image and Metal step arriving at
    /// sample 20 (t+100 s). The raw total reads +15; the leak-relevant count reads 0.
    func testALateLazyStepNoLongerFailsTheRuleButALeakStill() {
        func series(step: Int, leakPerSample: Int) -> (all: [Double], relevant: [Double]) {
            var all: [Double] = [], relevant: [Double] = []
            for i in 0..<24 {
                var rows = ["vnode /dev/null", "vnode /tmp/log", "vnode /tmp/log2", "vnode /tmp/media.mp4"]
                if i >= step { rows += (0..<16).map { "vnode /System/Library/Frameworks/CoreImage.framework/Resources/lib\($0).metallib" } }
                rows += (0..<(i * leakPerSample)).map { _ in "pipe" }
                let t = table(rows)
                all.append(Double(t.count)); relevant.append(Double(DescriptorAccounting.leakRelevantCount(t)))
            }
            return (all, relevant)
        }
        let late = series(step: 20, leakPerSample: 0)
        XCTAssertGreaterThan(DescriptorAccounting.quarterTrend(late.all), DescriptorAccounting.trendLimit, "the old rule misreads the step")
        XCTAssertLessThanOrEqual(DescriptorAccounting.quarterTrend(late.relevant), DescriptorAccounting.trendLimit)
        // The injected leak: one descriptor per 5 s sample (far less than one per action) must still fail, with or without the step.
        for step in [3, 20, 99] {
            let leaking = series(step: step, leakPerSample: 1)
            XCTAssertGreaterThan(DescriptorAccounting.quarterTrend(leaking.relevant), DescriptorAccounting.trendLimit, "a leak of one per sample hides behind a step at \(step)")
        }
    }

    /// Run the action that opened the step alone in a loop: after the warm-up render the count is flat (a bounded cache, not a leak).
    func testSaveFrameLoopIsFlatAfterTheFirstRender() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let source = try Fixtures.make("fd-loop.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 2)
        for _ in 0..<3 { _ = try await FrameExporter.render(url: source, info: nil, engine: .native, seconds: 0.5) }
        let warm = DescriptorAccounting.leakRelevantCount(DescriptorAccounting.snapshot())
        for i in 0..<60 { _ = try await FrameExporter.render(url: source, info: nil, engine: i % 2 == 0 ? .native : .extended, seconds: 0.5) }
        try await Task.sleep(nanoseconds: 500_000_000)
        let after = DescriptorAccounting.leakRelevantCount(DescriptorAccounting.snapshot())
        XCTAssertLessThanOrEqual(after - warm, 2, "60 more frames left \(after - warm) descriptors open")
    }

    /// Seed 90457's thread series (17 samples): busy at 51 to 35, a stretch with nothing open (a failed disc open) at 16 in the second quarter, busy again at 47 to 52 in the last.
    func testNothingOpenThreadsAreJudgedAgainstNothingOpenOnly() {
        let counts: [Double] = [51, 39, 34, 35, 21, 16, 16, 16, 16, 51, 50, 47, 43, 52, 48, 46, 47]
        let emptyIndexes = Set(5...8)
        func tagged(_ values: [Double], tag: Bool) -> [(value: Double, mix: String)] {
            values.enumerated().map { ($0.element, "extended/picture" + (tag && emptyIndexes.contains($0.offset) ? "/nothing-open" : "/busy")) }
        }
        XCTAssertGreaterThan(ThreadOwners.trendByMix(tagged(counts, tag: false)), 8, "the old reading: a failure")
        XCTAssertLessThanOrEqual(ThreadOwners.trendByMix(tagged(counts, tag: true)), 8)
        // A real thread leak (one thread per sample) in the busy state still fails with the tags.
        // (Needs at least three busy samples in both quarters: a stretch with nothing open that fills a whole quarter leaves that quarter unjudged.)
        var longRun = counts + counts + counts, longEmpty = Set<Int>()
        for i in stride(from: 5, to: longRun.count, by: 12) { longEmpty.insert(i); longEmpty.insert(i + 1); longRun[i] = 16; longRun[i + 1] = 16 }
        let flat = longRun.enumerated().map { (value: $0.element, mix: "extended/picture" + (longEmpty.contains($0.offset) ? "/nothing-open" : "/busy")) }
        let leaking = longRun.enumerated().map { (value: $0.element + ($0.offset >= 0 ? Double($0.offset) : 0), mix: "extended/picture" + (longEmpty.contains($0.offset) ? "/nothing-open" : "/busy")) }
        XCTAssertLessThanOrEqual(ThreadOwners.trendByMix(flat), 8)
        XCTAssertGreaterThan(ThreadOwners.trendByMix(leaking), 8)
    }
}

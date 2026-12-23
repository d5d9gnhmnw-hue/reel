import AppKit
import AVFoundation
import XCTest
@testable import Reel

/// Round 5: display lookup, window lifetime, chapters, subtitle text and sibling files.
@MainActor
final class BugHunt5Tests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("BugHunt5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    // MARK: EDR

    /// A video layer inside a window whose content view is not layer-backed (the layer lives in a child view)
    /// must still resolve to its own window, not to whichever window happens to be key.
    func testDisplayLookupFindsTheWindowOfALayerInAChildView() {
        _ = NSApplication.shared
        let mine = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        mine.isReleasedWhenClosed = false; other.isReleasedWhenClosed = false
        let plain = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))   // not layer-backed
        mine.contentView = plain
        let child = NSView(frame: plain.bounds)
        child.wantsLayer = true
        plain.addSubview(child)
        let video = CALayer()
        child.layer?.addSublayer(video)
        XCTAssertNil(plain.layer)
        XCTAssertTrue(EDR.window(containing: video) === mine, "the layer's own window was not found")
        _ = other
    }

    // MARK: Window lifetime

    func testPatternWindowReleasesItsModelWhenClosed() async throws {
        _ = NSApplication.shared
        let before = HDRPatternModel.liveCount
        for _ in 0..<3 {
            HDRPatternWindow.show()
            HDRPatternWindow.window?.close()
        }
        for _ in 0..<20 where HDRPatternModel.liveCount > before { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(HDRPatternModel.liveCount, before, "closed pattern windows keep their models alive")
    }

    // MARK: Chapters

    /// Chapter titles must not depend on the file itself carrying tags.
    func testChapterTitlesSurviveAFileWithoutGlobalMetadata() throws {
        let url = scratch.appendingPathComponent("ch.ffmeta")
        try ";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=1000\ntitle=First\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=1000\nEND=3000\ntitle=Second\n"
            .write(to: url, atomically: true, encoding: .utf8)
        let info = try MediaProbe.probe(url)
        XCTAssertEqual(info.chapters.map(\.title), ["First", "Second"])
    }

    // MARK: Subtitle text

    func testEscapedEntitiesAreDecodedOnce() {
        XCTAssertEqual(SubtitleText.stripMarkup("&amp;lt;b&amp;gt;"), "&lt;b&gt;")
    }

    func testAngleBracketsThatAreNotTagsSurvive() {
        XCTAssertEqual(SubtitleText.stripMarkup("I <3 you, 2 > 1"), "I <3 you, 2 > 1")
        XCTAssertEqual(SubtitleText.stripMarkup("<i>Wait</i> x < y and y > z"), "Wait x < y and y > z")
    }

    func testASSDrawingCommandsAreNotShownAsText() {
        let line = "0,0,Default,,0,0,0,,{\\p1}m 0 0 l 100 0 100 100 0 100{\\p0}Hello"
        XCTAssertEqual(SubtitleText.plainText(fromASSLine: line), "Hello")
    }

    func testLatin1SubtitleFileIsReadAsText() throws {
        let url = scratch.appendingPathComponent("latin1.srt")
        var data = Data("1\n00:00:01,000 --> 00:00:02,000\nCaf".utf8)
        data.append(0xE9)
        data.append(Data(" na".utf8)); data.append(0xEF); data.append(Data("ve\n\n".utf8))
        try data.write(to: url)
        let cues = try SubtitleFile.load(url)
        XCTAssertEqual(cues.first?.text, "Café naïve")
    }

    // MARK: Sibling subtitle files

    func testSiblingsDoNotIncludeAnotherEpisodesSubtitles() throws {
        let video = scratch.appendingPathComponent("Show.mkv")
        for name in ["Show.mkv", "Show.srt", "Show.en.srt", "Show 2.srt", "Show 2.en.srt", "Showdown.srt", "Show_fr.srt"] {
            try Data().write(to: scratch.appendingPathComponent(name))
        }
        let names = SubtitleFile.siblings(of: video).map(\.lastPathComponent)
        XCTAssertEqual(Set(names), ["Show.srt", "Show.en.srt", "Show_fr.srt"])
    }

    // MARK: Queues (looked for races, none found; kept as regression cover)

    func testBlockedProducersAndConsumersWakeOnCloseAndFlush() {
        let full = BoundedQueue<Int>(capacity: 1)
        full.push(1)
        let pushed = expectation(description: "blocked push returns")
        var pushResult = true
        DispatchQueue.global().async { pushResult = full.push(2); pushed.fulfill() }
        usleep(50_000)
        full.close()
        wait(for: [pushed], timeout: 2)
        XCTAssertFalse(pushResult)
        XCTAssertEqual(full.pop(), 1, "a closed queue still hands out what it holds")
        XCTAssertNil(full.pop())

        let flushed = BoundedQueue<Int>(capacity: 2)
        flushed.push(1); flushed.push(2)
        let freed = expectation(description: "push proceeds after flush")
        DispatchQueue.global().async { flushed.push(3); freed.fulfill() }
        usleep(50_000)
        flushed.removeAll()
        wait(for: [freed], timeout: 2)
        XCTAssertEqual(flushed.tryPop(), 3)

        let empty = BoundedQueue<Int>(capacity: 2)
        let popped = expectation(description: "blocked pop returns")
        var value: Int? = 7
        DispatchQueue.global().async { value = empty.pop(); popped.fulfill() }
        usleep(50_000)
        empty.close()
        wait(for: [popped], timeout: 2)
        XCTAssertNil(value)
    }
}

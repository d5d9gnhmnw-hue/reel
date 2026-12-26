import XCTest
@testable import Reel

/// Sync Subtitles to Sound offers the download it asks for.
@MainActor
final class HuntG15SyncSheetTests: XCTestCase {
    func testTheSheetCanDownloadTheLanguage() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Reel/Views/SyncSubtitlesSheet.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("choices.download()"))
        XCTAssertTrue(source.contains("choices.canDownload"))
    }

    func testTheButtonIsLiveOnlyBeforeAndBetweenRuns() async {
        let stub = StubTranscriber()
        let choices = GenerateSubtitlesChoices(transcriber: stub)
        stub.supported.append(Locale(identifier: "fr_FR"))
        await choices.load(trackLanguage: "fra")
        XCTAssertFalse(choices.canGenerate)
        var sync = SubtitleSyncState()
        XCTAssertTrue(SyncSubtitlesSheet.offersDownload(canDownload: choices.canDownload, sync: sync))
        XCTAssertFalse(SyncSubtitlesSheet.offersDownload(canDownload: false, sync: sync))
        sync.phase = .finished
        XCTAssertFalse(SyncSubtitlesSheet.offersDownload(canDownload: true, sync: sync))
    }
}

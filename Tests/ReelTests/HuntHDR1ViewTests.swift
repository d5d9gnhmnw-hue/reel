import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The parts of the player window and the sheets that need a device, a file or a stream to open: their views in a real window, with sample content.
/// That each sheet gets its interface and its request where the app opens it is in HuntHDR1SourceTests.
final class HuntHDR1ViewTests: HDR1Case {
    func testEveryPartOfThePlayerFollowsTheSetting() throws {
        try check(HDRWholeInterface.scenes.map { scene in
            Self.hosted(scene.name, scene.size, pictures: Self.pictures[scene.name] ?? [], least: 20) { scene.make(HDRWholeInterface.sampleModel()) }
        })
    }

    func testEverySheetFollowsTheSetting() throws {
        try check(try sheets())
    }

    /// The same as the window in front, with the accent color in switches, default buttons and selections.
    func testEverySheetInFrontFollowsTheSetting() throws {
        HDR1Front.set(true)
        try check(try sheets(), look: ", in front")
    }

    /// The owner's wish (Dec 24 2026): ordinary text has the whole brightness, wherever it is: in a list, in a form, beside a switch.
    func testOrdinaryTextReachesTheLevelItselfEverywhere() throws {
        let library = SampleWindows.libraryModelNow(), entry = try XCTUnwrap(library.groups.flatMap(\.items).first { !$0.isMissing })
        let kinds: [Kind] = [
            Self.hosted("Text: playlist row", CGSize(width: 300, height: 60)) { AnyView(PlaylistRow(url: URL(fileURLWithPath: "/tmp/MMMM MMMM.mkv"), isCurrent: false, isPlaying: false, isSelected: false).padding(8)) },
            Self.hosted("Text: Library list row", CGSize(width: 700, height: 40)) { AnyView(LibraryListRow(item: entry, model: library)) },
            Self.hosted("Text: switch", CGSize(width: 300, height: 40)) { AnyView(Toggle("MMMM MMMM", isOn: .constant(false)).toggleStyle(.checkbox)) },
            Self.hosted("Text: form", CGSize(width: 400, height: 200)) {
                AnyView(Form { LabeledContent("MMMM MMMM") { EmptyView() }; Text("MMMM MMMM") }.formStyle(.grouped))
            },
        ]
        for kind in kinds {
            let on = try read(kind, .maximum)
            XCTAssertEqual(on.peak, Float(Self.headroom), accuracy: Float(Self.headroom) * 0.03, kind.name)
        }
    }

    /// Left out: album art is a picture, not a mark.
    private static let pictures: [String: [CGRect]] = ["Music Now Playing": [CGRect(x: 36, y: 20, width: 242, height: 242)],
                                                       // The row that says how bright the interface is: other words with Off.
                                                       "Statistics overlay": [CGRect(x: 60, y: 340, width: 400, height: 20)]]

    private func sheets() throws -> [Kind] {
        let file = URL(fileURLWithPath: "/tmp/Sample.mkv")
        var list: [Kind] = [
            Self.hosted("Convert", ConvertSheet.size) {
                AnyView(ConvertSheet(model: ConvertSheetModel(mode: .convert, source: file), onCancel: {}, onConvert: { _ in }, onChooseFile: {}, readsTheFile: false))
            },
            Self.hosted("Export Clip", ConvertSheet.size) {
                AnyView(ConvertSheet(model: ConvertSheetModel(mode: .clip, source: file), onCancel: {}, onConvert: { _ in }, onChooseFile: {}, readsTheFile: false))
            },
            Self.hosted("Extract Audio", ConvertSheet.size) {
                AnyView(ConvertSheet(model: ConvertSheetModel(mode: .extractAudio, source: file), onCancel: {}, onConvert: { _ in }, onChooseFile: {}, readsTheFile: false))
            },
            Self.hosted("Export Animated GIF", GifExportSheet.size) {
                AnyView(GifExportSheet(model: GifExportModel(source: file, rangeStart: 0, rangeEnd: 5, aspect: 16.0 / 9), onClose: {}, onExport: {}, onReveal: {}))
            },
            Self.hosted("Question at quitting", QuitSaving.size) { AnyView(QuitSavingView(state: QuitSaving())) },
            Self.hosted("Smart folder editor", SmartFolderEditorSheet.size) {
                AnyView(SmartFolderEditorSheet(folder: SmartFolder(name: "Films", rules: [.watch(.unwatched)]), save: { _ in }, cancel: {}))
            },
            Self.hosted("Edit several files", BatchEditSheet.size) { AnyView(BatchEditSheet(model: BatchEditModel(urls: [file, URL(fileURLWithPath: "/tmp/Other.mp4")]), close: {})) },
            Self.hosted("Audio effects popover", CGSize(width: 480, height: 440)) {
                AnyView(AudioEffectsSettingsSection(audio: AudioSettings(defaults: MemoryDefaults())).editor.frame(width: 460).padding(.vertical, 6))
            },
            Self.hosted("Export Log choices", CGSize(width: 420, height: 62)) { AnyView(LogExportAccessory(choices: LogExportChoices())) },
            Self.hosted("Podcasts with a feed", PodcastView.size) {
                let store = PodcastStore(defaults: MemoryDefaults(), secrets: nil)
                let feed = """
                <?xml version="1.0"?><rss version="2.0"><channel><title>Harbor Stories</title>
                <item><title>The first tide</title><guid>a</guid><enclosure url="https://example.com/a.mp3" type="audio/mpeg"/></item>
                <item><title>Lights on the water</title><guid>b</guid><enclosure url="https://example.com/b.mp3" type="audio/mpeg"/></item></channel></rss>
                """
                let model = PodcastModel(store: store, fetch: { _ in Data(feed.utf8) })      // nothing is fetched
                model.newAddress = "https://example.com/feed.xml"
                model.subscribe()
                return AnyView(PodcastView(model: model))
            },
            Self.hosted("Find Subtitles Online, results", CGSize(width: 580, height: 450)) {
                let model = HDRWholeInterface.sampleModel()
                model.online.phase = .results
                model.online.query = OnlineSubtitleQuery(movieHash: "8e245d9679d31e12", title: "Sample", year: 2019)
                model.online.results = (1...3).map {
                    OnlineSubtitleResult(fileID: $0, fileName: "Sample \($0).srt", language: "en", release: "Sample.2019.\($0)", downloadCount: 1200 * $0, hearingImpaired: $0 == 1, fromTrusted: $0 == 2, hashMatch: $0 == 3)
                }
                return AnyView(SubtitleSearchSheet(model: model).padding(10))
            },
            Self.hosted("A waiting conversion", CGSize(width: 580, height: 78)) {
                AnyView(ConversionRow(job: ConversionJob(title: "Sample.mkv to MP4", request: ConvertRequest(source: file, destination: URL(fileURLWithPath: "/tmp/Sample.mp4"))), queue: .shared))   // never run
            },
            Self.hosted("Library as a list", LibraryView.defaultSize) {
                let model = SampleWindows.libraryModelNow()
                model.viewMode = .list
                return AnyView(LibraryView(model: model).onDisappear { model.viewMode = .grid })
            },
            Self.hosted("Library, empty", LibraryView.defaultSize) {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-hdr1-\(UUID().uuidString)")
                return AnyView(LibraryView(model: LibraryModel(store: LibraryStore(directory: folder), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults())))
            },
        ]
        let other = SampleWindows.shortcutEditor(.recording), editor = SampleWindows.shortcutEditor()
        other.record(ShortcutBinding(key: "9", flags: [.command]))
        let data = try other.exportData()
        let shortcuts = ShortcutImportChoices(plan: try editor.planImport(data), replacement: try editor.planReplacement(data))
        list.append(Self.hosted("Import Shortcuts", ShortcutImportSheet.size) { AnyView(ShortcutImportSheet(model: shortcuts) { _ in }) })
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let real = try Fixtures.make("hdr1-details.mkv", ["-c:v", "mpeg4", "-c:a", "aac", "-metadata", "title=Sample"], seconds: 2)
        list.append(Self.hosted("Edit Details", EditDetailsSheet.size) { AnyView(EditDetailsSheet(model: EditDetailsModel(url: real, container: "matroska,webm"), onClose: {})) })
        return list
    }
}

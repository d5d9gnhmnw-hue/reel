import AppKit
import XCTest
@testable import Reel

/// Things that only break with the weekend lanes (X1 network/audio/subtitles, X2 convert/record/discs/stream, T convert/audio/disc options) in one
/// build with the 0.1.44 lanes (360°, music, Library, Media Info, shortcuts, AirPlay, captions).
@MainActor
final class MergeM4Tests: XCTestCase {
    private var scratch: URL!
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-m4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func ffmpeg(_ args: [String]) throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        p.standardError = Pipe(); p.standardOutput = Pipe()
        try p.run(); p.waitUntilExit()
    }

    // MARK: 1. Convert for AirPlay (0.1.44) through the queue with X2's naming and quit rules and T's pause

    /// The AirPlay copy is a job of the ordinary queue: a name another job is about to write is taken, so it gets a numbered name and the copy
    /// that comes back is the numbered one; cancelling the waiting task cancels the job and leaves no file; Quit ends everything including a paused job.
    func testConvertForAirPlayGetsANumberedNameWhenTheNameIsTakenAndQuitCancelsIt() async throws {
        let source = scratch.appendingPathComponent("Clip.mp4")
        try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=120", "-c:v", "libx264", "-preset", "ultrafast", source.path])
        try reelSkipUnless(FileManager.default.fileExists(atPath: source.path), "could not make the fixture")
        let queue = ConversionQueue.shared
        queue.cancelAllAndWait()
        let held = scratch.appendingPathComponent("Clip (AirPlay).mp4")
        var first = ConvertRequest(source: source, destination: held, preset: .appleH264); first.container = .mp4
        let holder = queue.enqueue(first)
        XCTAssertNotNil(ConversionQueueAirPlayConverter.shared.unavailableReason, "the menu says why while a conversion runs")
        let before = queue.jobs.count
        let task = Task { try await ConversionQueueAirPlayConverter.shared.prepareAirPlayCopy(of: source) { _ in } }
        for _ in 0..<200 where queue.jobs.count <= before { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(queue.jobs.count, before, "jobs: \(queue.jobs.map { ($0.title, $0.request.destination.lastPathComponent, $0.request.title ?? "-") })")
        let airplay = try XCTUnwrap(queue.jobs.first { $0.id != holder.id && $0.request.title?.hasSuffix("for AirPlay") == true })
        XCTAssertEqual(airplay.request.destination.lastPathComponent, "Clip (AirPlay) 2.mp4", "a name the first job is writing is not reused")
        // T: pausing the waiting copy and resuming it changes nothing about its name.
        queue.pause(airplay)
        XCTAssertTrue(airplay.isPaused)
        queue.resume(airplay)
        XCTAssertFalse(airplay.isPaused)
        // X2: quit cancels all, paused or not.
        queue.pause(airplay)
        XCTAssertTrue(queue.cancelAllAndWait(), "quit ends the running job")
        do { _ = try await task.value; XCTFail("the copy must not come back after quit") } catch is CancellationError {} catch { XCTFail("\(error)") }
        for _ in 0..<200 where !queue.jobs.allSatisfy({ $0.state.isFinal }) { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(airplay.state, .cancelled)
        XCTAssertFalse(airplay.isPaused)
        let names = try FileManager.default.contentsOfDirectory(atPath: scratch.path).sorted()
        XCTAssertEqual(names, ["Clip.mp4"], "no partial or finished file after quit: \(names)")
        queue.clearFinished()
    }

    // MARK: 2. Menus and shortcuts

    /// A submenu whose title shows a value ("Delay for Bluetooth Speaker: +0.15 s") must give its commands the same shortcut id whatever it shows now.
    func testShortcutIdsDoNotDependOnTheOutputDelayInTheSubmenuTitle() {
        let ids = ["Delay for This Output: 0.00 s", "Delay for Bluetooth Speaker: +0.15 s", "Delay for This Output: -1.25 s"].map { title -> String in
            let main = NSMenu(), audio = NSMenu(title: "Audio"), sub = NSMenu(title: title)
            sub.addItem(NSMenuItem(title: "Output Earlier", action: #selector(NSObject.description), keyEquivalent: ""))
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: ""); parent.submenu = sub
            audio.addItem(parent)
            let top = NSMenuItem(title: "Audio", action: nil, keyEquivalent: ""); top.submenu = audio
            main.addItem(top)
            return ShortcutMenuWalker.leaves(of: main).map(\.id).joined(separator: "|")
        }
        XCTAssertEqual(Set(ids).count, 1, "\(ids)")
    }

    /// The Downmix menu holds only its four choices: no line of reason text that the shortcut list would offer as a command.
    func testDownmixMenuHasNoReasonLineThatCouldGetAShortcut() throws {
        let text = try String(contentsOf: root.appendingPathComponent("Sources/Reel/App/TimingMenus.swift"), encoding: .utf8)
        let part = try XCTUnwrap(text.components(separatedBy: "struct DownmixMenu").last?.components(separatedBy: "\nstruct ").first)
        XCTAssertFalse(part.contains("Text(reason)"))
    }

    /// Recently opened discs are names that change with use: never rows of the shortcut list.
    func testRecentDiscEntriesAreNotEditableShortcuts() throws {
        let text = try String(contentsOf: root.appendingPathComponent("Sources/Reel/Shortcuts/ShortcutEditing.swift"), encoding: .utf8)
        XCTAssertTrue(text.contains("\"Recent Discs\""))
    }

    // MARK: 4. Audio: the next song of a gapless chain keeps T's delay of the output and the remembered downmix

    func testGaplessNextSongCarriesTheOutputDelayAndTheRememberedDownmix() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let next = scratch.appendingPathComponent("next.flac")
        prefs.updateRememberedTracks(for: next) { $0.audioDelay = 0.2; $0.downmix = DownmixMode.surroundCompatible.rawValue }
        let model = PlayerModel(preferences: prefs); defer { model.shutdown() }
        model.deviceAudioDelay = 0.15
        XCTAssertEqual(model.gaplessAudioDelay(for: next), 0.35, accuracy: 1e-9, "the file's delay and the output's delay add up, as in the playing engine")
        XCTAssertEqual(model.gaplessAudioDelay(for: scratch.appendingPathComponent("other.flac")), 0.15, accuracy: 1e-9, "a song with no saved delay still gets the output's")
        XCTAssertEqual(model.gaplessDownmix(for: next), .surroundCompatible)
        XCTAssertEqual(model.gaplessDownmix(for: scratch.appendingPathComponent("other.flac")), .automatic)
    }

    // MARK: 5. Redaction in the places 0.1.44 added

    func testMediaInfoCopyAllHidesAnAddressTokenAndLogin() throws {
        let tone = try ProjectionDetectionTests.fixture("tone.flac")
        var info = try MediaProbe.probe(tone)
        info.url = URL(string: "https://owner:SECRETPW@cdn.test/live/index.m3u8?X-Plex-Token=SECRETTOK&quality=hd")!
        let text = MediaInfoText.make(info: info, details: nil, engine: nil, decoding: nil, hardware: nil, speed: nil)
        XCTAssertFalse(text.contains("SECRET"), text)
        XCTAssertTrue(text.contains("cdn.test"))
    }

    func testTheLogWindowNeverHoldsALoginOrASecretValue() {
        let store = LogStore()
        store.record(.warning, "FFmpeg/http", "Opening 'https://owner:SECRETPW@cdn.test/a.m3u8?X-Plex-Token=SECRETTOK&quality=hd' for reading")
        store.record(.error, "Reel", "Could not open rtsp://user:SECRETPW@cam.local/stream")
        store.record(.info, "Reel", "A plain line about a question? and no address")
        let lines = store.snapshot().map(\.message)
        XCTAssertFalse(lines.contains { $0.contains("SECRET") }, "\(lines)")
        XCTAssertTrue(lines.contains { $0.contains("quality=hd") })
        XCTAssertTrue(lines.contains("A plain line about a question? and no address"))
    }

    // MARK: 6. Flags

    /// Every flag the app answers at the command line without a window is in StateIsolation (or it would run on the owner's real settings): the
    /// merged source scan of both sides' entry points.
    func testEveryHeadlessFlagIsIsolated() throws {
        let debug = try String(contentsOf: root.appendingPathComponent("Sources/Reel/Debug/DebugCommands.swift"), encoding: .utf8)
        XCTAssertTrue(debug.contains("RecordCLI.runIfRequested"))
        for flag in ["--quit-test", "--record", "--convert", "--export-gif", "--stream-test", "--airplay", "--captions", "--projection-test", "--music-info", "--audio-stage-report",
                     "--info-report", "--library-snapshot", "--log-test", "--corpus-report", "--sync-subtitles", "--capture-test"] {
            XCTAssertTrue(StateIsolation.debugFlags.contains(flag), flag)
        }
        // The window-state rule of the lane that found the bundle's hidden "reopen windows?" alert stays in the init.
        let app = try String(contentsOf: root.appendingPathComponent("Sources/Reel/ReelApp.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("ApplePersistenceIgnoreState"))
        XCTAssertTrue(app.contains("CommandLineEntry.runEarly()"))
        XCTAssertEqual(app.components(separatedBy: "    init() {").count - 1, 1, "one init")
    }

    // MARK: 7. Discs are never read a second time by the automatic readers

    func testNoAutomaticReaderOpensADisc() throws {
        let disc = root.appendingPathComponent("Fixtures/disc/dvd-basic", isDirectory: true)
        try reelSkipUnless(FileManager.default.fileExists(atPath: disc.path), "no disc fixture")
        XCTAssertNil(MediaDetails.load(disc, captions: true), "Media Info details never open a disc")
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults())); defer { model.shutdown() }
        XCTAssertNotNil(model.detailsEditRefusal(for: disc))
        XCTAssertTrue(DiscDetector.detect(disc) != nil)
        let captions = try String(contentsOf: root.appendingPathComponent("Sources/Reel/Captions/CaptionFiles.swift"), encoding: .utf8)
        XCTAssertTrue(captions.contains("DiscDetector.detect(url) == nil"))
    }

    // MARK: 8. Convert, GIF and Stream leave a projected 360° / 3D picture flat

    func testConvertIgnoresTheStoredLookWhileAPictureIsProjected() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        let model = PlayerModel(preferences: prefs); defer { model.shutdown() }
        let url = try ProjectionDetectionTests.fixture("proj-equirect360-sv3d.mp4")
        model.open(url, autoplay: false)
        spin(12) { model.status == .ready && model.projection.detection.setup.rendersThroughProjection }
        try reelSkipUnless(model.status == .ready && model.projection.isActive, "the 360 fixture did not open projected")
        // The look the viewer set on this video earlier (a remembered turn and a slider): not shown while projected, so not written either.
        var geometry = VideoGeometry(); geometry.turns = 1
        model.look.geometry = geometry
        model.look.picture.brightness = 0.3
        model.look.pictureOn = true
        XCTAssertNil(model.convertAdjustments)
        XCTAssertTrue(model.convertPicture.rotationDegrees == 0 || model.convertPicture.rotationDegrees == model.fileTurnsClockwise * 90)
        model.projection.choose(kind: .flat)
        spin(1)
        XCTAssertNotNil(model.convertAdjustments, "flat again: the sliders go into the new file as the window shows them")
        XCTAssertEqual(model.convertPicture.rotationDegrees % 360, (90 + model.fileTurnsClockwise * 90) % 360)
    }

    // MARK: 9. HDR whole-interface readings do not depend on what ran earlier in the process

    /// Another test (the bare-letter shortcut test of BugHunt7) puts a text field in a window and makes it first responder, which loads AppKit's text
    /// machinery; after that SwiftUI's off-screen render also draws the system controls (volume thumb, glass buttons). The readings used to differ by order.
    func testWholeInterfaceReadingsAreTheSameBeforeAndAfterAppKitTextIsUsed() throws {
        let hdr = HDRInterface.resolve(strength: .bright, displayHeadroom: 8, a11y: ReelA11y(), lowPowerMode: false)
        let names = ["Control bar", "Welcome view"]
        func readings() throws -> [String: HDRWholeInterface.Reading] {
            var out: [String: HDRWholeInterface.Reading] = [:]
            for name in names {
                let scene = try XCTUnwrap(HDRWholeInterface.scenes.first { $0.name == name })
                out[name] = try XCTUnwrap(HDRWholeInterface.read(scene, hdr: hdr))
            }
            return out
        }
        let before = try readings()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        window.contentView?.addSubview(field)
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(field))
        defer { window.close() }
        let after = try readings()
        for name in names {
            XCTAssertEqual(before[name]?.nearWhite, after[name]?.nearWhite, name)
            XCTAssertEqual(before[name]?.boosted, after[name]?.boosted, name)
        }
    }
}

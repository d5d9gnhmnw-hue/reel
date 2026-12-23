import Foundation
import XCTest
@testable import Reel

/// Checks that only hold with lanes W (media sources), U (Mac integration) and Z (outputs) folded into J1.
@MainActor
final class CombineJ3Tests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func source(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }

    // MARK: Quit (X2, J1, W)

    /// A quit by the menu and a quit by SIGTERM must end every recording and conversion and remove the rewind-buffer folders. They used to differ:
    /// SIGTERM skipped the background recordings and the buffer folders.
    func testEveryQuitPathUsesTheOneCleanup() throws {
        let app = try source("Sources/Reel/ReelApp.swift")
        let signals = try source("Sources/Reel/Debug/QuitReport.swift")
        XCTAssertTrue(app.contains("QuitCleanup.run"), "the menu quit does not use the shared cleanup")
        XCTAssertTrue(signals.contains("QuitCleanup.run"), "the SIGTERM quit does not use the shared cleanup")
    }

    func testQuitCleanupRemovesTheRewindBufferFolders() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-j3-quit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = base
        defer { TimeShiftFolders.baseOverride = nil; try? FileManager.default.removeItem(at: base) }
        let folder = try XCTUnwrap(TimeShiftFolders.makeRunFolder())
        try Data(repeating: 1, count: 100).write(to: folder.appendingPathComponent("seg-0"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).count, 1)
        QuitCleanup.run()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).count, 0, "the quit left a buffer folder behind")
    }

    /// A folder a crashed run left behind is swept at the next launch, one of a live process is not.
    func testACrashLeftoverFolderIsSweptButALiveOneIsKept() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-j3-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = base
        defer { TimeShiftFolders.baseOverride = nil; try? FileManager.default.removeItem(at: base) }
        let mine = try XCTUnwrap(TimeShiftFolders.makeRunFolder())
        let dead = base.appendingPathComponent("run-999999-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dead, withIntermediateDirectories: true)
        try Data(repeating: 2, count: 10).write(to: dead.appendingPathComponent("seg-0"))
        TimeShiftFolders.sweepStale()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dead.path), "a dead process's folder is removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine.path), "this run's folder stays")
        TimeShiftFolders.removeAllMine()
    }

    // MARK: Automation (U) x network and disc sources (W, T)

    func testAutomationNeverReachesShareMountingOrDiscDevices() throws {
        for policy in [OpenRequest.Policy.automation, .link] {
            for text in ["smb://owner:pw@nas.local/media", "nfs://nas.local/export", "afp://nas.local/Share", "SMB://nas.local/x"] {
                guard case .failure(let refusal) = OpenRequest.resolve(text, policy: policy) else { return XCTFail("\(text) was accepted under \(policy)") }
                XCTAssertFalse(refusal.reason.contains("nas.local") || refusal.reason.contains("pw"), "the refusal names the address")
            }
        }
        // No automation file touches mounting or the Browse Network window.
        let dir = root.appendingPathComponent("Sources/Reel/Integration")
        for file in try FileManager.default.contentsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            for word in ["ShareMount", "NetFS", "mountShare", "NetworkBrowserModel", "NetFSMount"] { XCTAssertFalse(text.contains(word), "\(file) mentions \(word)") }
        }
        // A folder of audio tracks (what an Audio CD looks like), a raw device and a volume path with no media are not opened by automation.
        let cd = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-j3-cd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cd) }
        try Data(count: 64).write(to: cd.appendingPathComponent("1 Audio Track.aiff"))
        for text in [cd.path, "/dev/disk0", "/dev/rdisk1s1", "file:///dev/null"] {
            for policy in [OpenRequest.Policy.automation, .link] {
                if case .success = OpenRequest.resolve(text, policy: policy) { XCTFail("\(text) was accepted under \(policy)") }
            }
        }
        // The command layer never calls its open hook for a refused path.
        let control = ExternalControl()
        var opened: [URL] = []
        control.openTargets = { opened += $0 }
        XCTAssertFalse(control.open("smb://nas.local/media/film.mkv", policy: .automation, via: .script).succeeded)
        XCTAssertFalse(control.open(cd.path, policy: .automation, via: .shortcuts).succeeded)
        XCTAssertTrue(opened.isEmpty)
    }

    // MARK: Redaction (X1) x W and U

    func testShareAddressesBufferRowsAndDonationsCarryNoLoginOrToken() throws {
        let share = URL(string: "smb://owner:SECRETPW@nas.local/media/film?token=SECRETTOK")!
        let shown = ShareURL.display(share)
        XCTAssertFalse(shown.contains("SECRET"), shown)
        XCTAssertFalse(NetworkSource.redactLogLine("mount smb://owner:SECRETPW@nas.local/media failed (token=SECRETTOK)").contains("SECRETPW"))
        // Statistics rows: the rewind-buffer and growing-file text is built from sizes and times only.
        for file in ["Shift/TimeShiftStore.swift", "Shift/HybridEngine+Source.swift", "Shift/SourceReports.swift", "Growth/GrowthFollower.swift"] {
            let text = try source("Sources/Reel/\(file)")
            XCTAssertFalse(text.contains("absoluteString") && text.contains("statistics") && text.contains("Row(label"), "\(file) may put an address in a row")
        }
        // Spotlight and Handoff donations are for local files only.
        XCTAssertNil(ActivityDonation.payload(url: URL(string: "https://cdn.test/live.m3u8?token=SECRETTOK")!, title: "x", position: 5, duration: 0, isLive: false))
        XCTAssertNil(ActivityDonation.payload(url: URL(string: "smb://nas.local/media/film.mkv")!, title: "x", position: 5, duration: 100, isLive: false))
        XCTAssertNil(ActivityDonation.payload(url: URL(fileURLWithPath: "/Volumes/x/a.ts"), title: "x", position: 5, duration: 0, isLive: true))
        XCTAssertNotNil(ActivityDonation.payload(url: URL(fileURLWithPath: "/Volumes/x/a.ts"), title: "x", position: 5, duration: 100, isLive: false))
    }

    // MARK: Strict XML (X1) x DLNA (Z)

    func testAnEntityDeclarationAnywhereInADeviceDescriptionIsRefused() throws {
        let location = URL(string: "http://192.168.1.20:49152/desc.xml")!
        let body = "<root><device><friendlyName>TV</friendlyName><serviceList><service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/ctl</controlURL></service></serviceList></device></root>"
        XCTAssertNotNil(DLNARenderer.parse(Data(body.utf8), location: location), "the plain description parses")
        let padding = String(repeating: "<!-- padding padding padding -->", count: 400)
        for doc in ["<?xml version=\"1.0\"?>\(padding)<!DOCTYPE r [<!ENTITY a \"b\">]>\(body)", "<?xml version=\"1.0\"?><!DOCTYPE r [\(padding)<!ENTITY a \"b\">]>\(body)"] {
            XCTAssertGreaterThan(doc.utf8.count, 8192)
            XCTAssertNil(DLNARenderer.parse(Data(doc.utf8), location: location))
            XCTAssertThrowsError(try BoundedXML.parse(Data(doc.utf8)))
            XCTAssertThrowsError(try AVTransportClient.parseAnswer(Data(doc.utf8)))
        }
    }

    // MARK: Mini Player (U) x LIVE button (W)

    func testTheLiveButtonLeavesRoomForTheScrubberAtTheMiniPlayersMinimumWidth() {
        let inner = ControlBarLayout.innerWidth(container: MiniPlayerLayout.minimumWidth)
        let fixed = 44 + 10 + 10 + LiveEdgeButton.size.width     // time label, two gaps, the button
        XCTAssertGreaterThanOrEqual(inner - fixed, 36, "the scrubber would be squeezed to \(inner - fixed) points")
        XCTAssertEqual(LiveEdgeButton.size, CGSize(width: 68, height: 20), "the button never changes size")
    }

    // MARK: Open from Clipboard (V) x automation (U)

    /// The clipboard command and the automation `open` have one rule for what a text may open: a file that is media, a playlist or a disc folder, or an
    /// address on the network allow-list. A clipboard path to an arbitrary file or folder used to be accepted.
    func testOpenFromClipboardAcceptsOnlyWhatAutomationAccepts() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-j3-clip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let text = dir.appendingPathComponent("notes.txt"); try Data("x".utf8).write(to: text)
        let media = dir.appendingPathComponent("clip.mkv"); try Data("x".utf8).write(to: media)
        let folder = dir.appendingPathComponent("plain folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for refused in [text.path, folder.path, "/etc/hosts", "/dev/null", "smb://nas.local/x/a.mkv", "ftp://h/a.mkv", "udp://@239.1.1.1:5000"] {
            if case .refused = ClipboardOpen.classify(refused) { continue }
            XCTFail("\(refused) was accepted from the clipboard")
        }
        XCTAssertEqual(ClipboardOpen.classify(media.path), .file(media.standardizedFileURL))
        XCTAssertEqual(ClipboardOpen.classify("\"\(media.path)\""), .file(media.standardizedFileURL))
        // Whatever the clipboard accepts, automation accepts too.
        for accepted in [media.path, "https://example.test/live/index.m3u8", "rtsp://cam.test/stream"] {
            guard case .failure = OpenRequest.resolve(accepted, policy: .automation) else { continue }
            XCTFail("automation refuses what the clipboard accepts: \(accepted)")
        }
        // The command layer and the clipboard share the one validator.
        XCTAssertTrue(try source("Sources/Reel/Services/ClipboardOpen.swift").contains("OpenRequest.resolve"))
    }

    // MARK: Forced subtitles (V) x HLS renditions and disc menus (T), end actions (V) x quit rules and automation (U)

    func testTheForcedRuleReadsHLSRenditionsAndDiscSubtitleLists() {
        // An HLS stream: the sound renditions name their language; the forced subtitle rendition is flagged or says "Forced".
        let subs = [TrackCandidate(id: "s:0", title: "English", language: "eng"),
                    TrackCandidate(id: "s:1", title: "English (Forced)", language: "eng"),
                    TrackCandidate(id: "s:2", title: "Deutsch", language: "ger")]
        let hls = ForcedSubtitleRule.pick(switchOn: true, audioLanguage: "en", preferredSubtitle: "", preferredAudio: "", system: "en", candidates: subs)
        XCTAssertEqual(hls?.trackID, "s:1")
        XCTAssertNil(ForcedSubtitleRule.pick(switchOn: true, audioLanguage: "de", preferredSubtitle: "", preferredAudio: "", system: "en", candidates: subs), "another language's sound: the rule does not apply")
        // A disc's subtitle list (streams named only by number and language, one flagged forced by the disc's own table).
        let disc = [TrackCandidate(id: "s:0", title: "Subtitle 1", language: "eng"), TrackCandidate(id: "s:1", title: "Subtitle 2", language: "eng", isForced: true)]
        XCTAssertEqual(ForcedSubtitleRule.pick(switchOn: true, audioLanguage: "eng", preferredSubtitle: "", preferredAudio: "", system: "en", candidates: disc)?.trackID, "s:1")
        XCTAssertNil(ForcedSubtitleRule.pick(switchOn: true, audioLanguage: "eng", preferredSubtitle: "", preferredAudio: "", system: "en", candidates: [disc[0]]), "no forced stream, nothing is switched on")
        XCTAssertNil(ForcedSubtitleRule.pick(switchOn: false, audioLanguage: "eng", preferredSubtitle: "", preferredAudio: "", system: "en", candidates: disc))
    }

    /// "At End of Playlist" quits through the normal quit (which asks about running conversions and then runs the shared cleanup), and no automation
    /// door can set it, start it or skip its 30-second notice.
    func testTheEndActionQuitsTheNormalWayAndNoAutomationReachesIt() throws {
        let action = try source("Sources/Reel/Services/EndOfPlaylistAction.swift")
        XCTAssertTrue(action.contains("NSApp.terminate(nil)"), "the quit action must be the ordinary quit")
        XCTAssertFalse(action.contains("exit(") || action.contains("kill("), "the quit action must not skip the quit rules")
        XCTAssertTrue(action.contains("IOPMSleepSystem"))
        XCTAssertTrue(try source("Sources/Reel/ReelApp.swift").contains("QuitCleanup.run()"))
        let dir = root.appendingPathComponent("Sources/Reel/Integration")
        for file in try FileManager.default.contentsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            for word in ["EndOfPlaylistAction", "IOPMSleepSystem", "NSApp.terminate", "reallyPerform", "noticeSeconds"] { XCTAssertFalse(text.contains(word), "\(file) mentions \(word)") }
        }
        // The notice is 30 seconds and the real action only runs after it.
        XCTAssertEqual(EndOfPlaylistAction.noticeSeconds, 30)
    }
}

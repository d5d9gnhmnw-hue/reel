import AppKit
import SwiftUI

/// `Reel --accessibility-dump [FILE]` builds the real windows (the player with a fixture loaded, the playlist panel, every
/// Settings tab, What's New, the HDR test pattern, the welcome window), walks each window's accessibility tree and prints
/// role / label / value for every element. It flags elements without a label, duplicate labels inside one container and
/// labels that look like SF Symbol names, and exits 1 when anything is flagged. The tests run the same code.
/// A debug command that can never hang silently: a timer on its own thread (the main thread may be the one that is stuck) that, after
/// `seconds`, says where the command was, samples the process into a file in the temp folder so the stuck stack can be read afterwards,
/// removes the command's scratch folders and exits with status 3. Normal runs take about 11 seconds on a quiet Mac (26 s before the fixed pauses were shortened) and 23 s with other builds running; the limit is 240 (the dump has 46 scenes since the Mini Player, LIVE button, audio effects, TV tab and end-of-playlist scenes were added to the 41 of the 360, music, shortcut and caption lanes; the 41 took: 40 s measured on a quiet Mac and 53 s inside a full parallel test run, so 4 times the slow one is the limit; before that it had 28 scenes and 31 s was measured with 54 busy loops and a full parallel test run).
enum DebugWatchdog {
    nonisolated(unsafe) private static var stage = "starting"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var timer: DispatchSourceTimer?

    nonisolated(unsafe) private static var armed = false
    nonisolated(unsafe) private static var trail: [String] = []

    /// Where the command is now (printed when the watchdog fires).
    static func note(_ text: String) { lock.lock(); stage = text; lock.unlock() }

    /// A short note of state a stall would need to be explained (the transcript panel's steps, the last state it was in). Kept only while a
    /// watchdog is armed, so the app itself pays nothing; the last 16 are printed when the watchdog fires, newest last.
    static func breadcrumb(_ text: @autoclosure () -> String) {
        lock.lock(); defer { lock.unlock() }
        guard armed else { return }
        trail.append(String(format: "%.3f ", ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 10_000)) + text())
        if trail.count > 16 { trail.removeFirst(trail.count - 16) }
    }

    static var recentBreadcrumbs: [String] { lock.lock(); defer { lock.unlock() }; return trail }

    static func sampleFile(pid: Int32 = ProcessInfo.processInfo.processIdentifier) -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("reel-hang-\(pid).txt").path
    }

    /// The default limit in seconds. A healthy dump takes about 11 s on a quiet Mac and up to about 23 s with other builds running (31 s under the heaviest test load, with 28 scenes). With 41 scenes it is about 40 s quiet and up to 55 s in a parallel test run; with the 46 scenes of merge P3 it took 63 s under load. The limit keeps at least four times that.
    static let defaultLimit = 300.0

    /// Arms the watchdog; `onFire` runs on the watchdog's thread just before the exit (default: nothing).
    static func arm(_ name: String, seconds limit: Double = defaultLimit, exitStatus: Int32 = 3, onFire: @escaping @Sendable (String) -> Void = { _ in }) {
        // REEL_DEBUG_WATCHDOG_SECONDS shortens the limit (the tests use it to see the watchdog fire).
        let seconds = ProcessInfo.processInfo.environment["REEL_DEBUG_WATCHDOG_SECONDS"].flatMap(Double.init) ?? limit
        lock.lock(); armed = true; lock.unlock()
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "reel.debug-watchdog"))
        source.schedule(deadline: .now() + seconds)
        source.setEventHandler {
            lock.lock(); let where_ = stage; lock.unlock()
            let pid = ProcessInfo.processInfo.processIdentifier
            let file = sampleFile(pid: pid)
            let crumbs = recentBreadcrumbs
            let message = "\(name): no answer after \(Int(seconds)) s, stuck at: \(where_); stack sample in \(file)\n"
                + (crumbs.isEmpty ? "" : "last steps before the stall (uptime s, newest last):\n" + crumbs.map { "  " + $0 }.joined(separator: "\n") + "\n")
            FileHandle.standardError.write(Data(message.utf8))
            print(message, terminator: "")
            fflush(stdout)
            let sample = Process()
            sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            sample.arguments = [String(pid), "3", "-file", file]
            sample.standardOutput = FileHandle.nullDevice
            sample.standardError = FileHandle.nullDevice
            if (try? sample.run()) != nil { sample.waitUntilExit() }
            onFire(message)
            ScratchFiles.removeNow()
            _exit(exitStatus)
        }
        source.resume()
        lock.lock(); timer = source; lock.unlock()
    }
}

@MainActor
enum AccessibilityDump {
    struct Node: Equatable, Codable {
        var depth: Int
        var role: String
        var subrole: String
        var label: String
        var value: String
        var help: String
        var enabled: Bool
        /// Index of the parent in the node list (-1 for the root).
        var parent: Int
        /// Position and size in screen coordinates (zero when the element reports none).
        var frame = CGRect.zero
    }

    struct Finding: Equatable, CustomStringConvertible {
        enum Kind: String { case missingLabel = "no label", duplicateLabel = "duplicate label", symbolLabel = "label looks like a symbol name" }
        var kind: Kind
        var detail: String
        var description: String { "\(kind.rawValue): \(detail)" }
    }

    struct SceneReport {
        var name: String
        var nodes: [Node]
        var findings: [Finding]
    }

    // MARK: Walking

    /// Roles a person operates or that carry meaning on their own: each needs a name.
    static let needsLabel: Set<String> = ["AXButton", "AXPopUpButton", "AXMenuButton", "AXSlider", "AXCheckBox", "AXRadioButton",
                                          "AXIncrementor", "AXComboBox", "AXTextField", "AXImage", "AXDisclosureTriangle",
                                          "AXSegmentedControl", "AXRadioGroup", "AXTabGroup", "AXList", "AXTable", "AXOutline", "AXScrollArea"]
    /// Containers whose own label would only repeat their content or that AppKit leaves unnamed on purpose.
    static let exemptFromLabel: Set<String> = ["AXScrollArea", "AXTabGroup", "AXSegmentedControl", "AXRadioGroup"]
    /// Parts the system names itself: window buttons and the pieces of a scroll bar.
    static let systemSubroles: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton", "AXIncrementArrow",
                                              "AXDecrementArrow", "AXIncrementPage", "AXDecrementPage", "AXSortButton"]

    /// Whether this process may read its own accessibility tree through the system API (System Settings ▸ Privacy ▸ Accessibility
    /// for the app that launched it). Without it SwiftUI never builds the tree.
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Reads the first window's tree the way VoiceOver does: through the accessibility API, as a client. A client asking about its own
    /// process is answered on the thread that asks (crash reports showed the app's accessibility code running under the walker's frames),
    /// and SwiftUI's accessibility nodes belong to the main thread, so the walk runs here and never on a background thread.
    static func walkFirstWindow() async -> [Node] {
        let pid = ProcessInfo.processInfo.processIdentifier
        for _ in 0..<4 {
            let nodes = await Task.detached(priority: .userInitiated) { childWalk(pid: pid) }.value
            if nodes.count > 1 { return nodes }
            try? await Task.sleep(for: .milliseconds(400))   // the window is still being rebuilt
        }
        return []
    }

    /// Reads the tree from a second process (`Reel --ax-walk PID`), the way VoiceOver does. Reading it from a thread of the app itself was
    /// tried first and is not safe: with the panels changing at the same time the app stalled for good in SwiftUI's update lock (no thread
    /// held it) or crashed inside the reader, in 3 of 3 stress runs; with the reader in another process, none.
    nonisolated static func childWalk(pid: pid_t, seconds: Double = 25) -> [Node] {
        guard let executable = Bundle.main.executablePath else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--ax-walk", String(pid)]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        guard process.terminationStatus == 0 else { return [] }
        return (try? JSONDecoder().decode([Node].self, from: data)) ?? []
    }

    /// `Reel --ax-walk PID`: prints the first window's tree of another process as JSON (the client side of `childWalk`).
    static func runWalkClient(pid: pid_t) {
        guard AXIsProcessTrusted() else { FileHandle.standardError.write(Data("not trusted for accessibility\n".utf8)); exit(2) }
        let nodes = clientWalk(pid: pid)
        if let data = try? JSONEncoder().encode(nodes) { FileHandle.standardOutput.write(data) }
        exit(0)
    }

    /// The walk itself; only ever called in a process of its own (`--ax-walk`), never inside the app being read.
    nonisolated static func clientWalk(pid: pid_t, limit: Int = 4000, seconds: Double = 20) -> [Node] {
        // Every request can wait up to its messaging timeout when the app is busy; the whole walk has a limit of its own.
        let deadline = Date().addingTimeInterval(seconds)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 3)
        var windows: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, "AXWindows" as CFString, &windows)
        guard status == .success, let first = (windows as? [AXUIElement])?.first else {
            if ProcessInfo.processInfo.environment["REEL_LAYOUT_VERBOSE"] != nil { print("   AXWindows status \(status.rawValue) count \((windows as? [Any])?.count ?? -1)") }
            return []
        }
        var nodes: [Node] = []
        func string(_ value: CFTypeRef?) -> String {
            switch value {
            case let text as String: return text.trimmingCharacters(in: .whitespacesAndNewlines)
            case let number as NSNumber: return number.stringValue
            default: return ""
            }
        }
        func visit(_ element: AXUIElement, depth: Int, parent: Int) {
            guard nodes.count < limit, depth < 60, Date() < deadline else { return }
            let names = ["AXRole", "AXSubrole", "AXDescription", "AXTitle", "AXValue", "AXHelp", "AXEnabled", "AXChildren", "AXValueDescription", "AXFrame"] as CFArray
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, names, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
                  let list = values as? [Any], list.count == 10 else { return }
            func at(_ i: Int) -> CFTypeRef? {
                let v = list[i] as CFTypeRef
                return CFGetTypeID(v) == AXValueGetTypeID() ? nil : v
            }
            var frame = CGRect.zero
            let rawFrame = list[9] as CFTypeRef
            if CFGetTypeID(rawFrame) == AXValueGetTypeID() { AXValueGetValue(rawFrame as! AXValue, .cgRect, &frame) }
            let description = string(at(2)), title = string(at(3))
            nodes.append(Node(depth: depth, role: string(at(0)).isEmpty ? "AXUnknown" : string(at(0)), subrole: string(at(1)),
                              label: description.isEmpty ? title : description,
                              value: string(at(8)).isEmpty ? string(at(4)) : string(at(8)), help: string(at(5)),
                              enabled: (list[6] as? NSNumber)?.boolValue ?? true, parent: parent, frame: frame))
            let me = nodes.count - 1
            for child in (list[7] as? [AXUIElement]) ?? [] { visit(child, depth: depth + 1, parent: me) }
        }
        visit(first, depth: 0, parent: -1)
        return nodes
    }

    private static func clean(_ text: String?) -> String { (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    private static func describe(_ value: Any?) -> String {
        switch value {
        case nil: return ""
        case let text as String: return text.trimmingCharacters(in: .whitespacesAndNewlines)
        case let number as NSNumber: return number.stringValue
        default: return "\(value!)"
        }
    }

    // MARK: Checks

    /// SF Symbol names are lowercase words joined by dots ("backward.end.fill") or a bare symbol name.
    static func looksLikeSymbolName(_ label: String) -> Bool {
        guard !label.isEmpty, label == label.lowercased(), !label.contains(" ") else { return false }
        // The title bar's document icon is named after the open file ("tone.flac"), which is not a symbol name.
        if MediaTypes.isMedia(URL(fileURLWithPath: label)) { return false }
        if label.range(of: #"^[a-z0-9]+(\.[a-z0-9]+)+$"#, options: .regularExpression) != nil { return true }
        return NSImage(systemSymbolName: label, accessibilityDescription: nil) != nil
    }

    static func findings(in nodes: [Node]) -> [Finding] {
        var found: [Finding] = []
        for (index, node) in nodes.enumerated() {
            let named = !node.label.isEmpty || (node.role == "AXStaticText" && !node.value.isEmpty)
            if needsLabel.contains(node.role), !exemptFromLabel.contains(node.role), !systemSubroles.contains(node.subrole), !named {
                found.append(Finding(kind: .missingLabel, detail: "\(describe(node, index, in: nodes))"))
            }
            if !node.label.isEmpty, looksLikeSymbolName(node.label) {
                found.append(Finding(kind: .symbolLabel, detail: "\(node.role) \"\(node.label)\""))
            }
        }
        // Duplicates: siblings with the same role and label (operable elements and headings only).
        var seen: [String: Int] = [:]
        for node in nodes where needsLabel.contains(node.role) && !node.label.isEmpty {
            seen["\(node.parent)|\(node.role)|\(node.label)", default: 0] += 1
        }
        for (key, count) in seen where count > 1 {
            let parts = key.split(separator: "|", maxSplits: 2).map(String.init)
            found.append(Finding(kind: .duplicateLabel, detail: "\(count) × \(parts[1]) \"\(parts[2])\" in one container"))
        }
        return found.sorted { $0.description < $1.description }
    }

    private static func describe(_ node: Node, _ index: Int, in nodes: [Node]) -> String {
        var path: [String] = []
        var at = node.parent
        while at >= 0 {
            let up = nodes[at]
            if !up.label.isEmpty { path.append(up.label) }
            at = up.parent
        }
        return "\(node.role)\(node.subrole.isEmpty ? "" : "/\(node.subrole)") #\(index)" + (path.isEmpty ? "" : " in " + path.reversed().joined(separator: " ▸ "))
    }

    /// Reads the tree of the one window that is open and checks it.
    static func report(name: String) async -> SceneReport {
        DebugWatchdog.note("reading the accessibility tree of \"\(name)\"")
        let nodes = await walkFirstWindow()
        return SceneReport(name: name, nodes: nodes, findings: findings(in: nodes))
    }

    static func text(_ scene: SceneReport) -> String {
        var out = "== \(scene.name): \(scene.nodes.count) elements, \(scene.findings.count) findings\n"
        for node in scene.nodes {
            let role = node.role.replacingOccurrences(of: "AX", with: "") + (node.subrole.isEmpty ? "" : "/" + node.subrole.replacingOccurrences(of: "AX", with: ""))
            var line = String(repeating: "  ", count: min(node.depth, 12)) + role
            if !node.label.isEmpty { line += " | \(node.label)" }
            if !node.value.isEmpty { line += " | value: \(node.value)" }
            if !node.help.isEmpty { line += " | help: \(node.help)" }
            if !node.enabled { line += " | disabled" }
            out += line + "\n"
        }
        for finding in scene.findings { out += "!! \(finding)\n" }
        return out
    }

    // MARK: Scenes

    /// Waits up to `seconds` for `condition`, running the main loop meanwhile.
    static func wait(_ seconds: Double, until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// A short pause for SwiftUI to build a scene. `report` retries on its own while the tree is empty, so this is only a head start
    /// (the fixed pauses were most of the dump's 26 s; the machine spends under 2 s of CPU in it).
    static func settle(_ seconds: Double) async { await wait(seconds * 0.35) { false } }

    /// Fixture to load when the caller names none.
    static func defaultFixture() -> URL? {
        var folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for _ in 0..<5 {
            let candidate = folder.appendingPathComponent("Fixtures/bands-sdr.mp4")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    /// A window around `view`, shown (an unshown window has no accessibility tree).
    static func host<V: View>(_ view: V, size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: view)
        window.setContentSize(size)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    static func allScenes(file: URL?) async -> [SceneReport] {
        guard isTrusted else { print("accessibility dump: this process is not allowed to read its own accessibility tree"); return [] }
        var scenes: [SceneReport] = []
        let previousRecords = Announcer.recordsOnly
        Announcer.recordsOnly = true
        defer { Announcer.recordsOnly = previousRecords }

        // Welcome window.
        do {
            let controller = PlayerWindowController(model: PlayerModel())
            controller.show()
            await settle(0.6)
            scenes.append(await report(name: "welcome window"))
            controller.window?.close()
        }

        if let file {
            let prefs = Preferences.shared
            let savedQueue = prefs.queueNextEpisodes
            defer { prefs.queueNextEpisodes = savedQueue }
            prefs.queueNextEpisodes = false
            let controller = PlayerWindowController(model: PlayerModel())
            let model = controller.model
            controller.show()
            controller.window?.setContentSize(NSSize(width: 960, height: 540))
            DebugWatchdog.note("opening the fixture in the player window")
            model.open(file, autoplay: false)
            await wait(8) { model.status == .ready }
            model.noteActivity()
            model.controlsVisible = true
            let duration = model.duration
            if duration > 2 {
                model.seek(to: duration * 0.25); model.setLoopStart()
                model.seek(to: duration * 0.5); model.setLoopEnd()
            }
            model.showsStatistics = true
            await settle(1.2)
            scenes.append(await report(name: "player window (wide, statistics on, loop set)"))
            model.showsStatistics = false

            controller.window?.setContentSize(NSSize(width: 480, height: 320))
            model.noteActivity()
            await settle(0.8)
            scenes.append(await report(name: "player window (480 pt wide: More menu)"))

            // The Mini Player (View ▸ Mini Video Player): the same window, small, with the control bar's own buttons fitted to its width.
            if model.canResizeWindow {
                DebugWatchdog.note("entering the Mini Player")
                controller.enterMiniPlayer(preferences: Preferences(defaults: MemoryDefaults()))
                model.noteActivity()
                model.controlsVisible = true
                await settle(1.0)
                scenes.append(await report(name: "player window as the Mini Player"))
                controller.exitMiniPlayer()
                await settle(0.4)
            }

            controller.window?.setContentSize(NSSize(width: 960, height: 540))
            model.playlist = Playlist.explicit(fixtureLinks(for: file))
            model.showsPlaylist = true
            model.listPanel.selection = [model.playlist.items[1]]
            model.noteActivity()
            await settle(1.2)
            scenes.append(await report(name: "player window with the playlist panel"))

            // The transcript takes the playlist's slot, with the fixture's subtitle file listed.
            let subtitles = file.deletingLastPathComponent().appendingPathComponent("pattern.srt")
            if FileManager.default.fileExists(atPath: subtitles.path) { model.loadSubtitleFile(subtitles) }
            model.showsTranscript = true
            model.transcript.query = "line"
            model.noteActivity()
            await settle(1.2)
            scenes.append(await report(name: "player window with the transcript panel"))
            model.showsTranscript = false

            // Bookmark markers on the timeline (named, unnamed, two close together), then every sheet the player can show.
            if duration > 2 {
                for (fraction, name) in [(0.12, "Cold open"), (0.31, nil), (0.33, "Two close together"), (0.88, "Finale")] as [(Double, String?)] {
                    model.seek(to: duration * fraction)
                    model.addBookmark(named: name)
                }
                model.seek(to: duration * 0.2)
            }
            model.noteActivity()
            model.controlsVisible = true
            await settle(1.0)
            scenes.append(await report(name: "player window with bookmark markers on the timeline"))

            model.generatedStore = GeneratedSubtitleStore()
            model.subtitleTranslator = DebugCommands.SheetStubTranslator()
            for (name, show, hide) in [
                ("Go to Time sheet", { model.showsGoToTime = true }, { model.showsGoToTime = false }),
                ("Add Bookmark with Name sheet", { model.showsBookmarkName = true }, { model.showsBookmarkName = false }),
                ("Generate Subtitles sheet", { model.showsGenerateSheet = true }, { model.showsGenerateSheet = false }),
                ("Translate Subtitles sheet", { model.showsTranslateSheet = true }, { model.showsTranslateSheet = false }),
            ] as [(String, () -> Void, () -> Void)] {
                DebugWatchdog.note("opening the \(name)")
                show()
                model.noteActivity()
                await settle(1.2)
                scenes.append(await report(name: name))
                hide()
                await settle(0.6)
            }
            // The Sync sheet in its three steps (set directly: no sound is read here).
            model.subtitleSync = SubtitleSyncState()
            model.showsSyncSheet = true
            await settle(1.2)
            scenes.append(await report(name: "Sync Subtitles sheet (start)"))
            model.subtitleSync.phase = .listening
            model.subtitleSync.heard = 2
            model.subtitleSync.total = 6
            await settle(0.8)
            scenes.append(await report(name: "Sync Subtitles sheet (listening)"))
            model.subtitleSync.phase = .finished
            model.subtitleSync.message = "Subtitles were 2.4 seconds late and ran 4% fast."
            model.subtitleSync.result = SubtitleSyncResult(method: .words, offset: 2.4, rate: 25.0 / 23.976, snappedRatio: "25/23.976", anchors: 61, inliers: 58, windowsHeard: 3, windowsAgreeing: 3,
                                                           medianResidual: 0.04, piecewise: false, confidence: .high, verdict: .apply)
            model.subtitleSync.applied = AppliedSubtitleSync(key: "dump", offset: 2.4, rate: 25.0 / 23.976, method: .words, snappedRatio: "25/23.976", previousShift: 0, previousRate: 1)
            await settle(0.8)
            scenes.append(await report(name: "Sync Subtitles sheet (found)"))
            model.subtitleSync = SubtitleSyncState()
            model.showsSyncSheet = false
            await settle(0.6)

            // Media Info and Edit Details (the editor opens over Media Info) on a copy in a private folder, where editing is allowed.
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-ax-edit-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            ScratchFiles.removeAtExit(folder)
            let copy = folder.appendingPathComponent("Details Copy.\(file.pathExtension)")
            try? FileManager.default.copyItem(at: file, to: copy)
            DebugWatchdog.note("opening the copy for Media Info and Edit Details")
            model.open(copy, autoplay: false)
            await wait(8) { model.status == .ready }
            model.showsMediaInfo = true
            await settle(1.2)
            scenes.append(await report(name: "Media Info sheet"))
            model.showsMediaInfo = false
            await settle(0.8)
            model.editsDetailsOnOpen = true
            model.showsMediaInfo = true
            await settle(1.5)
            scenes.append(await report(name: "Edit Details sheet"))
            model.showsMediaInfo = false
            await settle(0.8)

            // Closed captions (lane P): a caption showing in the picture, and the subtitle choices with CC1 listed and with a Teletext
            // stream (Reel decodes it itself since lane Q). The choices are the menu's own content in a window, since an open menu is not in the tree.
            let fixtureFolder = file.deletingLastPathComponent()
            let captionFile = fixtureFolder.appendingPathComponent("cc-h264.ts")
            if FileManager.default.fileExists(atPath: captionFile.path) {
                DebugWatchdog.note("opening the closed-caption fixture")
                model.open(captionFile, autoplay: false)
                await wait(8) { model.status == .ready }
                await wait(5) { model.subtitleTracks.contains { $0.id.hasPrefix("cc:") } }
                if let option = model.subtitleTracks.first(where: { $0.id.hasPrefix("cc:") }) {
                    model.selectSubtitleTrack(option.id)
                    await settle(0.5)
                    model.seek(to: 1.6)                       // inside the first pop-on caption
                    await wait(5) { model.currentTime > 1.5 }
                    model.noteActivity()
                    model.controlsVisible = true
                    await settle(1.5)
                    scenes.append(await report(name: "player window showing a closed caption"))
                    let choices = host(VStack(alignment: .leading) { TrackMenuContent(model: model) }.padding(), size: NSSize(width: 320, height: 200))
                    await settle(0.8)
                    scenes.append(await report(name: "subtitle choices with closed captions"))
                    choices.close()
                }
            }
            let teletextFile = fixtureFolder.appendingPathComponent("cc-teletext.ts")
            if FileManager.default.fileExists(atPath: teletextFile.path) {
                DebugWatchdog.note("opening the Teletext fixture")
                model.open(teletextFile, autoplay: false)
                await wait(8) { model.status == .ready }
                await wait(3) { model.subtitleTracks.contains { $0.id.hasPrefix("s:") } }
                let choices = host(VStack(alignment: .leading) { TrackMenuContent(model: model) }.padding(), size: NSSize(width: 420, height: 200))
                await settle(0.8)
                scenes.append(await report(name: "subtitle choices with a Teletext stream"))
                choices.close()
            }
            controller.window?.close()
        }

        // A song (the Now Playing page with lyrics) and a 360 video (the compass), each in its own window.
        if let file {
            let folder = file.deletingLastPathComponent()
            for (name, fixture) in [("player window with a song (Now Playing page, lyrics)", "tone.flac"), ("player window with a 360° video (compass)", "proj-equirect360-sv3d.mp4")] {
                let url = folder.appendingPathComponent(fixture)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                let prefs = Preferences.shared
                let savedQueue = prefs.queueNextEpisodes
                prefs.queueNextEpisodes = false
                defer { prefs.queueNextEpisodes = savedQueue }
                let controller = PlayerWindowController(model: PlayerModel())
                let model = controller.model
                controller.show()
                controller.window?.setContentSize(NSSize(width: 800, height: 520))
                DebugWatchdog.note("opening \(fixture) in the player window")
                model.open(url, autoplay: false)
                await wait(8) { model.status == .ready }
                if model.isAudioOnly {
                    model.music.tags = MusicTags(["title": "Blue Hour on the Harbor", "artist": "Marlowe Quartet", "album": "Northern Lights, Vol. 2", "track": "3/9"])
                    model.music.lyrics = Lyrics.parse("[00:00.50]The harbor lights come on one by one\n[00:01.50]Water holds the last of the sun")
                    model.music.showsLyrics = true
                } else {
                    await wait(4) { model.projection.looksAround }
                }
                model.noteActivity()
                model.controlsVisible = true
                await settle(1.2)
                scenes.append(await report(name: name))
                controller.window?.close()
            }
        }

        // The Library window with a folder of sample files.
        do {
            DebugWatchdog.note("opening the Library window")
            let library = await SampleWindows.libraryModel(folder: SampleWindows.libraryFolder())
            LibraryWindow.show(with: library)
            await settle(1.5)
            if let window = LibraryWindow.current {
                scenes.append(await report(name: "Library window"))
                window.close()
            }
        }

        // The log window with lines of every level.
        do {
            DebugWatchdog.note("opening the log window")
            for (level, subsystem, text) in [(LogLevel.error, "Video", "Video renderer failed"), (.warning, "Damage", "Skipped a damaged picture (1 so far)"), (.info, "Engine", "Opened the sample file")] {
                LogStore.shared.record(level, subsystem, text)
            }
            LogWindow.show()
            await settle(1.0)
            if let window = LogWindow.current {
                scenes.append(await report(name: "Log window"))
                window.close()
            }
        }

        for pane in SettingsView.Pane.allCases {
            DebugWatchdog.note("opening Settings: \(pane.rawValue)")
            let window = host(SettingsView(pane: pane), size: NSSize(width: SettingsView.width, height: SettingsView.height))
            await settle(0.8)
            scenes.append(await report(name: "Settings: \(pane.rawValue)"))
            window.close()
        }

        do {
            let entries = Changelog.load()
            let window = host(WhatsNewView(entries: entries), size: NSSize(width: 460, height: 440))
            await settle(0.6)
            scenes.append(await report(name: "What's New"))
            window.close()
        }

        do {
            KeyboardShortcutsWindow.show()
            await settle(1.0)
            if KeyboardShortcutsWindow.current != nil {
                scenes.append(await report(name: "Keyboard Shortcuts"))
                KeyboardShortcutsWindow.close()
            }
        }

        // The shortcut editor: edit mode, a row recording a new key, and a key another command already holds (the conflict strip).
        do {
            let editor = ShortcutEditor()
            KeyboardShortcutsWindow.show(editing: true, editor: editor)
            await settle(1.0)
            if KeyboardShortcutsWindow.current != nil {
                scenes.append(await report(name: "Shortcut editor (edit mode)"))
                let menuCommands = editor.shortcuts.filter { $0.kind == .menu && !$0.isLocked }
                if let target = menuCommands.first(where: { $0.binding.isNone || $0.action == "Mute" }) ?? menuCommands.first,
                   let other = menuCommands.first(where: { $0.id != target.id && !$0.binding.isNone && ShortcutReserved.reason(for: $0.binding) == nil && !$0.binding.isPlainKey }) {
                    editor.beginRecording(target.id)
                    KeyboardShortcutsWindow.show(initialQuery: target.action, editing: true, editor: editor)
                    await settle(1.0)
                    scenes.append(await report(name: "Shortcut editor (recording)"))
                    editor.record(other.binding)
                    await settle(0.8)
                    scenes.append(await report(name: "Shortcut editor (conflict)"))
                    editor.resolve(replace: false)
                }
                KeyboardShortcutsWindow.close()
                await settle(0.6)
            }
        }

        do {
            Preferences.shared.audio.choose(.rock)
            EqualizerWindow.show()
            await settle(1.0)
            if let window = EqualizerWindow.current {
                scenes.append(await report(name: "Equalizer"))
                window.close()
            }
            Preferences.shared.audio.reset()
        }

        // A live stream with a rewind buffer (the LIVE button at the newest picture and behind it), the Audio effects controls, the TV tab of the
        // Stream to Network sheet and the end-of-playlist notice, each in a window of its own (none needs a stream, a device or a sound).
        do {
            let live = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            live.liveTimeline = LiveTimeline(kind: .timeShift, start: 0, end: 100)
            live.showSampleReadouts(statistics: nil, system: nil, time: 100, duration: 100)
            let behind = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            behind.liveTimeline = LiveTimeline(kind: .timeShift, start: 0, end: 190)
            behind.showSampleReadouts(statistics: nil, system: nil, time: 100, duration: 190)
            let window = host(VStack(spacing: 12) {
                // Two windows' buttons side by side: each in a container of its own, as in two control bars (a window never has two).
                LiveEdgeButton(model: live).accessibilityElement(children: .contain).accessibilityLabel("Control bar at the newest picture")
                LiveEdgeButton(model: behind).accessibilityElement(children: .contain).accessibilityLabel("Control bar behind the newest picture")
            }.padding(16), size: NSSize(width: 220, height: 100))
            await settle(0.8)
            scenes.append(await report(name: "LIVE button (at the newest picture and behind it)"))
            window.close()

            let effects = host(AudioEffectsSettingsSection(audio: AudioSettings(defaults: MemoryDefaults())).editor.frame(width: 460).padding(.vertical, 6), size: NSSize(width: 480, height: 440))
            await settle(0.8)
            scenes.append(await report(name: "Audio effects controls"))
            effects.close()

            let streamModel = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            streamModel.streamState.sheetMode = .dlna
            let sheet = host(StreamToNetworkSheet(model: streamModel), size: NSSize(width: 460, height: 566))
            await settle(0.8)
            scenes.append(await report(name: "Stream to Network sheet (TV tab)"))
            sheet.close()

            let pill = host(EndActionPill().padding(16), size: NSSize(width: 420, height: 90))
            await settle(0.6)
            scenes.append(await report(name: "End of playlist notice"))
            pill.close()
        }

        do {
            HDRPatternWindow.show()
            await settle(1.0)
            if let window = HDRPatternWindow.window {
                scenes.append(await report(name: "HDR Test Pattern"))
                window.close()
            }
        }
        return scenes
    }

    /// Three differently named links to the fixture, so the playlist has rows that read differently.
    static func fixtureLinks(for file: URL) -> [URL] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-ax-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(folder)
        return ["Episode 1", "Episode 2", "Episode 3"].map { name in
            let link = folder.appendingPathComponent("\(name).\(file.pathExtension)")
            try? FileManager.default.removeItem(at: link)
            try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            return link
        }
    }

    /// `--accessibility-layout [FILE]`: opens the player at several widths down to the window's minimum and reports every
    /// control that lies outside the window or crowds its edge (clipped). Returns the problems found.
    static func layoutProblems(file: URL) async -> [String] {
        var problems: [String] = []
        let prefs = Preferences.shared
        let savedQueue = prefs.queueNextEpisodes
        defer { prefs.queueNextEpisodes = savedQueue }
        prefs.queueNextEpisodes = false
        let controller = PlayerWindowController(model: PlayerModel())
        let model = controller.model
        controller.show()
        // The window is left open: the process exits right after, and closing a window whose accessibility tree was just
        // read can deadlock inside SwiftUI's observation machinery.
        model.open(file, autoplay: false)
        await wait(8) { model.status == .ready }
        guard model.status == .ready, let window = controller.window else { return ["the fixture did not load"] }
        let controls: Set<String> = ["AXButton", "AXMenuButton", "AXSlider", "AXPopUpButton"]
        for width: CGFloat in [320, 400, 480, 600, 800, 1100] {
            window.setContentSize(NSSize(width: width, height: max(240, width * 9 / 16)))
            model.noteActivity()
            await settle(0.6)
            let nodes = await walkFirstWindow()
            guard let root = nodes.first?.frame, nodes.contains(where: { $0.label == "Playback controls" }) else {
                problems.append("width \(Int(width)): no control bar in the tree"); continue
            }
            if ProcessInfo.processInfo.environment["REEL_LAYOUT_VERBOSE"] != nil {
                for n in nodes where n.frame.height > 0 { print("   \(n.role) \(n.label) \(Int(n.frame.minX - root.minX)),\(Int(n.frame.minY - root.minY)) \(Int(n.frame.width))x\(Int(n.frame.height))") }
            }
            // Every control sits inside the window with the bar's margin on both sides.
            let margin = ControlBarLayout.outerMargin + ControlBarLayout.innerPadding - 1
            var count = 0
            for node in nodes where controls.contains(node.role) && node.subrole.isEmpty && node.frame.height > 0 {
                count += 1
                if node.frame.minX < root.minX + margin - 0.5 || node.frame.maxX > root.maxX - margin + 0.5 {
                    problems.append("width \(Int(width)): \"\(node.label)\" is clipped or crowds the edge (\(Int(node.frame.minX - root.minX))…\(Int(node.frame.maxX - root.minX)) of \(Int(root.width)))")
                }
            }
            print("layout width \(Int(width)): window \(Int(root.width)) pt, \(count) controls inside")
            if count < 4 { problems.append("width \(Int(width)): only \(count) controls found") }
        }
        return problems
    }

    static func runLayout(file: URL?) {
        DebugWatchdog.arm("accessibility layout")
        setvbuf(stdout, nil, _IOLBF, 0)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        Task { @MainActor in
            guard isTrusted, let file = file ?? defaultFixture() else { print("layout: cannot read the accessibility tree or find a fixture"); exit(2) }
            let problems = await layoutProblems(file: file)
            problems.forEach { print("!! \($0)") }
            print("layout: \(problems.isEmpty ? "PASS" : "FAIL") (\(problems.count) problems)")
            fflush(stdout)
            exit(problems.isEmpty ? 0 : 1)
        }
    }

    /// `--transcript-storm FILE [--seconds N]`: shows and hides the transcript panel over and over (every 3 to 25 ms) while the accessibility client reads
    /// the window's tree, lines arrive in the subtitle track and the playhead jumps. Looking for the stall seen once in the `showsTranscript` setter.
    static func runTranscriptStorm(file: URL?, seconds: Double) {
        DebugWatchdog.arm("transcript storm", seconds: seconds + 60)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        Task { @MainActor in
            guard isTrusted, let file = file ?? defaultFixture() else { print("storm: cannot read the accessibility tree or find a fixture"); exit(2) }
            let controller = PlayerWindowController(model: PlayerModel())
            let model = controller.model
            controller.show()
            controller.window?.setContentSize(NSSize(width: 960, height: 540))
            model.open(file, autoplay: true)
            await wait(8) { model.status == .ready }
            let subtitles = file.deletingLastPathComponent().appendingPathComponent("pattern.srt")
            if FileManager.default.fileExists(atPath: subtitles.path) { model.loadSubtitleFile(subtitles) }
            let pid = ProcessInfo.processInfo.processIdentifier
            var toggles = 0, walks = 0, jumps = 0, lines = 0
            var generator = SystemRandomNumberGenerator()
            let end = Date().addingTimeInterval(seconds)
            var walk: Task<[Node], Never>?
            // REEL_STORM_SERIAL=ms: a walk is waited for before the next change, and the main loop is left alone for that long after it (the dump's own pattern).
            let serialValue = ProcessInfo.processInfo.environment["REEL_STORM_SERIAL"].flatMap(Int.init)
            let serial = serialValue != nil, quiet = serialValue ?? 0
            let noWalks = ProcessInfo.processInfo.environment["REEL_STORM_NO_WALKS"] != nil
            let storm = SubtitleTrack()
            while Date() < end {
                DebugWatchdog.note("storm: toggle \(toggles), walks \(walks), jumps \(jumps), lines \(lines)")
                model.toggleTranscript(); toggles += 1
                switch Int.random(in: 0..<5, using: &generator) {
                case 0:
                    if walk == nil, !noWalks { walk = Task.detached(priority: .userInitiated) { childWalk(pid: pid) }; walks += 1 }
                case 1:
                    if model.duration > 1 { DebugWatchdog.breadcrumb("storm seek"); model.seek(to: Double.random(in: 0..<model.duration, using: &generator)); jumps += 1 }
                case 2:
                    let t = Double(lines) * 0.5
                    storm.add([SubtitleCue(start: t, end: t + 0.4, text: "storm line \(lines)")]); lines += 1
                    DebugWatchdog.breadcrumb("storm line \(lines)"); model.refreshTranscript()
                case 3:
                    model.noteActivity(); model.controlsVisible.toggle()
                default:
                    model.findInTranscript()
                }
                if serial, let w = walk { _ = await w.value; walk = nil; for _ in 0..<(quiet == 0 ? 1 : 2) { try? await Task.sleep(for: .milliseconds(quiet)) } }
                if let w = walk, w.isCancelled == false {
                    // Collect a finished walk without waiting on a running one.
                    try? await Task.sleep(for: .milliseconds(Int.random(in: 3...25, using: &generator)))
                    if toggles % 7 == 0 { _ = await w.value; walk = nil }
                } else {
                    try? await Task.sleep(for: .milliseconds(Int.random(in: 3...25, using: &generator)))
                }
            }
            if let w = walk { _ = await w.value }
            model.showsTranscript = false
            print("storm: \(toggles) toggles, \(walks) accessibility walks, \(jumps) seeks, \(lines) lines in \(Int(seconds)) s: no stall (the main thread answered every time)")
            fflush(stdout)
            exit(0)
        }
    }

    /// The command-line entry: prints every scene and exits with 1 when anything is flagged.
    static func run(file: URL?) {
        DebugWatchdog.arm("accessibility dump")
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        Task { @MainActor in
            let scenes = await allScenes(file: file ?? defaultFixture())
            DebugWatchdog.note("printing the result")
            var total = 0
            for scene in scenes { print(text(scene)); total += scene.findings.count }
            print("accessibility dump: \(scenes.count) scenes, \(scenes.reduce(0) { $0 + $1.nodes.count }) elements, \(total) findings")
            fflush(stdout)
            exit(total == 0 ? 0 : 1)
        }
    }
}

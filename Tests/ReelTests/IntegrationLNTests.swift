import XCTest
@testable import Reel

/// Lane N (editable shortcuts, AirPlay) meeting lane L (Library, Media Info, Edit Details, log) and lane G (damage row): the commands of every
/// lane are in the shortcut editor, can be rebound, and the lanes' debug flags and statistics rows get along.
final class IntegrationLNTests: XCTestCase {
    /// Runs the built `Reel` with debug flags (a throwaway settings suite, see StateIsolation) and returns its output.
    static func runReel(_ arguments: [String], timeout: TimeInterval = 120) throws -> (status: Int32, output: String) {
        let binary = Bundle(for: IntegrationLNTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        _ = try XCTUnwrap(FileManager.default.isExecutableFile(atPath: binary.path) ? binary : nil, "build the Reel product first")
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let killer = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private struct EditorLine {
        var group, name, original, locked, free, reserved, taken: String
    }

    private func editorLines() throws -> [String: EditorLine] {
        let (status, output) = try Self.runReel(["--shortcuts", "--shortcut-editor-check"])
        XCTAssertEqual(status, 0)
        var result: [String: EditorLine] = [:]
        for line in output.split(separator: "\n") where line.hasPrefix("editor\t") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 8 else { continue }
            result["\(f[1]) ▸ \(f[2])"] = EditorLine(group: f[1], name: f[2], original: f[3], locked: f[4], free: f[5], reserved: f[6], taken: f[7])
        }
        let summary = try XCTUnwrap(output.split(separator: "\n").first { $0.hasPrefix("editor-summary") }, String(output.suffix(300)))
        XCTAssertTrue(summary.contains("collisions=0"), "two commands share a default shortcut: \(summary)")
        return result
    }

    /// Every command lane L added is in the editor under the menu it lives in, can be given a free shortcut, refuses a reserved one and
    /// conflicts with a shortcut another command holds.
    func testEveryCommandOfLaneLIsInTheEditorAndCanBeRebound() throws {
        let lines = try editorLines()
        let expected = ["File ▸ Media Info", "File ▸ Edit Details…", "Window ▸ Library", "Help ▸ Show Log", "Help ▸ Copy Diagnostic Report", "Help ▸ Install Command Line Tool…"]
        for key in expected {
            let line = try XCTUnwrap(lines[key], "\(key) is missing from the shortcut editor; has \(lines.keys.sorted())")
            XCTAssertEqual(line.locked, "-", "\(key) cannot be rebound: \(line.locked)")
            XCTAssertEqual(line.free, "free=assigned", key)
            XCTAssertEqual(line.reserved, "reserved=refused", key)
            XCTAssertTrue(line.taken.hasPrefix("taken=conflict:"), "\(key): \(line.taken)")
        }
        // Defaults: lane L's two keyed commands keep their keys.
        XCTAssertEqual(lines["File ▸ Media Info"]?.original, "⌘I")
        XCTAssertEqual(lines["Window ▸ Library"]?.original, "⌃⌘L")
        // The system's own window commands stay locked.
        XCTAssertNotEqual(lines["Window ▸ Minimize"]?.locked, "-")
    }

    func testEveryCommandOfLaneNIsInTheEditorToo() throws {
        let lines = try editorLines()
        XCTAssertNotNil(lines.keys.first { $0.contains("AirPlay") }, "AirPlay commands are missing from the editor: \(lines.keys.sorted())")
    }

    /// Found by the accessibility dump once the Library window was in it: two files with the same name in different folders were two buttons
    /// with the same label. The folder is part of the label when the file is not at the top of its library folder.
    func testLibraryCellsWithTheSameNameInDifferentFoldersAreToldApart() {
        let folder = LibraryFolder(id: UUID(), path: "/Videos", bookmark: nil, added: Date())
        func entry(_ directory: String) -> LibraryEntry {
            LibraryEntry(file: LibraryFile(path: "/Videos/\(directory)/Episode 1.mkv", folderID: folder.id, relativeDirectory: directory, name: "Episode 1.mkv", size: 1, modified: Date(), added: Date()),
                         duration: nil, progress: .unwatched, lastPlayed: nil)
        }
        let labels = Set([entry("Show One/Season 1"), entry("Show Two"), entry("")].map(\.accessibilityLabel))
        XCTAssertEqual(labels.count, 3, "\(labels)")
        XCTAssertEqual(entry("").accessibilityLabel, "Episode 1", "a file at the top of its folder keeps the short label")
        XCTAssertEqual(entry("Show One/Season 1").accessibilityLabel, "Episode 1 in Show One ▸ Season 1")
    }

    // MARK: The whole-interface list

    @MainActor
    func testTheWholeInterfaceListHasTheLibraryLogAndShortcutEditorScenes() {
        let names = Set(HDRWholeInterface.scenes.map(\.name))
        for name in ["Library cells", "Log lines", "Keyboard Shortcuts rows", "Shortcut editor rows", "Shortcut editor (recording)", "Shortcut editor (conflict)"] {
            XCTAssertTrue(names.contains(name), name)
        }
        XCTAssertEqual(HDRWholeInterface.scenes.count, 37, "recount the scenes in the HDR report notes when this changes")
    }

    /// The player's source scan covers Views/ only; the Library and the log window draw in their own folders and must follow the same rule.
    /// (Edit Details and Media Info are standard sheets drawn with system controls, like Settings.)
    @MainActor
    func testTheLibraryAndLogWindowsHaveNoRawWhiteOrColor() throws {
        let sources = HDRWholeInterfaceTests.sources
        let files = ["Library/LibraryView.swift", "Diagnostics/LogWindow.swift"].map { sources.appendingPathComponent($0) }
        let color = try NSRegularExpression(pattern: #"(?<![\w])\.(white|yellow|red|green|orange|purple|blue|gray|cyan|pink|mint|teal|indigo|brown)\b"#)
        let raw = try NSRegularExpression(pattern: #"\.foregroundColor\(|\.tint\(\.|accentColor|foregroundStyle\(\s*(\.|Color\.)(primary|secondary|tertiary|quaternary)|Color\.(primary|secondary)|NSColor\.|CGColor\("#)
        var problems: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() {
                let code = line.components(separatedBy: " // ").first ?? line
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                let range = NSRange(code.startIndex..., in: code)
                guard color.firstMatch(in: code, range: range) != nil || raw.firstMatch(in: code, range: range) != nil else { continue }
                if code.contains(".hdr(") || code.contains(".hdrWhite") || code.contains("HDRForeground") || line.contains("HDR-exempt:") { continue }
                problems.append("\(file.lastPathComponent):\(i + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        XCTAssertEqual(problems, [], "Raw white or colors in the Library or log window. Use .hdrWhite / .hdr(...), or add `// HDR-exempt: <reason>`.")
    }

    // MARK: Debug flags run on throwaway settings

    /// A debug flag missing from `StateIsolation.debugFlags` would run against the owner's real settings, recents and library.
    func testEveryDebugFlagOfLanesLGAndNIsIsolated() {
        let flags = ["--airplay", "--captions", "--sync-subtitles", "--info-report", "--metadata-test", "--library-bench", "--library-snapshot", "--launch-plan", "--diagnostic-report",
                     "--log-test", "--log-bench", "--corpus-one", "--corpus-report", "--corpus-tools-report", "--corpus-tools-one", "--hardware-report", "--hardware-one",
                     "--shortcuts", "--menus", "--accessibility-dump", "--accessibility-layout", "--snapshot"]
        for flag in flags { XCTAssertTrue(StateIsolation.debugFlags.contains(flag), "\(flag) would run on the owner's real settings") }
    }

    /// Every flag the code looks for that is not a listed flag must be a modifier of one (it only changes how a listed flag runs).
    @MainActor
    func testNoUnlistedFlagRunsOnItsOwn() throws {
        let modifiers: Set<String> = [
            "--a11y-only", "--airplay-watch", "--captions-only", "--bookmarks-only", "--chapters-only", "--continue-watching-only", "--design-pass-only", "--framing-only", "--no-avoidance", "--only",
            "--open-picker", "--organization-only", "--play", "--playlist-small-only", "--prefix", "--range", "--readback", "--shortcut-editor-check", "--shortcut-editor-only",
            "--shortcut-overrides", "--shortcut-play", "--shortcut-press", "--shortcut-press-command", "--statistics-only", "--timeout", "--transcript-only",
            // Modifiers of the music and projection flags (lanes J and K): they only change how a listed flag runs.
            "--seconds", "--window", "--projection-only", "--lag", "--preroll", "--extended",
            // Modifiers of the network, audio, convert, stream, disc and capture flags (lanes B to H): they only change how a listed flag runs.
            "--network-only", "--combined-only", "--video-only", "--export-only", "--live-only", "--audio-only", "--subtitle-lanes-only",
            "--title", "--encode", "--paced", "--out", "--cache", "--lang", "--flip-h", "--flip-v",
            // Options of Convert (lane T): they only change how --convert runs.
            "--tone-map", "--also", "--deinterlace",
            // Modifiers of the caption flags (lane Q): which decoder reads CC1/CC3, and whether an export keeps the caption's own style.
            "--own-608", "--styled",
            // Modifiers of the hunt X7 harnesses (--projection-stress, --spatial-stress, --scale-bench).
            "--no-readback", "--phases", "--then", "--chapter-file", "--tracks", "--label", "--files",
            // Modifiers of the design pass (D1: capture options of --snapshot) and of --info-report (--json prints the Media Info export).
            "--design-d1-only", "--scene", "--small-parent", "--json",
            // Modifier of --menus: prints the separator lines too.
            "--separators",
            // Modifiers of --plex-bench: how long it watches the idle window, and only the gate's scrolling, so many times.
            "--idle", "--gate",
        ]
        let pattern = try NSRegularExpression(pattern: #"(firstIndex\(of: |contains\(|== )"(--[a-z0-9-]+)""#)
        let enumerator = FileManager.default.enumerator(at: HDRWholeInterfaceTests.sources, includingPropertiesForKeys: nil)
        var unlisted: [String] = []
        var scanned = 0
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let flag = (text as NSString).substring(with: match.range(at: 2))
                if !StateIsolation.debugFlags.contains(flag), !modifiers.contains(flag) { unlisted.append("\(url.lastPathComponent): \(flag)") }
            }
        }
        XCTAssertGreaterThan(scanned, 150, "the scan must really read the sources")
        XCTAssertEqual(Set(unlisted), [], "A new debug flag must be added to StateIsolation.debugFlags (or to this list when it only modifies a listed flag).")
    }
}

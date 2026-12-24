import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The menu bar as it was rearranged: the order of every menu, nothing of 1.0.3 lost, no key twice.
final class HuntU1MenuTests: XCTestCase {
    private static func dump() throws -> [[String]] {
        let products = Bundle(for: Token.self).bundleURL.deletingLastPathComponent()
        let binary = products.appendingPathComponent("Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "no Reel binary next to the tests")
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--menus", "--separators"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.components(separatedBy: "\t") }
    }

    private final class Token {}

    /// The entries directly in the menu at `path`, submenus as one entry, lines as "---" (leading, trailing and doubled lines do not show).
    private static func entries(_ lines: [[String]], in path: [String]) -> [String] {
        var out: [String] = []
        for line in lines {
            let parts = line[0].components(separatedBy: " ▸ ")
            guard parts.count > path.count, Array(parts.prefix(path.count)) == path else { continue }
            var title = parts[path.count]
            if title.hasPrefix("Audio Delay: ") { title = "Audio Delay" }
            if title.hasPrefix("Subtitle Delay: ") { title = "Subtitle Delay" }
            if title.hasPrefix("Delay for This Output") { title = "Delay for This Output" }
            if out.last != title { out.append(title) }
        }
        while out.last == "---" { out.removeLast() }
        while out.first == "---" { out.removeFirst() }
        return out
    }

    private func check(_ path: [String], _ expected: String, _ lines: [[String]], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Self.entries(lines, in: path), expected.components(separatedBy: " | "), path.joined(separator: " ▸ "), file: file, line: line)
    }

    func testTheOrderOfEveryMenu() throws {
        let lines = try Self.dump()
        check(["File"], "New Window | Open… | Open URL… | Open Disc… | Open Other | --- | Close | Save Current Frame As… | Save Playlist As… | --- | Convert… | Export | --- | Show in Finder | Media Info | Edit Details…",
              lines.filter { !$0[0].contains("Open Recent") })
        check(["File", "Open Other"], "From Clipboard | Playlist File… | Podcast Feed… | Browse Network… | Capture Device…", lines.filter { !$0[0].contains("Recent Discs") })
        check(["File", "Export"], "Export Clip… | Extract Audio… | Animated GIF… | --- | Convert Several Files… | Convert Playlist…", lines)
        let edit = Self.entries(lines, in: ["Edit"])
        let copy = try XCTUnwrap(edit.firstIndex(of: "Copy Current Frame"))
        XCTAssertEqual(Array(edit[(copy - 2)...(copy + 1)]), ["Select All", "---", "Copy Current Frame", "Find"])
        check(["Edit", "Find"], "Find in Transcript… | Find Next | Find Previous", lines)
        check(["View"], "Show Playlist | Show Transcript | Show Lyrics | Show Playback Statistics | --- | Half Size | Actual Size | Double Size | Fit to Screen | Fit to Window | Fill Window | Zoom In | Zoom Out | Reset Zoom | Aspect Ratio | Reset Framing | --- | Float on Top | Mini Video Player | Mini Player | Standard Music Window | Picture in Picture | --- | Enter Full Screen", lines)
        check(["Playback"], "Play | Skip Back 10 s | Skip Forward 10 s | Skip Back 1 Minute | Skip Forward 1 Minute | Previous Frame | Next Frame | Go to Time… | Go to Live | --- | Chapters | Skip Intro, Recap or Credits | Bookmarks | --- | Speed | Loop | A–B Loop | Sleep Timer | --- | Previous in Playlist | Next in Playlist | Shuffle | Repeat | Playlist | --- | Recording | --- | Disc | --- | AirPlay | Cast to Chromecast… | Stream to Network…",
              lines.map { $0[0].hasPrefix("Playback ▸ Skip Back ") || $0[0].hasPrefix("Playback ▸ Skip Forward ") ? [$0[0].replacingOccurrences(of: #"Skip (Back|Forward) \d+ s$"#, with: "Skip $1 10 s", options: .regularExpression)] : $0 })
        check(["Playback", "Chapters"], "Previous Chapter | Next Chapter", lines)
        check(["Playback", "Playlist"], "Play Next | Add to Queue | Stop After Current | --- | Sort | Clear", lines)
        check(["Playback", "Recording"], "Start Recording | Show Last Recording | --- | Keep the Last 30 Seconds of This Stream | Record from 30 Seconds Ago | --- | Stop Background Recordings", lines)
        check(["Audio"], "Volume Up | Volume Down | Mute | --- | Next Audio Track | --- | Audio Delay | Audio Earlier | Audio Later | Reset Audio Delay | --- | Night Mode | Dialogue Boost | Normalize Volume | --- | Equalizer… | Use Equalizer | Stereo Mode | Downmix | --- | Output Device | Pass Through to Receiver | Delay for This Output | --- | Music",
              lines.filter { !$0[0].contains("Audio Effects") })
        check(["Subtitles"], "Off | --- | Next Subtitle Track | Second Subtitle Track | --- | Load Subtitle File… | Find Subtitles Online… | --- | Subtitle Delay | Subtitles Earlier | Subtitles Later | Reset Subtitle Delay | --- | Larger | Smaller | Default Size | --- | Generate Subtitles… | Save Generated Subtitles As… | Remove Generated Subtitles | --- | Translate Subtitles… | Save Translated Subtitles As… | Remove Translated Subtitles | --- | Sync Subtitles to Sound… | Save Synced Subtitles As… | Remove Subtitle Sync | --- | Export Captions…",
              lines.filter { !$0[0].contains("Text Encoding") })
        let window = Self.entries(lines, in: ["Window"])
        let library = try XCTUnwrap(window.firstIndex(of: "Library"))
        XCTAssertEqual(window[library + 1], "Conversions")
        XCTAssertLessThan(library, try XCTUnwrap(window.firstIndex(of: "Bring All to Front")), "Reel's windows are listed before Bring All to Front")
    }

    func testEveryCommandOfTheLastVersionIsThereExactlyOnce() throws {
        let now = try Self.dump().map { $0[0] }
        var renamed = ShortcutOverrides.movedCommands
        renamed["Playback ▸ Start Recording"] = "Playback ▸ Recording ▸ Start Recording"
        for command in Self.commands103 {
            let expected = renamed[command] ?? command
            XCTAssertEqual(now.filter { $0 == expected }.count, 1, "\(command) → \(expected)")
        }
    }

    func testNoKeyIsOnTwoCommands() throws {
        var owners: [String: [String]] = [:]
        for line in try Self.dump() where line.count > 1 && line[1] != "-" { owners[line[1], default: []].append(line[0]) }
        for (key, commands) in owners { XCTAssertEqual(commands.count, 1, "\(key): \(commands)") }
        XCTAssertEqual(owners["⌘1"], ["View ▸ Show Playback Statistics"])
        XCTAssertEqual(owners["⇧⌘2"], ["View ▸ Half Size"])
        XCTAssertNil(owners["⌥⌘I"])
    }

    // MARK: - Keys the viewer chose

    func testAShortcutFileFromBeforeKeepsItsKeysUnderTheNewNames() throws {
        let old = ShortcutOverrides(defaults: MemoryDefaults())
        let key = ShortcutBinding(key: "9", flags: [.command, .option])
        for name in ["File ▸ Export Clip…", "View ▸ Find in Transcript", "Playback ▸ Previous Chapter", "Playback ▸ Sort Playlist ▸ Name", "File ▸ Show Conversions"] {
            old.set(key, for: name, default: .none)
        }
        let result = try ShortcutOverrides.parse(try old.exportData())
        XCTAssertEqual(Set(result.accepted.keys), ["File ▸ Export ▸ Export Clip…", "Edit ▸ Find ▸ Find in Transcript…", "Playback ▸ Chapters ▸ Previous Chapter",
                                                   "Playback ▸ Playlist ▸ Sort ▸ Name", "Window ▸ Conversions"])
    }

    func testAStoredKeyIsReadUnderTheNewName() throws {
        let defaults = MemoryDefaults()
        let key = ShortcutBinding(key: "9", flags: [.command, .option])
        ShortcutOverrides(defaults: defaults).set(key, for: "File ▸ Export Clip…", default: .none)
        XCTAssertEqual(ShortcutOverrides(defaults: defaults).override(for: "File ▸ Export ▸ Export Clip…"), key)
    }

    func testAKeyTheViewerAlreadyUsesStaysTheirs() throws {
        let defaults = MemoryDefaults()
        let commandOne = ShortcutBinding(key: "1", flags: [.command])
        ShortcutOverrides(defaults: defaults).set(commandOne, for: "Playback ▸ Loop", default: .none)
        let now = ShortcutOverrides(defaults: defaults)
        XCTAssertEqual(now.override(for: "Playback ▸ Loop"), commandOne)
        XCTAssertEqual(now.override(for: "View ▸ Show or Hide Playback Statistics"), ShortcutBinding.none, "the statistics give the key up")
        XCTAssertNil(now.override(for: "View ▸ Half Size"))
    }

    /// What 1.0.3 stored, word for word: keys given to commands that have since been renamed, moved, or both.
    func testKeysStoredBy103StillWork() {
        let defaults = MemoryDefaults()
        let old = ["File ▸ Export Animated GIF…", "File ▸ Open Playlist…", "Playback ▸ Clear Playlist", "View ▸ Find Next in Transcript", "File ▸ Stop Background Recordings"]
        let entries = old.enumerated().map { "{\"command\":\"\($1)\",\"key\":\"\($0 + 4)\",\"modifiers\":[\"control\",\"option\"]}" }
        defaults.set("{\"format\":\"\(ShortcutOverrides.fileFormat)\",\"version\":1,\"shortcuts\":[\(entries.joined(separator: ","))]}", forKey: ShortcutOverrides.defaultsKey)
        let store = ShortcutOverrides(defaults: defaults)
        let new = ["File ▸ Export ▸ Animated GIF…", "File ▸ Open Other ▸ Playlist File…", "Playback ▸ Playlist ▸ Clear", "Edit ▸ Find ▸ Find Next", "Playback ▸ Recording ▸ Stop Background Recordings"]
        for (index, id) in new.enumerated() {
            XCTAssertEqual(store.override(for: id), ShortcutBinding(key: "\(index + 4)", flags: [.control, .option]), id)
        }
    }

    /// A short title in a submenu is spelled out where it stands without the submenu.
    func testShortTitlesAreSpelledOutInTheShortcutEditor() throws {
        let names = Set(ShortcutCatalog.fullNames.values)
        XCTAssertTrue(names.isSuperset(of: ["Clear Playlist", "Export Animated GIF…", "Find Next in Transcript", "Open Playlist File…"]))
        let paths = Set(try Self.dump().map { $0[0] })
        for id in ShortcutCatalog.fullNames.keys { XCTAssertTrue(paths.contains(id), "\(id) is not in the menus") }
    }

    /// AppKit must see ⇧⌘2 (which types "@") as the menu's "2" with Shift and Command.
    @MainActor
    func testShiftCommandTwoReachesAMenuItem() throws {
        _ = NSApplication.shared
        final class Target: NSObject { var fired = 0; @objc func fire() { fired += 1 } }
        let target = Target()
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "Half Size", action: #selector(Target.fire), keyEquivalent: "2")
        item.keyEquivalentModifierMask = [.command, .shift]
        item.target = target
        let cg = try XCTUnwrap(CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: 19, keyDown: true))
        cg.flags = [.maskCommand, .maskShift]
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        XCTAssertTrue(menu.performKeyEquivalent(with: event), "\(event.charactersIgnoringModifiers ?? "")")
        XCTAssertEqual(target.fired, 1)
    }

    @MainActor
    func testTheMacsOwnFullScreenKeys() throws {
        func key(_ character: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                           characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: 3))
        }
        XCTAssertTrue(PlayerWindowController.isSystemFullScreenKey(try key("f", [.command, .control])))
        XCTAssertTrue(PlayerWindowController.isSystemFullScreenKey(try key("f", [.function])))
        XCTAssertFalse(PlayerWindowController.isSystemFullScreenKey(try key("f", [])), "plain F is the menu item's")
        XCTAssertFalse(PlayerWindowController.isSystemFullScreenKey(try key("f", [.command])))
        XCTAssertFalse(PlayerWindowController.isSystemFullScreenKey(try key("g", [.command, .control])))
    }

    /// Every command of 1.0.3 that does not depend on this Mac or on what was opened before.
    static let commands103: [String] = """
        File ▸ New Window
        File ▸ Open…
        File ▸ Open URL…
        File ▸ Open from Clipboard
        File ▸ Open Podcast Feed…
        File ▸ Browse Network…
        File ▸ Open Disc…
        File ▸ Open Playlist…
        File ▸ Save Playlist As…
        File ▸ Open Capture Device…
        File ▸ Stop Background Recordings
        File ▸ Last 30 Seconds of a Stream ▸ Keep the Last 30 Seconds of This Stream
        File ▸ Last 30 Seconds of a Stream ▸ Record from 30 Seconds Ago
        File ▸ Load Subtitle File…
        File ▸ Show in Finder
        File ▸ Media Info
        File ▸ Edit Details…
        File ▸ Save Current Frame As…
        File ▸ Copy Current Frame
        File ▸ Convert…
        File ▸ Convert Several Files…
        File ▸ Convert Playlist…
        File ▸ Export Clip…
        File ▸ Extract Audio…
        File ▸ Export Animated GIF…
        File ▸ Show Conversions
        File ▸ Close
        View ▸ Show Playlist
        View ▸ Show Transcript
        View ▸ Show Lyrics
        View ▸ Mini Player
        View ▸ Standard Music Window
        View ▸ Show Playback Statistics
        View ▸ Find in Transcript
        View ▸ Find Next in Transcript
        View ▸ Find Previous in Transcript
        View ▸ Go to Live
        View ▸ Actual Size
        View ▸ Half Size
        View ▸ Double Size
        View ▸ Fit to Screen
        View ▸ Fit to Window
        View ▸ Fill Window
        View ▸ Zoom In
        View ▸ Zoom Out
        View ▸ Reset Zoom
        View ▸ Aspect Ratio ▸ Default
        View ▸ Aspect Ratio ▸ 16:9
        View ▸ Aspect Ratio ▸ 4:3
        View ▸ Aspect Ratio ▸ 2.39:1
        View ▸ Aspect Ratio ▸ 1.85:1
        View ▸ Reset Framing
        View ▸ Enter Full Screen
        View ▸ Float on Top
        View ▸ Mini Video Player
        View ▸ Picture in Picture
        Playback ▸ Play
        Playback ▸ Skip Back 10 s
        Playback ▸ Skip Forward 10 s
        Playback ▸ Skip Back 1 Minute
        Playback ▸ Skip Forward 1 Minute
        Playback ▸ Previous Frame
        Playback ▸ Next Frame
        Playback ▸ Go to Time…
        Playback ▸ Previous Chapter
        Playback ▸ Next Chapter
        Playback ▸ Skip Intro, Recap or Credits
        Playback ▸ Bookmarks ▸ Add Bookmark
        Playback ▸ Bookmarks ▸ Add Bookmark with Name…
        Playback ▸ Bookmarks ▸ Next Bookmark
        Playback ▸ Bookmarks ▸ Previous Bookmark
        Playback ▸ Bookmarks ▸ Remove Bookmark
        Playback ▸ Bookmarks ▸ Export Bookmarks…
        Playback ▸ Bookmarks ▸ Remove All Bookmarks…
        Playback ▸ Previous in Playlist
        Playback ▸ Next in Playlist
        Playback ▸ Shuffle
        Playback ▸ Repeat ▸ Repeat Off
        Playback ▸ Repeat ▸ Repeat All
        Playback ▸ Repeat ▸ Repeat One
        Playback ▸ Stop After Current
        Playback ▸ Play Next
        Playback ▸ Add to Queue
        Playback ▸ Sort Playlist ▸ Name
        Playback ▸ Sort Playlist ▸ Natural Episode Order
        Playback ▸ Sort Playlist ▸ Duration
        Playback ▸ Sort Playlist ▸ Date Added
        Playback ▸ Sort Playlist ▸ Shuffle Order
        Playback ▸ Sort Playlist ▸ Undo Sort
        Playback ▸ Clear Playlist
        Playback ▸ Loop
        Playback ▸ A–B Loop ▸ Set Loop Start (A)
        Playback ▸ A–B Loop ▸ Set Loop End (B)
        Playback ▸ A–B Loop ▸ Clear A–B Loop
        Playback ▸ Start Recording
        Playback ▸ Show Last Recording
        Playback ▸ Speed ▸ Faster
        Playback ▸ Speed ▸ Slower
        Playback ▸ Speed ▸ Normal Speed
        Playback ▸ Speed ▸ 0.25×
        Playback ▸ Speed ▸ 0.5×
        Playback ▸ Speed ▸ 0.75×
        Playback ▸ Speed ▸ 1×
        Playback ▸ Speed ▸ 1.25×
        Playback ▸ Speed ▸ 1.5×
        Playback ▸ Speed ▸ 1.75×
        Playback ▸ Speed ▸ 2×
        Playback ▸ Speed ▸ 3×
        Playback ▸ Speed ▸ 4×
        Playback ▸ Sleep Timer ▸ Off
        Playback ▸ Sleep Timer ▸ 15 Minutes
        Playback ▸ Sleep Timer ▸ 30 Minutes
        Playback ▸ Sleep Timer ▸ 45 Minutes
        Playback ▸ Sleep Timer ▸ 60 Minutes
        Playback ▸ Sleep Timer ▸ 90 Minutes
        Playback ▸ Sleep Timer ▸ End of Current Video
        Playback ▸ Sleep Timer ▸ At End of Playlist ▸ Do Nothing
        Playback ▸ Sleep Timer ▸ At End of Playlist ▸ Sleep the Mac
        Playback ▸ Sleep Timer ▸ At End of Playlist ▸ Quit Reel
        Playback ▸ Disc ▸ Play Main Title
        Playback ▸ Disc ▸ Choose Title…
        Playback ▸ Disc ▸ Previous Title
        Playback ▸ Disc ▸ Next Title
        Playback ▸ Disc ▸ Subtitles ▸ Off
        Playback ▸ Disc ▸ Disc Menu
        Playback ▸ Disc ▸ Title Menu
        Playback ▸ Disc ▸ Go Up
        Playback ▸ Stream to Network…
        Playback ▸ Cast to Chromecast…
        Playback ▸ AirPlay ▸ Choose AirPlay Destination…
        Playback ▸ AirPlay ▸ Convert for AirPlay…
        Video ▸ Video Adjustments…
        Video ▸ Apply Adjustments
        Video ▸ Reset Adjustments
        Video ▸ Rotate Right
        Video ▸ Rotate Left
        Video ▸ Flip Horizontal
        Video ▸ Flip Vertical
        Video ▸ Crop ▸ None
        Video ▸ Crop ▸ 16:9
        Video ▸ Crop ▸ 4:3
        Video ▸ Crop ▸ 1.85:1
        Video ▸ Crop ▸ 2.39:1
        Video ▸ Crop ▸ 1:1
        Video ▸ Crop ▸ Remove Black Bars
        Video ▸ Reset Rotation, Flips and Crop
        Video ▸ Deinterlace ▸ Automatic
        Video ▸ Deinterlace ▸ On
        Video ▸ Deinterlace ▸ Off
        Video ▸ Deinterlace ▸ Bwdif (best)
        Video ▸ Deinterlace ▸ Yadif (faster)
        Video ▸ Projection ▸ Flat
        Video ▸ Projection ▸ 360°
        Video ▸ Projection ▸ 180°
        Video ▸ Projection ▸ Cubemap
        Video ▸ Projection ▸ Fisheye 180°
        Video ▸ Projection ▸ Little Planet
        Video ▸ Projection ▸ 3D Layout ▸ Not 3D
        Video ▸ Projection ▸ 3D Layout ▸ Side-by-Side
        Video ▸ Projection ▸ 3D Layout ▸ Top and Bottom
        Video ▸ Projection ▸ 3D Layout ▸ Two Views (Spatial Video)
        Video ▸ Projection ▸ 3D View ▸ Left Eye
        Video ▸ Projection ▸ 3D View ▸ Right Eye
        Video ▸ Projection ▸ 3D View ▸ Red/Cyan Glasses
        Video ▸ Projection ▸ 3D View ▸ Green/Magenta Glasses
        Video ▸ Projection ▸ 3D View ▸ Side-by-Side
        Video ▸ Projection ▸ 3D View ▸ Top and Bottom
        Video ▸ Projection ▸ 3D View ▸ Swap Eyes
        Video ▸ Projection ▸ Reset View
        Video ▸ Projection ▸ Use Detected Settings
        Audio ▸ Volume Up
        Audio ▸ Volume Down
        Audio ▸ Mute
        Audio ▸ Next Audio Track
        Audio ▸ Night Mode
        Audio ▸ Dialogue Boost
        Audio ▸ Equalizer…
        Audio ▸ Use Equalizer
        Audio ▸ Normalize Volume
        Audio ▸ Stereo Mode ▸ Stereo
        Audio ▸ Stereo Mode ▸ Mono
        Audio ▸ Stereo Mode ▸ Left Only
        Audio ▸ Stereo Mode ▸ Right Only
        Audio ▸ Stereo Mode ▸ Swap Left and Right
        Audio ▸ Audio Effects ▸ Compressor ▸ Off
        Audio ▸ Audio Effects ▸ Compressor ▸ Gentle
        Audio ▸ Audio Effects ▸ Compressor ▸ Dialogue
        Audio ▸ Audio Effects ▸ Compressor ▸ Strong
        Audio ▸ Audio Effects ▸ Compressor ▸ Tight
        Audio ▸ Audio Effects ▸ Stereo Widener ▸ Off
        Audio ▸ Audio Effects ▸ Stereo Widener ▸ Subtle
        Audio ▸ Audio Effects ▸ Stereo Widener ▸ Wide
        Audio ▸ Audio Effects ▸ Stereo Widener ▸ Extra Wide
        Audio ▸ Audio Effects ▸ Headphone Crossfeed ▸ Off
        Audio ▸ Audio Effects ▸ Headphone Crossfeed ▸ Light
        Audio ▸ Audio Effects ▸ Headphone Crossfeed ▸ Natural
        Audio ▸ Audio Effects ▸ Headphone Crossfeed ▸ Strong
        Audio ▸ Audio Effects ▸ Karaoke (Center Cut) ▸ Off
        Audio ▸ Audio Effects ▸ Karaoke (Center Cut) ▸ Soft
        Audio ▸ Audio Effects ▸ Karaoke (Center Cut) ▸ Full
        Audio ▸ Audio Effects ▸ Reset Audio Effects
        Audio ▸ Pass Through to Receiver
        Audio ▸ Audio Earlier
        Audio ▸ Audio Later
        Audio ▸ Reset Audio Delay
        Audio ▸ Downmix ▸ Automatic
        Audio ▸ Downmix ▸ Stereo
        Audio ▸ Downmix ▸ Dolby Surround-Compatible Stereo
        Audio ▸ Downmix ▸ Night Downmix
        Audio ▸ Music ▸ Gapless Playback
        Audio ▸ Music ▸ Crossfade ▸ Off
        Audio ▸ Music ▸ Crossfade ▸ 2 Seconds
        Audio ▸ Music ▸ Crossfade ▸ 4 Seconds
        Audio ▸ Music ▸ Crossfade ▸ 6 Seconds
        Audio ▸ Music ▸ Crossfade ▸ 8 Seconds
        Audio ▸ Music ▸ Crossfade ▸ 12 Seconds
        Audio ▸ Music ▸ Shuffle Whole Albums
        Subtitles ▸ Off
        Subtitles ▸ Next Subtitle Track
        Subtitles ▸ Load Subtitle File…
        Subtitles ▸ Generate Subtitles…
        Subtitles ▸ Save Generated Subtitles As…
        Subtitles ▸ Remove Generated Subtitles
        Subtitles ▸ Translate Subtitles…
        Subtitles ▸ Save Translated Subtitles As…
        Subtitles ▸ Remove Translated Subtitles
        Subtitles ▸ Sync Subtitles to Sound…
        Subtitles ▸ Save Synced Subtitles As…
        Subtitles ▸ Export Captions…
        Subtitles ▸ Subtitles Earlier
        Subtitles ▸ Subtitles Later
        Subtitles ▸ Reset Subtitle Delay
        Subtitles ▸ Second Subtitle Track ▸ Off
        Subtitles ▸ Find Subtitles Online…
        Help ▸ Reel Help
        Help ▸ What's New in Reel
        Help ▸ Acknowledgments
        Help ▸ Keyboard Shortcuts
        Help ▸ HDR Test Pattern
        Help ▸ Show Log
        Help ▸ Copy Diagnostic Report
        Help ▸ Install Command Line Tool…
        """.split(separator: "\n").map(String.init)
}

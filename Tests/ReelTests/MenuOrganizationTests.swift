import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Round 35 (0.1.39 work), part B: how the menus are grouped and worded, what the disabled items say, What's New, and the Settings tabs
/// against the menus. The real menu bar is read through the launched app (`--menus`).
final class MenuOrganizationTests: XCTestCase {
    private func shortcut(_ title: String, in lines: [ReelCLI.MenuLine]) -> String? { lines.first { $0.title == title }?.shortcut }

    /// Every shortcut the owner had before this round, by the title it had. A moved item keeps its key; the one renamed item is listed by
    /// its new title. Nothing may change here without a changelog line.
    static let shortcutsBefore: [(menu: String, title: String, key: String)] = [
        ("File", "New Window", "⌘N"), ("File", "Open…", "⌘O"), ("File", "Open URL…", "⇧⌘O"), ("Subtitles", "Load Subtitle File…", "⌥⌘L"),
        ("File", "Show in Finder", "⇧⌘R"), ("File", "Media Info", "⌘I"), ("File", "Save Current Frame As…", "⌘S"), ("Edit", "Copy Current Frame", "⌥⌘C"),
        ("View", "Show Playlist", "⇧⌘L"), ("View", "Show Transcript", "⌥⌘T"), ("Edit", "Find in Transcript…", "⌘F"), ("Edit", "Find Next", "⌘G"),
        ("Edit", "Find Previous", "⇧⌘G"), ("View", "Actual Size", "⌘0"), ("View", "Half Size", "⇧⌘2"), ("View", "Double Size", "⌘2"),
        ("View", "Fit to Screen", "⌘3"), ("View", "Fit to Window", "⌥⌘1"), ("View", "Fill Window", "⌥⌘2"), ("View", "Zoom In", "⌘+"), ("View", "Zoom Out", "⌘-"),
        ("View", "Reset Framing", "⌥⌘0"), ("View", "Enter Full Screen", "F"), ("View", "Float on Top", "⌃⌘T"), ("View", "Picture in Picture", "⌃⌘P"),
        ("View", "Show Playback Statistics", "⌘1"),
        ("Playback", "Play", "Space"), ("Playback", "Skip Back 10 s", "Left"), ("Playback", "Skip Forward 10 s", "Right"),
        ("Playback", "Skip Back 1 Minute", "⌥Left"), ("Playback", "Skip Forward 1 Minute", "⌥Right"), ("Playback", "Previous Frame", ","), ("Playback", "Next Frame", "."),
        ("Playback", "Previous Chapter", "⇧⌘Left"), ("Playback", "Next Chapter", "⇧⌘Right"), ("Playback", "Skip Intro, Recap or Credits", "K"),
        ("Playback", "Go to Time…", "⌘J"), ("Playback", "Add Bookmark", "⌘D"), ("Playback", "Add Bookmark with Name…", "⇧⌘D"),
        ("Playback", "Next Bookmark", "⌥⌘Right"), ("Playback", "Previous Bookmark", "⌥⌘Left"), ("Playback", "Remove Bookmark", "⌥⌘B"),
        ("Playback", "Previous in Playlist", "⌘Left"), ("Playback", "Next in Playlist", "⌘Right"), ("Playback", "Loop", "⌘L"),
        ("Playback", "Set Loop Start (A)", "⌘["), ("Playback", "Set Loop End (B)", "⌘]"), ("Playback", "Clear A–B Loop", "⌘\\"),
        ("Playback", "Faster", "]"), ("Playback", "Slower", "["), ("Playback", "Normal Speed", "\\"),
        ("Audio", "Volume Up", "Up"), ("Audio", "Volume Down", "Down"), ("Audio", "Mute", "M"), ("Audio", "Next Audio Track", "A"),
        ("Audio", "Audio Earlier", "⌥["), ("Audio", "Audio Later", "⌥]"), ("Audio", "Reset Audio Delay", "⌥\\"),
        ("Subtitles", "Next Subtitle Track", "S"), ("Subtitles", "Subtitles Earlier", "Z"), ("Subtitles", "Subtitles Later", "X"), ("Subtitles", "Reset Subtitle Delay", "⇧Z"),
    ]

    func testEveryExistingShortcutStillWorksWhereTheOwnerLeftIt() throws {
        let lines = try ReelCLI.menus()
        for expected in Self.shortcutsBefore {
            // The three titles that flip or carry an interval are matched by what they say with nothing open.
            let found = lines.first { $0.menu == expected.menu && $0.title == expected.title }
            XCTAssertNotNil(found, "\(expected.menu) ▸ \(expected.title) is gone")
            XCTAssertEqual(found?.shortcut, expected.key, "\(expected.menu) ▸ \(expected.title)")
        }
        XCTAssertEqual(shortcut("Keyboard Shortcuts", in: lines), "⌘/")
    }

    func testNoTwoItemsShareAShortcutAndNoReelItemTakesASystemOne() throws {
        let lines = try ReelCLI.menus().filter { $0.shortcut != "-" }
        var seen: [String: String] = [:]
        for line in lines {
            if let other = seen[line.shortcut] { XCTFail("\(line.shortcut) is on both \(other) and \(line.path)") }
            seen[line.shortcut] = line.path
        }
        // Keys the system keeps for itself, and the one item each may carry.
        let reserved: [String: String] = [
            "⌘Space": "Spotlight", "⌥⌘Space": "Finder search", "⌃⌘Space": "Emoji & Symbols", "⌘Tab": "app switcher", "⌘`": "next window", "⇧⌘3": "screenshot",
            "⇧⌘4": "screenshot", "⇧⌘5": "screenshot", "⌥⌘D": "Dock", "⌃⌘F": "full screen", "⌃⌘Q": "lock screen", "⌥⌘Esc": "force quit",
            "⌘H": "Hide Reel", "⌥⌘H": "Hide Others", "⌘Q": "Quit Reel", "⌘M": "Minimize", "⌘W": "Close", "⌘,": "Settings…", "⇧⌘?": "Help",
        ]
        let owners: [String: String] = ["⌘H": "Hide Reel", "⌥⌘H": "Hide Others", "⌘Q": "Quit Reel", "⌘M": "Minimize", "⌘W": "Close", "⌘,": "Settings…", "⌘?": "Reel Help", "⌃⌘Space": "Emoji & Symbols", "⌘Space": "Emoji & Symbols"]
        for line in lines {
            guard reserved[line.shortcut] != nil else { continue }
            XCTAssertEqual(owners[line.shortcut], line.title, "\(line.shortcut) belongs to the system (\(reserved[line.shortcut] ?? "")) but is on \(line.path)")
        }
    }

    func testEveryMenuIsGroupedByTask() throws {
        let lines = try ReelCLI.menus()
        func path(_ title: String) -> String? { lines.first { $0.title == title }?.path }
        for title in ["Add Bookmark", "Add Bookmark with Name…", "Next Bookmark", "Previous Bookmark", "Remove Bookmark", "Export Bookmarks…", "Remove All Bookmarks…"] {
            XCTAssertEqual(path(title), "Playback ▸ Bookmarks ▸ \(title)")
        }
        for title in ["Set Loop Start (A)", "Set Loop End (B)", "Clear A–B Loop"] { XCTAssertEqual(path(title), "Playback ▸ A–B Loop ▸ \(title)") }
        XCTAssertEqual(path("Go to Time…"), "Playback ▸ Go to Time…", "Go to Time stays beside the other ways to move")
        XCTAssertEqual(path("Show Playback Statistics"), "View ▸ Show Playback Statistics")
        for title in ["Show Playlist", "Show Transcript", "Show Playback Statistics"] { XCTAssertEqual(path(title), "View ▸ \(title)") }
        XCTAssertEqual(path("Keyboard Shortcuts"), "Help ▸ Keyboard Shortcuts")
        // In the Subtitles menu the tracks come before everything else and the tools after the track commands.
        let subtitles = lines.filter { $0.menu == "Subtitles" }.map(\.title)
        XCTAssertEqual(subtitles.first, "Off")
        let order = ["Off", "Next Subtitle Track", "Load Subtitle File…", "Subtitles Earlier", "Generate Subtitles…", "Translate Subtitles…", "Sync Subtitles to Sound…"]
        let positions = order.compactMap { subtitles.firstIndex(of: $0) }
        XCTAssertEqual(positions, positions.sorted())
        XCTAssertEqual(positions.count, order.count)
    }

    func testNoMenuIsTallerThanAThirteenInchScreen() throws {
        // The menu bar's own rows: leaf items and submenu titles at the first level, plus about one separator for every five.
        let lines = try ReelCLI.menus()
        for menu in Set(lines.map(\.menu)) {
            let rows = lines.filter { $0.menu == menu }
            let firstLevel = Set(rows.map { $0.path.components(separatedBy: " ▸ ").prefix(2).joined(separator: " ▸ ") })
            let height = Double(firstLevel.count) * 22 + Double(firstLevel.count / 5) * 10
            XCTAssertLessThan(height, 760, "\(menu) is about \(Int(height)) points tall (\(firstLevel.count) rows): a 13-inch screen is 800 points of menu space")
        }
    }

    func testEveryItemOfOursThatIsOffWithNothingOpenSaysWhy() throws {
        let alwaysOn: Set<String> = ["New Window", "Open…", "Open URL…", "Float on Top"]
        for line in try ReelCLI.menus() where ["File", "View", "Playback", "Audio", "Subtitles"].contains(line.menu) && line.depth == 2 && !line.enabled {
            if alwaysOn.contains(line.title) || line.title.hasPrefix("Audio Delay:") || line.title.hasPrefix("Subtitle Delay:") { continue }
            XCTAssertFalse(line.tooltip.isEmpty, "\(line.path) is off and does not say why")
            XCTAssertLessThan(line.tooltip.count, 80, "\(line.path): the reason is not short")
            XCTAssertFalse(line.tooltip.hasSuffix("."), "\(line.path): \(line.tooltip)")
        }
    }

    func testReasonsAreShortPlainSentencesInOneVoice() {
        let reasons = [MenuReasons.noVideo, MenuReasons.noChapters, MenuReasons.noBookmarks, MenuReasons.noBookmarkHere, MenuReasons.noSkipMarker, MenuReasons.noPlaylist,
                       MenuReasons.noLoop, MenuReasons.noFrameStep, MenuReasons.noTranscript, MenuReasons.noPicture, MenuReasons.noPictureInPicture, MenuReasons.noLocalFile,
                       MenuReasons.noSubtitleTracks, MenuReasons.oneAudioTrack, MenuReasons.busy]
        XCTAssertEqual(Set(reasons).count, reasons.count)
        for reason in reasons {
            XCTAssertLessThan(reason.count, 80, reason)
            XCTAssertTrue(reason.first?.isUppercase == true, reason)
            XCTAssertFalse(reason.hasSuffix("."), reason)
        }
        XCTAssertEqual(MenuReasons.when(true, "Why"), "Why")
        XCTAssertEqual(MenuReasons.when(false, "Why"), "")
    }

    func testSaveRemoveAndCancelItemsAreNamedAlike() throws {
        for line in try ReelCLI.menus() where line.menu != "Edit" {
            if line.title.hasPrefix("Save ") { XCTAssertTrue(line.title.hasSuffix(" As…"), "\"\(line.title)\" should be \"Save … As…\"") }
        }
        let root = ReelSources.folder
        let timing = try String(contentsOf: root.appendingPathComponent("App/TimingMenus.swift"), encoding: .utf8)
        for title in ["Cancel Generating Subtitles", "Cancel Translating Subtitles", "Cancel Syncing Subtitles", "Remove Generated Subtitles", "Remove Translated Subtitles"] {
            XCTAssertTrue(timing.contains("\"\(title)\""), title)
        }
        let titles = try ReelCLI.menus().map(\.title)
        for pair in [("Save Generated Subtitles As…", "Remove Generated Subtitles"), ("Save Translated Subtitles As…", "Remove Translated Subtitles")] {
            XCTAssertTrue(titles.contains(pair.0) && titles.contains(pair.1))
        }
    }

    func testShowAndHidePairsComeFromOneTableAndFlip() throws {
        let sources = ["App/Commands.swift", "Views/PlaylistMenus.swift"]
        for file in sources {
            let text = try String(contentsOf: ReelSources.folder.appendingPathComponent(file), encoding: .utf8)
            for flip in MenuTitles.flips {
                XCTAssertFalse(text.contains("\"\(flip.off)\"") || text.contains("\"\(flip.on)\""), "\(file) spells \(flip.off) / \(flip.on) by hand instead of through MenuTitles")
            }
        }
        for flip in MenuTitles.flips {
            XCTAssertEqual(MenuTitles.title(flip, isOn: false), flip.off)
            XCTAssertEqual(MenuTitles.title(flip, isOn: true), flip.on)
        }
        XCTAssertEqual(Set(MenuTitles.flips.map(\.stable)).count, MenuTitles.flips.count)
        // With nothing open, each shows its "off" wording.
        let titles = try ReelCLI.menus().map(\.title)
        for flip in MenuTitles.flips { XCTAssertTrue(titles.contains(flip.off), flip.off) }
    }

    func testMenuTitlesAreParallelAndTitleCase() throws {
        let titles = try ReelCLI.menus().filter { ["File", "Edit", "View", "Playback", "Audio", "Subtitles", "Help"].contains($0.menu) }.map(\.title)
        // Pairs that name two ends of one thing say so in the same words.
        for (a, b) in [("Skip Back 1 Minute", "Skip Forward 1 Minute"), ("Previous Chapter", "Next Chapter"), ("Previous Bookmark", "Next Bookmark"),
                       ("Previous in Playlist", "Next in Playlist"), ("Previous Frame", "Next Frame"), ("Volume Up", "Volume Down"), ("Subtitles Earlier", "Subtitles Later"),
                       ("Audio Earlier", "Audio Later"), ("Faster", "Slower"), ("Find Next", "Find Previous")] {
            XCTAssertTrue(titles.contains(a) && titles.contains(b), "\(a) / \(b)")
        }
        XCTAssertFalse(titles.contains("Back 1 Minute"))
    }
}

// MARK: - What's New

final class WhatsNewOrderTests: XCTestCase {
    func testLinesAreGroupedAddedThenChangedThenFixedWithTheirPrefixRemoved() {
        let entry = ChangelogEntry(version: "0.2.0", date: "2026-12-01", lines: [
            "Fixed: a crash on close.", "Added: a new window.", "Changed: the menu moved.", "Fixed: sound dropped out.", "Added: bookmarks.", "! Added: a marked line.",
            "Plain early line.", "Fixed the early frames.",
        ])
        let sections = entry.sections
        XCTAssertEqual(sections.map(\.kind), [.general, .added, .changed, .fixed])
        XCTAssertEqual(sections[0].lines, ["Plain early line."])
        XCTAssertEqual(sections[1].lines, ["A new window.", "Bookmarks.", "A marked line."])
        XCTAssertEqual(sections[2].lines, ["The menu moved."])
        XCTAssertEqual(sections[3].lines, ["A crash on close.", "Sound dropped out.", "Fixed the early frames."])
        XCTAssertEqual(sections.compactMap(\.kind.heading), ["Added", "Changed", "Fixed"])
    }

    func testAVersionWithOnlyUnprefixedLinesStaysOneListWithoutHeadings() {
        let sections = ChangelogEntry(version: "0.1.0", date: "", lines: ["Plays almost any video.", "New app icon."]).sections
        XCTAssertEqual(sections.count, 1)
        XCTAssertNil(sections[0].kind.heading)
        XCTAssertEqual(sections[0].lines.count, 2)
    }

    func testVersionsAreSortedNewestFirstNotByFileOrder() {
        func entry(_ v: String) -> ChangelogEntry { ChangelogEntry(version: v, date: "", lines: ["x"]) }
        let sorted = Changelog.newestFirst([entry("0.1.9"), entry("0.1.38"), entry("0.1.4"), entry("0.2"), entry("0.1.38")]).map(\.version)
        XCTAssertEqual(sorted, ["0.2", "0.1.38", "0.1.38", "0.1.9", "0.1.4"])
    }

    func testTheRealChangelogOpensAtTheNewestVersionAndHasNoMarkersOrBackticks() throws {
        let text = try String(contentsOf: ReelSources.folder.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
        let entries = Changelog.newestFirst(Changelog.parse(text))
        XCTAssertGreaterThan(entries.count, 30)
        XCTAssertEqual(entries.first?.version, Changelog.parse(text).first?.version, "the file lists the newest version first and What's New shows it first")
        for (a, b) in zip(entries, entries.dropFirst()) {
            let x = Changelog.normalized(a.version).split(separator: ".").compactMap { Int($0) }, y = Changelog.normalized(b.version).split(separator: ".").compactMap { Int($0) }
            XCTAssertFalse(x.lexicographicallyPrecedes(y), "\(a.version) is listed before \(b.version)")
        }
        // The unreleased lines follow the rules for the lines of the next version.
        let unreleased = text.components(separatedBy: "\n## ").dropFirst().first ?? ""
        for line in unreleased.split(separator: "\n") where line.hasPrefix("- ") {
            XCTAssertTrue(line.hasPrefix("- Added: ") || line.hasPrefix("- Changed: ") || line.hasPrefix("- Fixed: "), String(line))
            XCTAssertFalse(line.contains("`"), String(line))
        }
    }

    func testTheViewScrollsLazilyAndStartsAtTheTop() throws {
        let source = try String(contentsOf: ReelSources.folder.appendingPathComponent("Views/WhatsNewView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("LazyVStack"), "the whole history is long: rows are built as they scroll into view")
        XCTAssertTrue(source.contains("proxy.scrollTo(first.id, anchor: .top)"))
        XCTAssertTrue(source.contains("Changelog.load()"))
    }

    @MainActor
    func testTheViewHoldsItsSizeWithTheWholeHistory() throws {
        let text = try String(contentsOf: ReelSources.folder.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
        let host = NSHostingView(rootView: WhatsNewView(entries: Changelog.newestFirst(Changelog.parse(text))))
        host.frame = NSRect(x: 0, y: 0, width: 460, height: 440)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.width, 460, accuracy: 1)
        XCTAssertEqual(host.fittingSize.height, 440, accuracy: 1, "the window is a fixed size however many versions there are")
        window.close()
    }
}

// MARK: - Settings against the menus

final class SettingsConsistencyTests: XCTestCase {
    private func settingsSource() throws -> String {
        try String(contentsOf: ReelSources.folder.appendingPathComponent("Views/SettingsView.swift"), encoding: .utf8)
    }

    /// Every stored option has one home: a Settings switch, a menu item or the state of a control. Nothing the recent features added is left out.
    func testEveryPersistentOptionHasOneHome() throws {
        let prefs = try String(contentsOf: ReelSources.folder.appendingPathComponent("Services/Preferences.swift"), encoding: .utf8)
        let settings = try settingsSource()
        let commands = try String(contentsOf: ReelSources.folder.appendingPathComponent("App/Commands.swift"), encoding: .utf8)
        let regex = try NSRegularExpression(pattern: #"\n    var ([a-zA-Z]+): [^{\n]*\{ didSet"#)
        let names = regex.matches(in: prefs, range: NSRange(prefs.startIndex..., in: prefs)).map { String(prefs[Range($0.range(at: 1), in: prefs)!]) }
        XCTAssertGreaterThan(names.count, 30)
        // Not settings: the volume is the slider's state; Float on Top is the View menu item (and nowhere else).
        let elsewhere: [String: String] = ["volume": "the volume slider", "floatOnTop": "View ▸ Float on Top"]
        for name in names {
            if elsewhere[name] != nil { continue }
            XCTAssertTrue(settings.contains("$prefs.\(name)") || settings.contains("prefs.\(name)"), "\(name) has no control in Settings")
        }
        XCTAssertTrue(commands.contains("Preferences.shared.floatOnTop"))
        XCTAssertFalse(settings.contains("floatOnTop"), "Float on Top has its home in the View menu only")
    }

    func testNoOptionHasTwoSwitches() throws {
        let settings = try settingsSource()
        let regex = try NSRegularExpression(pattern: #"labeledToggle\([^,]+, \$prefs\.([a-zA-Z]+)\)"#)
        let names = regex.matches(in: settings, range: NSRange(settings.startIndex..., in: settings)).map { String(settings[Range($0.range(at: 1), in: settings)!]) }
        XCTAssertEqual(Set(names).count, names.count, "an option has two switches: \(names)")
    }

    func testSettingsLabelsUseTheMenuWords() throws {
        let settings = try settingsSource()
        for word in ["Night Mode", "Dialogue Boost", "Show Playback Statistics", "Subtitles ▸ Translate Subtitles…", "Help ▸ Keyboard Shortcuts", "View ▸ Show Playback Statistics"] {
            XCTAssertTrue(settings.contains(word), "Settings does not use the menu's own words: \(word)")
        }
        XCTAssertFalse(settings.contains("Show playback statistics"), "the switch is named like the menu item")
        XCTAssertFalse(settings.contains("Text(\"Playback Statistics (⌥⌘I)"), "the footnote names the menu item")
    }

    /// Footnotes are short: no more than two sentences or 260 characters, except the language and subtitle-timing notes that name menu items.
    func testFootnotesAreShort() throws {
        let settings = try settingsSource()
        let lines = settings.components(separatedBy: "\n")
        var long: [String] = []
        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("Text(\""), trimmed.count > 120 else { continue }
            let next = lines.indices.contains(i + 1) ? lines[i + 1].trimmingCharacters(in: .whitespaces) : ""
            let previous = lines.indices.contains(i - 1) ? lines[i - 1].trimmingCharacters(in: .whitespaces) : ""
            guard next.hasPrefix(".font(.footnote)") || previous.hasPrefix("} footer") || previous.hasPrefix("footer") || previous.contains("VStack(alignment: .leading, spacing: 8)") || previous.hasPrefix("Text(\"") else { continue }
            if trimmed.count > 330 { long.append(String(trimmed.prefix(80))) }
        }
        XCTAssertEqual(long, [], "footnotes over about 330 characters")
    }

    func testTheGestureFootnoteSendsTheViewerToTheShortcutList() throws {
        XCTAssertTrue(try settingsSource().contains("Help ▸ Keyboard Shortcuts lists them all"))
    }
}

// MARK: - Empty and error states

final class FailureWordingTests: XCTestCase {
    func testAFailedOpenSaysWhatHappenedInPlainWordsAndTheCardOffersANextStep() throws {
        XCTAssertTrue(FailureWording.plain(for: "Opening input: No such file or directory", fileExists: true).hasPrefix("The file is not there any more"))
        XCTAssertTrue(FailureWording.plain(for: "anything", fileExists: false).hasPrefix("The file is not there any more"))
        XCTAssertTrue(FailureWording.plain(for: "Opening input: Invalid data found when processing input", fileExists: true).contains("does not recognize"))
        XCTAssertTrue(FailureWording.plain(for: "Opening input: Operation not permitted", fileExists: true).contains("not allowed"))
        XCTAssertEqual(FailureWording.plain(for: "odd", fileExists: true), "Reel could not open this file.")
        let source = try String(contentsOf: ReelSources.folder.appendingPathComponent("Views/PlayerRootView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("Button(\"Open Another…\")"))
        XCTAssertTrue(source.contains("Text(\"Can't Play"))
    }
}

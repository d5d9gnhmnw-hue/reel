import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import SwiftUI

/// Headless verification entry points:
///   Reel --probe FILE                 → container, streams, engine decision
///   Reel --displays                   → each screen's HDR capability and what Reel will ask of it
///   Reel --decode-test FILE [SECONDS] → plays headlessly, prints frames/audio delivered and clock progress
///   Reel --thumbnail FILE SECONDS OUT.png / --save-frame FILE SECONDS OUT.png → hover preview / full-size frame
///   Reel --subtitle-test FILE         → loads an external subtitle file the way the player does, prints the cue count
///   Reel --translate-subtitles FILE [--track N | --subtitle PATH] --to xx [--from yy] [--out PATH] → translates subtitles on this Mac and prints the pair, speed and cues (TranslateReport.swift)
///   Reel --sync-subtitles FILE (--subtitle PATH | --track N) [--locale xx-XX] [--out PATH] → lines subtitles up with the sound on this Mac and prints method, places, offset, rate, residuals, confidence (SyncReport.swift)
///   Reel --transcribe FILE [--locale xx-XX] [--from S] [--out PATH] → generates subtitles on this Mac and prints speed and cues (TranscribeReport.swift)
///   Reel --video-adjust-report FILE [--adjust SPEC] [--geometry SPEC] [--deinterlace SPEC] [--seconds N] → plays with the Video menu's settings on and prints stages, path and cost (VideoAdjustReport.swift)
///   Reel --network-report URL [--seconds N] [--cache low|normal|long] → open plan (protocol, allow-list decision, timeouts), then opens the stream and reports what happened (Network/NetworkReport.swift)
///   Reel --shift-report [URL] [--seconds N] [--minutes M] → opens a live stream with the rewind buffer, goes back and live, prints seconds and bytes held (Shift/SourceReports.swift)
///   Reel --plex-bench http://127.0.0.1:PORT → the Plex window's walls and pages measured with the stand-in server (PlexBench.swift); --plex-report plays one invented film from it and prints its statistics (Plex/Play/PlexReport.swift)
///   Reel --follow-report FILE [--seconds N] → follows a file that is still being written and prints how the timeline end moved and how it ended (Shift/SourceReports.swift)
///   Reel --capture-test list|fake|camera|microphone [SECONDS] → capture devices and the live path (CaptureReport.swift)
///   Reel --music-formats DIR → decodes every music file in DIR and seeks in it; prints duration, rate, bit depth, channels and how exactly each seek landed (Music/MusicFormatCheck.swift)
///   Reel --corpus-report DIR [--only TEXT] → plays every file of a broken-file corpus in its own process, one line each (Resilience/CorpusReport.swift, tools/make-broken-corpus.py)
///   Reel --hardware-report [DIR] [--only TEXT] [--sizes 1080,2160] → decodes a generated sample of every codec/profile and prints the hardware table (Resilience/HardwareReport.swift)
///   Reel --teletext-report FILE → the Teletext subtitle stream of a file, decoded by Reel's own decoder (Teletext.swift)
///   Reel --export-captions FILE OUT.srt|OUT.vtt [--channel s1|cc1..] [--styled] → writes a caption channel (or an .scc/.mcc file) as SubRip or WebVTT (CaptionExport.swift)
///   Reel --captions FILE [--field 1|2 | --channel cc1..cc4,t1..t4,s1..s6] [--latency MS] → closed captions a file carries (CC1/CC3) and their cues, or the cues of an .scc/.mcc file (CaptionReport.swift)
///   Reel --control-report → what Shortcuts, AppleScript, reel:// links, Services and Handoff accept and refuse, with sample inputs (Integration/ControlReport.swift); --control-host [SECONDS] runs the app for scripting checks
///   Reel --stress FILE... [--seconds N] [--seed S] → seeded random-action soak with a watchdog (see StressRun.swift, tools/stress.sh)
///   Reel --transcript-storm FILE [--seconds N] → shows/hides the transcript panel at random while the accessibility client reads the tree (looks for a stall)
///   Reel --accessibility-dump [FILE] → accessibility tree of every window (role / label / value), flags unlabeled,
///                                       duplicate and symbol-named elements, exits 1 if any
///   Reel --snapshot DIR [FILE]        → renders real windows and captures PNGs into DIR (player, Settings tabs,
///                                       windows restored from saved frames, which must land fully on screen)
@MainActor
enum DebugCommands {
    /// Keeps the offscreen window of `displayReadback` alive.
    private static var readbackWindow: NSWindow?

    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        if StressRun.runIfRequested(args) { return true }
        if QuitReport.runIfRequested(args) { return true }
        if DiscReport.runIfRequested(args) { return true }
        if ToolsDebugCommands.runIfRequested(args) { return true }
        if CorpusReport.runIfRequested(args) { return true }
        if CorpusToolsReport.runIfRequested(args) { return true }
        if HardwareReport.runIfRequested(args) { return true }
        if ChapterReport.runIfRequested(args) { return true }
        if AudioStageReport.runIfRequested(args) { return true }
        if LaneVReports.runIfRequested(args) { return true }
        if TranscribeReport.runIfRequested(args) { return true }
        if TranslateReport.runIfRequested(args) { return true }
        if SyncReport.runIfRequested(args) { return true }
        if VideoAdjustReport.runIfRequested(args) { return true }
        if NetworkReport.runIfRequested(args) { return true }
        if SourceReports.runIfRequested(args) { return true }
        if PlexBench.runIfRequested(args) || PlexReport.runIfRequested(args) { return true }
        if CaptureReport.runIfRequested(args) { return true }
        if StreamReport.runIfRequested(args) { return true }
        if ConvertCLI.runIfRequested(args) { return true }
        if GifCLI.runIfRequested(args) { return true }
        if RecordCLI.runIfRequested(args) { return true }
        if MusicFormatCheck.runIfRequested(args) { return true }
        if MusicSnapshot.runIfRequested(args) { return true }
        if AirPlayReport.runIfRequested(args) { return true }
        if CaptionReport.runIfRequested(args) { return true }
        if CaptionReport.runExportIfRequested(args) { return true }
        if CaptionReport.runTeletextIfRequested(args) { return true }
        if ControlReport.runIfRequested(args) { return true }
        if let i = args.firstIndex(of: "--probe"), i + 1 < args.count {
            probe(URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--hdr-pattern-snapshot"), i + 1 < args.count {
            HDRPatternSnapshot.run(to: URL(fileURLWithPath: args[i + 1]))
            return true
        }
        if let i = args.firstIndex(of: "--hdr-report") {
            // `--hdr-report FILE` plays the file for two seconds first, so the report carries that video's facts.
            if i + 1 < args.count, !args[i + 1].hasPrefix("--") {
                hdrReport(playing: URL(fileURLWithPath: args[i + 1]))
                return true
            }
            print(HDRReport.text(HDRReportInput.current()), terminator: "")
            exit(0)
        }
        if args.contains("--hdr-ui-report") {
            print(HDRInterfaceReport.text(), terminator: "")
            // `--hdr-ui-report --readback` also draws an accent in a real window and captures it back (needs screen access).
            if args.contains("--readback") {
                Task { @MainActor in
                    print(await HDRInterfaceReport.windowReadback().joined(separator: "\n"))
                    exit(0)
                }
                return true
            }
            exit(0)
        }
        if args.contains("--menus") {
            menus()
            return true
        }
        if let i = args.firstIndex(of: "--settings-window"), i + 1 < args.count {
            SettingsWindowReport.run(into: URL(fileURLWithPath: args[i + 1], isDirectory: true))
            return true
        }
        if args.contains("--shortcuts") {
            shortcuts()
            return true
        }
        if let i = args.firstIndex(of: "--accessibility-layout") {
            let file = i + 1 < args.count && !args[i + 1].hasPrefix("--") ? URL(fileURLWithPath: args[i + 1]) : nil
            AccessibilityDump.runLayout(file: file)
            return true
        }
        if let i = args.firstIndex(of: "--ax-walk"), i + 1 < args.count, let pid = Int32(args[i + 1]) {
            AccessibilityDump.runWalkClient(pid: pid)
            return true
        }
        if let i = args.firstIndex(of: "--transcript-storm") {
            let file = i + 1 < args.count && !args[i + 1].hasPrefix("--") ? URL(fileURLWithPath: args[i + 1]) : nil
            let seconds = args.firstIndex(of: "--seconds").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 30
            AccessibilityDump.runTranscriptStorm(file: file, seconds: seconds)
            return true
        }
        if let i = args.firstIndex(of: "--accessibility-dump") {
            let file = i + 1 < args.count && !args[i + 1].hasPrefix("--") ? URL(fileURLWithPath: args[i + 1]) : nil
            AccessibilityDump.run(file: file)
            return true
        }
        if args.contains("--displays") {
            displays()
            exit(0)
        }
        if let i = args.firstIndex(of: "--frames"), i + 1 < args.count {
            frames(URL(fileURLWithPath: args[i + 1]), count: i + 2 < args.count ? Int(args[i + 2]) ?? 10 : 10)
            exit(0)
        }
        if let i = args.firstIndex(of: "--decode-test"), i + 1 < args.count {
            let seconds = i + 2 < args.count ? Double(args[i + 2]) ?? 3 : 3
            decodeTest(URL(fileURLWithPath: args[i + 1]), seconds: seconds)
            return true
        }
        if let i = args.firstIndex(of: "--transcript-bench"), i + 1 < args.count {
            transcriptBench(URL(fileURLWithPath: args[i + 1]), seconds: i + 2 < args.count ? Double(args[i + 2]) ?? 12 : 12, lineCount: i + 3 < args.count ? max(20, Int(args[i + 3]) ?? 5000) : 5000)
            return true
        }
        if let i = args.firstIndex(of: "--projection-test"), i + 1 < args.count {
            ProjectionDebug.test(URL(fileURLWithPath: args[i + 1]))
            return true
        }
        if let i = args.firstIndex(of: "--projection-live"), i + 1 < args.count {
            ProjectionDebug.live(URL(fileURLWithPath: args[i + 1]), seconds: i + 2 < args.count ? Double(args[i + 2]) ?? 6 : 6)
            return true
        }
        if SpatialReport.runIfRequested(args) { return true }
        if ProjectionStress.runIfRequested(args) { return true }
        if SpatialStress.runIfRequested(args) { return true }
        if ScaleBench.runIfRequested(args) { return true }
        if let i = args.firstIndex(of: "--projection-bench"), i + 1 < args.count {
            ProjectionDebug.bench(URL(fileURLWithPath: args[i + 1]), seconds: i + 2 < args.count ? Double(args[i + 2]) ?? 4 : 4)
            return true
        }
        if let i = args.firstIndex(of: "--thumbnail"), i + 3 < args.count {
            frameExport(file: URL(fileURLWithPath: args[i + 1]), seconds: Double(args[i + 2]) ?? 0, out: URL(fileURLWithPath: args[i + 3]), thumbnail: true)
            return true
        }
        if let i = args.firstIndex(of: "--save-frame"), i + 3 < args.count {
            frameExport(file: URL(fileURLWithPath: args[i + 1]), seconds: Double(args[i + 2]) ?? 0, out: URL(fileURLWithPath: args[i + 3]), thumbnail: false)
            return true
        }
        if let i = args.firstIndex(of: "--subtitle-test"), i + 1 < args.count {
            do {
                let cues = try SubtitleFile.load(URL(fileURLWithPath: args[i + 1]))
                print("cues=\(cues.count)" + (cues.first.map { " first=\(($0.text ?? "").prefix(60))" } ?? ""))
            } catch {
                print("failed: \(error.localizedDescription)")
            }
            exit(0)
        }
        // --encoding-test FILE [--lang xx]: how a text file is read (which encoding, detected or marked) and how many cues it holds.
        if let i = args.firstIndex(of: "--encoding-test"), i + 1 < args.count {
            let url = URL(fileURLWithPath: args[i + 1])
            let lang = args.firstIndex(of: "--lang").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            if let data = PlaylistFile.readBounded(url) {
                let decoded = SubtitleEncodingDetector.decode(data, languages: lang.map { [$0] } ?? [])
                print("encoding=\(decoded.encoding.id) detected=\(decoded.wasDetected) chars=\(decoded.text.count)")
            } else { print("failed: unreadable") }
            exit(0)
        }
        // --playlist-test FILE: reads a playlist file the way File > Open Playlist does and prints what it found.
        if let i = args.firstIndex(of: "--playlist-test"), i + 1 < args.count {
            let url = URL(fileURLWithPath: args[i + 1])
            var visited = Set<String>(), budget = PlaylistFile.maximumEntries
            do {
                let list = try PlaylistFile.expand(url, visited: &visited, budget: &budget)
                let missing = list.entries.filter(\.isMissing).count
                print("entries=\(list.entries.count) playable=\(list.playable.count) missing=\(missing) blocked=\(list.blockedCount) truncated=\(list.truncated) nested=\(list.nestedExpanded) skippedNested=\(list.skippedNested)")
            } catch { print("failed: \(error.localizedDescription)") }
            exit(0)
        }
        if let i = args.firstIndex(of: "--hdr-capture"), i + 1 < args.count {
            HDRCapture.run(file: URL(fileURLWithPath: args[i + 1]))
            return true
        }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let dir = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            let file = i + 2 < args.count ? URL(fileURLWithPath: args[i + 2]) : nil
            snapshot(into: dir, file: file)
            return true
        }
        return false
    }

    /// `--menus` prints the real main menu SwiftUI builds from `ReelCommands`, one line per item:
    /// "Menu ▸ Item<TAB>shortcut<TAB>enabled<TAB>tooltip" (shortcut like "⌥]" or "-"; enabled is yes/no; the tooltip is the short reason an item is
    /// off, empty when it has none). No window is open, so this is the nothing-open state. Waits for SwiftUI to install the menu, then exits.
    static func menus() {
        func shortcut(_ item: NSMenuItem) -> String {
            item.keyEquivalent.isEmpty ? "-" : ShortcutKeys.dump(key: item.keyEquivalent, flags: item.keyEquivalentModifierMask)
        }
        let separators = CommandLine.arguments.contains("--separators")
        func walk(_ menu: NSMenu, path: String, into lines: inout [String]) {
            for item in menu.items where !item.isHidden && !item.isAlternate {
                if item.isSeparatorItem {
                    if separators { lines.append("\(path) ▸ ---") }
                    continue
                }
                let name = path.isEmpty ? item.title : "\(path) ▸ \(item.title)"
                if let sub = item.submenu { walk(sub, path: name, into: &lines); continue }
                lines.append("\(name)\t\(shortcut(item))\t\(item.isEnabled ? "yes" : "no")\t\(item.toolTip ?? "")")
            }
        }
        func attempt(_ tries: Int) {
            let top = NSApp.mainMenu?.items.count ?? 0
            if top < 5, tries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { attempt(tries - 1) }
                return
            }
            var lines: [String] = []
            // `--menus --window`: the menu bar as it is with a player window open (the system adds its own items then).
            if CommandLine.arguments.contains("--window"), WindowManager.shared.controllers.isEmpty {
                WindowManager.shared.newWindow()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { attempt(tries) }
                return
            }
            if let main = NSApp.mainMenu {
                main.update()
                MenuToolTips.apply(to: main, model: WindowManager.shared.current)
                walk(main, path: "", into: &lines)
            }
            print(lines.joined(separator: "\n"))
            fflush(stdout)
            exit(0)
        }
        attempt(40)
    }

    /// `--shortcuts` prints every line of Help ▸ Keyboard Shortcuts as the running app builds it:
    /// "kind<TAB>group<TAB>action<TAB>keys as --menus writes them<TAB>keys as VoiceOver reads them<TAB>caps joined by a plus sign<TAB>the default keys<TAB>custom or empty".
    /// `--shortcut-overrides FILE` loads a shortcut file (the form Export writes) into the throwaway settings first, so the lines show changed shortcuts
    /// applied to the real menu bar; nothing of the owner's is read or written.
    static func shortcuts() {
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--shortcut-overrides"), arguments.indices.contains(flag + 1),
           let data = try? Data(contentsOf: URL(fileURLWithPath: arguments[flag + 1])) {
            ShortcutEditor(store: .shared, usesApp: false).importDataWithoutMenu(data)
        }
        func attempt(_ tries: Int) {
            let top = NSApp.mainMenu?.items.count ?? 0
            if top < 5, tries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { attempt(tries - 1) }
                return
            }
            NSApp.mainMenu?.update()
            ShortcutApplier.shared.applyNow()
            let editable = Dictionary(ShortcutEditing.build(menu: NSApp.mainMenu).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let lines = ShortcutCatalog.liveRows().map { row -> String in
                let entry = editable[row.commandID]
                let original = entry.map { $0.defaultBinding.isNone ? "-" : $0.defaultBinding.dump } ?? row.dump
                return [row.kind.rawValue, row.group, row.action, row.dump, row.spoken, row.caps.joined(separator: "+"), original, (entry?.isCustom ?? false) ? "custom" : ""].joined(separator: "\t")
            }
            print(lines.joined(separator: "\n"))
            if arguments.contains("--shortcut-editor-check") { print(ShortcutEditing.editorCheckLines(menu: NSApp.mainMenu).joined(separator: "\n")) }
            fflush(stdout)
            guard let flag = arguments.firstIndex(of: "--shortcut-play"), arguments.indices.contains(flag + 1) else { exit(0) }
            rebuildProof(file: URL(fileURLWithPath: arguments[flag + 1]))
        }
        attempt(40)
    }

    /// `--shortcut-play FILE` (with `--shortcuts`): after the list, opens FILE in a window and plays it, which makes SwiftUI rebuild the menus and flips
    /// Play to Pause, then prints the Play or Pause line again ("rebuilt<TAB>title now<TAB>keys<TAB>default"): a changed shortcut has to still be there.
    private static func rebuildProof(file: URL) {
        // The same observers the real app installs; nothing below applies the shortcuts by hand.
        if ProcessInfo.processInfo.environment["REEL_SHORTCUT_NO_OBSERVERS"] == nil { ShortcutApplier.shared.install() }
        let controller = WindowManager.shared.newWindow()
        controller.model.open(file, autoplay: true)
        Task { @MainActor in
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(250))
                if controller.model.isPlaying { break }
            }
            try? await Task.sleep(for: .seconds(1.5))
            let editable = ShortcutEditing.build(menu: NSApp.mainMenu)
            let flips = ShortcutMenuWalker.leaves(of: NSApp.mainMenu).filter { $0.stableName == MenuTitles.playPause.stable || $0.stableName == MenuTitles.playlist.stable }
            for leaf in flips {
                let entry = editable.first { $0.id == leaf.id }
                let item = leaf.item
                print("rebuilt\t\(leaf.title)\t\(ShortcutKeys.dump(key: item.keyEquivalent, flags: item.keyEquivalentModifierMask))\t\(entry.map { $0.defaultBinding.dump } ?? "?")\tplaying=\(controller.model.isPlaying)\tpasses=\(ShortcutApplier.shared.passes)")
            }
            let arguments = CommandLine.arguments
            // `--shortcut-press KEY` (a bare key, or with `--shortcut-press-command`): sends the key through the real menu bar, the way a key press reaches it.
            if let press = arguments.firstIndex(of: "--shortcut-press"), arguments.indices.contains(press + 1) {
                let key = arguments[press + 1]
                let flags: NSEvent.ModifierFlags = arguments.contains("--shortcut-press-command") ? [.command] : []
                let before = controller.model.isMuted
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: controller.window?.windowNumber ?? 0, context: nil,
                                             characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!
                let handled = NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
                try? await Task.sleep(for: .milliseconds(300))
                print("pressed\t\(key)\thandled=\(handled)\tmuted \(before) -> \(controller.model.isMuted)")
            }
            // With REEL_SHORTCUT_FIELD: types into the playlist search and sends editing keys through the app, menu bar and all.
            if ProcessInfo.processInfo.environment["REEL_SHORTCUT_FIELD"] != nil { await searchFieldKeys(controller, file: file) }
            fflush(stdout)
            exit(0)
        }
    }

    /// One "field" line per key: the caret or selection in the search field and the playlist's place after the key; "unfocused" lines do the same with no field focused.
    private static func searchFieldKeys(_ controller: PlayerWindowController, file: URL) async {
        let model = controller.model
        guard let window = controller.window else { return }
        func wait(_ ms: Int = 250) async { try? await Task.sleep(for: .milliseconds(ms)) }
        func search(_ view: NSView?) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view?.subviews.lazy.compactMap(search).first
        }
        // The neighbors are real files, so that Next in Playlist has somewhere to go.
        model.playlist = Playlist.explicit([file] + MediaTypes.siblings(of: file).filter { $0.lastPathComponent != file.lastPathComponent }.prefix(9))
        // Paused: a short clip would play out and move the list on by itself.
        if model.isPlaying { model.togglePlayPause() }
        model.showsPlaylist = true
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<40 where search(window.contentView) == nil { await wait(100) }
        guard let field = search(window.contentView) else { print("field\tnone"); return }
        func press(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags) async {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                         context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
            NSApp.postEvent(event, atStart: false)
            await wait()
        }
        func arrow(_ code: UInt16, _ flags: NSEvent.ModifierFlags) async {
            let scalar = [123: NSLeftArrowFunctionKey, 124: NSRightArrowFunctionKey, 125: NSDownArrowFunctionKey, 126: NSUpArrowFunctionKey][Int(code)]!
            await press(code, String(UnicodeScalar(scalar)!), flags.union([.numericPad, .function]))
        }
        let keys: [(String, UInt16, NSEvent.ModifierFlags, Int)] = [
            ("left", 123, [], 5), ("option left", 123, [.option], 5), ("command left", 123, [.command], 5), ("shift command left", 123, [.command, .shift], 5),
            ("shift left", 123, [.shift], 5), ("right", 124, [], 0), ("option right", 124, [.option], 0), ("command right", 124, [.command], 0),
            ("shift command right", 124, [.command, .shift], 0), ("up", 126, [], 5), ("down", 125, [], 0)]
        for (label, code, flags, start) in keys {
            window.makeFirstResponder(field)
            await wait()
            guard let editor = field.currentEditor() as? NSTextView else { print("field\t\(label)\tno editor"); continue }
            editor.selectAll(nil)
            editor.insertText("ab cd", replacementRange: editor.selectedRange())
            editor.setSelectedRange(NSRange(location: start, length: 0))
            await arrow(code, flags)
            print("field\t\(label)\t\(editor.selectedRange().location),\(editor.selectedRange().length)\tindex=\(model.playlist.index)")
        }
        // Plain characters, some of which are menu shortcuts (mute, play or pause, next audio track).
        window.makeFirstResponder(field)
        await wait()
        if let editor = field.currentEditor() as? NSTextView {
            editor.selectAll(nil)
            editor.delete(nil)
            let muted = model.isMuted, playing = model.isPlaying
            for (code, c) in [(UInt16(46), "m"), (49, " "), (0, "a"), (40, "k")] { await press(code, c, []) }
            print("typed\t\(editor.string)\tmuted=\(model.isMuted != muted)\tpaused=\(model.isPlaying != playing)\tindex=\(model.playlist.index)")
        }
        // With nothing being typed in, the arrows are left to the menu.
        window.makeFirstResponder(nil)
        await wait()
        let right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .numericPad, .function], timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil, characters: right, charactersIgnoringModifiers: right, isARepeat: false, keyCode: 124)!
        print("unfocused\tcommand right\ttaken=\(ShortcutApplier.sendBareKeyToTextField(event, store: .shared))")
    }

    /// `--thumbnail FILE SECONDS OUT.png` makes the timeline's hover preview the way the app would for this
    /// file's engine; `--save-frame FILE SECONDS OUT.png` makes the full-resolution Save Current Frame image
    /// (OUT ending in .heic writes the 10-bit HDR file for HDR sources). Both print what they decoded.
    static func frameExport(file: URL, seconds: Double, out: URL, thumbnail: Bool) {
        Task { @MainActor in
            let started = Date()
            do {
                let info = try? MediaProbe.probe(file)
                // Automatic unless REEL_ENGINE says otherwise (the saved preference may be anything).
                let mode = ProcessInfo.processInfo.environment["REEL_ENGINE"].flatMap(EngineSelector.Mode.init(rawValue:)) ?? .automatic
                let engine = info.map { EngineSelector.choose(for: $0, mode: mode) } ?? .native
                let wantsHEIC = out.pathExtension.lowercased() == "heic"
                let frame = thumbnail
                    ? try await FrameExporter.thumbnail(url: file, info: info, engine: engine, seconds: seconds)
                    : try await FrameExporter.render(url: file, info: info, engine: engine, seconds: seconds, wantsHDRData: wantsHEIC)
                let data: Data?
                if wantsHEIC, let heic = frame.hdrHEIC { data = heic } else { data = FrameExporter.pngData(frame.image) }
                guard let data else { throw FrameError("Could not encode the image") }
                try data.write(to: out, options: .atomic)
                let backend = FrameExporter.source(info: info, engine: engine) == .native ? "AVAssetImageGenerator" : "FFmpeg"
                print(String(format: "%@: %dx%d hdr=%@ requested=%.3f decoded=%@ engine=%@ via %@ in %.0f ms -> %@ (%d bytes)",
                             thumbnail ? "thumbnail" : "save-frame", frame.image.width, frame.image.height, frame.isHDR ? "yes" : "no", seconds,
                             frame.time.map { String(format: "%.3f", $0) } ?? "n/a", engine.rawValue, backend,
                             Date().timeIntervalSince(started) * 1000, out.path, data.count))
                exit(0)
            } catch {
                print("error: \(error.localizedDescription)")
                exit(1)
            }
        }
    }

    /// Follows a video layer both ways: down to the layer that draws the picture (what range does it
    /// ask for?) and up to the window (does any ancestor flatten its content, which would clip HDR
    /// to SDR before it reaches the screen?).
    static func hdrPathReport(_ layer: CALayer) -> String {
        func drawing(_ l: CALayer) -> CALayer? {
            for sub in l.sublayers ?? [] { if let found = drawing(sub) { return found } }
            return l.contents != nil ? l : nil
        }
        let inner = drawing(layer)
        var flattening: [String] = []
        var depth = 0
        var current = layer.superlayer
        while let l = current {
            depth += 1
            var reasons: [String] = []
            if l.opacity < 1 { reasons.append("opacity \(l.opacity)") }
            if l.shouldRasterize { reasons.append("rasterized") }
            // The outermost layer is the window's own rounded corners; every window has it,
            // including Apple's AVPlayerView windows, and it does not affect HDR.
            if l.masksToBounds && l.cornerRadius > 0 && l.superlayer != nil { reasons.append("rounded clip") }
            if l.mask != nil { reasons.append("mask") }
            if !(l.filters ?? []).isEmpty || l.compositingFilter != nil { reasons.append("filter") }
            // Name the view that owns the layer, so a system layer can be told from one of Reel's.
            let owner = (l.delegate as? NSView).map { String(describing: type(of: $0)) } ?? "no view"
            if !reasons.isEmpty { flattening.append("#\(depth) \(type(of: l)) of \(owner) radius \(Int(l.cornerRadius)) [\(reasons.joined(separator: ", "))]") }
            current = l.superlayer
        }
        let innerText = inner.map { "\(type(of: $0)) asks for \"\($0.preferredDynamicRange.rawValue)\"" } ?? "no frame drawn yet"
        return "outer layer \"\(layer.preferredDynamicRange.rawValue)\" · drawing layer: \(innerText) · \(depth) ancestors, "
            + (flattening.isEmpty ? "none flatten the video" : "FLATTENING: " + flattening.joined(separator: "; "))
    }

    /// Each screen's HDR capability. An external display with HDR switched off in System Settings
    /// reports no headroom, exactly like an SDR display.
    static func displays() {
        print("Reel asks every display for its full range (\"high\"); the display uses it only for HDR video.")
        print("System says an HDR display is available: \(AVPlayer.eligibleForHDRPlayback ? "yes" : "no")")
        for screen in NSScreen.screens {
            let d = EDR.display(of: screen)
            let size = "\(Int(screen.frame.width))×\(Int(screen.frame.height)) @\(Int(screen.backingScaleFactor))x, \(screen.maximumFramesPerSecond) Hz"
            if d.isHDRCapable {
                print("  \(d.name.isEmpty ? "Display" : d.name) (\(size)): HDR, highlights up to \(HDRStatus.times(d.potentialHeadroom)) SDR white; right now \(HDRStatus.times(d.currentHeadroom))")
            } else {
                print("  \(d.name.isEmpty ? "Display" : d.name) (\(size)): SDR only. If this is an HDR display, turn on High Dynamic Range for it in System Settings ▸ Displays.")
            }
        }
    }

    static func probe(_ url: URL) {
        do {
            let info = try MediaProbe.probe(url)
            print("file: \(info.url.lastPathComponent)")
            print("container: \(info.container) (\(info.containerLongName)) · \(TimeFormatting.duration(info.duration)) · \(TimeFormatting.bitRate(info.bitRate))")
            if let title = info.title { print("title: \(title)") }
            for s in info.streams {
                var line = "  #\(s.index) \(s.kind.rawValue): \(s.codecName)"
                if let p = s.profile { line += " (\(p))" }
                switch s.kind {
                case .video: line += " \(s.width)×\(s.height) \(String(format: "%.3f", s.frameRate)) fps \(s.pixelFormat ?? "") \(s.bitDepth)-bit" + (s.isHDR ? " HDR" : "")
                case .audio: line += " \(s.sampleRate) Hz \(s.channelLayout ?? "\(s.channels) ch")"
                default: break
                }
                if let l = s.language { line += " lang=\(l)" }
                if let t = s.title { line += " title=\"\(t)\"" }
                if s.isDefault { line += " default" }
                if s.isForced { line += " forced" }
                print(line)
            }
            if !info.chapters.isEmpty { print("chapters: \(info.chapters.count)") }
            for (i, c) in info.chapters.enumerated() { print("  chapter \(i + 1): \(TimeFormatting.clock(c.start)) \(c.title ?? "")") }
            print("engine: \(EngineSelector.choose(for: info).label)")
            if info.primaryVideo != nil {
                print("dynamic hdr: " + (MediaProbe.dynamicHDRSample(url)?.line ?? "could not decode the first frames"))
                // The same frames through the software decoder: shows which side data VideoToolbox decoding keeps and which it loses.
                if let software = MediaProbe.dynamicHDRSample(url, hardware: false) {
                    print("dynamic hdr (software decode, same frames): " + software.line.replacingOccurrences(of: "planned path=\(software.plan.label) · ", with: ""))
                }
            }
        } catch {
            print("probe failed: \(error.localizedDescription)")
        }
    }

    /// What the first decoded frame carries into the display layer: pixel format, color
    /// attachments on the CVPixelBuffer, and the extensions of the CMFormatDescription.
    private static func describeColor(of sampleBuffer: CMSampleBuffer, decoder: VideoDecoder) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { print("  color: no image buffer"); return }
        print("  pixel format: \(decoder.outputPixelFormat) \(CVPixelBufferGetWidth(pixelBuffer))×\(CVPixelBufferGetHeight(pixelBuffer)) · \(decoder.usesHardware == true ? "VideoToolbox" : "software")")
        if let observed = decoder.observedColor {
            print("  frame says: \(observed.formatLabel) · \(observed.details)")
        }
        let keys: [(String, CFString)] = [
            ("transfer", kCVImageBufferTransferFunctionKey), ("primaries", kCVImageBufferColorPrimariesKey),
            ("matrix", kCVImageBufferYCbCrMatrixKey), ("mastering", kCVImageBufferMasteringDisplayColorVolumeKey),
            ("light levels", kCVImageBufferContentLightLevelInfoKey), ("chroma", kCVImageBufferChromaLocationTopFieldKey),
        ]
        for (label, key) in keys {
            guard let value = CVBufferCopyAttachment(pixelBuffer, key, nil) else { continue }
            if let data = value as? Data {
                print("  attachment \(label): \(data.map { String(format: "%02x", $0) }.joined()) (\(data.count) bytes)")
            } else {
                print("  attachment \(label): \(value)")
            }
        }
        if let description = CMSampleBufferGetFormatDescription(sampleBuffer),
           let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any] {
            let interesting = extensions.keys.filter { $0.contains("Transfer") || $0.contains("Primaries") || $0.contains("Matrix") || $0.contains("Mastering") || $0.contains("ContentLight") }.sorted()
            print("  format description extensions: \(interesting.joined(separator: ", "))")
        }
    }

    /// Prints packet and decoded-frame timing for the first video frames.
    static func frames(_ url: URL, count: Int) {
        do {
            let demuxer = try Demuxer(url: url)
            guard let v = demuxer.info.primaryVideo else { print("no video"); return }
            let tb = demuxer.timeBase(v.index)
            print("stream \(v.index) time_base \(tb.num)/\(tb.den) fps \(demuxer.averageFrameRate(v.index)) start offset \(demuxer.startOffsetSeconds)")
            let decoder = try VideoDecoder(parameters: demuxer.codecParameters(v.index), timeBase: tb, frameRate: demuxer.averageFrameRate(v.index),
                                           startOffsetSeconds: demuxer.startOffsetSeconds, hardware: true)
            demuxer.setActiveStreams([v.index])
            var shown = 0
            var packets = 0
            loop: while shown < count {
                switch demuxer.readPacket() {
                case .packet(let p):
                    guard p.streamIndex == v.index else { continue }
                    packets += 1
                    if packets <= count { print(String(format: "  packet %2d pts=%lld dts=%lld dur=%lld key=%@", packets, p.pts, p.dts, p.duration, p.isKeyframe ? "y" : "n")) }
                    _ = decoder.send(p)
                    while case .frame(let out) = decoder.receive(), shown < count {
                        shown += 1
                        print(String(format: "  frame  %2d pts=%.3f dur=%.4f end=%.3f", shown, out.presentationTime.seconds, out.duration.seconds, out.endTime.seconds))
                        if shown == 1 { describeColor(of: out.sampleBuffer, decoder: decoder) }
                    }
                case .endOfStream, .failure:
                    break loop
                }
            }
        } catch {
            print("failed: \(error.localizedDescription)")
        }
    }

    static func decodeTest(_ url: URL, seconds: Double) {
        // REEL_VIDEO_ADJUST, REEL_VIDEO_GEOMETRY and REEL_DEINTERLACE_CHOICE play with the Video menu's settings on (VideoLookParsing.swift).
        PlayerModel.debugLookOverride = VideoLook.fromEnvironment()
        let model = PlayerModel()
        if let forced = ProcessInfo.processInfo.environment["REEL_ENGINE"], let mode = EngineSelector.Mode(rawValue: forced) {
            Preferences.shared.engineMode = mode
        }
        // The test plays exactly this file: no folder queue, no hop to the next file when a short one ends.
        Preferences.shared.queueNextEpisodes = false
        Preferences.shared.autoAdvance = false
        // REEL_NIGHT_MODE=1 / REEL_DIALOGUE_BOOST=1 play with those Audio-menu switches on (the report shows what they did).
        Preferences.shared.nightMode = ProcessInfo.processInfo.environment["REEL_NIGHT_MODE"] == "1"
        Preferences.shared.dialogueBoost = ProcessInfo.processInfo.environment["REEL_DIALOGUE_BOOST"] == "1"
        model.open(url, autoplay: true)
        // The command is the reader of the statistics for the whole run (the native engine counts only while somebody is).
        _ = model.keepNativeStatisticsRead()
        // REEL_VOLUME=150 plays at 150 % (the volume boost; 0 to 200); the report shows the gain it applied.
        if let percent = ProcessInfo.processInfo.environment["REEL_VOLUME"].flatMap(Double.init) { model.volume = percent / 100 }
        // REEL_AUDIO_DELAY=0.35 plays with the audio shifted by that many seconds (extended engine); the report shows where
        // the first audio buffer landed on the clock, which is the file's own first timestamp plus the delay.
        // REEL_RATE=2 plays at that speed (the clock, dropped and late counts then show what a faster stream costs).
        if let speed = ProcessInfo.processInfo.environment["REEL_RATE"].flatMap(Float.init) { model.rate = speed }
        let requestedDelay = ProcessInfo.processInfo.environment["REEL_AUDIO_DELAY"].flatMap(Double.init)
        if let requestedDelay { model.audioDelay = requestedDelay }
        let started = Date()
        var ticks = 0
        // Process CPU (percent of one core) between the first tick and the report, and the memory footprint at the end.
        let monitor = SystemMonitor()
        // Time from the open request to "ready" and to the first picture handed to the renderer (polled every 10 ms).
        var readyMs: Double?, firstPictureMs: Double?
        var finishing = false
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            MainActor.assumeIsolated {
                let ms = Date().timeIntervalSince(started) * 1000
                if readyMs == nil, model.status == .ready { readyMs = ms }
                if firstPictureMs == nil, let hybrid = model.engine as? HybridEngine, hybrid.diagnostics.videoFrames > 0 { firstPictureMs = ms }
                if readyMs != nil, firstPictureMs != nil || !(model.engine is HybridEngine) { timer.invalidate() }
            }
        }
        // REEL_THUMB_STRESS=1 sweeps the pointer along the timeline the whole time, so the dropped/late counts
        // below show what hover previews cost playback.
        if ProcessInfo.processInfo.environment["REEL_THUMB_STRESS"] != nil {
            Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard model.duration > 0 else { return }
                    model.hoverTimeline(at: Double.random(in: 0..<model.duration))
                }
            }
        }
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
            MainActor.assumeIsolated {
                ticks += 1
                if ticks == 2 { _ = monitor.sample() }
                let elapsed = Date().timeIntervalSince(started)
                var line = String(format: "t+%.1fs status=%@ engine=%@ playing=%@ time=%.2f/%.1f",
                                  elapsed, "\(model.status)", model.engineKind?.rawValue ?? "-", model.isPlaying ? "yes" : "no", model.currentTime, model.duration)
                if let hybrid = model.engine as? HybridEngine {
                    let s = hybrid.diagnostics
                    line += " video=\(s.videoFrames) audio=\(s.audioBuffers) subs=\(s.subtitleCues) [\(s.videoStatus)/\(s.audioStatus)]"
                }
                if let hybrid = model.engine as? HybridEngine, ProcessInfo.processInfo.environment["REEL_TRACE"] != nil { line += "\n    " + hybrid.traceLine }
                if ticks % 2 == 0 || elapsed >= seconds || ProcessInfo.processInfo.environment["REEL_TRACE"] != nil { print(line) }
                if elapsed >= seconds, !finishing {
                    finishing = true
                    timer.invalidate()
                    Task { @MainActor in
                        // The native engine reads its access log asynchronously; wait for the last read so the numbers below are final.
                        await model.engine?.settleStatistics()
                        print("decoder: \(model.decoderDescription.replacingOccurrences(of: "\n", with: " | "))")
                        print("hardware: \(model.usesHardwareDecoding.map { $0 ? "yes" : "no" } ?? "n/a")")
                        if let hybrid = model.engine as? HybridEngine {
                            print("audio delay: \(PlayerModel.delayText(hybrid.audioDelay, decimals: 2)) (requested \(requestedDelay.map { PlayerModel.delayText($0, decimals: 2) } ?? "none")) · first audio buffer on the clock at \(hybrid.firstAudioTimestamp.map { String(format: "%.3f s", $0) } ?? "none")")
                        } else if requestedDelay != nil {
                            print("audio delay: not applied, \(model.audioDelayUnavailableReason ?? "unavailable")")
                        }
                        if let hybrid = model.engine as? HybridEngine { print("audio path: \(hybrid.audioPathReport) · renderer \(hybrid.diagnostics.audioStatus)") }
                        if let hybrid = model.engine as? HybridEngine { print(hybrid.audioOutputReport) }
                        else if let native = model.engine as? NativeEngine, native.audioOutputSummary != nil { print("audio out: \(native.audioOutputSummary ?? "") · output: \(native.audioDeviceSummary) · spatial audio: \(native.audioSpatialSummary)")
                            print(native.audioEnhancementReport) }
                        print("audio stage: \(model.audioStage.report)")
                        if let st = model.engine?.statistics() {
                            print("stats: decoder=\(st.decoder ?? "-") pixfmt=\(st.pixelFormat ?? "-") delivered=\(st.framesDelivered.map(String.init) ?? "-") dropped=\(st.droppedFrames.map(String.init) ?? "-") late=\(st.lateFrames.map(String.init) ?? "-") underruns=\(st.audioUnderruns.map(String.init) ?? "-") audio=\(st.audioPath ?? "-") buffers=\(st.buffers ?? "-")\(st.uncheckedFrames.map { " unchecked=\($0)" } ?? "")")
                            if let hybrid = model.engine as? HybridEngine, let report = hybrid.deinterlaceReport {
                                print("interlace: \(report.debugLine) · stats row: \(st.deinterlacing ?? "-")")
                            }
                            if let conversion = st.softwareConversion { print("software conversion: \(conversion) · \(st.softwareConversionWhy ?? "")") }
                            print("video processing: \(model.videoProcessingStatisticsText.isEmpty ? "-" : model.videoProcessingStatisticsText)")
                            print("hdr: \(st.hdr.summary)\(st.hdr.details.isEmpty ? "" : " · " + st.hdr.details) · source: \(st.hdr.source)")
                            print("hdr path: \(model.engine.map { hdrPathReport($0.layer) } ?? "-") · \(st.hdr.displaySummary)")
                            print("dynamic hdr: \(st.hdr.dynamic.line)")
                            print("stats rows: video path=\(st.hdr.dynamic.pathSummary) · dolby vision=\(st.hdr.dynamic.dolbyVisionSummary ?? "-") · hdr10+=\(st.hdr.dynamic.hdr10PlusSummary ?? "-")")
                            if let notice = DolbyVisionNotice.text(for: st.hdr.dynamic) { print("notice: \(notice)") }
                            if let disc = model.discStatisticsText, let stream = model.discStream {
                                print("disc: \(disc)")
                                stream.statistics().forEach { print("disc stats: \($0)") }
                            }
                        }
                        let sys = monitor.sample()
                        print("system: gpu=\(sys.gpuUtilization.map { String(format: "%.0f%%", $0) } ?? "n/a") mem=\(sys.memoryFootprint / 1_048_576) MB thermal=\(sys.thermalState.label) cores=\(sys.coreCount)")
                        print(String(format: "process cpu: %.0f%% of one core (since t+1.0 s) · ready after %@ · first picture after %@ (both from the open request)", sys.processCPU, readyMs.map { String(format: "%.0f ms", $0) } ?? "n/a", firstPictureMs.map { String(format: "%.0f ms", $0) } ?? "n/a (native engine: ready is the first-picture bound)"))
                        print("tracks: audio=\(model.audioTracks.map(\.title)) subtitles=\(model.subtitleTracks.map(\.title))")
                        print("subtitle now: \(model.activeCues.compactMap(\.text))")
                        let verdict = model.currentTime > min(seconds, model.duration) * 0.5 && model.status == .ready ? "PASS" : "FAIL"
                        print("verdict: \(verdict) (clock advanced to \(String(format: "%.2f", model.currentTime)) s)")
                        // REEL_SEEK_SOAK=200 replaces the single seek below with that many random seeks at random
                        // intervals, then reports first-frame times, memory and the dropped/late counts.
                        if let soak = ProcessInfo.processInfo.environment["REEL_SEEK_SOAK"].flatMap(Int.init), soak > 0 {
                            seekSoak(model, count: soak, playbackVerdict: verdict)
                            return
                        }
                        // For HDR video, stop and read back the picture the layer shows (attachments the system put on it).
                        displayReadback(model, label: "after playing") {
                            // Seek test: jump and confirm the clock lands near the target.
                            let target = min(max(0, model.duration * 0.6), max(0, model.duration - 1))
                            model.seek(to: target)
                            model.play()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                MainActor.assumeIsolated {
                                    let t = model.currentTime
                                    let ok = abs(t - target) < 2.5 && t >= target - 0.1
                                    print(String(format: "seek: target %.2f → now %.2f %@", target, t, ok ? "PASS" : "FAIL"))
                                    if let hybrid = model.engine as? HybridEngine {
                                        print(hybrid.lastSeekFirstFrameMs.map { String(format: "seek timing: first frame after %.0f ms", $0) } ?? "seek timing: no frame")
                                    }
                                    displayReadback(model, label: "after the seek") {
                                        print("dynamic hdr after seek: \(model.engine?.hdrStatus.dynamic.line ?? "-")")
                                        model.shutdown()
                                        exit(verdict == "PASS" && ok ? 0 : 1)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// `--hdr-report FILE`: plays the file headlessly for two seconds, closes it, and prints the report, which then
    /// ends with that file's HDR summary exactly as Copy Report would after the window was closed.
    private static func hdrReport(playing url: URL) {
        let model = PlayerModel()
        if let forced = ProcessInfo.processInfo.environment["REEL_ENGINE"], let mode = EngineSelector.Mode(rawValue: forced) {
            Preferences.shared.engineMode = mode
        }
        Preferences.shared.queueNextEpisodes = false
        Preferences.shared.autoAdvance = false
        model.open(url, autoplay: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            MainActor.assumeIsolated {
                model.shutdown()
                print(HDRReport.text(HDRReportInput.current()), terminator: "")
                fflush(stdout)
                exit(0)
            }
        }
    }

    /// HDR video on the extended engine: pauses, waits for the picture to settle and prints the attachments of the pixel
    /// buffer the display layer is showing (`displayedPixelBuffer()` answers only while the rate is zero), then resumes.
    /// Other files go straight to `then`.
    private static func displayReadback(_ model: PlayerModel, label: String, then: @escaping () -> Void) {
        guard let hybrid = model.engine as? HybridEngine, hybrid.hdrStatus.format.isHDR else { then(); return }
        // The layer shows (and can report) a picture only while it is in a window; the headless run has none.
        if hybrid.layer.superlayer == nil {
            let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView?.wantsLayer = true
            hybrid.layer.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
            window.contentView?.layer?.addSublayer(hybrid.layer)
            window.orderBack(nil)
            readbackWindow = window
        }
        model.pause()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            MainActor.assumeIsolated {
                print("display readback (\(label)): \(hybrid.displayedPictureReport)")
                model.play()
                then()
            }
        }
    }

    /// The end-of-soak check: after the last seek the clock must be at or past the target, no further than playing since the
    /// seek could have taken it (plus a second of slack), and, once a couple of seconds have passed, actually moving, unless
    /// the file ended. (The old rule was a fixed "less than five seconds past the target", which a soak run with
    /// REEL_SEEK_INTERVAL=5 exceeds by design, because it waits that long before it ends, and which a stuck clock passed.)
    nonisolated static func soakClockAdvanced(clock t: Double, lastTarget: Double, sinceLastSeek: Double, duration: Double) -> Bool {
        let atEnd = duration > 0 && t >= duration - 0.5
        guard t >= lastTarget - 0.1 else { return false }
        if duration > 0, t > duration + 0.1 { return false }
        guard t <= lastTarget + max(0, sinceLastSeek) + 1.0 else { return false }
        return atEnd || t >= lastTarget + min(1.0, max(0, sinceLastSeek) * 0.3)
    }

    /// `--decode-test` with REEL_SEEK_SOAK=N: N random seeks (and play) 0.15 to 1.2 s apart, so seeks land while the
    /// previous one is still starting up, which is the case that stresses flushing and the feeders.
    private static func seekSoak(_ model: PlayerModel, count: Int, playbackVerdict: String) {
        let memoryMB = { SystemMonitor().sample().memoryFootprint / 1_048_576 }
        let memoryStart = memoryMB()
        var memoryPeak = memoryStart
        var firstFrame: [Double] = []
        var withoutFrame = 0
        var issued = 0
        var lastTarget = 0.0
        var lastSeekAt = Date()
        func finish() {
            let t = model.currentTime
            let advanced = soakClockAdvanced(clock: t, lastTarget: lastTarget, sinceLastSeek: Date().timeIntervalSince(lastSeekAt), duration: model.duration)
            let sorted = firstFrame.sorted()
            func percentile(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
            let st = model.engine?.statistics()
            print(String(format: "soak: %d seeks · first frame median %.0f ms, p95 %.0f ms, max %.0f ms (%d timed, %d superseded before a frame) · memory %d → peak %d → end %d MB",
                         issued, percentile(0.5), percentile(0.95), sorted.last ?? 0, sorted.count, withoutFrame, memoryStart, memoryPeak, memoryMB()))
            print("soak: dropped=\(st?.droppedFrames.map(String.init) ?? "-") late=\(st?.lateFrames.map(String.init) ?? "-") underruns=\(st?.audioUnderruns.map(String.init) ?? "-") status=\(model.status) final clock \(String(format: "%.2f", t)) after target \(String(format: "%.2f", lastTarget)) \(advanced ? "PASS" : "FAIL")")
            let healthy = playbackVerdict == "PASS" && advanced && model.status == .ready
            model.shutdown()
            exit(healthy ? 0 : 1)
        }
        func next() {
            if issued > 0 {
                if let ms = (model.engine as? HybridEngine)?.lastSeekFirstFrameMs { firstFrame.append(ms) } else { withoutFrame += 1 }
            }
            if issued >= count {
                // Let the last seek settle and the clock run.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { Task { @MainActor in await model.engine?.settleStatistics(); finish() } }
                return
            }
            issued += 1
            lastTarget = Double.random(in: 0..<max(1, model.duration - 8))
            lastSeekAt = Date()
            model.seek(to: lastTarget)
            model.play()
            if issued % 10 == 0 { memoryPeak = max(memoryPeak, memoryMB()) }
            // REEL_SEEK_INTERVAL=5 makes it one seek every 5 s instead (long soaks sampled from outside).
            let fixedInterval = ProcessInfo.processInfo.environment["REEL_SEEK_INTERVAL"].flatMap(Double.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + (fixedInterval ?? Double.random(in: 0.15...1.2))) { MainActor.assumeIsolated { next() } }
        }
        next()
    }

    // MARK: - Snapshots

    /// `--look light|dark` pins every capture to one appearance (the design check renders each scene in both).
    static func applyLook() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--look"), i + 1 < args.count { NSApp.appearance = NSAppearance(named: args[i + 1] == "dark" ? .darkAqua : .aqua) }
    }

    static func snapshot(into dir: URL, file: URL?) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        print("platform: \(Platform.summary)")
        applyLook()
        // A scene that waits for something that never arrives (a window that cannot become key, a capture) ends the run with its name.
        // (The limit is for the whole run; every page of the Plex window in three sizes takes five minutes and more at low priority.)
        DebugWatchdog.arm("snapshot", seconds: CommandLine.arguments.contains("--plex-only") ? 1_200 : 300)
        Task { @MainActor in
            if CommandLine.arguments.contains("--playlist-small-only") { await capturePlaylistSmallWindows(into: dir, file: file); exit(0) }
            if CommandLine.arguments.contains("--continue-watching-only") { await captureContinueWatching(into: dir); exit(0) }
            if CommandLine.arguments.contains("--chapters-only") { await captureChapters(into: dir, file: file); exit(0) }
            if CommandLine.arguments.contains("--statistics-only") { await captureStatistics(into: dir, file: file); exit(0) }
            if CommandLine.arguments.contains("--plex-only") { await capturePlex(into: dir); exit(0) }
            if CommandLine.arguments.contains("--network-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "network"
                #if DEBUG
                await captureNetwork(into: dir, file: file, prefix: prefix)
                #else
                print("--network-only needs a debug build (the loopback test server is not part of a release build)")
                #endif
                exit(0)
            }
            if CommandLine.arguments.contains("--live-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "live"
                await captureLive(into: dir, prefix: prefix); exit(0)
            }
            if CommandLine.arguments.contains("--transcript-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "transcript"
                await captureTranscript(into: dir, file: file, prefix: prefix); exit(0)
            }
            if CommandLine.arguments.contains("--video-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "0.1.41"
                await captureVideo(into: dir, file: file, prefix: prefix); exit(0)
            }
            if CommandLine.arguments.contains("--projection-only") { await ProjectionDebug.capture(into: dir, file: file); exit(0) }
            if CommandLine.arguments.contains("--framing-only") { await captureFraming(into: dir, file: file); exit(0) }
            if CommandLine.arguments.contains("--bookmarks-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "bookmarks"
                await captureBookmarks(into: dir, file: file, prefix: prefix); exit(0)
            }
            if CommandLine.arguments.contains("--export-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "export"
                await captureExport(into: dir, file: file, prefix: prefix); exit(0)
            }
            if CommandLine.arguments.contains("--captions-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "captions"
                await captureCaptions(into: dir, file: file, prefix: prefix); exit(0)
            }
            if CommandLine.arguments.contains("--design-pass-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "design"
                await captureDesignPass(into: dir, file: file, prefix: prefix); exit(0)
            }
            #if DEBUG
            if CommandLine.arguments.contains("--design-d1-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "d1"
                await captureDesignD1(into: dir, file: file, prefix: prefix); exit(0)
            }
            #endif
            if CommandLine.arguments.contains("--audio-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "audio"
                await captureAudio(into: dir, file: file, prefix: prefix); exit(0)
            }
            if CommandLine.arguments.contains("--subtitle-lanes-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "lanes"
                await captureSubtitleLanes(into: dir, file: file, prefix: prefix); exit(0)
            }
            if CommandLine.arguments.contains("--combined-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "combined"
                await captureCombined(into: dir, file: file, prefix: prefix); exit(0)
            }
            if CommandLine.arguments.contains("--shortcut-editor-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "shortcuts"
                await captureShortcutEditor(into: dir, file: file, prefix: prefix); exit(0)
            }
            if CommandLine.arguments.contains("--organization-only") {
                let args = CommandLine.arguments
                let prefix = args.firstIndex(of: "--prefix").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "organization"
                await captureOrganization(into: dir, file: file, prefix: prefix); exit(0)
            }
            if CommandLine.arguments.contains("--a11y-only") { await captureAccessibility(into: dir, file: file); exit(0) }
            await captureAll(into: dir, file: file)
            exit(0)
        }
    }

    /// The welcome screen with Continue Watching: eight generated clips with made-up names (never the owner's own recents), their resume points
    /// kept in the isolated in-memory preferences, plus two points that must not show (barely started, nearly finished).
    private static func captureContinueWatching(into dir: URL) async {
        let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-cw-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(work)
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else { print("continue watching: ffmpeg not found, nothing captured"); return }
        // (name, seconds long, share watched, generator)
        let clips: [(String, Int, Double, String)] = [
            ("Harbor Lights S01E04", 2640, 0.42, "testsrc2"), ("The Long Way Home", 6180, 0.18, "smptebars"), ("Night Shift – Pilot", 2400, 0.77, "rgbtestsrc"),
            ("Desert Crossing (2019)", 7260, 0.55, "testsrc"), ("Cooking With Fire E07", 1860, 0.09, "yuvtestsrc"), ("Lecture 12 – Orbits", 3000, 0.64, "mandelbrot"),
            ("Northern Rail Journeys", 3300, 0.31, "gradients"), ("Short Films Collection", 5400, 0.88, "smptehdbars"),
            ("Barely Started", 1200, 0.01, "testsrc2"), ("Almost Done", 1500, 0.97, "testsrc"),
        ]
        let prefs = Preferences.shared
        prefs.resumePlayback = true
        prefs.showContinueWatching = true
        var urls: [URL] = []
        for (index, clip) in clips.enumerated() {
            let url = work.appendingPathComponent("\(clip.0).mkv")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "\(clip.3)=size=320x180:rate=2", "-t", "\(clip.1)", "-an",
                                 "-c:v", "libx264", "-preset", "ultrafast", "-crf", "34", "-g", "10", url.path]
            try? process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { print("continue watching: could not make \(index)"); continue }
            urls.append(url)
        }
        for (url, clip) in zip(urls, clips) {
            prefs.savePosition(Double(clip.1) * clip.2, for: url, duration: Double(clip.1))
            RecentFiles.shared.note(url)
        }
        let items = ContinueWatching.items(points: prefs.resumePoints(), duration: { prefs.savedDuration(for: $0) }, exists: { FileManager.default.fileExists(atPath: $0.path) }, hidden: { _, _ in false })
        print("continue watching: \(items.count) cards: " + items.map { "\($0.title) — \($0.remainingText)" }.joined(separator: " | "))
        for size in [("", NSSize(width: 960, height: 640)), ("-small", NSSize(width: 640, height: 420))] {
            let welcome = WindowManager.shared.newWindow()
            welcome.window?.setContentSize(size.1)
            welcome.window?.center()
            welcome.window?.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .seconds(7))
            await capture(welcome.window, to: dir.appendingPathComponent("0.1.26-welcome-continue-watching\(size.0).png"))
            welcome.window?.close()
        }
    }

    private static func captureAll(into dir: URL, file: URL?) async {
        // 1. Welcome window.
        let welcome = WindowManager.shared.newWindow()
        welcome.window?.setContentSize(NSSize(width: 900, height: 560))
        welcome.window?.center()
        welcome.window?.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .seconds(1.2))
        await capture(welcome.window, to: dir.appendingPathComponent("welcome.png"))

        guard let file else {
            welcome.window?.close()
            await capturePlaylist(into: dir, file: nil)
            await captureSettings(into: dir)
            await captureRestoredFrames(into: dir, file: nil)
            return
        }

        // 2. Player with controls, mid-playback.
        let controller = welcome
        controller.model.open(file, autoplay: true)
        try? await Task.sleep(for: .seconds(3.0))
        controller.model.noteActivity()
        try? await Task.sleep(for: .seconds(0.4))
        print("player: engine=\(controller.model.engineKind?.rawValue ?? "-") status=\(controller.model.status) time=\(String(format: "%.2f", controller.model.currentTime)) playing=\(controller.model.isPlaying) size=\(controller.model.naturalSize) hw=\(controller.model.usesHardwareDecoding.map(String.init) ?? "n/a")")
        if let engine = controller.model.engine {
            print("hdr: \(engine.hdrStatus.summary) · \(hdrPathReport(engine.layer)) · \(engine.hdrStatus.displaySummary)")
        }
        await capture(controller.window, to: dir.appendingPathComponent("player-controls.png"))

        // 2b. Statistics overlay.
        controller.model.showsStatistics = true
        try? await Task.sleep(for: .seconds(1.6))
        print("stats: \(controller.model.statistics.map { "\($0.decoder ?? "-") · \(PlaybackStatistics.fps($0.deliveryRate))" } ?? "none") system: cpu=\(controller.model.system.map { String(format: "%.0f%%", $0.processCPU) } ?? "-") gpu=\(controller.model.system?.gpuUtilization.map { String(format: "%.0f%%", $0) } ?? "n/a")")
        await capture(controller.window, to: dir.appendingPathComponent("player-stats.png"))
        controller.model.showsStatistics = false

        // 3. Controls hidden.
        controller.model.controlsVisible = false
        try? await Task.sleep(for: .seconds(0.6))
        await capture(controller.window, to: dir.appendingPathComponent("player-clean.png"))

        // 4. Paused with the HUD, subtitles on if any.
        controller.model.pause()
        if let sub = controller.model.subtitleTracks.first { controller.model.selectSubtitleTrack(sub.id) }
        controller.model.seek(to: 1.5)
        controller.model.noteActivity()
        try? await Task.sleep(for: .seconds(1.0))
        print("paused: time=\(String(format: "%.2f", controller.model.currentTime)) cues=\(controller.model.activeCues.compactMap(\.text))")
        await capture(controller.window, to: dir.appendingPathComponent("player-paused.png"))

        // 4b. A–B loop markers and the timeline hover preview (the pointer is pinned: there is no real one here).
        let duration = controller.model.duration
        if duration > 2, controller.model.canExportFrame {
            controller.model.seek(to: duration * 0.25)
            controller.model.setLoopStart()
            controller.model.seek(to: duration * 0.5)
            controller.model.setLoopEnd()
            controller.model.pinnedHoverFraction = 0.75
            controller.model.hoverTimeline(at: duration * 0.75)
            controller.model.noteActivity()
            try? await Task.sleep(for: .seconds(1.5))
            print("loop: a=\(controller.model.abLoop.a.map { String(format: "%.2f", $0) } ?? "-") b=\(controller.model.abLoop.b.map { String(format: "%.2f", $0) } ?? "-") thumbnail=\(controller.model.hoverThumbnail.map { "\($0.width)x\($0.height)" } ?? "none")")
            await capture(controller.window, to: dir.appendingPathComponent("player-loop-thumbnail.png"))
            controller.model.pinnedHoverFraction = nil
            controller.model.endHoverTimeline()
            controller.model.clearLoop()
        } else {
            print("loop: skipped (no local video)")
        }

        // 5. Media info sheet.
        controller.model.showsMediaInfo = true
        try? await Task.sleep(for: .seconds(1.0))
        await capture(controller.window, to: dir.appendingPathComponent("media-info.png"))
        controller.model.showsMediaInfo = false

        // 5b. What's New.
        let news = NSHostingController(rootView: WhatsNewView(entries: Changelog.load()))
        let newsWindow = NSWindow(contentViewController: news)
        newsWindow.title = "What's New in Reel"
        newsWindow.appearance = NSAppearance(named: .darkAqua)
        newsWindow.center()
        newsWindow.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .seconds(0.8))
        await capture(newsWindow, to: dir.appendingPathComponent("whats-new.png"))
        newsWindow.close()

        // 6. Settings, every tab, then restored player windows.
        controller.window?.close()
        await capturePlaylist(into: dir, file: file)
        await captureSettings(into: dir)
        await captureAccessibility(into: dir, file: file)
        await captureRestoredFrames(into: dir, file: file)
    }

    /// The Settings window, one PNG per tab, at the size the app gives it.
    private static func captureSettings(into dir: URL) async {
        for pane in SettingsView.Pane.allCases {
            let settings = NSHostingController(rootView: SettingsView(pane: pane))
            let window = NSWindow(contentViewController: settings)
            window.title = "Settings"
            window.styleMask.remove(.resizable)
            window.center()
            window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .seconds(1.0))
            // The content must fit: no scrolling form (a scroll view means the tab is taller than the window).
            let fitting = settings.view.fittingSize
            print("settings \(pane.rawValue): window=\(Int(window.frame.width))×\(Int(window.frame.height)) content fits=\(Int(fitting.width))×\(Int(fitting.height))")
            await capture(window, to: dir.appendingPathComponent("settings-\(pane.rawValue).png"))
            window.close()
        }
    }

    /// Player windows opened from a saved frame: a normal one, one far off every screen, one bigger than the screen.
    /// Each must come back fully inside the visible area of a screen. The user's saved frame is put back afterwards.
    private static func captureRestoredFrames(into dir: URL, file: URL?) async {
        let prefs = Preferences.shared
        let originalFrame = prefs.savedWindowFrame
        let originalRemember = prefs.rememberWindow
        defer { prefs.savedWindowFrame = originalFrame; prefs.rememberWindow = originalRemember }
        prefs.rememberWindow = true
        let screen = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let cases: [(name: String, frame: CGRect)] = [
            ("normal", CGRect(x: screen.minX + 120, y: screen.minY + 90, width: 720, height: 420)),
            ("offscreen", CGRect(x: screen.maxX + 4000, y: screen.maxY + 3000, width: 800, height: 450)),
            ("oversize", CGRect(x: screen.minX - 300, y: screen.minY - 200, width: screen.width * 2.5, height: screen.height * 2.5)),
        ]
        for item in cases {
            prefs.savedWindowFrame = item.frame
            let controller = WindowManager.shared.newWindow()
            controller.window?.makeKeyAndOrderFront(nil)
            if let file { controller.model.open(file, autoplay: false) }
            try? await Task.sleep(for: .seconds(file == nil ? 1.0 : 2.5))
            guard let window = controller.window else { continue }
            let inside = visibleOnSomeScreen(window.frame)
            print("restored \(item.name): saved=\(NSStringFromRect(item.frame)) now=\(NSStringFromRect(window.frame)) screen=\(NSStringFromRect(screen)) fullyVisible=\(inside ? "yes" : "NO")")
            await capture(window, to: dir.appendingPathComponent("restored-\(item.name).png"))
            // Closing saves the frame again; the defer above restores the user's own value at the end.
            controller.window?.close()
        }
    }

    private static func visibleOnSomeScreen(_ frame: CGRect) -> Bool {
        NSScreen.screens.contains { $0.visibleFrame.insetBy(dx: -1, dy: -1).contains(frame) }
    }

    /// Window-server composite of one of our windows via ScreenCaptureKit.
    /// Runs `operation` and gives up after `seconds`: nil when it did not answer in time. A stuck system call is left behind, never waited for.
    static func timeboxed<T: Sendable>(seconds: Double, _ operation: @escaping @Sendable () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask { try? await Task.sleep(for: .seconds(seconds)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// The window as it is drawn in this process (no screen capture): used when ScreenCaptureKit does not answer, which it does not on a locked screen.
    private static func drawWindowInProcess(_ window: NSWindow) -> CGImage? {
        guard let view = window.contentView?.superview ?? window.contentView else { return nil }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.cgImage
    }

    static func capture(_ window: NSWindow?, to url: URL) async {
        guard let window else { return }
        let id = CGWindowID(window.windowNumber)
        guard id > 0 else { return }
        DebugWatchdog.note("capturing \(url.lastPathComponent)")
        // ScreenCaptureKit can stop answering while the screen is locked; a capture must never stall the whole run.
        let limit = ProcessInfo.processInfo.environment["REEL_DEBUG_CAPTURE_SECONDS"].flatMap(Double.init) ?? 10
        let hangs = ProcessInfo.processInfo.environment["REEL_DEBUG_CAPTURE_HANG"] == "1"
        let scale = window.backingScaleFactor
        let image: CGImage? = await timeboxed(seconds: limit) { () -> CGImage? in
            if hangs { try? await Task.sleep(for: .seconds(3600)); return nil }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let scWindow = content.windows.first(where: { $0.windowID == id }) else {
                    print("capture: window \(id) not in shareable content"); return nil
                }
                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                let config = SCStreamConfiguration()
                config.width = Int(scWindow.frame.width * scale)
                config.height = Int(scWindow.frame.height * scale)
                config.showsCursor = false
                config.captureResolution = .best
                return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            } catch {
                print("capture failed: \(error)")
                return nil
            }
        }
        var result = image
        if result == nil {
            result = drawWindowInProcess(window)
            print("capture: the screen capture gave no picture within \(Int(limit)) s (is the screen locked?); drew \(url.lastPathComponent) inside the app instead (video and HDR areas stay empty)")
        }
        guard let result, let data = NSBitmapImageRep(cgImage: result).representation(using: .png, properties: [:]) else { return }
        try? data.write(to: url)
        print("wrote \(url.lastPathComponent) (\(result.width)×\(result.height))")
        DebugWatchdog.note("after capturing \(url.lastPathComponent), before the next scene finished")
    }
}

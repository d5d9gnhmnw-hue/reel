import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// What the check of lane HDR1 found: titles at normal white, a visible point after a late answer, a new round that draws nothing, and a request that
/// could have been empty without any test noticing.
final class HuntHDR1TitleTests: HDR1Case {
    /// Every kind of window with a title of its own (sheets have none).
    private var titled: [Kind] {
        let sheets = ["Media Info", "Go to Time", "Add Bookmark", "Generate Subtitles", "Translate Subtitles", "Sync Subtitles", "Find Subtitles Online"]
        let panes = ["Settings, Playback", "Settings, Window and Controls"]
        return Self.kinds.filter { !sheets.contains($0.name) && (!$0.name.hasPrefix("Settings") || panes.contains($0.name)) }
    }

    private func readTitle(_ kind: Kind, _ strength: InterfaceHDRStrength) throws -> (picture: HDR1Picture, buttons: CGRect) {
        ReelA11y.forced = ReelA11y(reduceTransparency: true)
        Preferences.shared.interfaceHDR = strength
        let window = try XCTUnwrap(try kind.open(self), "\(kind.name) did not open")
        defer { kind.close(); spin(0.05) }
        if HDR1Front.isOn { HDR1Front.tell(window) }
        spin(0.5)
        XCTAssertFalse(window.title.isEmpty, kind.name)
        let buttons = HDR1Light.buttons(window)
        return (try HDR1Light.readTitleBar(window), buttons)
    }

    private func check(_ kinds: [Kind], at strength: InterfaceHDRStrength = .maximum, look: String) throws {
        let gain: Float = strength == .subtle ? 1.6 : strength == .bright ? 2.5 : Float(Self.headroom)
        for kind in kinds {
            try autoreleasepool {
                let off = try readTitle(kind, .off), on = try readTitle(kind, strength)
                HDR1Light.save(off.picture, "Title, \(kind.name)\(look) off", peak: 1)
                HDR1Light.save(on.picture, "Title, \(kind.name)\(look) on", peak: gain)
                // The title is dim behind another window: every pixel that can be seen counts, and light on a dark bar is mixed, so it rises by a little less than the factor.
                var marks = 0, raised = 0
                for y in 0..<off.picture.height {
                    for x in 0..<off.picture.width where !off.buttons.contains(CGPoint(x: x, y: y)) {
                        let i = y * off.picture.width + x, was = off.picture.top(i)
                        if was > 0.15 { marks += 1; if on.picture.top(i) >= was * (1 + 0.6 * (gain - 1)) { raised += 1 } }
                    }
                }
                let peak = on.picture.peak(except: [on.buttons])
                HDR1Light.note("Title, \(kind.name)\(look) at \(strength): off peak \(off.picture.peak(except: [off.buttons])), on peak \(peak), marks \(marks), raised \(raised)")
                XCTAssertGreaterThan(marks, 20, "\(kind.name): no title to measure")
                // The same words in the same place: a title drawn a point beside the old one would miss most of its marks.
                // (In front, the picture of the system's own toolbar title comes out upside down here, so the places cannot be compared.)
                if !(HDR1Front.isOn && kind.name.hasPrefix("Settings")) { XCTAssertGreaterThanOrEqual(Double(raised), Double(marks) * 0.9, "\(kind.name)\(look): \(raised) of \(marks) marks of the title follow the setting") }
                XCTAssertLessThanOrEqual(peak, gain * 1.05, "\(kind.name): above what was asked for")
                // In front, a title is as bright as the text below it.
                if HDR1Front.isOn { XCTAssertGreaterThan(peak, gain * 0.65, "\(kind.name)\(look)") }
            }
        }
    }

    func testTheTitleOfEveryWindowFollowsTheSetting() throws {
        let before = NSApp.appearance
        NSApp.appearance = NSAppearance(named: .darkAqua)
        defer { NSApp.appearance = before }
        try check(titled, look: "")
    }

    func testTheTitleOfTheFrontWindowFollowsTheSetting() throws {
        HDR1Front.set(true)
        let before = NSApp.appearance
        NSApp.appearance = NSAppearance(named: .darkAqua)
        defer { NSApp.appearance = before }
        let some = ["Player, welcome", "Settings, Playback", "Library", "Video Adjustments"]
        try check(titled.filter { some.contains($0.name) }, look: ", in front")
        try check(titled.filter { some.prefix(2).contains($0.name) }, at: .subtle, look: ", in front, Subtle")
    }

    /// In a light window black words stay black, and the bar stays as light as it is.
    func testATitleInALightWindowStaysBlack() throws {
        let before = NSApp.appearance
        NSApp.appearance = NSAppearance(named: .aqua)
        defer { NSApp.appearance = before }
        for kind in titled where ["Settings, Playback", "HDR Test Pattern"].contains(kind.name) {
            let off = try readTitle(kind, .off), on = try readTitle(kind, .maximum)
            HDR1Light.save(on.picture, "Title, \(kind.name), light on", peak: 1)
            func dark(_ read: (picture: HDR1Picture, buttons: CGRect)) -> Int {
                (0..<read.picture.width * read.picture.height).filter { read.picture.top($0) < 0.35 && !read.buttons.contains(CGPoint(x: $0 % read.picture.width, y: $0 / read.picture.width)) }.count
            }
            HDR1Light.note("Title, \(kind.name), light: dark pixels \(dark(off)) off, \(dark(on)) on, peak \(on.picture.peak(except: [on.buttons]))")
            XCTAssertGreaterThan(dark(off), 20, kind.name)
            XCTAssertEqual(dark(on), dark(off), kind.name)
            XCTAssertLessThan(on.picture.peak(except: [on.buttons]), 1.05, kind.name)
        }
    }
}

/// The raised title goes with everything that happens to the window and its title.
final class HuntHDR1TitleChangeTests: HDR1Case {
    private func watcher(of window: NSWindow) -> HDRDisplayWatcher? { HDRDisplayWatcher.open.first { $0.window === window } }

    private func systemTitle(of window: NSWindow) -> NSTextField? {
        var queue = [window.standardWindowButton(.closeButton)?.superview].compactMap { $0 }
        while let view = queue.popLast() {
            if let field = view as? NSTextField, field.stringValue == window.title { return field }
            queue += view.subviews
        }
        return nil
    }

    func testTheTitleFollowsItsWordsAndTheSetting() throws {
        let controller = PlayerWindowController(model: model())
        let window = try XCTUnwrap(controller.window)
        window.orderFrontRegardless()
        defer { controller.model.shutdown(); window.close() }
        XCTAssertTrue(wait(upTo: 5) { self.watcher(of: window)?.title.shown == "Reel" })
        let field = try XCTUnwrap(systemTitle(of: window))
        XCTAssertEqual(field.alphaValue, 0, "the words would be there twice")
        window.title = "A film with a longer name"
        XCTAssertTrue(wait(upTo: 5) { self.watcher(of: window)?.title.shown == "A film with a longer name" })
        // Clicks go to the system's title: with ⌘ it shows the folders of the file, and it moves the window.
        let bar = try XCTUnwrap(field.superview), point = bar.convert(NSPoint(x: field.frame.midX, y: field.frame.midY), to: bar.superview)
        XCTAssertTrue(bar.hitTest(point) === field || bar.hitTest(point)?.isDescendant(of: field) == true, "\(String(describing: bar.hitTest(point)))")
        // Off, and a display without HDR: the system's own title, as ever.
        Preferences.shared.interfaceHDR = .off
        XCTAssertTrue(wait(upTo: 5) { self.watcher(of: window)?.title.shown == nil })
        XCTAssertEqual(field.alphaValue, 1)
        Preferences.shared.interfaceHDR = .bright
        XCTAssertTrue(wait(upTo: 5) { self.watcher(of: window)?.title.shown == "A film with a longer name" })
        displayChanged(to: 1)
        XCTAssertTrue(wait(upTo: 5) { self.watcher(of: window)?.title.shown == nil })
        XCTAssertEqual(field.alphaValue, 1)
    }

    func testTheTitleOfSettingsFollowsThePane() throws {
        let before = NSApp.appearance
        NSApp.appearance = NSAppearance(named: .darkAqua)
        SettingsWindow.lastPane = .playback
        SettingsWindow.show()
        defer { SettingsWindow.close(); SettingsWindow.lastPane = .playback; NSApp.appearance = before }
        let window = try XCTUnwrap(SettingsWindow.window)
        XCTAssertTrue(wait(upTo: 5) { self.watcher(of: window)?.title.shown == SettingsView.Pane.playback.title }, "\(String(describing: watcher(of: window)?.title.shown))")
        XCTAssertEqual(systemTitle(of: window)?.alphaValue, 0)
        // Settings follows the Mac's look: in a light window the black title is the system's.
        window.appearance = NSAppearance(named: .aqua)
        XCTAssertTrue(wait(upTo: 5) { self.watcher(of: window)?.title.shown == nil })
        XCTAssertEqual(systemTitle(of: window)?.alphaValue, 1)
        window.appearance = NSAppearance(named: .darkAqua)
        XCTAssertTrue(wait(upTo: 5) { self.watcher(of: window)?.title.shown == SettingsView.Pane.playback.title })
    }
}

/// Reel's own questions and messages (`ReelAlert`): as bright as everything else, and they answer like the alerts they replaced.
final class HuntHDR1DialogTests: HDR1Case {
    private var parent: NSWindow?

    private func dialog(_ name: String, _ make: @escaping @MainActor () -> ReelAlert) -> Kind {
        var parent: NSWindow?
        return Kind(name: name, open: { _ in
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = NSHostingView(rootView: Color.black)
            window.orderFrontRegardless()
            parent = window
            make().beginSheetModal(for: window)
            return window.attachedSheet
        }, close: {
            if let sheet = parent?.attachedSheet { parent?.endSheet(sheet, returnCode: .cancel) }
            parent?.close()
            parent = nil
        }, pictures: [CGRect(x: 18, y: 18, width: 60, height: 60)])   // the picture of the app
    }

    private var dialogs: [Kind] {
        let titles = [DiscTitle(id: 1, playlist: 800, duration: 7_260, chapterCount: 28, angleCount: 1, isMain: true, caution: nil),
                      DiscTitle(id: 2, playlist: 801, duration: 7_260, chapterCount: 28, angleCount: 1, isMain: false, caution: "repeats itself")]
        return [
            dialog("Open URL") { OpenStreamSheet.makeAlert(pasteboardText: "https://example.com/a.m3u8").alert },
            dialog("Open URL, nothing typed") { OpenStreamSheet.makeAlert(pasteboardText: nil).alert },
            dialog("Open URL, refused address") { OpenStreamSheet.makeAlert(pasteboardText: "srt://camera.local:9000").alert },
            dialog("Server sign-in") {
                let (alert, entry) = NetworkLoginSheet.makeAlert(host: "example.com", wrongBefore: false)
                entry.user = "sample"
                entry.password = "sample"
                entry.remember = true
                return alert
            },
            dialog("Disc title") { DiscTitlePicker.makeAlert(titles: titles, current: nil).alert },
            dialog("The reel command") { CommandLineTool.makeAlert(command: CommandLineTool.installCommand(script: "/Applications/Reel.app/Contents/Resources/reel")) },
            dialog("Save Preset") { PresetName.makeAlert().alert },
            dialog("A question with a warning") {
                let alert = ReelAlert()
                alert.messageText = "Remove all 3 bookmarks from this video?"
                alert.informativeText = "This cannot be undone."
                alert.addButton(withTitle: "Remove All").hasDestructiveAction = true
                alert.addButton(withTitle: "Cancel")
                return alert
            },
            dialog("A message") {
                let alert = ReelAlert()
                alert.messageText = "Cannot record"
                alert.informativeText = "The disk is full."
                return alert
            },
            Self.hosted("Save Current Frame, format", FrameFormatMenu.size) { AnyView(FrameFormatMenu(chooser: FrameFormatChooser(panel: NSSavePanel()))) },
        ]
    }

    func testEveryDialogFollowsTheSetting() throws { try check(dialogs) }

    func testEveryDialogInFrontFollowsTheSetting() throws {
        HDR1Front.set(true)
        try check(dialogs, look: ", in front")
    }

    func testEveryDialogAsksTheDisplay() throws {
        for kind in dialogs {
            let window = try XCTUnwrap(try kind.open(self), kind.name)
            defer { kind.close(); spin(0.05) }
            XCTAssertTrue(wait(upTo: 5) { !HDR1Light.living(in: window).isEmpty }, "\(kind.name): no request (\(HDR1Light.requests(in: window).map { HDR1Light.fault(of: $0, in: window) ?? "fine" }))")
        }
    }

    // MARK: Answers

    private func key(_ characters: String, _ code: UInt16, in window: NSWindow) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                     characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        if let event { NSApp.sendEvent(event) }
    }

    private func player() throws -> (PlayerWindowController, NSWindow) {
        let controller = PlayerWindowController(model: model())
        let window = try XCTUnwrap(controller.window)
        window.orderFrontRegardless()
        spin(0.1)
        return (controller, window)
    }

    private func box(in window: NSWindow) -> NSComboBox? {
        var queue = [window.contentView].compactMap { $0 }
        while let view = queue.popLast() {
            if let found = view as? NSComboBox { return found }
            queue += view.subviews
        }
        return nil
    }

    /// Typed, checked line by line, and opened with Return; the player's own keys are off meanwhile.
    func testOpenURLIsASheetOfThePlayerAndTakesWhatIsTyped() throws {
        let (controller, window) = try player()
        defer { controller.model.shutdown(); window.close() }
        var got: [(url: URL, record: Bool)] = []
        OpenStreamSheet.ask(pasteboardText: "not an address", model: controller.model) { got.append($0) }
        let sheet = try XCTUnwrap(window.attachedSheet, "not a sheet of the player window")
        XCTAssertTrue(controller.model.isPresentingSheet)
        // Chosen a second time: the same one, not another.
        OpenStreamSheet.ask(pasteboardText: nil, model: controller.model) { _ in XCTFail("a second sheet") }
        XCTAssertTrue(window.attachedSheet === sheet)
        XCTAssertTrue(wait(upTo: 5) { self.box(in: sheet)?.currentEditor() != nil }, "the cursor is not in the box")
        let address = "https://example.com/a.mp4"
        key("\r", 36, in: sheet)
        XCTAssertTrue(window.attachedSheet === sheet, "Return does nothing before there is an address")
        for character in address { key(String(character), 0, in: sheet) }
        XCTAssertEqual(box(in: sheet)?.stringValue, address)
        spin(0.1)
        key("\r", 36, in: sheet)
        XCTAssertTrue(wait(upTo: 5) { !got.isEmpty })
        XCTAssertEqual(got.map(\.url.absoluteString), [address])
        XCTAssertEqual(got.map(\.record), [false])
        XCTAssertFalse(controller.model.isPresentingSheet)
        XCTAssertTrue(wait(upTo: 5) { window.attachedSheet == nil })
    }

    func testEscapeLeavesOpenURLWithoutAnAnswer() throws {
        let (controller, window) = try player()
        defer { controller.model.shutdown(); window.close() }
        OpenStreamSheet.ask(pasteboardText: "https://example.com/a.mp4", model: controller.model) { _ in XCTFail("it was canceled") }
        let sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertTrue(wait(upTo: 5) { self.box(in: sheet)?.currentEditor() != nil })
        key("\u{1b}", 53, in: sheet)
        XCTAssertTrue(wait(upTo: 5) { window.attachedSheet == nil })
        XCTAssertFalse(controller.model.isPresentingSheet)
    }

    /// Without a player window it is a window of its own; the buttons follow what is typed.
    func testOpenURLWithoutAPlayerWindow() throws {
        XCTAssertNil(OpenStreamSheet.host(for: nil))
        let (alert, entry) = OpenStreamSheet.makeAlert(pasteboardText: "nothing of use")
        XCTAssertEqual(alert.buttons.map(\.title), ["Open", "Record in Background", "Cancel"])
        XCTAssertEqual(entry.text, "")
        XCTAssertEqual(alert.buttons.map(\.isEnabled), [false, false, true])
        entry.text = "https://example.com/a.mp4"
        XCTAssertEqual(alert.buttons.map(\.isEnabled), [true, true, true])
        XCTAssertFalse(entry.isWarning)
        entry.text = "https"
        XCTAssertEqual(alert.buttons.map(\.isEnabled), [false, false, true])
        XCTAssertTrue(entry.isWarning)
    }

    /// A message may be shown from inside a block of the main queue (a task that failed): its button must work there, too.
    func testAModalMessageIsAnsweredByReturnAlsoFromInsideATask() {
        for (name, code, character) in [("Return", UInt16(36), "\r"), ("Escape", 53, "\u{1b}")] {
            var answer: NSApplication.ModalResponse?
            let alert = ReelAlert()
            alert.messageText = "Cannot record"
            alert.informativeText = "The disk is full."
            // Pressed when the window is there; after ten seconds the message is ended by force, so that a fault cannot hold the run.
            let began = Date()
            let press = Timer(timeInterval: 0.3, repeats: true) { timer in
                MainActor.assumeIsolated {
                    guard let window = alert.window, NSApp.modalWindow === window else { return }
                    if Date().timeIntervalSince(began) > 10 { NSApp.abortModal(); timer.invalidate(); return }
                    if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                    characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code) { NSApp.postEvent(event, atStart: false) }
                }
            }
            RunLoop.main.add(press, forMode: .common)
            RunLoop.main.add(press, forMode: .modalPanel)
            DispatchQueue.main.async { MainActor.assumeIsolated { answer = alert.runModal() } }
            XCTAssertTrue(wait(upTo: 15) { answer != nil }, name)
            press.invalidate()
            XCTAssertEqual(answer, .alertFirstButtonReturn, name)
            XCTAssertNil(alert.window?.isVisible == true ? alert.window : nil)
        }
    }

    /// Return must not remove anything: like the system's alert, a button that destroys something has to be clicked. Escape still cancels.
    func testReturnDoesNotPressADestructiveButton() throws {
        let (controller, window) = try player()
        defer { controller.model.shutdown(); window.close() }
        let alert = ReelAlert()
        alert.messageText = "Remove all 3 bookmarks from this video?"
        alert.addButton(withTitle: "Remove All").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        var answers: [NSApplication.ModalResponse] = []
        alert.beginSheetModal(for: window) { answers.append($0) }
        let sheet = try XCTUnwrap(window.attachedSheet)
        spin(0.3)
        key("\r", 36, in: sheet)
        spin(0.3)
        XCTAssertEqual(answers, [], "Return pressed Remove All")
        XCTAssertTrue(window.attachedSheet === sheet)
        key("\u{1b}", 53, in: sheet)
        XCTAssertTrue(wait(upTo: 5) { !answers.isEmpty })
        XCTAssertEqual(answers, [.alertSecondButtonReturn])
    }

    /// What is typed for a server reaches the answer; Cancel gives nothing.
    func testTheSignInAnswersWithWhatWasTyped() throws {
        for canceled in [false, true] {
            let (controller, window) = try player()
            defer { controller.model.shutdown(); window.close() }
            var answers: [(NetworkSource.Credentials?, Bool)] = []
            let alert = NetworkLoginSheet.ask(host: "example.com", wrongBefore: false, window: window, model: controller.model) { answers.append(($0, $1)) }
            let sheet = try XCTUnwrap(window.attachedSheet)
            // The cursor is in the first field: the keys go there.
            XCTAssertTrue(wait(upTo: 5) { (sheet.firstResponder as? NSTextView)?.isFieldEditor == true })
            for character in "sample" { key(String(character), 0, in: sheet) }
            spin(0.1)
            alert.press(canceled ? alert.cancelButton : alert.defaultButton)
            alert.press(alert.defaultButton)   // a second press changes nothing
            XCTAssertTrue(wait(upTo: 5) { !answers.isEmpty })
            XCTAssertEqual(answers.count, 1)
            XCTAssertEqual(answers.first?.0?.user, canceled ? nil : "sample")
            XCTAssertFalse(controller.model.isPresentingSheet)
        }
    }

    /// Nothing of a dialog stays behind.
    func testAnAnsweredDialogIsGone() throws {
        weak var alert: ReelAlert?
        weak var panel: NSWindow?
        try autoreleasepool {
            let (controller, window) = try player()
            let made = OpenStreamSheet.makeAlert(pasteboardText: nil).alert
            alert = made
            made.beginSheetModal(for: window)
            panel = window.attachedSheet
            XCTAssertNotNil(panel)
            spin(0.3)
            made.press(made.cancelButton)
            wait(upTo: 5) { window.attachedSheet == nil }
            controller.model.shutdown(); window.close()
        }
        XCTAssertTrue(wait(upTo: 5) { autoreleasepool { alert == nil } }, "the dialog is still there")
        XCTAssertTrue(wait(upTo: 5) { autoreleasepool { panel == nil || panel?.isVisible == false } })
    }
}

/// The steps of the request: which one, in which order, and what is really drawn.
final class HuntHDR1StepTests: HDR1Case {
    override func setUp() async throws {
        try await super.setUp()
        HDRRequestCheck.workingStep = .quiet
    }

    override func tearDown() async throws {
        HDRRequestCheck.workingStep = .quiet
        HDRDisplayWatcher.checkDelay = 2
        HDRInterface.simulatedLive = nil
        try await super.tearDown()
    }

    private func blackWindow(_ size: CGSize = CGSize(width: 300, height: 200)) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: 80, y: 80), size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Color.black.frame(maxWidth: .infinity, maxHeight: .infinity).reelHDREnvironment())
        window.orderFrontRegardless()
        return window
    }

    private func watcher(of window: NSWindow) -> HDRDisplayWatcher? { HDRDisplayWatcher.open.first { $0.window === window } }

    /// What the Metal layer itself shows: the ordinary layer beside it is hidden, so an empty picture cannot pass.
    private func light(ofTheRequestAt step: HDRRequestStep) throws -> Float {
        HDRRequestCheck.workingStep = step
        HDRInterface.simulatedLive = 4
        let window = blackWindow()
        defer { window.close() }
        XCTAssertTrue(wait(upTo: 5) { self.watcher(of: window)?.check.outcome == .answered })
        let view = try XCTUnwrap(watcher(of: window)?.request)
        XCTAssertEqual(view.step, step)
        XCTAssertTrue(wait(upTo: 5) { view.isAlive && view.draws > 0 })
        for layer in view.layer?.sublayers ?? [] where !(layer is CAMetalLayer) { layer.isHidden = true }
        CATransaction.flush()
        spin(0.4)   // the picture is presented by the graphics processor
        let square = view.convert(view.bounds, to: nil)
        let picture = try HDR1Light.read(window)
        var best: Float = 0
        for y in Int(200 - square.maxY)...Int(200 - square.minY) { for x in Int(square.minX)...Int(square.maxX) { best = max(best, picture.top(y * picture.width + x)) } }
        HDR1Light.note("The request's own light at step \(step): \(best)")
        return best
    }

    func testTheRequestReallyHoldsValuesAboveWhite() throws {
        HDRDisplayWatcher.checkDelay = 0.2
        XCTAssertEqual(try light(ofTheRequestAt: .solid), 4, accuracy: 0.1, "the picture of the request is empty or not above white")
        // The quiet one lets nearly nothing through, but it is not empty.
        let quiet = try light(ofTheRequestAt: .quiet)
        XCTAssertGreaterThan(quiet, 0.0003)
        XCTAssertLessThan(quiet, 0.02)
    }

    /// The display answers the first request, but only after the check has gone on: no window may keep a visible point for that.
    func testALateAnswerLeavesNothingVisible() throws {
        HDRInterface.simulatedLive = 1
        HDRDisplayWatcher.checkDelay = 0.4
        let first = blackWindow()
        defer { first.close() }
        XCTAssertTrue(wait(upTo: 8) { [.quiet, nil].contains(self.watcher(of: first)?.check.step) == false }, "the check goes on")
        HDRInterface.simulatedLive = 4        // the answer to the first request arrives now
        XCTAssertTrue(wait(upTo: 8) { self.watcher(of: first)?.check.outcome == .answered })
        let second = blackWindow()
        defer { second.close() }
        XCTAssertTrue(wait(upTo: 8) { self.watcher(of: second)?.check.outcome == .answered })
        spin(0.4)
        XCTAssertLessThan(try HDR1Light.read(second).peak, 0.02, "the next window shows a point")
        XCTAssertLessThan(try HDR1Light.read(first).peak, 0.02, "the window shows a point")
        XCTAssertEqual(HDRRequestCheck.workingStep, .quiet)
    }

    /// The answer goes away: the request is really made again, not only looked at again.
    func testANewRoundDrawsTheRequestAgain() throws {
        HDRInterface.simulatedLive = 4
        let window = blackWindow()
        defer { window.close() }
        XCTAssertTrue(wait(upTo: 10) { self.watcher(of: window)?.check.outcome == .answered })
        let watcher = try XCTUnwrap(watcher(of: window)), request = try XCTUnwrap(watcher.request)
        XCTAssertTrue(wait(upTo: 5) { request.draws > 0 })
        let before = request.draws
        HDRInterface.simulatedLive = 1
        watcher.refresh()
        XCTAssertEqual(watcher.check.outcome, .waiting)
        XCTAssertGreaterThan(request.draws, before, "the same request was not drawn again")
    }

    /// The layer over the whole window stays as large as the window.
    func testTheWholeWindowLayerFollowsTheWindow() throws {
        HDRRequestCheck.workingStep = .whole
        HDRInterface.simulatedLive = 4
        let window = blackWindow()
        defer { window.close() }
        func cover() -> CGSize? { watcher(of: window)?.request?.layer?.sublayers?.compactMap { ($0 as? CAMetalLayer)?.bounds.size }.max { $0.width < $1.width } }
        XCTAssertTrue(wait(upTo: 5) { cover() == CGSize(width: 300, height: 200) }, "\(String(describing: cover()))")
        window.setContentSize(NSSize(width: 700, height: 500))
        XCTAssertTrue(wait(upTo: 2) { cover() == CGSize(width: 700, height: 500) }, "\(String(describing: cover()))")
    }
}

/// Reel's own questions and messages.
final class HuntHDR1DialogSourceTests: XCTestCase {
    /// macOS draws its alerts at normal white, whatever is put into them: Reel asks with `ReelAlert`.
    func testNothingInReelUsesTheSystemsAlerts() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 200)
        var problems: [String] = []
        for file in files {
            for (i, line) in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                for call in ["NSAlert(", ".alert(", ".confirmationDialog("] where line.contains(call) { problems.append("\(file.lastPathComponent):\(i + 1): \(call)") }
                // What Reel puts into a panel of the system is a view with Interface HDR.
                if line.contains(".accessoryView = "), !line.contains("host"), !line.contains("makeView()") { problems.append("\(file.lastPathComponent):\(i + 1): accessoryView") }
            }
        }
        XCTAssertEqual(problems, [], "These stay at normal white. Use ReelAlert, and a view with reelHDREnvironment() in the system's panels.")
    }
}

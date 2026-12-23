import AVFoundation
import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Bug hunt, round 19: interface HDR (Settings picker, display moves, system settings, the display watcher's timer),
/// framing × rotation / full screen / Picture in Picture / subtitles / Save Frame, subtitles opened alone, angle brackets in
/// subtitle text, bitmap subtitles with a large negative delay, a huge drop, and the NSWorkspace observers behind the
/// thread-count tests.
@MainActor
class BugHunt19Case: XCTestCase {
    func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    func makePrefs(remember: Bool = true) -> Preferences {
        let defaults = MemoryDefaults()
        let prefs = Preferences(defaults: defaults)
        prefs.rememberTracks = remember
        prefs.resumePlayback = false
        prefs.autoLoadSubtitles = false
        return prefs
    }

    func scratchFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-bh19-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func find<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        var out: [T] = []
        if let v = view as? T { out.append(v) }
        for s in view.subviews { out += find(type, in: s) }
        return out
    }
}

// MARK: - 0. The NSWorkspace observers behind the thread-count tests (Part A)

final class BugHunt19WorkspaceHubTests: BugHunt19Case {
    /// Every engine used to add its own NSWorkspace observers; each time the last one left and a new one came, AppKit built a
    /// new power notifier that registered with IOKit and never unregistered (lldb: two `IOPMScheduleUserActivityLevelNotification`
    /// calls per opened file). When the Mac's user-activity level changed, hundreds of those registrations called back at once on
    /// their own dispatch threads: about 90 extra threads for several seconds after 300 opens, which is what failed the
    /// thread-count tests. The hub keeps the observers to two for the life of the process.
    func testOpeningManyEnginesAddsNoWorkspaceRegistrations() throws {
        let hub = WorkspaceEventHub.shared
        let first = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        first.load()
        XCTAssertTrue(first.listensForSystemEvents)
        let registrations = hub.workspaceRegistrations
        XCTAssertEqual(registrations, 2, "one pair of NSWorkspace observers for the whole process")
        first.shutdown()
        XCTAssertFalse(first.listensForSystemEvents)
        let listeners = hub.listenerCount
        for i in 0..<40 {
            let engine = try HybridEngine(url: fixture(i % 2 == 0 ? "pattern-h264-aac.mkv" : "pattern-vp9-opus.webm"), options: EngineOptions())
            engine.load()
            XCTAssertEqual(hub.listenerCount, listeners + 1)
            engine.shutdown()
        }
        XCTAssertEqual(hub.workspaceRegistrations, registrations, "opening files must not add NSWorkspace observers")
        XCTAssertEqual(hub.listenerCount, listeners, "closed engines no longer listen")
    }

    func testTheHubDeliversSleepAndWakeToEveryListenerUntilItLeaves() {
        let hub = WorkspaceEventHub.shared
        var log: [String] = []
        let a = hub.add(willSleep: { log.append("a-sleep") }, didWake: { log.append("a-wake") })
        let b = hub.add(didWake: { log.append("b-wake") })
        hub.postForTesting(sleep: true)
        hub.postForTesting(sleep: false)
        XCTAssertEqual(Set(log), ["a-sleep", "a-wake", "b-wake"])
        log = []
        hub.remove(a)
        hub.postForTesting(sleep: true)
        hub.postForTesting(sleep: false)
        XCTAssertEqual(log, ["b-wake"])
        hub.remove(b)
    }

    /// The real notification reaches the hub (not only the test hook).
    func testARealWorkspaceNotificationReachesTheHub() {
        let hub = WorkspaceEventHub.shared
        var woke = 0
        let id = hub.add(didWake: { woke += 1 })
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        spin(0.2) { woke > 0 }
        XCTAssertEqual(woke, 1)
        hub.remove(id)
    }
}

// MARK: - 1. Interface HDR

final class BugHunt19HDRTests: BugHunt19Case {
    private func quiet() -> ReelA11y { ReelA11y() }

    /// The four-segment picker at the Settings window's real width: the same size at every text size, every label fits its segment.
    func testPickerKeepsItsSizeAndNoLabelIsCut() throws {
        var frames: [CGRect] = []
        for size in [DynamicTypeSize.large, .xxxLarge, .accessibility1, .accessibility3, .accessibility5] {
            let host = NSHostingView(rootView: SettingsView(pane: .window).environment(\.dynamicTypeSize, size))
            host.frame = NSRect(x: 0, y: 0, width: SettingsView.width, height: SettingsView.height)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            spin(0.2)
            host.layoutSubtreeIfNeeded()
            let pickers = find(NSSegmentedControl.self, in: host).filter { $0.segmentCount == InterfaceHDRStrength.allCases.count }
            let picker = try XCTUnwrap(pickers.first, "no 4-segment picker at \(size)")
            XCTAssertEqual(picker.segmentCount, 4)
            let labels = (0..<4).map { picker.label(forSegment: $0) ?? "" }
            XCTAssertEqual(labels, ["Off", "Subtle", "Bright", "Maximum"])
            let font = picker.font ?? .systemFont(ofSize: 13)
            let segmentWidth = picker.frame.width / 4
            for label in labels {
                let text = (label as NSString).size(withAttributes: [.font: font]).width
                XCTAssertLessThanOrEqual(text + 8, segmentWidth, "\"\(label)\" would be cut at \(size)")
            }
            XCTAssertLessThanOrEqual(picker.frame.maxX, host.bounds.width - 16, "the picker reaches the window's edge at \(size)")
            frames.append(picker.frame)
        }
        XCTAssertEqual(Set(frames.map { $0.width }).count, 1, "the picker changed size with the text size: \(frames)")
    }

    /// Every level against every system setting: Off stays off, Subtle and Bright turn off for each of the four, Maximum stays on.
    func testSystemSettingsPerLevel() {
        let conditions: [(String, ReelA11y, Bool)] = [
            ("none", quiet(), false),
            ("Reduce Motion", ReelA11y(reduceMotion: true), false),
            ("Reduce Transparency", ReelA11y(reduceTransparency: true), false),
            ("Increase Contrast", ReelA11y(increaseContrast: true), false),
            ("Low Power Mode", quiet(), true),
            ("all four", ReelA11y(reduceMotion: true, reduceTransparency: true, increaseContrast: true), true),
        ]
        for strength in InterfaceHDRStrength.allCases {
            for (name, a11y, lowPower) in conditions {
                let hdr = HDRInterface.resolve(strength: strength, displayHeadroom: 8, a11y: a11y, lowPowerMode: lowPower)
                let calm = name == "none"
                let expected: Bool
                switch strength {
                case .off: expected = false
                case .subtle, .bright: expected = calm
                case .maximum: expected = true
                }
                XCTAssertEqual(hdr.isActive, expected, "\(strength) with \(name)")
                // With no HDR headroom nothing is ever on.
                XCTAssertFalse(HDRInterface.resolve(strength: strength, displayHeadroom: 1, a11y: a11y, lowPowerMode: lowPower).isActive, "\(strength) on an SDR display with \(name)")
            }
        }
    }

    /// Nothing in the test sources may leave the simulated display set for the next test of the same process.
    func testNoTestLeavesSimulatedHeadroomSet() throws {
        XCTAssertNil(HDRInterface.simulatedHeadroom, "a test left the simulated display on")
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for file in try FileManager.default.contentsOfDirectory(at: tests, includingPropertiesForKeys: nil) where file.pathExtension == "swift" && file.lastPathComponent != "BugHunt19Tests.swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            let sets = text.components(separatedBy: "simulatedHeadroom = ").count - 1
            let nils = text.components(separatedBy: "simulatedHeadroom = nil").count - 1
            // Every file that sets the simulated display to a value also sets it back to nil.
            if sets > nils { XCTAssertGreaterThan(nils, 0, "\(file.lastPathComponent) sets simulatedHeadroom without putting it back") }
        }
    }

    /// A window moved from a simulated HDR screen to an SDR one drops its interface and gives the layer back; moving it back raises it again.
    func testWindowMovedBetweenHDRAndSDRScreens() throws {
        let saved = Preferences.shared.interfaceHDR
        Preferences.shared.interfaceHDR = .maximum
        addTeardownBlock { @MainActor in
            Preferences.shared.interfaceHDR = saved
            HDRInterface.simulatedHeadroom = nil
        }
        HDRInterface.simulatedHeadroom = 8
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Color.black.reelHDREnvironment())
        window.contentView = host
        defer { window.close() }
        let layer = try XCTUnwrap(host.layer)
        let original = layer.preferredDynamicRange
        spin(1) { layer.preferredDynamicRange == .high }
        XCTAssertEqual(layer.preferredDynamicRange, .high, "on the HDR screen the window asks for extended range")
        // The window moves to an SDR screen.
        HDRInterface.simulatedHeadroom = 1
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: window)
        spin(1) { layer.preferredDynamicRange == original }
        XCTAssertEqual(layer.preferredDynamicRange, original, "on the SDR screen the layer goes back to what the system made it")
        // And back.
        HDRInterface.simulatedHeadroom = 8
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: window)
        spin(1) { layer.preferredDynamicRange == .high }
        XCTAssertEqual(layer.preferredDynamicRange, .high)
    }

    // MARK: The display watcher's timer

    private func hostWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Color.black)
        return window
    }

    /// The once-a-second read stops while the window is minimized, hidden or closed and starts again on return.
    func testWatcherTimerPausesWhileTheWindowCannotBeSeen() {
        let window = hostWindow()
        defer { window.close() }
        var live = true
        let watcher = HDRDisplayWatcher(pollInterval: 0.02)
        watcher.isWindowLive = { _ in live }
        watcher.attach(window)
        XCTAssertTrue(watcher.isPolling)
        spin(0.4) { watcher.pollTicks >= 5 }
        XCTAssertGreaterThanOrEqual(watcher.pollTicks, 5, "the timer runs while the window is live")

        // Minimized.
        live = false
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        XCTAssertFalse(watcher.isPolling)
        let frozen = watcher.pollTicks
        spin(0.3)
        XCTAssertEqual(watcher.pollTicks, frozen, "no ticks while minimized")

        // Back.
        live = true
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertTrue(watcher.isPolling)
        spin(0.4) { watcher.pollTicks >= frozen + 3 }
        XCTAssertGreaterThanOrEqual(watcher.pollTicks, frozen + 3, "ticks resume on return")

        // Hidden (the occlusion state says it cannot be seen).
        live = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(watcher.isPolling)
        let hiddenTicks = watcher.pollTicks
        spin(0.3)
        XCTAssertEqual(watcher.pollTicks, hiddenTicks, "no ticks while hidden")
        live = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(watcher.isPolling)

        // Closed: stays stopped even if the closure still says live (the window is going away).
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertFalse(watcher.isPolling)
        let closedTicks = watcher.pollTicks
        spin(0.3)
        XCTAssertEqual(watcher.pollTicks, closedTicks, "no ticks for a closed window")
    }

    /// Coming back reads the display at once, not up to a second later.
    func testWatcherReadsTheDisplayTheMomentTheWindowComesBack() {
        let window = hostWindow()
        defer { window.close() }
        var live = false
        let watcher = HDRDisplayWatcher(pollInterval: 30)
        watcher.isWindowLive = { _ in live }
        watcher.attach(window)
        XCTAssertFalse(watcher.isPolling, "an unseen window does not poll")
        HDRInterface.simulatedHeadroom = 6
        addTeardownBlock { @MainActor in HDRInterface.simulatedHeadroom = nil }
        live = true
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertEqual(watcher.headroom, 6, "the headroom was read on return, not on the next tick")
    }

    /// With the real window state (no override): a window on screen polls, an ordered-out one does not, and it resumes.
    func testWatcherFollowsARealWindowsVisibility() throws {
        let window = hostWindow()
        defer { window.close() }
        window.orderFront(nil)
        try reelSkipUnless(window.isVisible, "The window never came on screen (no window server session), so its visibility cannot be exercised")
        let watcher = HDRDisplayWatcher(pollInterval: 0.02)
        watcher.attach(window)
        XCTAssertTrue(watcher.isPolling)
        // The window server posts the occlusion notification when a window leaves or enters the screen; it is posted here by hand.
        window.orderOut(nil)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(watcher.isPolling, "an ordered-out window still polls")
        window.orderFront(nil)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(watcher.isPolling, "the timer did not come back with the window")
    }
}

// MARK: - 2. Framing

final class BugHunt19FramingTests: BugHunt19Case {
    private let container = CGSize(width: 960, height: 568)

    /// Display shapes a rotated 320×180 clip can have once the rotation is applied (90 and 270 turn it on its side).
    private let shapes: [(String, CGSize)] = [("0", CGSize(width: 320, height: 180)), ("90", CGSize(width: 180, height: 320)),
                                              ("180", CGSize(width: 320, height: 180)), ("270", CGSize(width: 180, height: 320))]

    /// Fit, Fill, every zoom step and every aspect override over every rotated shape: the picture is centered, has the shape
    /// asked for, Fill covers the window at 100 %, and what subtitles are laid out against is always inside the window.
    func testGeometryInvariantsForEveryRotationModeZoomAndAspect() throws {
        for (rotation, natural) in shapes {
            for mode in [Framing.Mode.fit, .fill] {
                for aspect in Framing.Aspect.allCases {
                    for steps in Framing.zoomRange {
                        let framing = Framing(mode: mode, zoomSteps: steps, aspect: aspect)
                        let label = "rotation \(rotation), \(mode), zoom \(framing.zoomPercent)%, \(aspect)"
                        let picture = try XCTUnwrap(framing.pictureRect(natural: natural, in: container), label)
                        let ratio = try XCTUnwrap(framing.displayRatio(natural: natural), label)
                        XCTAssertEqual(picture.midX, container.width / 2, accuracy: 0.01, label)
                        XCTAssertEqual(picture.midY, container.height / 2, accuracy: 0.01, label)
                        XCTAssertEqual(picture.width / picture.height, ratio, accuracy: 0.0001, label)
                        let base = mode == .fit ? min(container.width, container.height * ratio) : max(container.width, container.height * ratio)
                        XCTAssertEqual(picture.width, base * framing.zoomFactor, accuracy: 0.01, label)
                        if mode == .fill, steps >= 0 {
                            XCTAssertTrue(picture.insetBy(dx: -0.01, dy: -0.01).contains(CGRect(origin: .zero, size: container)), "Fill leaves a bar: \(label)")
                        }
                        let visible = framing.visiblePictureRect(natural: natural, in: container)
                        XCTAssertTrue(CGRect(origin: .zero, size: container).insetBy(dx: -0.01, dy: -0.01).contains(visible), "visible part leaves the window: \(label)")
                        XCTAssertGreaterThan(visible.width, 0, label)
                        let cropped = framing.croppedFraction(natural: natural, in: container)
                        XCTAssertTrue((0...1).contains(cropped), label)
                        // The host places exactly that rectangle on the layer.
                        let placement = LayerHostView.placement(framing: framing, naturalSize: natural, in: CGRect(origin: .zero, size: container))
                        if framing.isDefault { XCTAssertEqual(placement.gravity, .resizeAspect, label) } else { XCTAssertEqual(placement.frame, picture, label) }
                    }
                }
            }
        }
    }

    /// The limits: 50 % and 300 % exactly, one step beyond does nothing, and Reset is 100 % Fit with the file's shape.
    func testZoomLimitsAndReset() {
        XCTAssertEqual(Framing(zoomSteps: Framing.zoomRange.lowerBound).zoomPercent, 50)
        XCTAssertEqual(Framing(zoomSteps: Framing.zoomRange.upperBound).zoomPercent, 300)
        XCTAssertEqual(Framing(zoomSteps: -500).zoomPercent, 50)
        XCTAssertEqual(Framing(zoomSteps: 500).zoomPercent, 300)
        let natural = CGSize(width: 1920, height: 1080)
        let small = Framing(zoomSteps: -10).pictureRect(natural: natural, in: container)!
        let fit = Framing().pictureRect(natural: natural, in: container)!
        XCTAssertEqual(small.width, fit.width / 2, accuracy: 0.01)
        let big = Framing(zoomSteps: 40).pictureRect(natural: natural, in: container)!
        XCTAssertEqual(big.width, fit.width * 3, accuracy: 0.01)
        XCTAssertTrue(Framing().isDefault)
    }

    /// Model: limits, messages, Reset, mode changes, and every framing remembered per video, rotated files included.
    func testRotatedFilesThroughTheModelKeepTheirShapeAndMemory() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let prefs = makePrefs()
        let source = try Fixtures.make("bh19-source.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 2)
        for degrees in [90, 180, 270] {
            for ext in ["mp4", "mkv"] {
                let url = try rotated(source, degrees: degrees, name: "bh19-rot\(degrees).\(ext)")
                let model = PlayerModel(preferences: prefs)
                model.open(url, autoplay: false)
                spin(10) { model.status == .ready }
                XCTAssertEqual(model.status, .ready, "\(degrees) \(ext)")
                let sideways = degrees % 180 == 90
                let size = model.naturalSize
                XCTAssertEqual(size.height > size.width, sideways, "rotation \(degrees) in \(ext): natural size \(size)")
                // Fit shows all of the picture, in the displayed shape.
                let fit = try XCTUnwrap(model.framing.pictureRect(natural: size, in: container))
                XCTAssertEqual(fit.width / fit.height, size.width / size.height, accuracy: 0.001)
                XCTAssertLessThanOrEqual(fit.height, container.height + 0.01)
                // Fill + zoom + aspect, remembered and restored when the file is reopened.
                model.setFramingMode(.fill)
                model.zoomFramingIn()
                model.zoomFramingIn()
                model.setAspectOverride(.r185)
                let chosen = model.framing
                XCTAssertEqual(chosen, Framing(mode: .fill, zoomSteps: 2, aspect: .r185))
                model.shutdown()
                let again = PlayerModel(preferences: prefs)
                again.open(url, autoplay: false)
                spin(10) { again.status == .ready }
                XCTAssertEqual(again.framing, chosen, "the framing of the rotated file (\(degrees), \(ext)) was not restored")
                XCTAssertEqual(again.displayNaturalSize.width / again.displayNaturalSize.height, 1.85, accuracy: 0.01, "the window shape follows the remembered override")
                again.resetFraming()
                XCTAssertEqual(again.framing, Framing())
                XCTAssertNil(prefs.rememberedTracks(for: url)?.framing)
                again.shutdown()
            }
        }
    }

    private func rotated(_ source: URL, degrees: Int, name: String) throws -> URL {
        let out = Fixtures.dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: out.path) { return out }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-display_rotation", "\(degrees)", "-i", source.path, "-c", "copy", out.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw reelSkip("ffmpeg could not build \(name)") }
        return out
    }

    /// Full screen: the layer host follows the window's new size in both directions, for every mode; nothing is left over from before.
    func testFullScreenEnterAndExitRederiveThePicture() {
        let natural = CGSize(width: 1920, height: 1080)
        for framing in [Framing(), Framing(mode: .fill), Framing(zoomSteps: 8), Framing(mode: .fill, zoomSteps: -4, aspect: .r239)] {
            let view = LayerHostView(frame: NSRect(x: 0, y: 0, width: 960, height: 568))
            let layer = AVSampleBufferDisplayLayer()
            view.hostedLayer = layer
            view.setFraming(framing, naturalSize: natural)
            view.layout()
            let windowed = layer.frame
            view.frame = NSRect(x: 0, y: 0, width: 2560, height: 1440)
            view.layout()
            let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
            let expected = LayerHostView.placement(framing: framing, naturalSize: natural, in: screen)
            XCTAssertEqual(layer.frame, expected.frame, "full screen, \(framing)")
            XCTAssertEqual(layer.frame.midX, 1280, accuracy: 0.01)
            XCTAssertEqual(layer.frame.midY, 720, accuracy: 0.01)
            view.frame = NSRect(x: 0, y: 0, width: 960, height: 568)
            view.layout()
            XCTAssertEqual(layer.frame, windowed, "back from full screen, \(framing)")
            layer.removeFromSuperlayer()
        }
    }

    /// Picture in Picture takes the layer off the window and hands it back: the framing is applied again, not forgotten.
    func testLayerReturningFromPictureInPictureIsPlacedByTheFraming() {
        let natural = CGSize(width: 1920, height: 1080)
        let view = LayerHostView(frame: NSRect(x: 0, y: 0, width: 960, height: 568))
        let layer = AVSampleBufferDisplayLayer()
        view.hostedLayer = layer
        view.setFraming(Framing(mode: .fill, zoomSteps: 6), naturalSize: natural)
        view.layout()
        let placed = layer.frame
        // Picture in Picture moves the layer into its own window and resets what it likes.
        layer.removeFromSuperlayer()
        layer.frame = CGRect(x: 0, y: 0, width: 400, height: 225)
        layer.videoGravity = .resizeAspect
        // The window comes back (SwiftUI sets the same layer again on its next update).
        view.hostedLayer = layer
        XCTAssertTrue(layer.superlayer === view.layer)
        XCTAssertEqual(layer.frame, placed, "the layer came back to the window without its framing")
        XCTAssertEqual(layer.videoGravity, .resize)
        // Framing changed while in the PiP window: applied on return.
        layer.removeFromSuperlayer()
        view.setFraming(Framing(), naturalSize: natural)
        view.hostedLayer = layer
        view.layout()
        XCTAssertEqual(layer.frame, view.bounds)
        XCTAssertEqual(layer.videoGravity, .resizeAspect)
        layer.removeFromSuperlayer()
    }

    /// Text is laid out inside the picture's visible part at both ends of the zoom range, for every rotation.
    func testSubtitlePositionAtTheZoomLimits() {
        for (rotation, natural) in shapes {
            for framing in [Framing(zoomSteps: Framing.zoomRange.lowerBound), Framing(zoomSteps: Framing.zoomRange.upperBound),
                            Framing(mode: .fill, zoomSteps: Framing.zoomRange.upperBound), Framing(mode: .fill, zoomSteps: Framing.zoomRange.lowerBound)] {
                let picture = framing.pictureRect(natural: natural, in: container)
                let visible = framing.visiblePictureRect(natural: natural, in: container)
                let overlay = SubtitleOverlay(cues: [], videoRect: visible, pictureRect: picture, scale: 1)
                let label = "rotation \(rotation), \(framing.mode), zoom \(framing.zoomPercent)%"
                XCTAssertEqual(overlay.viewHeight, container.height, accuracy: 0.01, label)
                XCTAssertGreaterThanOrEqual(overlay.bottomPadding, 0, label)
                // The text's bottom edge is inside the visible picture, and its top edge inside the window.
                let textTop = container.height - overlay.bottomPadding - overlay.fontSize
                XCTAssertGreaterThanOrEqual(textTop, 0, "text above the window: \(label)")
                XCTAssertLessThanOrEqual(container.height - overlay.bottomPadding, visible.maxY + 0.01, "text below the picture: \(label)")
            }
        }
    }

    /// Save Frame (and the hover thumbnails) come from the file, never from what is on screen: the whole frame at its own
    /// size however the window is framed, upright for rotated files.
    func testSaveFrameIsTheWholeFrameWhateverTheFraming() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let source = try Fixtures.make("bh19-source.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 2)
        let plain = try await FrameExporter.render(url: source, info: nil, engine: .native, seconds: 0.5)
        XCTAssertEqual(plain.image.width, 320)
        XCTAssertEqual(plain.image.height, 180)
        for degrees in [90, 270] {
            let url = try rotated(source, degrees: degrees, name: "bh19-rot\(degrees).mp4")
            let probe = try MediaProbe.open(url)
            for engine in [EngineKind.native, .extended] {
                let frame = try await FrameExporter.render(url: url, info: probe.info, engine: engine, seconds: 0.5)
                XCTAssertEqual(frame.image.width, 180, "rotation \(degrees) \(engine): saved frame width")
                XCTAssertEqual(frame.image.height, 320, "rotation \(degrees) \(engine): saved frame height")
            }
        }
        // A zoomed, filled, re-shaped window changes nothing about the saved frame.
        let model = PlayerModel(preferences: makePrefs(remember: false))
        model.open(source, autoplay: false)
        spin(10) { model.status == .ready }
        model.setFramingMode(.fill)
        for _ in 0..<40 { model.zoomFramingIn() }
        model.setAspectOverride(.r4x3)
        let framed = try await FrameExporter.render(url: source, info: nil, engine: .native, seconds: 0.5)
        XCTAssertEqual(framed.image.width, plain.image.width)
        XCTAssertEqual(framed.image.height, plain.image.height)
        model.shutdown()
    }

    /// An aspect ratio chosen in full screen reshapes the window when it comes back (the resize cannot happen in full screen).
    func testAspectChosenInFullScreenReshapesTheWindowOnExit() throws {
        let model = PlayerModel(preferences: makePrefs(remember: false))
        let controller = PlayerWindowController(model: model)
        defer { controller.window?.close() }
        let window = try XCTUnwrap(controller.window)
        controller.fit(to: CGSize(width: 1920, height: 1080), allowGrow: true)
        XCTAssertEqual(window.contentAspectRatio.width / window.contentAspectRatio.height, 16.0 / 9, accuracy: 0.001)
        controller.isFullScreenForFitting = { true }
        controller.fit(to: CGSize(width: 1000, height: 1000), allowGrow: false)   // 1:1 picked while in full screen
        controller.isFullScreenForFitting = { false }
        controller.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification))
        XCTAssertEqual(window.contentAspectRatio.width / window.contentAspectRatio.height, 1, accuracy: 0.001,
                       "the window kept the old shape after full screen")
    }
}

// MARK: - 3. Subtitles opened alone, text in angle brackets, bitmap delay, large drops

final class BugHunt19SubtitleOpenTests: BugHunt19Case {
    private func folder(videos: [String], subtitles: [String]) throws -> (URL, [URL], [URL]) {
        let dir = try scratchFolder()
        var v: [URL] = [], s: [URL] = []
        for name in videos { let url = dir.appendingPathComponent(name); try Data("x".utf8).write(to: url); v.append(url) }
        for name in subtitles { let url = dir.appendingPathComponent(name); try Data("x".utf8).write(to: url); s.append(url) }
        return (dir, v, s)
    }

    func testSubtitleAloneFindsTheVideoBesideItOrExplains() throws {
        let (_, videos, subs) = try folder(videos: ["Movie.mkv", "Movie 2.mkv", "Other.mp4"], subtitles: ["Movie.en.srt", "Movie 2.srt", "Stranger.srt", "Other.vtt"])
        // A video is playing in the front window: the subtitle goes there, as before.
        XCTAssertEqual(WindowManager.subtitleOnlyOutcome(for: [subs[2]], windowHasMedia: true), .loadIntoCurrent)
        // Nothing playing: the video named like the subtitle plays, with the subtitle.
        XCTAssertEqual(WindowManager.subtitleOnlyOutcome(for: [subs[0]], windowHasMedia: false), .openVideo(videos[0], subtitles: [subs[0]]))
        XCTAssertEqual(WindowManager.subtitleOnlyOutcome(for: [subs[1]], windowHasMedia: false), .openVideo(videos[1], subtitles: [subs[1]]), "\"Movie 2\" belongs to Movie 2, not Movie")
        XCTAssertEqual(WindowManager.subtitleOnlyOutcome(for: [subs[3]], windowHasMedia: false), .openVideo(videos[2], subtitles: [subs[3]]))
        // No match: say so, naming the file.
        guard case .explain(let title, let message)? = WindowManager.subtitleOnlyOutcome(for: [subs[2]], windowHasMedia: false) else { return XCTFail("a lone subtitle with no video must explain") }
        XCTAssertEqual(title, "Open a video first")
        XCTAssertTrue(message.contains("Stranger.srt"), message)
        XCTAssertNil(WindowManager.subtitleOnlyOutcome(for: [], windowHasMedia: false))
    }

    func testMostSpecificVideoWins() throws {
        let (_, videos, subs) = try folder(videos: ["Show.mkv", "Show.en.mkv"], subtitles: ["Show.en.srt"])
        XCTAssertEqual(WindowManager.matchingVideo(for: subs[0]), videos[1])
    }

    func testOpeningALoneSubtitleExplainsWhenNothingIsPlaying() throws {
        let (_, _, subs) = try folder(videos: [], subtitles: ["Alone.srt"])
        let manager = WindowManager()
        var told: [(String, String)] = []
        manager.explainSubtitleNeedsVideo = { told.append(($0, $1)) }
        manager.open(subs)
        XCTAssertEqual(told.count, 1)
        XCTAssertTrue(told.first?.1.contains("Alone.srt") == true)
        XCTAssertTrue(manager.controllers.isEmpty, "no window for a subtitle with no video")
    }

    func testOpeningASubtitleBesideItsVideoPlaysTheVideoWithTheSubtitle() throws {
        let dir = try scratchFolder()
        let video = dir.appendingPathComponent("Movie.mkv")
        try FileManager.default.copyItem(at: fixture("pattern-h264-aac.mkv"), to: video)
        let sub = dir.appendingPathComponent("Movie.en.srt")
        try "1\n00:00:00,500 --> 00:00:01,500\nHello\n".write(to: sub, atomically: true, encoding: .utf8)
        let manager = WindowManager()
        let model = PlayerModel(preferences: makePrefs(remember: false))
        manager.current = model   // an empty front window is reused, so no new window is made
        var told = 0
        manager.explainSubtitleNeedsVideo = { _, _ in told += 1 }
        manager.open([sub])
        XCTAssertEqual(told, 0)
        spin(10) { model.status == .ready && model.externalSubtitles.count == 1 }
        XCTAssertEqual(model.url, video)
        XCTAssertEqual(model.externalSubtitles.count, 1, "the subtitle was not loaded with its video")
        model.shutdown()
    }

    func testDropOfASubtitleAloneIsAcceptedEvenOnAnEmptyWindow() throws {
        let (_, _, subs) = try folder(videos: [], subtitles: ["Alone.srt"])
        XCTAssertEqual(WindowManager.dropPlan(for: subs, windowHasMedia: false)?.subtitles, subs)
        XCTAssertEqual(WindowManager.dropPlan(for: subs, windowHasMedia: false)?.media, [])
    }
}

final class BugHunt19DropTests: BugHunt19Case {
    func testPlanForManyFilesWithPlaylistOff() {
        let few = (0..<WindowManager.maximumSeparateWindows).map { URL(fileURLWithPath: "/tmp/f\($0).mkv") }
        XCTAssertEqual(WindowManager.openPlan(for: few, asPlaylist: false), .separateWindows)
        XCTAssertEqual(WindowManager.openPlan(for: few, asPlaylist: true), .playlist(cappedWindows: false))
        XCTAssertEqual(WindowManager.openPlan(for: Array(few.prefix(1)), asPlaylist: true), .separateWindows, "a single file is never a playlist")
        let many = (0..<300).map { URL(fileURLWithPath: "/tmp/f\($0).mkv") }
        XCTAssertEqual(WindowManager.openPlan(for: many, asPlaylist: false), .playlist(cappedWindows: true))
        XCTAssertEqual(WindowManager.openPlan(for: many, asPlaylist: true), .playlist(cappedWindows: false))
    }

    /// 300 files with "open as playlist" off: one window with a playlist, not 300 windows, and the viewer is told why.
    func testThreeHundredFilesDoNotOpenThreeHundredWindows() throws {
        let dir = try scratchFolder()
        var files: [URL] = []
        for i in 0..<300 { let u = dir.appendingPathComponent(String(format: "clip %03d.mkv", i)); try Data("x".utf8).write(to: u); files.append(u) }
        let prefs = makePrefs(remember: false)
        let model = PlayerModel(preferences: prefs)
        let manager = WindowManager()
        manager.current = model
        let saved = Preferences.shared.openMultipleAsPlaylist
        Preferences.shared.openMultipleAsPlaylist = false
        addTeardownBlock { @MainActor in Preferences.shared.openMultipleAsPlaylist = saved }
        manager.open(files)
        XCTAssertTrue(manager.controllers.isEmpty, "a window was made for each file")
        XCTAssertEqual(model.playlist.items.count, 300)
        XCTAssertTrue(model.hud?.text?.contains("300 files") == true, "no message: \(String(describing: model.hud?.text))")
        model.shutdown()
    }
}

final class BugHunt19SubtitleTextTests: BugHunt19Case {
    private struct Case { let input: String; let expected: String }

    /// Lines that must come out exactly as written (angle brackets that are not real tags) or with only the real tags removed.
    private let cases: [Case] = [
        Case(input: "a < b and c > d", expected: "a < b and c > d"),
        Case(input: "I <3 you", expected: "I <3 you"),
        Case(input: "<3", expected: "<3"),
        Case(input: "x<y", expected: "x<y"),
        Case(input: "5 > 3 and 2 < 4", expected: "5 > 3 and 2 < 4"),
        Case(input: "<i>unclosed italic", expected: "unclosed italic"),
        Case(input: "<unknown>text</unknown>", expected: "<unknown>text</unknown>"),
        Case(input: "<Name>: hello", expected: "<Name>: hello"),
        Case(input: "<>", expected: "<>"),
        Case(input: "a <b and 3 > 2", expected: "a <b and 3 > 2"),
        Case(input: "<i>a < b</i>", expected: "a < b"),
        Case(input: "<b>bold</b> <u>u</u> <font color=\"red\">red</font>", expected: "bold u red"),
    ]

    private func load(_ name: String, _ text: String) throws -> [SubtitleCue] {
        let url = try scratchFolder().appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return try SubtitleFile.load(url)
    }

    func testSRTKeepsEveryLineAndShowsNonTagsLiterally() throws {
        var srt = ""
        for (i, c) in cases.enumerated() { srt += "\(i + 1)\n00:00:\(String(format: "%02d", i * 2)),000 --> 00:00:\(String(format: "%02d", i * 2 + 1)),500\n\(c.input)\n\n" }
        let cues = try load("brackets.srt", srt)
        XCTAssertEqual(cues.count, cases.count, "a cue was dropped")
        for (i, c) in cases.enumerated() {
            let got = cues.first { abs($0.start - Double(i * 2)) < 0.01 }?.text
            XCTAssertEqual(got, c.expected, "SRT line [\(c.input)]")
        }
    }

    func testWebVTTKeepsEveryLineAndShowsNonTagsLiterally() throws {
        var vtt = "WEBVTT\n\n"
        for (i, c) in cases.enumerated() { vtt += "\(i + 1)\n00:\(String(format: "%02d", i * 2)).000 --> 00:\(String(format: "%02d", i * 2 + 1)).500\n\(c.input)\n\n" }
        // Real WebVTT markup is still removed.
        vtt += "00:40.000 --> 00:41.000\n<v Roy>Hello <c.yellow>there</c> <00:00:40.500>now</v>\n"
        let cues = try load("brackets.vtt", vtt)
        XCTAssertEqual(cues.count, cases.count + 1, "a cue was dropped")
        for (i, c) in cases.enumerated() {
            let got = cues.first { abs($0.start - Double(i * 2)) < 0.01 }?.text
            XCTAssertEqual(got, c.expected, "WebVTT line [\(c.input)]")
        }
        XCTAssertEqual(cues.first { abs($0.start - 40) < 0.01 }?.text, "Hello there now")
    }

    /// Escaped angle brackets and entities written by the file's author read as the characters they stand for.
    func testEntitiesStillReadAsCharacters() throws {
        let srt = "1\n00:00:00,000 --> 00:00:01,000\n&lt;tag&gt; &amp; more\n"
        XCTAssertEqual(try load("entities.srt", srt).first?.text, "<tag> & more")
    }
}

final class BugHunt19BitmapDelayTests: BugHunt19Case {
    /// bitmap-dvdsub.mkv: DVD subtitle cues at 2.0–14.0 s and 16.0–18.0 s. With the subtitles 12 s early, the second cue is due
    /// at 4 s, long before the session's own reader (a second or two ahead of the clock) has got to it.
    func testBitmapCuesAreReadAheadForALargeNegativeDelay() throws {
        let engine = try HybridEngine(url: fixture("bitmap-dvdsub.mkv"), options: EngineOptions())
        defer { engine.shutdown() }
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        engine.selectSubtitleTrack("s:2")
        spin(1)
        let track = try XCTUnwrap(engine.embeddedSubtitles)
        XCTAssertEqual(track.cues(at: 16.5).count, 0, "precondition: the cue at 16 s has not been read yet at the start of the file")
        engine.subtitleLookahead = 12   // delay −12 s
        spin(8) { !track.cues(at: 16.5).isEmpty }
        XCTAssertEqual(track.cues(at: 16.5).count, 1, "the bitmap cue due at 16 s is not available 12 s ahead of the clock")
        XCTAssertTrue(track.cues(at: 16.5).first?.isBitmap ?? false)
        // Back to no delay: nothing extra is read, nothing breaks.
        engine.subtitleLookahead = 0
        spin(0.3)
    }
}

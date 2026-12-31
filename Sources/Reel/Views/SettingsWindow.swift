import AppKit
import SwiftUI

/// Reel ▸ Settings… (⌘,): one window like System Settings, with the sidebar over the full height, the window buttons in it, and the pane's title
/// in a unified toolbar. It is Reel's own window because SwiftUI's `Settings` scene gives its window the toolbar style for tabs, which leaves an
/// empty band above a sidebar. Closes with ⌘W and Esc, and opens on the pane used last while the app runs, where it was closed.
///
/// Its height is the one every pane fits in; on a screen that has less room (a MacBook Pro set to larger text) it is as tall as the screen allows
/// and the pane scrolls.
@MainActor
enum SettingsWindow {
    private(set) static var window: NSWindow?
    static var lastPane: SettingsView.Pane = .playback
    private static var observers: [NSObjectProtocol] = []
    private static let placeKey = "settingsWindowFrame"
    /// The room of the screens when the window was last fitted.
    private static var fittedTo: [CGRect] = []

    /// The unified toolbar over the pane (a test checks that it is this high): a pane has the window's height less this.
    static let toolbarHeight: CGFloat = 52
    static let fullHeight = SettingsView.height + toolbarHeight

    /// The room each screen has (without the menu bar and the Dock), and the main screen's. Replaced in tests.
    static var visibleFrames: () -> (all: [CGRect], main: CGRect) = {
        let all = NSScreen.screens.map(\.visibleFrame)
        return (all, NSScreen.main?.visibleFrame ?? all.first ?? CGRect(x: 0, y: 0, width: 1440, height: 900))
    }

    /// `frame` with the full height where the screen has room for it and less where it has not. The top edge stays; the whole window is on the screen.
    static func fitted(_ frame: CGRect, screens: (all: [CGRect], main: CGRect)) -> CGRect {
        let full = CGRect(x: frame.minX, y: frame.maxY - fullHeight, width: frame.width, height: fullHeight)
        return WindowFrameMemory.clamp(full, screens: screens.all, main: screens.main)
    }

    static func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let hosting = NSHostingController(rootView: SettingsView(pane: lastPane, onPaneChange: { lastPane = $0 }).reelHDREnvironment())
        hosting.sceneBridgingOptions = [.toolbars, .title]
        // The window sets its own size: the controller must not resize it to whatever the content asks for.
        hosting.sizingOptions = []
        let size = NSSize(width: SettingsView.width, height: fullHeight)
        let panel = SettingsPanelWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.tabbingMode = .disallowed
        panel.toolbarStyle = .unified
        panel.contentViewController = hosting
        let screens = visibleFrames()
        let saved = StateIsolation.defaults.string(forKey: placeKey).map(NSRectFromString)
        let start = saved.map { CGRect(x: $0.minX, y: $0.maxY - size.height, width: size.width, height: size.height) } ?? WindowFrameMemory.centered(size, on: screens.main)
        panel.setFrame(fitted(start, screens: screens), display: false)
        fittedTo = screens.all
        func observe(_ name: Notification.Name, _ object: AnyObject?, _ action: @escaping @MainActor () -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { _ in MainActor.assumeIsolated { action() } })
        }
        // Dragged to another screen: only the height changes, the window stays under the pointer. A new resolution also brings it back on the screen.
        observe(NSWindow.didChangeScreenNotification, panel) { refit(moves: false) }
        // The system posts that notice for every change of a screen's HDR headroom too (a video starts, the brightness moves): the window stays then.
        observe(NSApplication.didChangeScreenParametersNotification, nil) {
            let room = visibleFrames().all
            guard room != fittedTo else { return }
            fittedTo = room
            refit(moves: true)
        }
        observe(NSApplication.willTerminateNotification, nil) { savePlace() }
        observe(NSWindow.willCloseNotification, panel) {
            savePlace()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            window = nil
        }
        window = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private static func refit(moves: Bool) {
        guard let window else { return }
        var fit = fitted(window.frame, screens: visibleFrames())
        if !moves { fit.origin = CGPoint(x: window.frame.minX, y: window.frame.maxY - fit.height) }
        if fit != window.frame { window.setFrame(fit, display: true) }
    }

    private static func savePlace() {
        guard let window else { return }
        StateIsolation.defaults.set(NSStringFromRect(window.frame), forKey: placeKey)
    }

    static func close() { window?.close() }
}

/// How high a sheet can be on the screen the person works on: macOS keeps 32 points above it, and what does not fit is cut off at the bottom, where its buttons are.
@MainActor
enum SheetRoom {
    static func height(_ wanted: CGFloat) -> CGFloat { min(wanted, max(360, SettingsWindow.visibleFrames().main.height - 40)) }
}

/// Esc closes the Settings window, as ⌘W does, but only one thing at a time: a popover (its Esc arrives here as well) closes alone, and in a text field
/// the first Esc only leaves the field, so what was typed there is not lost to one key.
final class SettingsPanelWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        if let popover = childWindows?.last(where: \.isVisible) { popover.performClose(sender); return }
        if (firstResponder as? NSTextView)?.isFieldEditor == true { makeFirstResponder(nil) } else { performClose(sender) }
    }
}

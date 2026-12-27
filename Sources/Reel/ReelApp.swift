import AppKit
import SwiftUI

@main
struct ReelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var manager = WindowManager.shared

    init() {
        // Command line: help, mistakes, and handing a request to a running Reel all end the process before any window exists.
        CommandLineEntry.runEarly()

        // A headless run (a debug flag) that was killed once leaves "crash history", and the next launch of the bundle then waits forever on the
        // "reopen windows?" alert. Registered defaults live in memory only; nothing is written to the owner's settings.
        if StateIsolation.isDebugRun(CommandLine.arguments) {
            UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true, "NSQuitAlwaysKeepsWindows": false])
        }
    }

    var body: some Scene {
        // Player windows and the Settings window are AppKit windows (PlayerWindowController, SettingsWindow); SwiftUI supplies the menu bar.
        // The empty Settings scene is what SwiftUI needs to have a scene at all; its "Settings…" item is replaced in ReelCommands.
        Settings {
            EmptyView()
        }
        .commands { ReelCommands(manager: manager) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var openedFilesAtLaunch = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        _ = FFmpeg.configure
        // Rewind-buffer folders a crashed run left behind.
        DispatchQueue.global(qos: .utility).async { TimeShiftFolders.sweepStale() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        TimeShiftFolders.removeAllMine()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        QuitSignals.install()
        if DebugCommands.runIfRequested() { return }
        DispatchQueue.global(qos: .utility).async { PartialFiles.sweep() }
        NSApp.setActivationPolicy(.regular)
        MenuToolTips.install()
        ShortcutApplier.shared.install()
        NSApp.servicesProvider = ReelServices.shared
        if PlexFeature.isShown { PlexHouse.shared.launched() }
        DispatchQueue.main.async {
            if !self.openedFilesAtLaunch { WindowManager.shared.openEmptyWindowIfNeeded() }
        }
        NSApp.activate()
        WhatsNewWindow.showIfUpdated()
        UpdateController.shared?.start()
        CommandLineEntry.launchPending()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        // reel:// links go through their own strict check (Integration/ReelLink.swift); everything else opens as always.
        let remaining = CommandLineEntry.withoutCommandLineFiles(urls)
        let linked = remaining.filter(ReelLink.isReelLink).map { ExternalControl.shared.openLink($0).succeeded }
        let rest = remaining.filter { !ReelLink.isReelLink($0) }
        if linked.contains(true) || !rest.isEmpty || remaining.count < urls.count { openedFilesAtLaunch = true }
        if !rest.isEmpty { WindowManager.shared.open(rest) }
    }

    func application(_ application: NSApplication, willContinueUserActivityWithType userActivityType: String) -> Bool {
        userActivityType == ActivityDonation.activityType
    }

    func application(_ application: NSApplication, continue userActivity: NSUserActivity, restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard userActivity.activityType == ActivityDonation.activityType else { return false }
        let continued = ExternalControl.shared.continueActivity(userActivity.userInfo).succeeded
        if continued { openedFilesAtLaunch = true }
        return continued
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { WindowManager.shared.openEmptyWindowIfNeeded() }
        return true
    }

    /// Quit while a conversion runs asks first; a recording is closed properly and a cancelled conversion removes its partial file.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let queue = ConversionQueue.shared
        if QuitSaving.shared.isWaiting { QuitSaving.shared.bringForward(); return .terminateLater }
        // A recording being saved is not asked about: it is finished before Reel leaves.
        if !queue.preparing.isEmpty || queue.active.contains(where: { !RecordingRegistry.shared.isSavingRecording($0) }), !StateIsolation.isActive {
            let alert = ReelAlert()
            alert.messageText = "Conversions are still running."
            alert.informativeText = "If you quit now they are canceled and nothing is saved for them."
            alert.addButton(withTitle: "Keep Running")
            alert.addButton(withTitle: "Quit and Cancel")
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        queue.cancelPreparing()
        let saving = RecordingRegistry.shared.queueForQuit()
        if !saving.isEmpty {
            // The others are given up (as just said), so that the recordings are next in line.
            let others = queue.active.filter { job in !job.interrupt.isCancelled && !saving.contains { $0.id == job.id } }
            others.forEach(queue.cancel)
            saving.forEach(queue.resume)   // a paused copy would hold the quit for good
            QuitSaving.shared.wait(for: saving, givenUp: others)
            return .terminateLater
        }
        QuitCleanup.run()
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let recents = RecentFiles.shared.existingURLs.prefix(8)
        for url in recents {
            let item = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.representedObject = url
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    var activateForDockChoice: () -> Void = { NSApp.activate() }
    var openFromDock: ([URL]) -> Void = { WindowManager.shared.open($0) }

    @objc private func openRecent(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        // The system does not bring an app forward for its own Dock menu; the film would start behind the app in front.
        activateForDockChoice()
        openFromDock([url])
    }
}

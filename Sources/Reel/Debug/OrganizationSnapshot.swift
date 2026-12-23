import AppKit
import Foundation
import SwiftUI

/// `--snapshot DIR FILE --organization-only [--prefix P]`: the windows the 0.1.39 organization pass added or changed, from generated fixtures only
/// (nothing of the owner's is read): the Keyboard Shortcuts window (empty search, a search with results, a search with none), the failed-open card
/// for each kind of failure, Continue Watching with a file that went missing, and What's New at the top and scrolled.
extension DebugCommands {
    static func captureOrganization(into dir: URL, file: URL?, prefix: String) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func out(_ name: String) -> URL { dir.appendingPathComponent("\(prefix)-\(name).png") }
        let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-organization-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(work)

        // The player window first: the shortcut list is read from the live menu bar, which needs the app's windows up.
        let controller = WindowManager.shared.newWindow()
        controller.window?.setContentSize(NSSize(width: 960, height: 640))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .seconds(1.0))

        // Keyboard Shortcuts: empty search, results, none.
        for (name, query) in [("shortcuts-empty-search", ""), ("shortcuts-search-results", "bookmark"), ("shortcuts-search-keys", "cmd ⌥"), ("shortcuts-search-none", "zzzq")] {
            DebugWatchdog.note("keyboard shortcuts: \(name)")
            KeyboardShortcutsWindow.show(initialQuery: query)
            try? await Task.sleep(for: .seconds(1.0))
            if name == "shortcuts-empty-search" { for row in ShortcutCatalog.liveRows() { print("  row | \(row.group) | \(row.action) | \(row.dump)") } }
            print("\(name): window \(KeyboardShortcutsWindow.current?.frame.size.debugDescription ?? "none"), \(ShortcutCatalog.liveRows().count) rows")
            await capture(KeyboardShortcutsWindow.current, to: out(name))
            KeyboardShortcutsWindow.close()
            try? await Task.sleep(for: .seconds(0.4))
        }

        // The failed-open card: a file that is not there, one that is not media, one that cannot be read, a server that refuses, a subtitle opened as a video.
        let notMedia = work.appendingPathComponent("not-a-video.mkv")
        try? Data("this is plain text, not a video".utf8).write(to: notMedia)
        let unreadable = work.appendingPathComponent("no-permission.mkv")
        try? Data("x".utf8).write(to: unreadable)
        chmod(unreadable.path, 0)
        let subtitleFile = work.appendingPathComponent("just-subtitles.mkv")
        try? "1\n00:00:01,000 --> 00:00:02,000\nHello\n".write(to: subtitleFile, atomically: true, encoding: .utf8)
        let cases: [(String, URL)] = [
            ("failed-missing", work.appendingPathComponent("moved-away.mkv")),
            ("failed-not-media", notMedia),
            ("failed-no-permission", unreadable),
            ("failed-server", URL(string: "http://127.0.0.1:9/never.mkv")!),
            ("failed-subtitle-as-video", subtitleFile),
        ]
        for (name, url) in cases {
            DebugWatchdog.note("failed-open card: \(name)")
            controller.model.open(url, autoplay: true)
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(250))
                if case .failed = controller.model.status { break }
            }
            try? await Task.sleep(for: .seconds(0.6))
            var shown = "\(controller.model.status)"
            if case .failed(let message) = controller.model.status { shown = FailureWording.plain(for: message, fileExists: !url.isFileURL || FileManager.default.fileExists(atPath: url.path), isRemote: !url.isFileURL) + " | raw: " + message }
            print("\(name): url=\(controller.model.url?.lastPathComponent ?? "-") \(shown)")
            await capture(controller.window, to: out(name))
        }
        controller.window?.close()

        // Continue Watching and the recent list with a file that went missing: three made-up clips with resume points, one deleted afterwards.
        DebugWatchdog.note("continue watching with a missing file")
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        if FileManager.default.isExecutableFile(atPath: ffmpeg) {
            let prefs = Preferences.shared
            prefs.resumePlayback = true
            prefs.showContinueWatching = true
            var made: [URL] = []
            for (name, generator) in [("Harbor Lights S01E04", "testsrc2"), ("Desert Crossing (2019)", "smptebars"), ("Night Shift – Pilot", "rgbtestsrc")] {
                let url = work.appendingPathComponent("\(name).mkv")
                let process = Process()
                process.executableURL = URL(fileURLWithPath: ffmpeg)
                process.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "\(generator)=size=320x180:rate=2", "-t", "2400", "-an", "-c:v", "libx264", "-preset", "ultrafast", "-crf", "34", "-g", "10", url.path]
                try? process.run(); process.waitUntilExit()
                if process.terminationStatus == 0 { made.append(url) }
            }
            for (i, url) in made.enumerated() {
                prefs.savePosition(2400 * (0.3 + 0.2 * Double(i)), for: url, duration: 2400)
                RecentFiles.shared.note(url)
            }
            if let gone = made.dropFirst().first { try? FileManager.default.removeItem(at: gone) }
            let welcome = WindowManager.shared.newWindow()
            welcome.window?.setContentSize(NSSize(width: 960, height: 640))
            welcome.window?.center()
            welcome.window?.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .seconds(5))
            await capture(welcome.window, to: out("welcome-missing-file"))
            welcome.window?.close()
        } else {
            print("continue watching: ffmpeg not found, nothing captured")
        }

        // Reel Help.
        DebugWatchdog.note("reel help")
        ReelHelpWindow.show()
        try? await Task.sleep(for: .seconds(1.0))
        await capture(ReelHelpWindow.current, to: out("reel-help"))
        ReelHelpWindow.close()

        // What's New at the top and scrolled.
        DebugWatchdog.note("whats new")
        let news = NSHostingController(rootView: WhatsNewView(entries: Changelog.load()))
        let newsWindow = NSWindow(contentViewController: news)
        newsWindow.title = "What's New in Reel"
        newsWindow.appearance = NSAppearance(named: .darkAqua)
        newsWindow.center()
        newsWindow.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .seconds(1.0))
        await capture(newsWindow, to: out("whats-new-top"))
        func scrollView(in view: NSView?) -> NSScrollView? {
            guard let view else { return nil }
            if let found = view as? NSScrollView { return found }
            for sub in view.subviews { if let found = scrollView(in: sub) { return found } }
            return nil
        }
        if let scroll = scrollView(in: newsWindow.contentView), let document = scroll.documentView {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(document.frame.height * 0.5, 4000)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        try? await Task.sleep(for: .seconds(0.8))
        await capture(newsWindow, to: out("whats-new-scrolled"))
        newsWindow.close()
    }
}

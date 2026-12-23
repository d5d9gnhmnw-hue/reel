import AppKit
import SwiftUI

/// `Reel --settings-window DIR [--look light|dark]` opens the real Settings window the way the menu does (Reel ▸ Settings…), prints what kind of window macOS made of it, and saves
/// one picture per pane. The other captures host `SettingsView` in a window of their own, which cannot show what the system does to the real one.
enum SettingsWindowReport {
    @MainActor
    static func run(into dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--look"), i + 1 < args.count { NSApp.appearance = NSAppearance(named: args[i + 1] == "dark" ? .darkAqua : .aqua) }
        Task { @MainActor in
            for _ in 0..<50 where settingsItem == nil { try? await Task.sleep(for: .milliseconds(100)) }
            guard let item = settingsItem, let menu = item.menu else { print("settings-window: no Settings item in the menu"); exit(1) }
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            NSApp.activate()
            menu.performActionForItem(at: menu.index(of: item))
            var window: NSWindow?
            for _ in 0..<50 where window == nil {
                try? await Task.sleep(for: .milliseconds(100))
                window = NSApp.windows.first { !before.contains(ObjectIdentifier($0)) && $0.isVisible && $0.frame.width > 300 }
            }
            guard let window else { print("settings-window: no window opened"); exit(1) }
            try? await Task.sleep(for: .seconds(1))
            print("title=\(window.title) subtitle=\(window.subtitle) titleVisibility=\(window.titleVisibility.rawValue) toolbarStyle=\(window.toolbarStyle.rawValue) frame=\(window.frame.size) content=\(window.contentLayoutRect)")
            print("style=\(window.styleMask.rawValue) fullSize=\(window.styleMask.contains(.fullSizeContentView)) resizable=\(window.styleMask.contains(.resizable)) hasToolbar=\(window.toolbar != nil) titlebar=\(window.frame.height - window.contentLayoutRect.height) toolbar items=\(window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? [])")
            guard let table = firstTable(in: window.contentView?.superview ?? window.contentView) else {
                print("no sidebar table"); await DebugCommands.capture(window, to: dir.appendingPathComponent("settings.png")); exit(0)
            }
            print("sidebar frame in window=\(table.enclosingScrollView.map { $0.convert($0.bounds, to: nil) } ?? .zero) rows=\(table.numberOfRows) row height=\(table.rect(ofRow: 1).height)")
            var shot = 0
            var lastTitle = ""
            for row in 0..<table.numberOfRows where !(table.delegate?.tableView?(table, isGroupRow: row) ?? false) && table.rect(ofRow: row).height >= table.rect(ofRow: 1).height {
                table.selectRowIndexes([row], byExtendingSelection: false)
                try? await Task.sleep(for: .milliseconds(600))
                if window.title == lastTitle { continue }   // a heading: the pane did not change
                lastTitle = window.title
                shot += 1
                print("row \(row): title=\(window.title) frame=\(window.frame.size)")
                await DebugCommands.capture(window, to: dir.appendingPathComponent(String(format: "%02d.png", shot)))
            }
            exit(0)
        }
    }

    @MainActor private static var settingsItem: NSMenuItem? { NSApp.mainMenu?.items.first?.submenu?.items.first { $0.title.hasPrefix("Settings") } }

    @MainActor private static func firstTable(in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        if let table = view as? NSTableView { return table }
        for child in view.subviews { if let found = firstTable(in: child) { return found } }
        return nil
    }
}

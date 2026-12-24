import AppKit
import SwiftUI

/// The "What's New in Reel" list: versions newest first, each with its plain-language lines.
struct WhatsNewView: View {
    let entries: [ChangelogEntry]
    var onDone: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            Text("What's New in Reel").foregroundStyle(.hdrPrimary)
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 22)
                .padding(.bottom, 12)
            Divider().hdrControl()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        if entries.isEmpty {
                            Text("No version notes are available.").foregroundStyle(.hdrSecondary)
                        }
                        ForEach(entries) { entry in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text("Version \(entry.version)").foregroundStyle(.hdrPrimary).font(.headline).accessibilityAddTraits(.isHeader)
                                    if !entry.date.isEmpty { Text(entry.date).font(.subheadline).foregroundStyle(.hdrSecondary) }
                                }
                                .accessibilityElement(children: .combine)
                                ForEach(Array(entry.sections.enumerated()), id: \.offset) { _, section in
                                    if let heading = section.kind.heading {
                                        Text(heading)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.hdrSecondary)
                                            .padding(.top, 4)
                                            .accessibilityAddTraits(.isHeader)
                                    }
                                    ForEach(Array(section.lines.enumerated()), id: \.offset) { _, line in
                                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                                            Text("•").foregroundStyle(.hdrSecondary).accessibilityHidden(true)
                                            Text(line).foregroundStyle(.hdrPrimary).fixedSize(horizontal: false, vertical: true)
                                        }
                                        .accessibilityElement(children: .combine)
                                    }
                                }
                            }
                            .id(entry.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
                }
                // Always opens at the newest version, whatever the scroll position of an earlier visit was.
                .onAppear { if let first = entries.first { proxy.scrollTo(first.id, anchor: .top) } }
            }
            .accessibilityLabel("Version notes")
            Divider().hdrControl()
            HStack {
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
                    .frame(width: 80)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
        .frame(width: 460, height: 440)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
    }
}

/// Owns the single What's New window and the "open once after an update" rule.
@MainActor
enum WhatsNewWindow {
    private static var window: NSWindow?
    private static let lastSeenKey = "lastSeenVersion"

    static func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 440),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "What's New in Reel"
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentViewController = NSHostingController(rootView: WhatsNewView(entries: Changelog.load()) {
            window?.close()
        }.reelHDREnvironment())
        panel.center()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated { window = nil }
        }
        window = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Opens the list once after the version changes; never on the very first launch.
    static func showIfUpdated() {
        let current = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
        guard !current.isEmpty else { return }
        let defaults = UserDefaults.standard
        let last = defaults.string(forKey: lastSeenKey)
        defaults.set(current, forKey: lastSeenKey)
        guard let last, last != current else { return }
        show()
    }
}

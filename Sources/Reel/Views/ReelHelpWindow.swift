import AppKit
import SwiftUI

/// One thing Reel can do: in plain words, and the command that does it as the menu bar has it ("File ▸ Open…"; a command whose title changes
/// goes by its stable name, see `MenuTitles`).
struct ReelHelpLine: Identifiable, Equatable {
    let text: String
    let command: String
    var id: String { command }
}

struct ReelHelpTopic: Identifiable, Equatable {
    let title: String
    let lines: [ReelHelpLine]
    /// One sentence about something that is not a command of Reel's.
    var note: String? = nil
    var id: String { title }

    /// The short version of docs/FEATURES.md. A test checks every command against the real menu bar.
    static var all: [ReelHelpTopic] { PlexFeature.isShown ? [usual[0], server] + usual.dropFirst() : usual }

    static let server = ReelHelpTopic(title: PlexFeature.name, lines: [
        ReelHelpLine(text: "The films and shows of your own \(PlexFeature.service) media server, or of a friend's; you sign in once, in your web browser", command: "Window ▸ \(PlexFeature.name)"),
        ReelHelpLine(text: "A quick look at what is selected; Space does it too, and the arrow keys go on to the next one", command: "\(PlexFeature.shortName) ▸ Look"),
        ReelHelpLine(text: "Sort the posters, change their size, or show only what you have not watched", command: "\(PlexFeature.shortName) ▸ Arrange"),
        ReelHelpLine(text: "The server does not answer, or a film does not play: test the connection (in the menu once you have signed in)", command: "Help ▸ Check This Server…"),
    ])

    private static let usual: [ReelHelpTopic] = [
        ReelHelpTopic(title: "Open", lines: [
            ReelHelpLine(text: "Films, music, playlists, disc images and whole folders, such as a season; you can also drop them on the window", command: "File ▸ Open…"),
            ReelHelpLine(text: "A web address, a live stream or internet radio", command: "File ▸ Open URL…"),
            ReelHelpLine(text: "A DVD, Blu-ray, Audio CD or Video CD without copy protection", command: "File ▸ Open Disc…"),
            ReelHelpLine(text: "Media servers, shared folders and cameras on your network", command: "File ▸ Open Other ▸ Browse Network…"),
            ReelHelpLine(text: "Your own folders of films, with what is watched and what is new; also on the welcome window", command: "Window ▸ Library"),
        ], note: "To make Reel the player for a kind of file, select such a file in Finder, choose File ▸ Get Info, pick Reel under Open with, and press Change All."),
        ReelHelpTopic(title: "Watch", lines: [
            ReelHelpLine(text: "Play and pause", command: "Playback ▸ Play or Pause"),
            ReelHelpLine(text: "Jump ahead; scrolling sideways with two fingers does it too", command: "Playback ▸ Skip Forward"),
            ReelHelpLine(text: "Go to an exact time", command: "Playback ▸ Go to Time…"),
            ReelHelpLine(text: "Fill the whole screen; a double-click on the picture does it too", command: "View ▸ Enter or Exit Full Screen"),
            ReelHelpLine(text: "Fill the window without black bars", command: "View ▸ Fill Window"),
            ReelHelpLine(text: "See and sort what plays next", command: "View ▸ Show or Hide Playlist"),
            ReelHelpLine(text: "A small picture that stays in front of other windows", command: "View ▸ Mini Video Player"),
            ReelHelpLine(text: "A film pauses when the Mac sleeps or headphones disconnect, and keeps its place when renamed or moved. It can also pause when the screen locks (Window and Controls, off at first)", command: "Reel ▸ Settings…"),
        ]),
        ReelHelpTopic(title: "Subtitles and Sound", lines: [
            ReelHelpLine(text: "Switch to the next subtitles, or turn them off", command: "Subtitles ▸ Next Subtitle Track"),
            ReelHelpLine(text: "Add a subtitle file", command: "Subtitles ▸ Load Subtitle File…"),
            ReelHelpLine(text: "Subtitles come too early: show them later", command: "Subtitles ▸ Subtitles Later"),
            ReelHelpLine(text: "Subtitles too small to read from the sofa", command: "Subtitles ▸ Larger"),
            ReelHelpLine(text: "Make subtitles from the speech, on this Mac", command: "Subtitles ▸ Generate Subtitles…"),
            ReelHelpLine(text: "Switch to another language", command: "Audio ▸ Next Audio Track"),
            ReelHelpLine(text: "Loud scenes quieter and quiet ones louder, for late evenings", command: "Audio ▸ Night Mode"),
        ]),
        ReelHelpTopic(title: "Save and Send", lines: [
            ReelHelpLine(text: "Make a file that other devices play", command: "File ▸ Convert…"),
            ReelHelpLine(text: "Save only a part of a video", command: "File ▸ Export ▸ Export Clip…"),
            ReelHelpLine(text: "Save the picture you see", command: "File ▸ Save Current Frame As…"),
            ReelHelpLine(text: "Record what is playing", command: "Playback ▸ Recording ▸ Start or Stop Recording"),
            ReelHelpLine(text: "Watch on a Chromecast", command: "Playback ▸ Cast to Chromecast…"),
            ReelHelpLine(text: "Watch on another TV or in a browser at home", command: "Playback ▸ Stream to Network…"),
        ]),
        ReelHelpTopic(title: "When Something Is Wrong", lines: [
            ReelHelpLine(text: "What Reel does with this video: decoder, lost pictures, HDR", command: "View ▸ Show or Hide Playback Statistics"),
            ReelHelpLine(text: "What is in the file", command: "File ▸ Media Info"),
            ReelHelpLine(text: "Facts about this Mac and Reel to send to whoever helps you, without file names", command: "Help ▸ Copy Diagnostic Report"),
        ]),
    ]
}

/// Help ▸ Reel Help: the main things Reel does, where they are in the menus, and the keys they have now. Nothing is looked up online.
struct ReelHelpView: View {
    /// The keys of a command as the menu bar has them now (they can be changed), by command.
    let keys: [String: [String]]
    var onShortcuts: () -> Void = {}
    var onDone: () -> Void = {}

    static let size = CGSize(width: 620, height: 640)

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Reel plays almost every video and music file. These are the main things it does and where to find them. Most commands need an open video.")
                        .foregroundStyle(.hdrSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(ReelHelpTopic.all) { topic in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(topic.title).font(.headline).foregroundStyle(.hdrPrimary).accessibilityAddTraits(.isHeader)
                            ForEach(topic.lines) { line in row(line) }
                            if let note = topic.note { Text(note).font(.callout).foregroundStyle(.hdrSecondary).fixedSize(horizontal: false, vertical: true) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            HDRDivider()
            HStack {
                Button("Keyboard Shortcuts", action: onShortcuts).frame(width: 150)
                Spacer()
                Button("Done", action: onDone).keyboardShortcut(.defaultAction).frame(width: 80)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
        .reelA11yEnvironment()
        .reelHDREnvironment()
        .onExitCommand(perform: onDone)
    }

    private func row(_ line: ReelHelpLine) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(line.text).foregroundStyle(.hdrPrimary).fixedSize(horizontal: false, vertical: true)
                Text(line.command).font(.callout).foregroundStyle(.hdrSecondary)
            }
            Spacer(minLength: 12)
            HStack(spacing: 4) {
                ForEach(Array((keys[line.command] ?? []).enumerated()), id: \.offset) { _, cap in KeyCap(text: cap) }
            }
        }
    }
}

/// Owns the one Reel Help window. Opening it again brings the same window forward.
@MainActor
enum ReelHelpWindow {
    private static var window: NSWindow?
    private static var controller: NSHostingController<ReelHelpView>?
    /// The window itself (captures and tests).
    static var current: NSWindow? { window }

    static func keys(in rows: [ShortcutRow]) -> [String: [String]] {
        Dictionary(rows.filter { $0.kind == .menu }.map { ($0.commandID, $0.caps) }, uniquingKeysWith: { first, _ in first })
    }

    static func show() {
        let view = ReelHelpView(keys: keys(in: ShortcutCatalog.liveRows()), onShortcuts: { KeyboardShortcutsWindow.show() }, onDone: { window?.close() })
        if let window, let controller {
            controller.rootView = view   // the keys may have been changed since
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = []
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: ReelHelpView.size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Reel Help"
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentViewController = hosting
        panel.setContentSize(ReelHelpView.size)
        panel.center()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            MainActor.assumeIsolated { window = nil; controller = nil }
        }
        window = panel
        controller = hosting
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    static func close() { window?.close() }
}

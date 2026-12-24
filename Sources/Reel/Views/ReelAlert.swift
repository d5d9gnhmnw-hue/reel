import AppKit
import SwiftUI

/// Reel's own question or message. `NSAlert` is drawn by macOS at SDR white, whatever is put into it, so everything Reel asks or says in a window of its own
/// goes through this: the same names, the same look (picture of the app, title, text, buttons) and the same answers as `NSAlert`, with Interface HDR.
///
/// As a sheet (`beginSheetModal`) or on its own (`runModal`). Return presses the first button, unless it destroys something, and Escape the one named Cancel,
/// or the only one.
@MainActor
@Observable
final class ReelAlert {
    @MainActor
    @Observable
    final class Choice: Identifiable {
        let title: String
        let response: NSApplication.ModalResponse
        var isEnabled = true
        @ObservationIgnored var hasDestructiveAction = false

        fileprivate init(_ title: String, _ response: NSApplication.ModalResponse) { self.title = title; self.response = response }
    }

    @ObservationIgnored var messageText = ""
    @ObservationIgnored var informativeText = ""
    /// Reel's own fields, between the text and the buttons, `width` points wide.
    @ObservationIgnored var accessory: AnyView?
    @ObservationIgnored var width: CGFloat = 300
    @ObservationIgnored private(set) var buttons: [Choice] = []
    @ObservationIgnored private weak var panel: NSPanel?
    @ObservationIgnored private var isOver = false

    init() {}

    /// A message with one button. It starts from the run loop, not from inside the task or the main queue's block that may have led here: films and everything
    /// else that works through the main queue go on while it waits for OK.
    static func tell(_ title: String, _ text: String) {
        let alert = ReelAlert()
        alert.messageText = title
        alert.informativeText = text
        RunLoop.main.perform { MainActor.assumeIsolated { _ = alert.runModal() } }
    }

    /// What went wrong, in the system's words.
    static func tell(_ error: Error) { tell(error.localizedDescription, (error as NSError).localizedRecoverySuggestion ?? "") }

    @discardableResult
    func addButton(withTitle title: String) -> Choice {
        let choice = Choice(title, NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + buttons.count))
        buttons.append(choice)
        return choice
    }

    var defaultButton: Choice? { buttons.first.flatMap { $0.hasDestructiveAction ? nil : $0 } }
    var cancelButton: Choice? { buttons.count == 1 ? buttons.first : buttons.first { $0.title == "Cancel" } }

    /// In a window of its own; nothing else in Reel takes clicks until it is answered.
    func runModal() -> NSApplication.ModalResponse {
        let panel = makePanel()
        panel.level = .modalPanel
        // (`center()` goes by the panel's own display, and a new panel is on the first one, not where the person works.)
        if let visible = NSScreen.main?.visibleFrame { panel.setFrameOrigin(Self.place(panel.frame.size, in: visible)) } else { panel.center() }
        let response = NSApp.runModal(for: panel)
        panel.close()
        return response
    }

    /// In the middle and a little above it, as the system places its own; the top never leaves the display.
    nonisolated static func place(_ size: CGSize, in visible: CGRect) -> CGPoint {
        CGPoint(x: (visible.midX - size.width / 2).rounded(), y: min(visible.minY + ((visible.height - size.height) * 2 / 3).rounded(), visible.maxY - size.height))
    }

    func beginSheetModal(for window: NSWindow, completionHandler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        let panel = makePanel()
        window.beginSheet(panel) { response in
            panel.close()
            completionHandler?(response)
        }
    }

    /// Answers with `choice`, once.
    func press(_ choice: Choice?) {
        guard let choice, choice.isEnabled, !isOver, let panel else { return }
        if let parent = panel.sheetParent {
            isOver = true
            parent.endSheet(panel, returnCode: choice.response)
        } else if NSApp.modalWindow === panel {
            isOver = true
            NSApp.stopModal(withCode: choice.response)
            // The modal loop looks only after an event, and a press need not come from one.
            if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) { NSApp.postEvent(wake, atStart: false) }
        }
    }

    /// Where the dialog is now (nil before and after).
    var window: NSWindow? { panel }

    private func makePanel() -> NSPanel {
        if buttons.isEmpty { addButton(withTitle: "OK") }
        isOver = false
        let panel = ReelAlertPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        panel.alert = self
        panel.title = "Message"   // for the reports; never what it says, which can hold a name
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        let content = NSHostingController(rootView: ReelAlertView(alert: self).reelA11yEnvironment().reelHDREnvironment())
        content.sizingOptions = []
        content.safeAreaRegions = []
        panel.contentViewController = content
        panel.setContentSize(content.sizeThatFits(in: CGSize(width: width + 2 * ReelAlertView.margin, height: 4000)))
        self.panel = panel
        return panel
    }
}

/// Escape and ⌘. answer with Cancel, or close a message that has one button.
private final class ReelAlertPanel: NSPanel {
    weak var alert: ReelAlert?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { alert?.press(alert?.cancelButton) }
}

private struct ReelAlertView: View {
    let alert: ReelAlert

    static let margin: CGFloat = 20

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)
            Text(alert.messageText)
                .font(.headline)
                .foregroundStyle(.hdrPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
                .accessibilityAddTraits(.isHeader)
            if !alert.informativeText.isEmpty {
                Text(alert.informativeText)
                    .foregroundStyle(.hdrPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
            if let accessory = alert.accessory { accessory.padding(.top, 14) }
            Group {
                if alert.buttons.count == 2 {
                    HStack(spacing: 8) { ForEach(alert.buttons.reversed()) { button($0) } }
                } else {
                    VStack(spacing: 8) { ForEach(alert.buttons) { button($0) } }
                }
            }
            .controlSize(.large)
            .padding(.top, 18)
        }
        .frame(width: alert.width, alignment: .leading)
        .padding(Self.margin)
    }

    private func button(_ choice: ReelAlert.Choice) -> some View {
        Button(role: choice.hasDestructiveAction ? .destructive : nil) { alert.press(choice) } label: { Text(choice.title).frame(maxWidth: .infinity) }
            .keyboardShortcut(choice === alert.defaultButton ? .defaultAction : choice === alert.cancelButton ? .cancelAction : nil)
            .disabled(!choice.isEnabled)
    }
}

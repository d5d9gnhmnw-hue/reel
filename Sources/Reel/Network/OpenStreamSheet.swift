import AppKit
import SwiftUI

/// File ▸ Open URL…: one sheet. A box for the address with the recent streams in its drop-down list, a pasted address
/// ready in the box, and one line under it that says at once whether Reel can play that kind of address.
@MainActor
enum OpenStreamSheet {
    static let size = CGSize(width: 400, height: 50)
    static let placeholder = "https://…   rtsp://…   udp://@239.1.1.1:5004   ftp://…"

    /// What the hint line says for the text in the box.
    static func hint(for text: String) -> (message: String, canOpen: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("Paste or type an address.", false) }
        guard let url = NetworkSource.parse(trimmed) else { return ("This is not a web or stream address yet.", false) }
        if !StreamHistory.isComplete(trimmed) { return ("Fill in the hidden part of the address.", false) }
        switch NetworkSource.decision(for: url) {
        case .allowed(let entry):
            if StreamResolver.needsResolving(url) { return ("\(entry.label). The playlist is read and its first stream plays.", true) }
            return ("\(entry.label).", true)
        case .unavailable(let why): return (why.prefix(1).uppercased() + why.dropFirst() + ".", false)
        case .refused(let why): return (why + ".", false)
        }
    }

    /// What is typed, and what follows from it for the line under the box and the two buttons.
    @MainActor
    @Observable
    final class Entry {
        var text: String { didSet { if text != oldValue { refresh() } } }
        private(set) var hint = ""
        private(set) var isWarning = false
        @ObservationIgnored let recent: [String]
        @ObservationIgnored fileprivate let history: StreamHistory
        @ObservationIgnored fileprivate weak var alert: ReelAlert?
        @ObservationIgnored fileprivate weak var box: NSComboBox?
        /// The entry whose hidden part was asked for and did not come.
        @ObservationIgnored fileprivate var missing: String?
        @ObservationIgnored fileprivate var isOver = false

        fileprivate init(_ pasted: String?, history: StreamHistory) {
            self.history = history
            recent = history.entries
            text = OpenStreamSheet.address(in: pasted) ?? ""
        }

        /// What the line under the box and the buttons go by. The Keychain is not asked for this: what is hidden in an entry of the list is kept
        /// for it, so such an entry counts as complete. It is read when the address is opened.
        fileprivate var judged: String {
            let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let known = history.remembered(typed) { return known }
            return typed != missing && recent.contains(typed) ? typed.replacingOccurrences(of: "=hidden", with: "=kept") : typed
        }

        /// The text of the clipboard, there later than the sheet: it goes into the box only if nothing is in it yet.
        fileprivate func paste(_ clipboard: String?) {
            guard !isOver, text.isEmpty, box?.stringValue.isEmpty ?? true, let address = OpenStreamSheet.address(in: clipboard) else { return }
            box?.stringValue = address
            if box?.currentEditor() != nil { box?.selectText(nil) }
            text = address
        }

        fileprivate func refresh() {
            let result = OpenStreamSheet.hint(for: judged)
            hint = result.message
            isWarning = !result.canOpen && !text.isEmpty
            for button in alert?.buttons ?? [] where button.title != "Cancel" { button.isEnabled = result.canOpen }
        }

        func submit() { alert?.press(alert?.defaultButton) }
        func cancel() { alert?.press(alert?.cancelButton) }
    }

    /// The question, ready to be shown.
    static func makeAlert(pasteboardText: String?, history: StreamHistory = .shared, missing: String? = nil) -> (alert: ReelAlert, entry: Entry) {
        let alert = ReelAlert()
        alert.messageText = "Open Network Stream"
        alert.informativeText = "Web video and audio, HLS, internet radio, RTSP cameras, FTP, multicast and playlists of stations."
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Record in Background")
        alert.addButton(withTitle: "Cancel")
        let entry = Entry(pasteboardText, history: history)
        entry.missing = missing
        entry.alert = alert
        entry.refresh()
        alert.width = size.width
        alert.accessory = AnyView(OpenStreamFields(entry: entry))
        return (alert, entry)
    }

    private static weak var open: ReelAlert?

    /// The clipboard's text as the box takes it: only when it is an address.
    static func address(in pasted: String?) -> String? {
        pasted.flatMap { NetworkSource.looksLikeStream($0) ? $0.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
    }

    /// Asks for an address, as a sheet of the player window in front, or in a window of its own when none is. `then` gets the address and whether it is to be
    /// recorded in the background instead of played; it is not called on Cancel. `clipboard` is asked in the background, the sheet waits 0.05 s for it at most.
    static func ask(pasteboardText: String? = nil, clipboard: (@Sendable () -> String?)? = nil, history: StreamHistory = .shared, missing: String? = nil, model: PlayerModel?,
                    then: @escaping (_ choice: (url: URL, record: Bool)) -> Void) {
        if let window = open?.window, window.isVisible { window.makeKeyAndOrderFront(nil); return }
        // A clipboard that answers at once is in the box from the start. The short wait is also what keeps this thread away from the clipboard while its list of
        // types is read: AppKit crashes when two threads do that at the same moment.
        let reading = clipboard.map { ClipboardText($0) }, quick = reading?.now(within: 0.05)
        let (alert, entry) = makeAlert(pasteboardText: pasteboardText ?? quick ?? nil, history: history, missing: missing)
        open = alert
        model?.isPresentingSheet = true
        if quick == nil { reading?.then { [weak entry] in entry?.paste($0) } }
        let finish: (NSApplication.ModalResponse) -> Void = { [weak model] response in
            model?.isPresentingSheet = false
            entry.isOver = true
            guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn, hint(for: entry.judged).canOpen else { return }
            let typed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines), record = response == .alertSecondButtonReturn
            if let full = history.remembered(typed) {
                if let url = NetworkSource.parse(full), hint(for: full).canOpen { then((url, record)) }
                return
            }
            // The hidden part has to come from the Keychain first. What is asked for meanwhile wins over this address.
            let ticket = record ? nil : model?.presentRequest()
            Task { @MainActor [weak model] in
                let full = await history.reading(typed)
                if let ticket { guard let model, model.isUnchanged(since: ticket) else { return } }
                if let url = NetworkSource.parse(full), hint(for: full).canOpen { then((url, record)); return }
                // Nothing is kept for it, or the answer was no: the sheet again, which now says that the hidden part is to be filled in.
                // From the run loop: in a window of its own it would hold the main queue from inside this task.
                RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { ask(pasteboardText: typed, history: history, missing: typed, model: model, then: then) } }
            }
        }
        if let window = host(for: model) { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    /// The window the sheet belongs on: the player's, when that is the one in use, is free, and is not the Mini Video Player in its corner.
    static func host(for model: PlayerModel?) -> NSWindow? {
        guard let controller = model?.windowController, let window = controller.window, window.isVisible, !window.isMiniaturized, window.attachedSheet == nil, !controller.isMini,
              NSApp.keyWindow == nil || NSApp.keyWindow === window else { return nil }
        return window
    }
}

private struct OpenStreamFields: View {
    let entry: OpenStreamSheet.Entry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            StreamAddressBox(entry: entry)
                .hdrControl()
                .frame(height: 26)
            // One line, always there: nothing moves while the address is typed.
            Text(entry.hint)
                .font(.system(size: 11))
                .foregroundStyle(entry.isWarning ? .hdr(Color(nsColor: .systemOrange)) : .hdrSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(height: 18)
        }
        .frame(width: OpenStreamSheet.size.width, height: OpenStreamSheet.size.height, alignment: .topLeading)
    }
}

/// The system's box with a drop-down list, which SwiftUI does not have.
private struct StreamAddressBox: NSViewRepresentable {
    let entry: OpenStreamSheet.Entry

    /// Has the cursor from the start.
    final class Box: NSComboBox {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.initialFirstResponder = self
            window?.makeFirstResponder(self)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSComboBoxDelegate {
        let entry: OpenStreamSheet.Entry
        private var isListOpen = false
        init(_ entry: OpenStreamSheet.Entry) { self.entry = entry }

        func comboBoxWillPopUp(_ notification: Notification) { isListOpen = true }
        func comboBoxWillDismiss(_ notification: Notification) { isListOpen = false }

        func controlTextDidChange(_ obj: Notification) { if let box = obj.object as? NSComboBox { entry.text = box.stringValue } }

        func comboBoxSelectionDidChange(_ notification: Notification) {
            guard let box = notification.object as? NSComboBox else { return }
            // The selection is not in `stringValue` yet when this comes. In every mode: in a window of its own the dialog is modal.
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                MainActor.assumeIsolated {
                    guard box.indexOfSelectedItem >= 0, let item = box.objectValueOfSelectedItem as? String else { return }
                    box.stringValue = item
                    self?.entry.text = item
                }
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !isListOpen else { return false }   // the open list has these keys
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): entry.submit(); return true
            case #selector(NSResponder.cancelOperation(_:)): entry.cancel(); return true
            default: return false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(entry) }

    func makeNSView(context: Context) -> Box {
        let box = Box()
        box.placeholderString = OpenStreamSheet.placeholder
        box.completes = false
        box.numberOfVisibleItems = 12
        box.addItems(withObjectValues: entry.recent)
        box.stringValue = entry.text
        box.delegate = context.coordinator
        entry.box = box
        box.setAccessibilityLabel("Stream address")
        box.setContentHuggingPriority(.defaultLow, for: .horizontal)
        box.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return box
    }

    func updateNSView(_ box: Box, context: Context) {}
}

@MainActor
extension PlayerModel {
    /// What arrives from outside (a link, a script, a drop, the command line): a station playlist is read first, anything else opens as it is.
    func openAddress(_ url: URL, autoplay: Bool = true) {
        if !url.isFileURL, StreamResolver.needsResolving(url) { openNetworkStream(url) } else { open(url, autoplay: autoplay) }
    }

    /// Opens an address from the Open URL sheet, the browser or a feed: logins move to the vault, the address goes into
    /// the stream history, a station playlist is resolved to its first stream. `fromLink`: what the playlist names has to pass the rules for links too.
    func openNetworkStream(_ requested: URL, fromLink: Bool = false) {
        let url = NetworkLogin.adopt(requested)
        StreamHistory.shared.note(url)
        let ticket = newOpenRequest()
        guard StreamResolver.needsResolving(url) else { open(url); return }
        flash(symbol: "dot.radiowaves.left.and.right", text: "Reading the station playlist…", duration: 10)
        Task { [weak self] in
            let answer: Result<URL, Error>
            do { answer = .success(try await StreamResolver.resolve(url)) } catch { answer = .failure(error) }
            guard let self else { return }
            // The answer is there (used or dropped): its message goes. A newer request has its own.
            if ticket.request == self.networkPlayback.openRequest { self.clearFlash(symbol: "dot.radiowaves.left.and.right") }
            guard self.claimOpenRequest(ticket) else { return }   // something else was opened meanwhile
            switch answer {
            case .success(let stream):
                if fromLink, case .failure(let refusal) = OpenRequest.stream(stream, policy: .link) { self.stationFailed(url, refusal.reason, fromLink: true) } else { self.open(stream) }
            case .failure(let error): self.stationFailed(url, error.localizedDescription, fromLink: fromLink)
            }
        }
    }

    /// The playlist of the station at `address` could not be read, or names what a link may not open. Trying again keeps the rules for links.
    private func stationFailed(_ address: URL, _ why: String, fromLink: Bool) {
        switch status {
        case .ready, .loading:   // what plays there, or is being opened, goes on
            flash(symbol: "exclamationmark.triangle", text: "Can't play \(address.lastPathComponent). \(why)", duration: 4)
            return
        case .failed: close()   // the card that is there is about something else
        case .empty: break
        }
        failLoad(why, asked: FailedRequest(address: address) { $0.openNetworkStream(address, fromLink: fromLink) })
    }
}

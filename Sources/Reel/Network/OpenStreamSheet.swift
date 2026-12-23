import AppKit

/// File ▸ Open URL…: one sheet. A box for the address with the recent streams in its drop-down list, a pasted address
/// ready in the box, and one line under it that says at once whether Reel can play that kind of address.
@MainActor
final class OpenStreamSheet: NSObject, NSComboBoxDelegate, NSControlTextEditingDelegate {
    static let size = NSSize(width: 400, height: 52)
    static let placeholder = "https://…   rtsp://…   udp://@239.1.1.1:5004   ftp://…"

    private let combo = NSComboBox(frame: NSRect(x: 0, y: 28, width: 400, height: 24))
    private let hint = NSTextField(labelWithString: "")
    private var openButton: NSButton?
    private var recordButton: NSButton?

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

    /// Runs the sheet. Returns the address to open, or nil when canceled (or when Record in Background was chosen: use `runChoosing`).
    static func run(pasteboardText: String? = NSPasteboard.general.string(forType: .string), model: PlayerModel?) -> URL? {
        guard let choice = runChoosing(pasteboardText: pasteboardText, model: model), !choice.record else { return nil }
        return choice.url
    }

    /// The address and whether it is to be recorded in the background instead of played.
    static func runChoosing(pasteboardText: String? = NSPasteboard.general.string(forType: .string), model: PlayerModel?) -> (url: URL, record: Bool)? {
        let sheet = OpenStreamSheet()
        return sheet.present(pasteboardText: pasteboardText, model: model)
    }

    /// The alert, laid out and ready to run (captures show it without running it).
    func makeAlert(pasteboardText: String?) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Open Network Stream"
        alert.informativeText = "Web video and audio, HLS, internet radio, RTSP cameras, FTP, multicast and playlists of stations."
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        let record = alert.addButton(withTitle: "Record in Background")
        record.setAccessibilityLabel("Record this stream in the background without playing it")
        openButton = alert.buttons.first
        recordButton = record
        let view = NSView(frame: NSRect(origin: .zero, size: Self.size))
        combo.placeholderString = Self.placeholder
        combo.completes = false
        combo.numberOfVisibleItems = 12
        combo.addItems(withObjectValues: StreamHistory.shared.entries)
        combo.delegate = self
        combo.setAccessibilityLabel("Stream address")
        if let pasted = pasteboardText, NetworkSource.looksLikeStream(pasted) { combo.stringValue = pasted.trimmingCharacters(in: .whitespacesAndNewlines) }
        hint.frame = NSRect(x: 0, y: 4, width: 400, height: 18)
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        view.addSubview(combo)
        view.addSubview(hint)
        alert.accessoryView = view
        alert.window.initialFirstResponder = combo
        refresh()
        return alert
    }

    private func present(pasteboardText: String?, model: PlayerModel?) -> (url: URL, record: Bool)? {
        let alert = makeAlert(pasteboardText: pasteboardText)
        model?.isPresentingSheet = true
        let response = alert.runModal()
        model?.isPresentingSheet = false
        let typed = StreamHistory.shared.resolved(combo.stringValue)
        guard response == .alertFirstButtonReturn || response == .alertThirdButtonReturn, Self.hint(for: typed).canOpen, let url = NetworkSource.parse(typed) else { return nil }
        return (url, response == .alertThirdButtonReturn)
    }

    private func refresh() {
        let result = Self.hint(for: StreamHistory.shared.resolved(combo.stringValue))
        hint.stringValue = result.message
        hint.textColor = result.canOpen || combo.stringValue.isEmpty ? .secondaryLabelColor : .systemOrange
        openButton?.isEnabled = result.canOpen
        recordButton?.isEnabled = result.canOpen
    }

    func controlTextDidChange(_ obj: Notification) { refresh() }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        // The selection is not in `stringValue` yet when this fires.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.combo.indexOfSelectedItem >= 0, let item = self.combo.objectValueOfSelectedItem as? String else { return }
            self.combo.stringValue = item
            self.refresh()
        }
    }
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

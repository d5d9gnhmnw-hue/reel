import AppKit
import Foundation

/// File ▸ Open Other ▸ From Clipboard: what the text on the clipboard is, and whether Reel will open it. Only ever a path of an existing file or folder, or a
/// web or stream address that is on the network whitelist (the same one Open URL… uses). Nothing is run, nothing is looked up, and the text is
/// never passed to a shell.
enum ClipboardOpen {
    enum Result: Equatable {
        case file(URL)
        case stream(URL)
        case refused(String)
    }

    /// Schemes this command takes from the clipboard: web and RTSP addresses only (other protocols go through Open URL…, where the owner sees them).
    static let schemes: Set<String> = ["http", "https", "rtsp", "rtsps"]

    static func classify(_ text: String?, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Result {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return .refused("The clipboard has no text") }
        guard raw.count <= 4096, !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return .refused("The clipboard text is not an address or a file path") }
        if raw.contains("://") {
            guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else { return .refused("This is not a web address") }
            if scheme == "file" { return .refused("Reel opens files by their path, not as file:// addresses from the clipboard") }
            guard url.host?.isEmpty == false else { return .refused("This is not a web address") }
            guard schemes.contains(scheme) else { return .refused("That kind of address is opened with File ▸ Open URL…") }
            // The one rule for every text from outside (Shortcuts, AppleScript, Services, the clipboard): OpenRequest, which asks the network allow-list.
            switch OpenRequest.resolve(raw, policy: .automation, fileExists: fileExists) {
            case .success(let target): return .stream(target.url)
            case .failure(let refusal): return .refused(refusal.reason)
            }
        }
        var path = raw
        if (path.hasPrefix("\"") && path.hasSuffix("\"")) || (path.hasPrefix("'") && path.hasSuffix("'")), path.count >= 2 { path = String(path.dropFirst().dropLast()) }
        path = (path as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { return .refused("The clipboard text is not a full file path or a web address") }
        guard fileExists(path) else { return .refused("There is no file at that path") }
        // Same rule as an automation `open`: media, playlists and disc folders only, never a text file, a system file or a plain folder.
        switch OpenRequest.resolve(path, policy: .automation, fileExists: fileExists) {
        case .success(let target): return .file(target.url)
        case .failure(let refusal): return .refused(refusal.reason)
        }
    }

    /// What the menu item's tooltip and the statistics row say about the current clipboard (never the text itself: it may be private).
    static func summary(_ text: String?) -> String {
        switch classify(text) {
        case .file: "A file path is on the clipboard"
        case .stream: "A web address is on the clipboard"
        case .refused(let why): why
        }
    }
}

/// The text on the clipboard, asked for away from the main thread: whoever put it there may give it only now (an iPhone through Universal
/// Clipboard, a busy app), and macOS may ask the person first.
final class ClipboardText: @unchecked Sendable {
    static let general: @Sendable () -> String? = { NSPasteboard.general.string(forType: .string) }
    private static let queue = DispatchQueue(label: "reel.clipboard", qos: .userInitiated)
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var answer: String??
    private var waiting: (@MainActor (String?) -> Void)?

    init(_ read: @escaping @Sendable () -> String?) {
        Self.queue.async { [self] in
            let text = read()
            lock.lock(); answer = .some(text); let go = waiting; waiting = nil; lock.unlock()
            done.signal()
            if let go { Self.deliver(text, to: go) }
        }
    }

    /// The answer, if it is there within `limit` (it nearly always is); otherwise nil.
    func now(within limit: TimeInterval) -> String?? {
        _ = done.wait(timeout: .now() + limit)
        return lock.withLock { answer }
    }

    /// Calls `go` on the main thread once the answer is there.
    func then(_ go: @escaping @MainActor (String?) -> Void) {
        lock.lock()
        guard let text = answer else { waiting = go; lock.unlock(); return }
        lock.unlock()
        Self.deliver(text, to: go)
    }

    /// As a block of the run loop, in every mode: the sheet may be a window of its own, run from inside a task.
    private static func deliver(_ text: String?, to go: @escaping @MainActor (String?) -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated { go(text) } }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

@MainActor
extension WindowManager {
    /// From Clipboard: the text is read in the background. When it takes its time, what is opened or asked for meanwhile wins.
    func openFromClipboard(reading read: @escaping @Sendable () -> String? = ClipboardText.general) {
        clipboardRound += 1
        controllers.forEach { $0.model.clearFlash(symbol: "doc.on.clipboard") }   // the choice before this one is not waited for any more
        let pending = ClipboardText(read)
        if let text = pending.now(within: 0.05) { return openFromClipboard(text: text) }
        let round = clipboardRound, front = current
        let ticket = front?.presentRequest()
        front?.flash(symbol: "doc.on.clipboard", text: "Reading the clipboard…", duration: 60)
        pending.then { [weak self, weak front] text in
            guard let self, round == self.clipboardRound else { return }
            if let ticket {
                guard let front else { return }
                front.clearFlash(symbol: "doc.on.clipboard")
                guard front.isUnchanged(since: ticket), self.controllers.contains(where: { $0.model === front }) else { return }
            } else if self.current?.url != nil {
                return
            }
            self.openFromClipboard(text: text)
        }
    }

    /// Opens what `ClipboardOpen` accepts; says why in an alert-free way (the window's flash line) when it will not.
    func openFromClipboard(text: String?) {
        let path = text.flatMap { OpenRequest.path(in: $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \n"))) }
        guard let path else { return carryOut(ClipboardOpen.classify(text)) }
        let answer = DriveQuestions.ask(about: path) { () -> ClipboardOpen.Result in
            DriveQuestions.looking(at: URL(fileURLWithPath: path))
            return ClipboardOpen.classify(text)
        }
        if let kind = answer.now() { return carryOut(kind) }
        // A window that waits to open something is asked no second question: what it opens in the end would call this one off.
        let window = current.flatMap { $0.driveWait == nil && !$0.networkPlayback.isAwaitingList ? $0 : nil } ?? windowForOpening()
        whenAnswered(answer, showing: nil, in: window) { kind, _ in self.carryOut(kind) }
    }

    private func carryOut(_ kind: ClipboardOpen.Result) {
        switch kind {
        case .file(let url): open([url])
        case .stream(let url): windowForOpening().openNetworkStream(url)
        case .refused(let why):
            (current ?? newWindow().model).flash(symbol: "doc.on.clipboard", text: why, duration: 3)
        }
    }
}

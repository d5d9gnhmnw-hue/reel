import Foundation
import Observation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The batches that are writing right now, so that quitting can stop them and wait until their hidden copies are gone.
final class BatchWork: @unchecked Sendable {
    let token: IOInterruptToken
    /// Entered until `finished()`.
    private let writing = DispatchGroup()

    private static let listLock = NSLock()
    nonisolated(unsafe) private static var list: [BatchWork] = []

    init(token: IOInterruptToken) {
        self.token = token
        writing.enter()
        Self.listLock.withLock { Self.list.append(self) }
    }

    func finished() {
        Self.listLock.withLock { Self.list.removeAll { $0 === self } }
        writing.leave()
    }

    static var hasActive: Bool { listLock.withLock { !list.isEmpty } }

    /// Quitting: stops every batch and waits (a few seconds at most) for the writers to remove their half-made copies.
    static func endAllAndWait(seconds: Double = 5) {
        let all = listLock.withLock { list }
        all.forEach { $0.token.cancel() }
        let deadline = DispatchTime.now() + seconds
        all.forEach { _ = $0.writing.wait(timeout: deadline) }
        // Single edits too, and copies that wait for a yes.
        MetadataWriter.endAllAndWait(seconds: seconds)
    }
}

/// Edit Details for several files at once: the same fields (and cover) go to every file, one file at a time, each through the same
/// verified write and atomic replace as a single edit, so a damaged file is refused and left alone while the others carry on.
/// The result is a list of what happened to each file; nothing is all-or-nothing, and nothing about a failure is hidden.
enum BatchEditing {
    struct Request {
        var changes: [(key: String, value: String)] = []
        var cover = MetadataEdits.Cover.keep
        /// Whether a file whose format has no place for some of its tags may lose them (single edits ask; a batch asks once, here).
        var allowDroppingTags = false
    }

    enum Outcome: Equatable {
        case changed
        /// Nothing needed changing (every field already had the value).
        case unchanged
        case refused(String)
        case failed(String)

        var isFailure: Bool { if case .refused = self { true } else if case .failed = self { true } else { false } }
    }

    struct Result: Equatable {
        let url: URL
        let outcome: Outcome
    }

    /// The most files one batch takes.
    static let maximumFiles = 500

    /// Fields that differ from what `url` holds now (so a file that already has the values is left untouched, not rewritten).
    static func pendingChanges(for url: URL, request: Request) -> [(key: String, value: String)] {
        let details = MediaDetails.load(url)
        return request.changes.filter { change in
            let current = details?.tag(change.key)
            return change.value.isEmpty ? current != nil : current != change.value
        }
    }

    /// Writes every file in turn on the calling (background) thread. `held` names a file another part of the app is using right now and says why
    /// it cannot be edited ("playing in a window"); such files are refused, not skipped silently.
    static func run(urls: [URL], request: Request, held: (URL) -> String? = { _ in nil }, cancelled: () -> Bool = { false },
                    interrupt: IOInterruptToken = IOInterruptToken(), afterWriting: ((URL) -> Void)? = nil,
                    progress: (Int, Int) -> Void = { _, _ in }) -> [Result] {
        let work = BatchWork(token: interrupt)
        defer { work.finished() }
        var results: [Result] = []
        for (index, url) in urls.prefix(maximumFiles).enumerated() {
            if cancelled() || interrupt.isCancelled {
                results.append(contentsOf: urls.dropFirst(index).prefix(maximumFiles - index).map { Result(url: $0, outcome: .refused("Canceled before this file.")) })
                break
            }
            progress(index, urls.count)
            results.append(Result(url: url, outcome: edit(url, request: request, held: held, interrupt: interrupt, afterWriting: afterWriting)))
        }
        if urls.count > maximumFiles {
            results.append(contentsOf: urls.dropFirst(maximumFiles).map { Result(url: $0, outcome: .refused("A batch takes at most \(maximumFiles) files.")) })
        }
        progress(urls.count, urls.count)
        return results
    }

    private static func edit(_ url: URL, request: Request, held: (URL) -> String?, interrupt: IOInterruptToken, afterWriting: ((URL) -> Void)?) -> Outcome {
        // Asked here, away from the main thread.
        if DiscDetector.detect(url) != nil { return .refused("Details cannot be edited in a disc or a disc folder") }
        if let reason = held(url) { return .refused(reason) }
        let changes = pendingChanges(for: url, request: request)
        if changes.isEmpty, request.cover == .keep { return .unchanged }
        do {
            let prepared = try MetadataWriter.prepare(url: url, changes: changes, cover: request.cover, interrupt: interrupt, afterWriting: afterWriting)
            // Stopped after the writer's last check: the file stays as it was.
            if interrupt.isCancelled {
                MetadataWriter.discard(prepared)
                return .refused("Canceled. The file was not changed.")
            }
            if !prepared.droppedTags.isEmpty, !request.allowDroppingTags {
                MetadataWriter.discard(prepared)
                return .refused("The new file could not keep \(prepared.droppedTags.prefix(4).joined(separator: ", ")); the file was not changed.")
            }
            try MetadataWriter.commit(prepared)
            // The file has a new number and size: what is kept about it goes by the new ones, or its next rename would lose its place and its marks.
            let file = FileIdentity.of(url)
            Task { @MainActor in
                MetadataWriter.moveBelongings(prepared)
                if let file { Preferences.shared.fileWasRewritten(file, at: url); LibraryHistory.shared.fileWasRewritten(file, at: url) }
            }
            return .changed
        } catch {
            let message = error.localizedDescription
            if interrupt.isCancelled { return .refused(message) }
            return message.contains("not available") || message.contains("read-only") || message.contains("cover") || message.contains("damaged") ? .refused(message) : .failed(message)
        }
    }

    /// "5 files changed, 1 already had these values, 2 not changed."
    static func summary(_ results: [Result]) -> String {
        let changed = results.filter { $0.outcome == .changed }.count
        let same = results.filter { $0.outcome == .unchanged }.count
        let bad = results.filter { $0.outcome.isFailure }.count
        var parts = ["\(changed) \(changed == 1 ? "file" : "files") changed"]
        if same > 0 { parts.append("\(same) already had these values") }
        if bad > 0 { parts.append("\(bad) not changed") }
        return parts.joined(separator: ", ") + "."
    }

    /// The failure list as text: one line per file, "name: reason". File names are the owner's own, shown only in this window and its copy.
    static func failureText(_ results: [Result]) -> String {
        results.compactMap { result -> String? in
            switch result.outcome {
            case .refused(let reason), .failed(let reason): return "\(result.url.lastPathComponent): \(reason)"
            default: return nil
            }
        }.joined(separator: "\n")
    }
}

/// The batch sheet's state.
@MainActor
@Observable
final class BatchEditModel {
    struct Field: Identifiable {
        let id: String
        let label: String
        var enabled = false
        var value = ""
    }

    let urls: [URL]
    var fields: [Field] = [
        Field(id: "title", label: "Title"), Field(id: "artist", label: "Artist"), Field(id: "album", label: "Album"),
        Field(id: "date", label: "Year"), Field(id: "track", label: "Track"), Field(id: "comment", label: "Comment"),
    ]
    var cover = MetadataEdits.Cover.keep
    var allowDroppingTags = false
    private(set) var isRunning = false
    private(set) var done = 0
    private(set) var results: [BatchEditing.Result] = []
    @ObservationIgnored private var cancelFlag = IOInterruptToken()
    @ObservationIgnored var held: (URL) -> String? = { _ in nil }
    /// Asked on the main actor when the batch starts: the files that cannot be touched right now and why (a disc, a file being recorded or converted,
    /// one a window has open or queued). They are refused one by one in the result list, never skipped silently.
    @ObservationIgnored var heldNow: (([URL]) -> [URL: String])?
    @ObservationIgnored var onFinished: () -> Void = {}

    init(urls: [URL]) { self.urls = urls }

    var request: BatchEditing.Request {
        var r = BatchEditing.Request()
        r.changes = fields.filter(\.enabled).map { ($0.id, $0.value.trimmingCharacters(in: .whitespacesAndNewlines)) }
        r.cover = cover
        r.allowDroppingTags = allowDroppingTags
        return r
    }

    var canRun: Bool { !isRunning && results.isEmpty && (!request.changes.isEmpty || cover != .keep) }
    var summary: String { BatchEditing.summary(results) }
    var failures: String { BatchEditing.failureText(results) }

    func setCover(_ data: Data) -> Bool {
        guard let picture = CoverPicture.make(from: data) else { return false }
        cover = .replace(picture.data)
        return true
    }

    func run() {
        guard canRun else { return }
        isRunning = true
        done = 0
        cancelFlag = IOInterruptToken()
        let reasons = heldNow?(urls) ?? [:]
        let base = held
        let urls = urls, request = request, token = cancelFlag
        // `held` reads the player windows, which only the main thread may do. A plain wait for it could meet a quit that is itself
        // waiting on the main thread for the batch, so the wait ends when the batch is canceled.
        let held: (URL) -> String? = { url in
            if let why = reasons[url] { return why }
            final class Answer: @unchecked Sendable { var why: String? }
            let answer = Answer(), done = DispatchSemaphore(value: 0)
            Task { @MainActor in answer.why = base(url); done.signal() }
            while done.wait(timeout: .now() + 0.1) == .timedOut { if token.isCancelled { return "Canceled before this file." } }
            return answer.why
        }
        Task { [weak self] in
            let results = await Task.detached(priority: .userInitiated) {
                BatchEditing.run(urls: urls, request: request, held: held, cancelled: { token.isCancelled }, interrupt: token, progress: { index, _ in
                    Task { @MainActor in self?.done = index }
                })
            }.value
            guard let self else { return }
            self.results = results
            self.done = urls.count
            self.isRunning = false
            self.onFinished()
        }
    }

    func cancel() { cancelFlag.cancel() }
}

struct BatchEditSheet: View {
    @Bindable var model: BatchEditModel
    var close: () -> Void

    static let size = CGSize(width: 520, height: 520)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Edit \(model.urls.count) Files").foregroundStyle(.hdrPrimary).font(.title3.weight(.semibold)).padding([.horizontal, .top]).padding(.bottom, 4).accessibilityAddTraits(.isHeader)
            Text("Tick the fields to change. Each file is written to a copy, checked, and only then replaced; a file that fails is left alone.")
                .font(.callout).foregroundStyle(.hdrSecondary).padding(.horizontal).padding(.bottom, 8)
            Divider().hdrControl()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach($model.fields) { $field in
                        HStack(spacing: 8) {
                            Toggle(field.label, isOn: $field.enabled).frame(width: 100, alignment: .leading)
                            TextField(field.label, text: $field.value, prompt: Text(field.enabled ? "New \(field.label.lowercased())" : "Not changed"))
                                .hdrControl()
                                .textFieldStyle(.roundedBorder)
                                .disabled(!field.enabled)
                                .accessibilityLabel("New \(field.label) for every file")
                        }
                    }
                    HStack(spacing: 8) {
                        Text("Cover").foregroundStyle(.hdrPrimary).frame(width: 100, alignment: .leading)
                        Button("Choose…") { chooseCover() }
                        Button("Remove") { model.cover = .remove }
                        Button("Revert") { model.cover = .keep }.disabled(model.cover == .keep)
                        Text(coverText).font(.callout).foregroundStyle(.hdrSecondary)
                    }
                    Toggle("Allow removing tags a file type has no place for", isOn: $model.allowDroppingTags)
                    if !model.results.isEmpty { resultList }
                }
                .padding()
                .disabled(model.isRunning)
            }
            Divider().hdrControl()
            HStack {
                if model.isRunning {
                    ProgressView(value: Double(model.done), total: Double(max(model.urls.count, 1))).frame(maxWidth: .infinity)
                    Text("\(model.done) of \(model.urls.count)").font(.callout).monospacedDigit().foregroundStyle(.hdrSecondary)
                    Button("Stop") { model.cancel() }
                } else if !model.results.isEmpty {
                    Text(model.summary).font(.callout).foregroundStyle(.hdrSecondary).accessibilityLabel(model.summary)
                    Spacer()
                    if !model.failures.isEmpty {
                        Button("Copy Failures") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(model.failures, forType: .string) }
                    }
                    Button("Done") { close() }.keyboardShortcut(.defaultAction)
                } else {
                    Spacer()
                    Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                    Button("Edit Files") { model.run() }.keyboardShortcut(.defaultAction).disabled(!model.canRun)
                }
            }
            .padding()
            .frame(height: 56)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        // The window closing or the sheet going away: nobody is left to see the results, so no further file is touched.
        .onDisappear { model.cancel() }
    }

    private var coverText: String {
        switch model.cover {
        case .keep: "unchanged"
        case .remove: "will be removed"
        case .replace: "a new picture"
        }
    }

    private var resultList: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Results").font(.caption).foregroundStyle(.hdrSecondary)
            ForEach(Array(model.results.enumerated()), id: \.offset) { _, result in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: result.outcome.isFailure ? "xmark.circle" : "checkmark.circle").hdrSymbol()
                        .foregroundStyle(.hdr(result.outcome.isFailure ? .red : .green))
                        .accessibilityHidden(true)
                    Text(result.url.lastPathComponent).foregroundStyle(.hdrPrimary).lineLimit(1)
                    Text(detail(result.outcome)).foregroundStyle(.hdrSecondary).lineLimit(2)
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func detail(_ outcome: BatchEditing.Outcome) -> String {
        switch outcome {
        case .changed: "changed"
        case .unchanged: "already had these values"
        case .refused(let reason), .failed(let reason): reason
        }
    }

    private func chooseCover() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        _ = model.setCover(data)
    }
}

extension BatchEditModel: Identifiable {
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}

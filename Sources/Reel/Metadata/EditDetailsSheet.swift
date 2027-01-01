import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// One Save of the sheet: the writer at work, or the verified copy that waits for a yes. Ended by Cancel, by any further change, by the window
/// closing, by the sheet going away and by quitting, so no hidden copy outlives it.
final class EditWork: @unchecked Sendable {
    let token = IOInterruptToken()
    /// Entered while the writer runs.
    let writing = DispatchGroup()
    private let lock = NSLock()
    private var copy: MetadataWriter.Prepared?

    private static let listLock = NSLock()
    nonisolated(unsafe) private static var list: [Weak] = []
    private struct Weak { weak var work: EditWork? }

    init() {
        Self.listLock.withLock {
            Self.list.removeAll { $0.work == nil }
            Self.list.append(Weak(work: self))
        }
    }

    /// The writer's last step: keeps the copy, or throws it away when the work was called off meanwhile.
    func keep(_ made: MetadataWriter.Prepared) -> Bool {
        lock.withLock {
            guard !token.isCancelled else { MetadataWriter.discard(made); return false }
            copy = made
            return true
        }
    }

    /// Hands the copy over to be committed; nil when the work was ended.
    func take() -> MetadataWriter.Prepared? {
        lock.withLock {
            defer { copy = nil }
            return token.isCancelled ? nil : copy
        }
    }

    /// Calls the work off and removes the copy. Safe to call more than once, from any thread.
    func end() {
        lock.withLock {
            token.cancel()
            if let copy { MetadataWriter.discard(copy) }
            copy = nil
        }
    }

    static var hasActive: Bool { listLock.withLock { list.contains { $0.work.map { !$0.token.isCancelled } ?? false } } }

    /// Quitting: ends every piece of work and waits (a few seconds at most) for the writers to remove their half-made copies.
    static func endAllAndWait(seconds: Double = 5) {
        let all = listLock.withLock { list.compactMap(\.work) }
        all.forEach { $0.end() }
        let deadline = DispatchTime.now() + seconds
        all.forEach { _ = $0.writing.wait(timeout: deadline) }
    }
}

/// Edit Details…: title, artist, album, year, track, comment and the cover picture of the file that is playing.
@MainActor
@Observable
final class EditDetailsModel {
    enum Phase: Equatable {
        case editing
        case saving
        /// The copy is verified but the format has no place for some tags: waiting for a yes.
        case confirmDrop([String])
        case failed(String)
    }

    let url: URL
    let format: MetadataEditSupport.Format?
    let blockedReason: String?
    private(set) var original = MetadataEdits()
    var edits = MetadataEdits() {
        // A change after the question: the copy no longer says what the sheet says, so it goes, and Save makes a new one.
        didSet { if edits != oldValue { withdrawQuestion() } }
    }
    private(set) var currentCover: NSImage?
    private(set) var chosenCover: NSImage?
    private(set) var phase = Phase.editing
    private(set) var progress = 0.0
    private(set) var isLoaded = false
    /// The file's length, for checking chapter times.
    private(set) var duration = 0.0
    @ObservationIgnored private var work: EditWork?
    /// Chapter rows whose time is being typed and does not read as a time.
    private(set) var unreadableTimes: Set<UUID> = []
    @ObservationIgnored var onSaved: () -> Void = {}
    typealias Prepare = @Sendable (URL, [(key: String, value: String)], MetadataEdits.Cover, [ChapterEdit]?, IOInterruptToken,
                                   @escaping @Sendable (Double) -> Void) throws -> MetadataWriter.Prepared
    /// Makes the verified copy (replaced in tests).
    @ObservationIgnored var prepare: Prepare = { try MetadataWriter.prepare(url: $0, changes: $1, cover: $2, chapters: $3, interrupt: $4, progress: $5) }
    /// Reads what the file says now (replaced in tests).
    @ObservationIgnored var read: @Sendable (URL) async -> (MediaDetails?, [ChapterInfo], Double) = { url in
        await Task.detached(priority: .userInitiated) {
            let probed = try? MediaProbe.probe(url)
            return (MediaDetails.load(url), probed?.chapters ?? [], probed?.duration ?? 0)
        }.value
    }

    init(url: URL, container: String?) {
        self.url = url
        format = container.flatMap { MetadataEditSupport.format(container: $0, pathExtension: url.pathExtension) }
        blockedReason = MetadataEditSupport.blockedReason(for: url, container: container)
    }

    var supportsCover: Bool { format?.supportsCover ?? false }
    var supportsChapters: Bool { format?.supportsChapters ?? false }
    /// What this kind of file cannot hold, in one sentence (nil when it holds everything the sheet edits).
    var formatLimits: String? { format?.limits }

    /// Why the chapter list cannot be written now, nil when it can.
    var chapterProblem: String? {
        if !unreadableTimes.isEmpty { return "A chapter time cannot be read. Type it as 1:23 or 0:01:23.500." }
        guard let list = edits.chapters, edits.chaptersChanged(from: original) else { return nil }
        return ChapterEdit.problem(in: list, duration: duration)
    }

    func addChapter(at time: Double) { edits.chapters = ChapterEdit.adding(at: time, to: edits.chapters ?? []) }
    func removeChapter(_ id: UUID) { unreadableTimes.remove(id); edits.chapters?.removeAll { $0.id == id } }
    func revertChapters() { unreadableTimes = []; edits.chapters = original.chapters }
    func removeAllChapters() { unreadableTimes = []; edits.chapters = [] }
    var canRevertChapters: Bool { edits.chaptersChanged(from: original) || !unreadableTimes.isEmpty }
    /// A time field that no longer (or again) reads as a time.
    func chapterTime(_ id: UUID, reads: Bool) {
        if reads { unreadableTimes.remove(id) } else { unreadableTimes.insert(id); withdrawQuestion() }
    }
    var hasChanges: Bool { edits.hasChanges(from: original) }
    var canSave: Bool { isLoaded && blockedReason == nil && hasChanges && phase == .editing && chapterProblem == nil }
    var isBusy: Bool { phase == .saving }
    /// Off until the file is read (what is typed before would be replaced), while saving, and for a file that cannot be edited.
    var acceptsInput: Bool { isLoaded && !isBusy && blockedReason == nil }

    var coverImage: NSImage? {
        switch edits.cover {
        case .keep: currentCover
        case .remove: nil
        case .replace: chosenCover
        }
    }

    func load() async {
        let (details, chapters, length) = await read(url)
        duration = length
        original = MetadataEdits(from: details)
        // MKV and MP4 keep a description apart from the comment and only the comment is written: showing the description here
        // would offer text that clearing the field cannot remove.
        if format == .mp4 || format == .matroska { original.comment = details?.tag("comment") ?? "" }
        if supportsChapters { original.chapters = ChapterEdit.from(chapters) }
        edits = original
        currentCover = details?.coverArt.flatMap { NSImage(data: $0) }
        isLoaded = true
    }

    func chooseCover() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a picture for the cover"
        guard panel.runModal() == .OK, let picked = panel.url, let data = try? Data(contentsOf: picked) else { return }
        setCover(data)
    }

    func setCover(_ data: Data) {
        guard let picture = CoverPicture.make(from: data), let image = NSImage(data: picture.data) else {
            work?.end()
            phase = .failed("This picture cannot be used as a cover. Choose a JPEG or PNG picture under 20 MB.")
            return
        }
        if case .failed = phase { phase = .editing }
        edits.cover = .replace(picture.data)
        chosenCover = image
    }

    func removeCover() { edits.cover = .remove }
    func keepCover() { edits.cover = .keep }

    func save() {
        guard canSave else { return }
        phase = .saving
        progress = 0
        work?.end()
        let work = EditWork()
        self.work = work
        let url = url, changes = edits.changes(from: original), cover = edits.cover, prepare = prepare
        let chapters = edits.chaptersChanged(from: original) ? edits.chapters : nil
        work.writing.enter()
        Task { [weak self] in
            let outcome: Result<MetadataWriter.Prepared, Error> = await Task.detached(priority: .userInitiated) {
                defer { work.writing.leave() }
                return Result {
                    let made = try prepare(url, changes, cover, chapters, work.token) { fraction in
                        Task { @MainActor in self?.progress = fraction }
                    }
                    guard work.keep(made) else { throw MetadataEditError("Canceled. The file was not changed.") }
                    return made
                }
            }.value
            // The sheet is gone: nobody is left to say yes.
            guard let self else { work.end(); return }
            guard self.work === work else { return }
            switch outcome {
            case .failure(let error):
                self.phase = .failed(error.localizedDescription)
            case .success(let made):
                if made.droppedTags.isEmpty { self.finish() } else { self.phase = .confirmDrop(made.droppedTags) }
            }
        }
    }

    func confirmDrop() { if case .confirmDrop = phase { finish() } }

    private func finish() {
        guard let made = work?.take() else { phase = .editing; return }
        do {
            try MetadataWriter.commit(made)
            MetadataWriter.moveBelongings(made)
            onSaved()
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func withdrawQuestion() {
        guard case .confirmDrop = phase else { return }
        work?.end()
        phase = .editing
    }

    /// Cancel, the window closing and the sheet going away: the writer stops, and a copy waiting for a yes is deleted.
    func cancel() {
        work?.end()
        withdrawQuestion()
    }

    deinit { work?.end() }

    func dismissFailure() { phase = .editing }
}

struct EditDetailsSheet: View {
    @Bindable var model: EditDetailsModel
    var onClose: () -> Void
    @FocusState private var cursorInTitle: Bool

    static let size = CGSize(width: 480, height: 540)
    /// A file that can hold chapters gets a taller sheet, so the chapter list shows without scrolling past the cover.
    static let chapterHeight: CGFloat = 640

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Edit Details").foregroundStyle(.hdrPrimary).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding([.horizontal, .top])
            .padding(.bottom, 8)
            Text(subtitle).font(.callout).foregroundStyle(.hdrSecondary).padding(.horizontal).padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            Divider().hdrControl()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    field("Title", $model.edits.title)
                        .focused($cursorInTitle)
                    field("Artist", $model.edits.artist)
                    field("Album", $model.edits.album)
                    HStack(spacing: 12) {
                        field("Year", $model.edits.year, width: 130)
                        field("Track", $model.edits.track, width: 130)
                    }
                    field("Comment", $model.edits.comment)
                    coverRow
                    if model.supportsChapters { chaptersSection }
                    if let limits = model.formatLimits { Text(limits).font(.caption).foregroundStyle(.hdrSecondary).fixedSize(horizontal: false, vertical: true) }
                }
                .padding()
                .disabled(!model.acceptsInput)
            }
            Divider().hdrControl()
            footer
        }
        .frame(width: Self.size.width, height: SheetRoom.height(model.supportsChapters ? Self.chapterHeight : Self.size.height))
        .task { await model.load() }
        // The sheet appears with every field off, so none gets the cursor by itself: it goes to Title once they come on. Nothing can
        // have taken it meanwhile.
        .onChange(of: model.acceptsInput) { was, now in
            if !was, now, model.original == model.edits { Task { @MainActor in cursorInTitle = true } }
        }
        // Closed by something else (another sheet, the window): a copy that waits for a yes goes too.
        .onDisappear { model.cancel() }
    }

    private var subtitle: String {
        if let reason = model.blockedReason { return reason }
        return "Reel writes a new copy of the file, checks it against the original, and only then replaces the original."
    }

    private func field(_ label: String, _ text: Binding<String>, width: CGFloat? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.hdrSecondary)
            TextField(label, text: text, prompt: Text(""))
                .hdrControl()
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(label)
                .frame(width: width)
        }
    }

    private var coverRow: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.quaternary.opacity(0.5))
                if let image = model.coverImage {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    Image(systemName: "photo").hdrSymbol().font(.title2).foregroundStyle(.hdrSecondary)
                }
            }
            .frame(width: 84, height: 84)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.coverImage == nil ? "No cover picture" : "Cover picture")
            VStack(alignment: .leading, spacing: 6) {
                Text("Cover").font(.caption).foregroundStyle(.hdrSecondary)
                HStack {
                    Button("Choose…") { model.chooseCover() }
                    Button("Remove") { model.removeCover() }.disabled(model.coverImage == nil)
                    Button("Revert") { model.keepCover() }.disabled(model.edits.cover == .keep)
                }
                if !model.supportsCover {
                    Text("This kind of file cannot hold a cover picture.").font(.caption).foregroundStyle(.hdrSecondary)
                }
            }
            .disabled(!model.supportsCover)
            Spacer()
        }
    }

    private var chaptersSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Chapters").font(.caption).foregroundStyle(.hdrSecondary)
                Spacer()
                Button("Add") { model.addChapter(at: model.edits.chapters?.last.map { $0.start + 60 } ?? 0) }
                    .controlSize(.small).accessibilityLabel("Add a chapter")
                Button("Remove All") { model.removeAllChapters() }
                    .controlSize(.small).disabled((model.edits.chapters ?? []).isEmpty).accessibilityLabel("Remove all chapters")
                Button("Revert") { model.revertChapters() }
                    .controlSize(.small).disabled(!model.canRevertChapters).accessibilityLabel("Put the chapters back as they were")
            }
            if (model.edits.chapters ?? []).isEmpty {
                Text("No chapters").font(.callout).foregroundStyle(.hdrSecondary)
            }
            // 300 rows at once made the sheet stand for a second. (Few rows are all made: one that is made only when it is seen forgets a time that cannot be read.)
            if (model.edits.chapters ?? []).count > 60 { LazyVStack(alignment: .leading, spacing: 6) { chapterRows } } else { chapterRows }
            if let problem = model.chapterProblem { Text(problem).font(.caption).foregroundStyle(.hdr(.red)).accessibilityLabel("Chapter problem: \(problem)") }
        }
    }

    private var chapterRows: some View {
        ForEach(Array((model.edits.chapters ?? []).enumerated()), id: \.element.id) { index, chapter in
            ChapterEditRow(chapter: chapter, index: index, flagged: model.unreadableTimes.contains(chapter.id), reads: { model.chapterTime(chapter.id, reads: $0) }) { updated in
                if let at = model.edits.chapters?.firstIndex(where: { $0.id == chapter.id }) { model.edits.chapters?[at] = updated }
            } remove: { model.removeChapter(chapter.id) }
        }
    }

    @ViewBuilder
    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch model.phase {
            case .editing:
                Text(" ").font(.callout)
            case .saving:
                HStack {
                    ProgressView(value: model.progress).frame(maxWidth: .infinity)
                    Text("Writing and checking…").font(.callout).foregroundStyle(.hdrSecondary)
                }
            case .confirmDrop(let tags):
                Text("The new file cannot keep: \(tags.prefix(6).joined(separator: ", "))\(tags.count > 6 ? " and \(tags.count - 6) more" : ""). Saving removes them.")
                    .font(.callout).foregroundStyle(.hdr(.orange)).fixedSize(horizontal: false, vertical: true)
            case .failed(let message):
                Text(message).font(.callout).foregroundStyle(.hdr(.red)).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Error: \(message)")
            }
            HStack {
                Spacer()
                Button("Cancel") { model.cancel(); onClose() }
                    .keyboardShortcut(.cancelAction)
                    .frame(minWidth: 70)
                if case .confirmDrop = model.phase {
                    Button("Save Anyway") { model.confirmDrop() }.keyboardShortcut(.defaultAction).frame(minWidth: 90)
                } else if case .failed = model.phase {
                    Button("Try Again") { model.dismissFailure() }.keyboardShortcut(.defaultAction).frame(minWidth: 90)
                } else {
                    Button("Save") { model.save() }.keyboardShortcut(.defaultAction).disabled(!model.canSave).frame(minWidth: 90)
                }
            }
        }
        .padding()
        .frame(minHeight: 96, alignment: .top)   // (a long sentence takes its room from the fields above, never from the buttons)
    }
}

extension PlayerModel {
    /// After Edit Details replaced the playing file: open it again where it was (the playing copy is the old file).
    func reopenAfterEditing(of edited: URL? = nil) {
        // The track moved on while the copy was being made (a hand-over or the next file of the playlist): the new file is not the one edited.
        if let edited, edited != url { return }
        guard let url, hasMedia else { return }
        let position = currentTime
        let wasPlaying = playIsWanted
        let loop = abLoop
        open(url, playlist: playlist, autoplay: wasPlaying)
        abLoop = loop   // the same film: an A–B loop is not what was edited
        Task { @MainActor [weak self] in
            for _ in 0..<50 {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.url == url else { return }
                if self.status == .ready {
                    if position > 1, abs(self.currentTime - position) > 2 { self.seek(to: position) }
                    return
                }
            }
        }
    }
}

/// One chapter: its start time (taken over with every keystroke that reads as a time), its title, and a remove button. The row has
/// one fixed height.
struct ChapterEditRow: View {
    let chapter: ChapterEdit
    let index: Int
    /// The sheet counts this row's time as unreadable.
    var flagged = false
    /// Told on every keystroke whether the time field reads as a time.
    var reads: (Bool) -> Void = { _ in }
    var update: (ChapterEdit) -> Void
    var remove: () -> Void
    @State private var timeText = ""
    @State private var titleText = ""

    var body: some View {
        HStack(spacing: 8) {
            TextField("Start", text: $timeText)
                .hdrControl()
                .textFieldStyle(.roundedBorder)
                .frame(width: 110)
                .foregroundStyle(ChapterEdit.parseTime(timeText) == nil && !timeText.isEmpty ? .hdr(.red) : HDRForeground.hdrPrimary)
                .accessibilityLabel("Start of chapter \(index + 1)")
                // Taken over as it is typed, like the title: clicking Save does not submit a field.
                .onChange(of: timeText) { _, _ in commitTime() }
            TextField("Title", text: $titleText)
                .hdrControl()
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Title of chapter \(index + 1)")
                .onChange(of: titleText) { _, value in var next = chapter; next.title = value; update(next) }
            Button { remove() } label: { Image(systemName: "minus.circle").hdrSymbol().foregroundStyle(.hdrPrimary) }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove chapter \(index + 1)")
        }
        .frame(height: 26)
        .onAppear { timeText = ChapterEdit.timeText(chapter.start); titleText = chapter.title }
        // Revert clears the flag without changing the stored time: the field shows that time again.
        .onChange(of: flagged) { _, now in if !now, ChapterEdit.parseTime(timeText) == nil { timeText = ChapterEdit.timeText(chapter.start) } }
        .onChange(of: chapter.title) { _, value in if titleText != value { titleText = value } }
        .onChange(of: chapter.start) { _, value in if ChapterEdit.parseTime(timeText) != value { timeText = ChapterEdit.timeText(value) } }
    }

    private func commitTime() {
        // The field as it was filled in: not a change, even where the text is rounder than the stored time.
        if timeText == ChapterEdit.timeText(chapter.start) { reads(true); return }
        guard let seconds = ChapterEdit.parseTime(timeText) else { reads(false); return }
        reads(true)
        guard seconds != chapter.start else { return }
        var next = chapter
        next.start = seconds
        update(next)
    }
}

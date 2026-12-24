import AppKit
import CFFmpeg
import Foundation
import ImageIO

/// What the Edit Details sheet changes: six text fields and the cover picture.
struct MetadataEdits: Equatable {
    enum Cover: Equatable {
        case keep
        case remove
        /// A JPEG or PNG picture (anything else is converted first, see `CoverPicture`).
        case replace(Data)
    }

    var title = ""
    var artist = ""
    var album = ""
    var year = ""
    var track = ""
    var comment = ""
    var cover = Cover.keep
    /// The chapter list to write, or nil to leave the file's chapters as they are.
    var chapters: [ChapterEdit]?

    /// Container tag names for each field, as FFmpeg writes them in every supported format.
    static let keys: [(name: String, key: String, path: WritableKeyPath<MetadataEdits, String>)] = [
        ("Title", "title", \.title), ("Artist", "artist", \.artist), ("Album", "album", \.album),
        ("Year", "date", \.year), ("Track", "track", \.track), ("Comment", "comment", \.comment),
    ]

    /// What the file says now.
    init(from details: MediaDetails?, title fallbackTitle: String? = nil) {
        title = details?.tag("title") ?? fallbackTitle ?? ""
        artist = details?.tag("artist") ?? ""
        album = details?.tag("album") ?? ""
        year = details?.tag("date") ?? details?.tag("year") ?? ""
        track = details?.tag("track") ?? details?.tag("tracknumber") ?? ""
        comment = details?.tag("comment") ?? details?.tag("description") ?? ""
    }

    init() {}

    /// The fields that differ from `original`, trimmed. An empty value removes the tag.
    func changes(from original: MetadataEdits) -> [(key: String, value: String)] {
        Self.keys.compactMap { entry in
            let new = self[keyPath: entry.path].trimmingCharacters(in: .whitespacesAndNewlines)
            let old = original[keyPath: entry.path].trimmingCharacters(in: .whitespacesAndNewlines)
            return new == old ? nil : (entry.key, new)
        }
    }

    func hasChanges(from original: MetadataEdits) -> Bool { !changes(from: original).isEmpty || cover != .keep || chaptersChanged(from: original) }

    /// Whether the chapter list differs from the one the file had (compared by start to the millisecond and by trimmed title).
    func chaptersChanged(from original: MetadataEdits) -> Bool {
        guard let mine = chapters else { return false }
        return ChapterEdit.normalized(mine) != ChapterEdit.normalized(original.chapters ?? [])
    }
}

/// A picture ready to go into a file: JPEG or PNG bytes with their size.
struct CoverPicture: Equatable {
    let data: Data
    let isPNG: Bool
    let width: Int
    let height: Int

    static let maximumBytes = 20 * 1_048_576

    /// The most pixels a cover may have (100 megapixels): a small file can still unpack to many gigabytes, so the size is read from the header first.
    static let maximumPixels = 100_000_000

    static func withinPixelLimit(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return false }
        return width <= maximumPixels / height
    }

    /// The same limit for a picture the system has read the header of (nothing is unpacked until it is drawn).
    static func withinPixelLimit(_ image: NSImage) -> Bool {
        image.representations.allSatisfy { $0.pixelsHigh <= 0 || $0.pixelsWide <= maximumPixels / $0.pixelsHigh }
    }

    /// JPEG and PNG pass through as they are; any other picture the system can read (HEIC, TIFF, GIF …) becomes a JPEG.
    static func make(from data: Data) -> CoverPicture? {
        guard data.count <= maximumBytes, withinPixelLimit(data), let rep = NSBitmapImageRep(data: data), rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return nil }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return CoverPicture(data: data, isPNG: false, width: rep.pixelsWide, height: rep.pixelsHigh) }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return CoverPicture(data: data, isPNG: true, width: rep.pixelsWide, height: rep.pixelsHigh) }
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92]) else { return nil }
        return CoverPicture(data: jpeg, isPNG: false, width: rep.pixelsWide, height: rep.pixelsHigh)
    }
}

struct MetadataEditError: Error, LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Which files can have their details edited, and why not when they cannot.
enum MetadataEditSupport {
    enum Format: String {
        case mp4 = "MP4, M4A or MOV"
        case matroska = "MKV"
        case mp3 = "MP3"
        case flac = "FLAC"
        case ogg = "Ogg, Opus"
        case wav = "WAV"
        case avi = "AVI"

        /// Whether this format can hold a cover picture (the Ogg, WAV and AVI writers in the bundled FFmpeg cannot).
        var supportsCover: Bool { self != .ogg && self != .wav && self != .avi }
        /// Whether this format can hold chapters Reel writes: MP4 and MKV.
        var supportsChapters: Bool { self == .mp4 || self == .matroska }
        /// What this format keeps of the six fields: WAV and AVI hold them as RIFF INFO text (title, artist, album, year, track, comment).
        var limits: String? {
            switch self {
            case .wav, .avi: "\(rawValue) keeps the six text fields as RIFF INFO tags. It has no place for a cover picture or chapters."
            case .ogg: "Ogg and Opus keep the six text fields but no cover picture."
            case .mp3, .flac: "\(rawValue) keeps the text fields and a cover picture. It has no chapters Reel can write."
            default: nil
            }
        }
    }

    /// The format class, from the container FFmpeg found and the file's extension (an AVI is read as AVI whatever it is named).
    static func format(container: String, pathExtension: String) -> Format? {
        let ext = pathExtension.lowercased()
        switch container {
        case "mov,mp4,m4a,3gp,3g2,mj2": return ["mp4", "m4a", "m4v", "mov"].contains(ext) ? .mp4 : nil
        case "matroska,webm": return ["mkv", "mka"].contains(ext) ? .matroska : nil
        case "mp3": return ext == "mp3" ? .mp3 : nil
        case "flac": return ext == "flac" ? .flac : nil
        case "ogg": return ["ogg", "oga", "opus"].contains(ext) ? .ogg : nil
        case "wav": return ext == "wav" ? .wav : nil
        case "avi": return ext == "avi" ? .avi : nil
        default: return nil
        }
    }

    /// Nil when the details of this file can be edited; otherwise one short sentence saying why not.
    static func blockedReason(for url: URL?, container: String?) -> String? {
        guard let url else { return "Open a video first" }
        guard url.isFileURL else { return "Details can only be edited in a file on this Mac" }
        guard PlaylistImport.isOnLocalVolume(url) else { return "Details cannot be edited in a file on a network volume" }
        guard let container else { return "Details are not available yet" }
        guard format(container: container, pathExtension: url.pathExtension) != nil else {
            return "Editing details is not available for this kind of file. It works for MP4, M4A, MOV, MKV, MP3, FLAC, Ogg or Opus, WAV and AVI."
        }
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: url.path) else { return "This file is read-only" }
        guard fm.isWritableFile(atPath: url.deletingLastPathComponent().path) else { return "Reel cannot write in this file's folder" }
        if let values = try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]), values.volumeIsReadOnly == true { return "This file is on a read-only disk" }
        return nil
    }
}

/// Which state of a file was read: a file that is no longer in that state is never replaced.
struct EditStamp: Equatable {
    var device: Int64
    var file: UInt64
    var size: Int64
    var seconds: Int
    var nanoseconds: Int

    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        device = Int64(info.st_dev)
        file = UInt64(info.st_ino)
        size = Int64(info.st_size)
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }
}

/// Writes new details into a copy of the file, checks the copy, and only then replaces the original.
///
/// Nothing is re-muxed: `prepare` copies the file byte for byte into a hidden file beside it, replacing only the pieces that hold the
/// edited details (Writers/), then checks that every other byte is the same and that FFmpeg reads the same tracks, packets, chapters,
/// tags and cover in both. `commit` replaces the original in one step, and only if it has not changed meanwhile; until then the
/// original is untouched and `discard` removes the copy. Nothing here runs on the main thread.
enum MetadataWriter {
    struct Prepared {
        let original: URL
        let temporary: URL
        /// What the new file cannot hold, asked about before it replaces anything.
        let droppedTags: [String]
        let format: MetadataEditSupport.Format
        /// What was verified, for the report and the tests.
        let checks: [String]
        /// The original as it was read.
        let stamp: EditStamp
        /// The copy as it was checked.
        let copy: EditStamp
        /// The codes that bookmarks and saved subtitles are filed under, of the file as it was and as it will be.
        var oldCode: String? = nil
        var newCode: String? = nil
    }

    /// Every hidden copy of this run of the app, from the first byte written until it is used or thrown away, so that quitting can end
    /// the writers and remove the copies, and the clean-up of old copies leaves these alone.
    private final class Live: @unchecked Sendable {
        let interrupt: IOInterruptToken
        /// Entered while the writer runs.
        let writing = DispatchGroup()
        init(_ interrupt: IOInterruptToken) { self.interrupt = interrupt; writing.enter() }
    }
    private static let liveLock = NSLock()
    nonisolated(unsafe) private static var live: [URL: Live] = [:]

    private static func isLive(_ name: String) -> Bool { liveLock.withLock { live.keys.contains { $0.lastPathComponent == name } } }
    private static func forget(_ temporary: URL) {
        liveLock.withLock { _ = live.removeValue(forKey: temporary) }
        PartialFiles.remove(temporary)
    }

    /// Quitting: stops every writer, waits (a few seconds at most) and removes the copies, those waiting for a yes included.
    static func endAllAndWait(seconds: Double = 5) {
        let all = liveLock.withLock { live }
        all.values.forEach { $0.interrupt.cancel() }
        let deadline = DispatchTime.now() + seconds
        all.values.forEach { _ = $0.writing.wait(timeout: deadline) }
        for temporary in all.keys {
            SafeReplace.remove(temporary)
            forget(temporary)
        }
    }

    /// Tags that a muxer writes by itself: not counted as lost when they are not copied.
    static let structuralTags: Set<String> = ["encoder", "major_brand", "minor_version", "compatible_brands", "handler_name", "vendor_id"]

    static let changedMessage = "This file changed while its new copy was being made (something else is writing it). The file was not changed."

    static let goneMessage = "This file can no longer be reached (its drive was disconnected, or it was moved or renamed). Reel did not change it."
    private static func changed(_ url: URL) -> MetadataEditError { MetadataEditError(EditStamp(url) == nil ? goneMessage : changedMessage) }

    static func temporaryURL(for original: URL) -> URL {
        let name = temporaryPrefix(for: original) + "\(UUID().uuidString.prefix(8)).\(original.pathExtension)"
        return original.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// The start of a hidden copy's name; a very long name is shortened so that the copy's name still fits (255 bytes).
    private static func temporaryPrefix(for original: URL) -> String {
        var stem = original.deletingPathExtension().lastPathComponent
        while stem.utf8.count > 200 - original.pathExtension.utf8.count { stem.removeLast() }
        return ".\(stem).reel-edit-"
    }

    /// How old a hidden copy beside a file must be before the next edit treats it as left over from a writer that died.
    static let staleTemporaryAge: TimeInterval = 3600

    /// Removes old hidden copies of `original` that an interrupted edit left behind; a recent one may belong to a writer still running.
    static func removeStaleTemporaries(for original: URL, now: Date = Date()) {
        let folder = original.deletingLastPathComponent()
        let prefix = temporaryPrefix(for: original)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix(prefix) && (name as NSString).pathExtension == original.pathExtension {
            let file = folder.appendingPathComponent(name)
            guard !isLive(name), let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]), values.isRegularFile == true,
                  let modified = values.contentModificationDate, now.timeIntervalSince(modified) > staleTemporaryAge else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Tag values cannot hold a zero character (the writer would cut the text there), so it is dropped.
    static func cleaned(_ changes: [(key: String, value: String)]) -> [(key: String, value: String)] {
        changes.map { ($0.key, $0.value.replacingOccurrences(of: "\u{0}", with: "")) }
    }

    /// `afterWriting` runs once the copy is written and before it is checked (tests change the files there).
    static func prepare(url given: URL, changes rawChanges: [(key: String, value: String)], cover: MetadataEdits.Cover, chapters: [ChapterEdit]? = nil,
                        interrupt: IOInterruptToken = IOInterruptToken(), progress: @escaping @Sendable (Double) -> Void = { _ in },
                        afterWriting: ((URL) -> Void)? = nil) throws -> Prepared {
        _ = FFmpeg.configure
        // A link is followed: the file it points to is rewritten and the link stays a link.
        let url = given.resolvingSymlinksInPath()
        let changes = cleaned(rawChanges)
        // On the list before anything is read, so that a quit at any moment ends this writer and waits for it.
        let temporary = temporaryURL(for: url)
        let running = Live(interrupt)
        liveLock.withLock { live[temporary] = running }
        var handedOver = false
        defer { if !handedOver { forget(temporary) }; running.writing.leave() }
        let stamp = EditStamp(url)
        // The original's own state, read first: what the new file is checked against.
        guard let stamp, let before = try? MediaProbe.probe(url) else { throw MetadataEditError("Reel could not read this file. It may be damaged. The file was not changed.") }
        guard let format = MetadataEditSupport.format(container: before.container, pathExtension: url.pathExtension) else {
            throw MetadataEditError(MetadataEditSupport.blockedReason(for: url, container: before.container) ?? "Editing details is not available for this kind of file")
        }
        if let reason = MetadataEditSupport.blockedReason(for: url, container: before.container) { throw MetadataEditError(reason) }
        let originalDetails = MediaDetails.load(url)
        var chapterList: [ChapterEdit]?
        if let chapters {
            guard format.supportsChapters else { throw MetadataEditError("\(format.rawValue) files have no place for chapters Reel can write. The file was not changed.") }
            if let problem = ChapterEdit.problem(in: chapters, duration: before.duration) { throw MetadataEditError(problem + " The file was not changed.") }
            chapterList = ChapterEdit.normalized(chapters)
        }

        var picture: CoverPicture?
        if case .replace(let data) = cover {
            guard let made = CoverPicture.make(from: data) else { throw MetadataEditError("This picture cannot be used as a cover. Choose a JPEG or PNG picture under 20 MB.") }
            picture = made
        }
        if cover != .keep, !format.supportsCover { throw MetadataEditError("\(format.rawValue) files cannot hold a cover picture. The file was not changed.") }
        removeStaleTemporaries(for: url)
        if interrupt.isCancelled { throw MetadataEditError("Canceled. The file was not changed.") }

        let edit = TagEdit(changes: changes, removeCover: cover == .remove, newCover: picture, chapters: chapterList, duration: before.duration)
        do {
            let source = try EditSource(url)
            let plan = try plan(source, format: format, edit: edit, url: url)
            // Listed while it exists, so that the next start can remove it after a crash or a power cut.
            PartialFiles.add(temporary)
            try EditSplicer.write(source, splices: plan.splices, to: temporary, cancelled: { interrupt.isCancelled }, progress: { progress($0 * 0.4) })
            afterWriting?(temporary)
            let written = EditStamp(temporary)
            guard try EditSplicer.matches(source, splices: plan.splices, output: temporary, cancelled: { interrupt.isCancelled }) else {
                throw MetadataEditError("The new file did not pass the check (it was not copied exactly), so it was not used. The file was not changed.")
            }
            progress(0.6)
            let (checks, dropped) = try verify(temporary, original: url, source: source, splices: plan.splices, before: before, originalDetails: originalDetails, edit: edit, format: format,
                                              interrupt: interrupt, progress: { progress(0.6 + $0 * 0.4) })
            // The data goes to the drive here, away from the main thread.
            try SafeReplace.flush(temporary)
            guard let copy = EditStamp(temporary), copy == written else { throw MetadataEditError(SafeReplace.copyChangedMessage) }
            guard EditStamp(url) == stamp else { throw changed(url) }
            if interrupt.isCancelled { throw MetadataEditError("Canceled. The file was not changed.") }
            progress(1)
            handedOver = true
            return Prepared(original: url, temporary: temporary, droppedTags: plan.losses + dropped, format: format, checks: checks, stamp: stamp, copy: copy,
                            oldCode: GeneratedSubtitleStore.contentKey(for: url), newCode: GeneratedSubtitleStore.contentKey(for: temporary))
        } catch {
            SafeReplace.remove(temporary)
            forget(temporary)
            if interrupt.isCancelled { throw MetadataEditError("Canceled. The file was not changed.") }
            if EditStamp(url) != stamp { throw changed(url) }
            if let known = error as? MetadataEditError { throw known }
            LogStore.shared.record(.warning, "Edit Details", "Writing the new file failed: \(LogRedaction.withoutName(of: url, in: "\(error)"))")
            throw MetadataEditError("Reel could not copy this file into a new one: \(error.localizedDescription) The file was not changed.")
        }
    }

    private static func plan(_ source: EditSource, format: MetadataEditSupport.Format, edit: TagEdit, url: URL) throws -> EditPlan {
        switch format {
        case .mp4:
            let brand = source.size >= 12 ? try source.bytes(4, 8) : []
            return try MP4Editor.plan(source, edit: edit, quickTime: url.pathExtension.lowercased() == "mov" || brand == [UInt8].latin("ftypqt  "))
        case .matroska: return try MatroskaEditor.plan(source, edit: edit, audio: url.pathExtension.lowercased() == "mka")
        case .mp3: return try ID3Editor.plan(source, edit: edit)
        case .flac: return try FLACEditor.plan(source, edit: edit)
        case .ogg: return try OggEditor.plan(source, edit: edit)
        case .wav: return try RIFFEditor.plan(source, edit: edit, isAVI: false)
        case .avi: return try RIFFEditor.plan(source, edit: edit, isAVI: true)
        }
    }

    /// The other names a field is read back under.
    private static let aliases: [String: [String]] = [
        "title": ["title", "com.apple.quicktime.title", "com.apple.quicktime.displayname", "titl"],
        "artist": ["artist", "com.apple.quicktime.artist"],
        "album": ["album", "product", "com.apple.quicktime.album"],
        "date": ["date", "year", "tyer", "tdrc", "tdat", "time", "date_recorded", "com.apple.quicktime.year"],
        "track": ["track", "tracknumber", "part_number"],
        "comment": ["comment", "description", "com.apple.quicktime.comment"],
    ]

    /// Every picture the file carries.
    static func pictures(_ url: URL) -> [Data] {
        guard let demuxer = try? Demuxer(url: url) else { return [] }
        let context = demuxer.context.pointee
        return (0..<Int(context.nb_streams)).compactMap { i in
            guard let stream = context.streams[i] else { return nil }
            if stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0, let data = stream.pointee.attached_pic.data { return Data(bytes: data, count: Int(stream.pointee.attached_pic.size)) }
            let par = stream.pointee.codecpar.pointee
            if par.codec_type == AVMEDIA_TYPE_ATTACHMENT, let extra = par.extradata, FFmpeg.dictionaryValue(stream.pointee.metadata, "mimetype")?.hasPrefix("image/") == true {
                return Data(bytes: extra, count: Int(par.extradata_size))
            }
            return nil
        }
    }

    /// Reopens the new file and compares it with the original. Throws with a plain sentence at the first difference.
    private static func verify(_ temporary: URL, original: URL, source: EditSource, splices: [EditSplice], before: MediaInfo, originalDetails: MediaDetails?, edit: TagEdit,
                               format: MetadataEditSupport.Format, interrupt: IOInterruptToken, progress: (Double) -> Void) throws -> (checks: [String], dropped: [String]) {
        func fail(_ what: String) -> MetadataEditError { MetadataEditError("The new file did not pass the check (\(what)), so it was not used. The file was not changed.") }
        var checks: [String] = []
        guard let after = try? MediaProbe.probe(temporary) else { throw fail("it could not be opened") }
        // Removing the last chapters or a longer chapter list cannot change how long the picture and sound run.
        let tolerance = max(0.5, before.duration * 0.01)
        guard abs(after.duration - before.duration) <= tolerance else { throw fail("the length changed from \(TimeFormatting.duration(before.duration)) to \(TimeFormatting.duration(after.duration))") }
        checks.append("length")

        var edited = Set<String>()
        for change in edit.changes { edited.formUnion(aliases[change.key] ?? [change.key]) }
        if let difference = try EditVerify.difference(original: original, new: temporary, edited: edited, duration: before.duration, interrupt: interrupt, progress: progress) {
            throw fail(difference)
        }
        switch format {
        case .mp4:
            if try MP4Editor.trackFacts(source) != MP4Editor.trackFacts(EditSource(temporary)) { throw fail("a track's description changed") }
            if let what = try MP4Editor.positionFault(original: original, new: temporary, splices: splices, chaptersReplaced: edit.chapters != nil) { throw fail(what) }
        case .matroska: if let what = try MatroskaEditor.fault(original: source, new: EditSource(temporary), edit: edit, audio: original.pathExtension.lowercased() == "mka") { throw fail(what) }
        default: break
        }
        checks += ["streams", "packets"]

        let chapters = edit.chapters
        let expected = chapters.map { $0.map { (start: $0.start, title: $0.title) } } ?? before.chapters.map { (start: $0.start, title: $0.title ?? "") }
        guard after.chapters.count == expected.count else { throw fail(chapters == nil ? "the chapters changed" : "it has \(after.chapters.count) chapters instead of \(expected.count)") }
        for (index, chapter) in after.chapters.enumerated() {
            guard abs(chapter.start - expected[index].start) <= 0.01 else { throw fail("chapter \(index + 1) starts at the wrong time") }
            guard expected[index].title.isEmpty || chapter.title == expected[index].title else { throw fail("chapter \(index + 1) has the wrong title") }
        }
        checks.append("chapters")

        let newDetails = MediaDetails.load(temporary)
        for change in edit.changes {
            let found = newDetails?.tag(change.key)
            if change.value.isEmpty {
                guard found == nil else {
                    throw MetadataEditError("Another part of this file (a series or season tag, or a second set of tags) also holds a \(change.key), which Reel does not remove. The file was not changed.")
                }
            } else {
                guard found == change.value else { throw fail("the \(change.key) tag reads \"\(found ?? "")\"") }
            }
        }
        var dropped: [String] = []
        let kept = Dictionary(grouping: newDetails?.containerTags ?? []) { $0.label.lowercased() }.mapValues { $0.map(\.value) }
        for row in originalDetails?.containerTags ?? [] {
            let key = row.label.lowercased()
            if edited.contains(key) || structuralTags.contains(key) { continue }
            guard let values = kept[key] else { dropped.append(row.label); continue }
            // Old MP3 text that was not valid Unicode is shown with placeholders; moved into the new tag it reads properly.
            guard values.contains(row.value) || (format == .mp3 && row.value.contains("\u{FFFD}")) else { throw fail("the \(row.label) tag changed") }
        }
        checks.append("tags")

        let old = pictures(original), new = pictures(temporary)
        if let cover = edit.newCover {
            guard new.contains(cover.data), newDetails?.coverArt == cover.data else { throw fail("the new cover picture is missing") }
        } else if edit.removeCover {
            // The same picture may also belong to a chapter of an MP4, where it stays: one of them has to be gone.
            if let shown = originalDetails?.coverArt, newDetails?.coverArt == shown, format != .mp4 || new.count >= old.count {
                throw format == .mp4 ? EditSource.unsupported("the picture shown belongs to a chapter") : fail("the cover picture was not removed")
            }
        } else {
            guard old == new else { throw fail("the cover picture changed") }
        }
        checks.append("cover")
        return (checks, dropped)
    }

    /// Replaces the original with the verified copy in one step (at every moment the name holds either the old file or the whole new one),
    /// keeping its permissions, Finder tags and other extended attributes and its creation date. Refused when the original has changed
    /// since it was read.
    static func commit(_ prepared: Prepared) throws {
        defer { forget(prepared.temporary) }
        do {
            guard EditStamp(prepared.original) == prepared.stamp else { throw changed(prepared.original) }
            try SafeReplace.replace(prepared.original, with: prepared.temporary, checked: prepared.copy) { EditStamp(prepared.original) == prepared.stamp }
        } catch {
            SafeReplace.remove(prepared.temporary)
            if let known = error as? MetadataEditError { throw known }
            throw MetadataEditError("The file could not be replaced: \(error.localizedDescription) The file was not changed.")
        }
    }

    /// Bookmarks and generated and translated subtitles are filed under a code made from the file's bytes, which an edit changes: after
    /// `commit` they are filed under the new one. The media file is not touched.
    @MainActor static func moveBelongings(_ prepared: Prepared, bookmarks: BookmarkStore? = nil, subtitles: GeneratedSubtitleStore = .shared) {
        guard let old = prepared.oldCode, let new = prepared.newCode, old != new else { return }
        let bookmarks = bookmarks ?? Preferences.shared.bookmarkStore
        let from = BookmarkStore.key(forFileCode: old), to = BookmarkStore.key(forFileCode: new), list = bookmarks.load(key: from)
        if !list.isEmpty, bookmarks.load(key: to).isEmpty {
            bookmarks.save([], key: from)
            bookmarks.save(list, key: to)
        }
        let before = TranslatedSubtitleKeys.prefix(fileKey: old), after = TranslatedSubtitleKeys.prefix(fileKey: new)
        let pairs = [(old, new)] + subtitles.keys(withPrefix: before).map { ($0, after + $0.dropFirst(before.count)) }
        for (key, renamed) in pairs {
            guard !subtitles.contains(key: renamed), let text = subtitles.loadText(key: key) else { continue }
            if (try? subtitles.saveText(text, key: renamed)) != nil { subtitles.remove(key: key) }
        }
    }

    static func discard(_ prepared: Prepared) {
        SafeReplace.remove(prepared.temporary)
        forget(prepared.temporary)
    }
}

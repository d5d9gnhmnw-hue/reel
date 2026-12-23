import XCTest
@testable import Reel

private func tmp(_ label: String = "liby") -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    ScratchFiles.removeAtExit(url)
    return url.resolvingSymlinksInPath()
}

private func touch(_ url: URL, bytes: Int = 4) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 1, count: bytes))
}

/// Lane Y: list view, columns, tags, smart folders, scan control, removal, offline folders.
@MainActor
final class LibraryYTests: XCTestCase {
    private let folder = LibraryFolder(id: UUID(), path: "/Lib/Media", bookmark: nil, added: Date())

    private func entry(_ name: String, dir: String = "", added: Double = 0, size: Int64 = 1, facts: LibraryFacts? = nil, progress: LibraryEntry.Progress = .unwatched,
                       played: Double? = nil, duration: Double? = nil) -> LibraryEntry {
        let file = LibraryFile(path: folder.path + (dir.isEmpty ? "" : "/" + dir) + "/" + name, folderID: folder.id, relativeDirectory: dir, name: name, size: size,
                               modified: Date(timeIntervalSince1970: 100), added: Date(timeIntervalSince1970: added))
        var e = LibraryEntry(file: file, duration: duration, progress: progress, lastPlayed: played.map { Date(timeIntervalSince1970: $0) })
        e.facts = facts
        return e
    }

    private func video(_ w: Int, _ h: Int, codec: String = "HEVC", hdr: Bool = false) -> LibraryFacts {
        var f = LibraryFacts(); f.width = w; f.height = h; f.codec = codec; f.isHDR = hdr; f.hasVideo = true; return f
    }

    private func song(artist: String, album: String, track: Int, year: Int = 2000, genre: String = "Rock") -> LibraryFacts {
        var f = LibraryFacts(); f.artist = artist; f.album = album; f.track = track; f.year = year; f.genre = genre; f.codec = "FLAC"; return f
    }

    private func model(base: URL) -> LibraryModel {
        LibraryModel(store: LibraryStore(directory: base.appendingPathComponent("support")), history: LibraryHistory(directory: base.appendingPathComponent("history")),
                     durations: LibraryDurations(directory: base.appendingPathComponent("cache")), posters: LibraryPosters(directory: base.appendingPathComponent("cache/Posters")),
                     preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                     facts: LibraryFactsStore(directory: base.appendingPathComponent("cache")), smartFolders: SmartFolderStore(directory: base.appendingPathComponent("support")),
                     exclusions: LibraryExclusions(directory: base.appendingPathComponent("support")))
    }

    // MARK: Facts

    func testYearTrackAndResolutionClassParsing() {
        XCTAssertEqual(LibraryFacts.year("2001-05-04"), 2001)
        XCTAssertEqual(LibraryFacts.year("May 1999"), 1999)
        XCTAssertEqual(LibraryFacts.year("12345"), 0)
        XCTAssertEqual(LibraryFacts.year(""), 0)
        XCTAssertEqual(LibraryFacts.leadingNumber("3/12"), 3)
        XCTAssertEqual(LibraryFacts.leadingNumber("x"), 0)
        XCTAssertEqual(video(3840, 2160).resolutionClass, "4K")
        XCTAssertEqual(video(1920, 800).resolutionClass, "1080p")
        XCTAssertEqual(video(1280, 720).resolutionClass, "720p")
        XCTAssertEqual(video(640, 360).resolutionClass, "SD")
        XCTAssertEqual(LibraryFacts().resolutionClass, "")
    }

    func testFactsReadFromRealFiles() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let mp4 = try Fixtures.make("y-lib.mp4", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"])
        let facts = try XCTUnwrap(LibraryFactsReader.read(mp4))
        XCTAssertEqual(facts.width, 320); XCTAssertEqual(facts.height, 180); XCTAssertTrue(facts.hasVideo)
        XCTAssertFalse(facts.codec.isEmpty)
        let mp3 = try Fixtures.make("y-lib.mp3", ["-vn", "-c:a", "libmp3lame", "-metadata", "artist=Ann", "-metadata", "album=Disc", "-metadata", "track=4/9", "-metadata", "date=2003-01-02", "-metadata", "genre=Pop"])
        let song = try XCTUnwrap(LibraryFactsReader.read(mp3))
        XCTAssertEqual([song.artist, song.album, song.genre], ["Ann", "Disc", "Pop"])
        XCTAssertEqual(song.track, 4); XCTAssertEqual(song.year, 2003); XCTAssertFalse(song.hasVideo)
        XCTAssertNil(LibraryFactsReader.read(URL(fileURLWithPath: "/nonexistent/x.mkv")))
    }

    func testReaderIsBoundedAndStoresUnreadableFilesAsKnown() async {
        let base = tmp()
        let store = LibraryFactsStore(directory: base)
        let files = (0..<300).map { LibraryFile(path: "/x/\($0).mkv", folderID: folder.id, relativeDirectory: "", name: "\($0).mkv", size: 1, modified: Date(timeIntervalSince1970: 1), added: Date()) }
        let reader = LibraryFactsReader()
        let delivered = LockedCounter()
        await reader.run(files: files, store: store, read: { url in
            Thread.sleep(forTimeInterval: 0.002)
            return url.lastPathComponent == "5.mkv" ? nil : LibraryFacts()
        }, deliver: { delivered.add($0) })
        XCTAssertLessThanOrEqual(reader.maximumInFlight, LibraryFactsReader.concurrency)
        XCTAssertEqual(reader.filesRead + reader.filesFailed, 300)
        XCTAssertEqual(reader.filesFailed, 1)
        XCTAssertEqual(delivered.value, 300)
        XCTAssertEqual(store.snapshot(for: files).count, 300, "a file that cannot be opened is remembered, not retried")
    }

    func testFactsCountOnlyWhileTheFileIsUnchanged() {
        let store = LibraryFactsStore(directory: tmp())
        let file = entry("a.mkv").file
        store.store(video(1920, 1080), for: file)
        XCTAssertNotNil(store.facts(for: file))
        let changed = LibraryFile(path: file.path, folderID: file.folderID, relativeDirectory: "", name: file.name, size: 999, modified: file.modified, added: file.added)
        XCTAssertNil(store.facts(for: changed))
    }

    // MARK: Smart folders

    func testBuiltInSmartFolders() {
        let now = Date(timeIntervalSince1970: 100 * 86_400)
        let fresh = entry("new.mkv", added: 99 * 86_400, facts: video(3840, 2160, hdr: true))
        let old = entry("old.mkv", added: 1 * 86_400, facts: video(1280, 720, codec: "H.264"), progress: .watched)
        let half = entry("half.mkv", added: 50 * 86_400, progress: .partway(0.4))
        let music = entry("s.flac", facts: song(artist: "A", album: "B", track: 1))
        let all = [fresh, old, half, music]
        func names(_ f: SmartFolder) -> [String] { f.filter(all, now: now).map(\.file.name) }
        XCTAssertEqual(names(.unwatched), ["new.mkv", "s.flac"])
        XCTAssertEqual(names(.inProgress), ["half.mkv"])
        XCTAssertEqual(names(.recentlyAdded), ["new.mkv"])
        XCTAssertEqual(names(.music), ["s.flac"])
        XCTAssertEqual(names(.videos), ["new.mkv", "old.mkv", "half.mkv"])
        XCTAssertEqual(names(.fourK), ["new.mkv"])
        XCTAssertEqual(names(.hdr), ["new.mkv"])
        // All or any.
        let any = SmartFolder(name: "x", matchAll: false, rules: [.watch(.watched), .hdr])
        XCTAssertEqual(names(any), ["new.mkv", "old.mkv"])
        let both = SmartFolder(name: "y", matchAll: true, rules: [.watch(.unwatched), .codec("hevc"), .folder("")])
        XCTAssertEqual(names(both), ["new.mkv"])
        XCTAssertEqual(names(SmartFolder(name: "z", rules: [.folder("Season")])), [])
        XCTAssertTrue(SmartFolder.fourK.needsFacts); XCTAssertFalse(SmartFolder.unwatched.needsFacts)
    }

    func testSmartFolderStoreRoundTripAndDefensiveLoad() throws {
        let base = tmp()
        let store = SmartFolderStore(directory: base)
        let mine = SmartFolder(name: "Mine", matchAll: false, rules: [.codec("AV1"), .addedWithin(days: 7), .resolution(.hd1080), .kind(.music), .folder("x"), .playedWithin(days: 2)])
        store.save(SmartFolder.builtIn + [mine])
        let loaded = store.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].rules, mine.rules)
        XCTAssertFalse(loaded[0].isBuiltIn)
        try Data("not json".utf8).write(to: base.appendingPathComponent("smartfolders.json"))
        XCTAssertTrue(store.load().isEmpty)
        let huge = SmartFolder(name: String(repeating: "n", count: 500), rules: Array(repeating: .hdr, count: 100))
        store.save([huge])
        XCTAssertEqual(store.load()[0].rules.count, SmartFolderStore.maximumRules)
        XCTAssertEqual(store.load()[0].name.count, 80)
    }

    func testModelSmartFolderChoiceIsRememberedAndFilters() async {
        let base = tmp(), media = tmp("media")
        touch(media.appendingPathComponent("a.mkv")); touch(media.appendingPathComponent("b.flac"))
        let m = model(base: base)
        m.open(); _ = m.addFolder(media)
        for _ in 0..<200 { await m.deriveNow(); if m.totalFiles == 2, !m.isScanning { break }; try? await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(m.shownFiles, 2)
        m.activeSmartFolderID = SmartFolder.music.id
        await m.deriveNow()
        XCTAssertEqual(m.flatIDs.map { ($0 as NSString).lastPathComponent }, ["b.flac"])
        m.saveSmartFolder(SmartFolder(name: "Vids", rules: [.kind(.video)]))
        XCTAssertEqual(m.activeSmartFolder?.name, "Vids")
        await m.deriveNow()
        XCTAssertEqual(m.shownFiles, 1)
        let saved = m.activeSmartFolderID
        m.deleteSmartFolder(SmartFolder.music.id)
        XCTAssertNotNil(m.smartFolders.first { $0.id == SmartFolder.music.id }, "built-in ones cannot be deleted")
        m.deleteSmartFolder(saved!)
        XCTAssertNil(m.activeSmartFolderID)
        m.close()
    }

    // MARK: Sorting, columns, groups

    func testSortsByEveryColumnInBothDirectionsWithUnknownLast() {
        let a = entry("a.mkv", added: 1, size: 300, facts: video(1920, 1080, codec: "H.264"), played: 10, duration: 60)
        let b = entry("b.mkv", added: 2, size: 100, facts: video(3840, 2160, codec: "HEVC"), played: 20, duration: 30)
        let c = entry("c.mkv", added: 3, size: 200, facts: nil, played: nil, duration: nil)
        func order(_ s: LibrarySort, _ reversed: Bool = false) -> [String] { LibraryOrdering.sorted([a, b, c], by: s, reversed: reversed).map { String($0.file.name.prefix(1)) } }
        XCTAssertEqual(order(.size), ["a", "c", "b"]); XCTAssertEqual(order(.size, true), ["b", "c", "a"])
        XCTAssertEqual(order(.resolution), ["b", "a", "c"]); XCTAssertEqual(order(.resolution, true), ["a", "b", "c"], "unknown stays last when reversed")
        XCTAssertEqual(order(.codec), ["a", "b", "c"]); XCTAssertEqual(order(.codec, true), ["b", "a", "c"])
        XCTAssertEqual(order(.duration), ["a", "b", "c"]); XCTAssertEqual(order(.duration, true), ["b", "a", "c"])
        XCTAssertEqual(order(.recentlyPlayed), ["b", "a", "c"]); XCTAssertEqual(order(.recentlyPlayed, true), ["a", "b", "c"])
        XCTAssertEqual(order(.dateAdded), ["c", "b", "a"]); XCTAssertEqual(order(.dateAdded, true), ["a", "b", "c"])
        XCTAssertEqual(order(.name, true), ["c", "b", "a"])
    }

    func testMusicTagSortsAndAlbumGrouping() {
        let list = [entry("1.flac", dir: "x", facts: song(artist: "Zed", album: "Beta", track: 2, year: 1999)),
                    entry("2.flac", dir: "y", facts: song(artist: "Zed", album: "Beta", track: 1, year: 1999)),
                    entry("3.flac", dir: "z", facts: song(artist: "Amy", album: "Alpha", track: 1, year: 2010, genre: "Jazz")),
                    entry("loose.flac", dir: "z", facts: LibraryFacts())]
        let groups = LibraryOrdering.groups(items: list, folders: [folder], query: "", sort: .album, grouping: .album)
        XCTAssertEqual(groups.map(\.title), ["Alpha · Amy", "Beta · Zed", "No album"])
        XCTAssertEqual(groups[1].items.map(\.file.name), ["2.flac", "1.flac"], "track order inside an album, whatever the folder")
        XCTAssertEqual(LibraryOrdering.sorted(list, by: .year).map(\.file.name), ["3.flac", "1.flac", "2.flac", "loose.flac"])
        XCTAssertEqual(LibraryOrdering.sorted(list, by: .artist).map(\.file.name).first, "3.flac")
        XCTAssertEqual(LibraryOrdering.sorted(list, by: .genre).first?.file.name, "3.flac")
        let byFolder = LibraryOrdering.groups(items: list, folders: [folder], query: "", sort: .name)
        XCTAssertEqual(byFolder.count, 3)
    }

    func testColumnsAreRememberedAndNameStays() {
        XCTAssertEqual(LibraryColumnChoice.decode(nil), LibraryColumn.defaults)
        XCTAssertEqual(LibraryColumnChoice.decode("size,artist,bogus,size,name"), [.name, .size, .artist])
        XCTAssertEqual(LibraryColumnChoice.decode(LibraryColumnChoice.encode([.name, .genre, .year])), [.name, .genre, .year])
        let defaults = MemoryDefaults()
        let base = tmp()
        let m = LibraryModel(store: LibraryStore(directory: base), history: LibraryHistory(directory: base), durations: LibraryDurations(directory: base),
                             posters: LibraryPosters(directory: base), preferences: Preferences(defaults: MemoryDefaults()), defaults: defaults,
                             facts: LibraryFactsStore(directory: base), smartFolders: SmartFolderStore(directory: base), exclusions: LibraryExclusions(directory: base))
        m.columns = [.name, .album, .track]; m.viewMode = .list; m.sort = .size; m.sortReversed = true; m.grouping = .album
        let again = LibraryModel(store: LibraryStore(directory: base), history: LibraryHistory(directory: base), durations: LibraryDurations(directory: base),
                                 posters: LibraryPosters(directory: base), preferences: Preferences(defaults: MemoryDefaults()), defaults: defaults,
                                 facts: LibraryFactsStore(directory: base), smartFolders: SmartFolderStore(directory: base), exclusions: LibraryExclusions(directory: base))
        XCTAssertEqual(again.columns, [.name, .album, .track])
        XCTAssertEqual(again.viewMode, .list); XCTAssertEqual(again.sort, .size); XCTAssertTrue(again.sortReversed); XCTAssertEqual(again.grouping, .album)
    }

    func testCellTextOfEveryColumn() {
        var e = entry("Ep 1.mkv", added: 0, size: 2_000_000, facts: video(1920, 1080), progress: .partway(0.5), played: 86_400, duration: 3600)
        XCTAssertEqual(LibraryColumn.name.text(for: e), "Ep 1")
        XCTAssertEqual(LibraryColumn.duration.text(for: e), "1 h")
        XCTAssertEqual(LibraryColumn.resolution.text(for: e), "1920×1080")
        XCTAssertEqual(LibraryColumn.codec.text(for: e), "HEVC")
        XCTAssertEqual(LibraryColumn.state.text(for: e), "50 %")
        XCTAssertFalse(LibraryColumn.size.text(for: e).isEmpty)
        e.isMissing = true
        XCTAssertEqual(LibraryColumn.state.text(for: e), "Missing")
        XCTAssertEqual(LibraryColumn.track.text(for: entry("a.mkv")), "")
        XCTAssertEqual(LibraryColumnChoice.nameWidth(total: 300, columns: LibraryColumn.allCases), 160)
    }

    func testListLayoutHasOneRowPerFileAndTheSameArithmetic() {
        let layout = LibraryLayout(groupSizes: [3, 0, 2], columns: 6, list: true)
        XCTAssertEqual(layout.columns, 1)
        XCTAssertEqual(layout.rows.count, 2 + 3 + 2)
        XCTAssertEqual(layout.rows[1], .file(group: 0, index: 0))
        XCTAssertEqual(layout.offsets[2] - layout.offsets[1], LibraryLayout.listRowHeight)
        XCTAssertEqual(layout.offset(ofGroup: 2, index: 1), layout.offsets[6])
        let huge = LibraryLayout(groupSizes: [50_000], columns: 1, list: true)
        XCTAssertLessThan(huge.window(offset: 400_000, viewport: 700).count, 60)
        XCTAssertEqual(layout.rowIndex(at: layout.offsets[4] + 1), 4)
    }

    // MARK: Scan control, removal, offline, missing

    func testScanCountsPausesResumesAndStopsKeepingWhatWasFound() async throws {
        let media = tmp("scan")
        for i in 0..<400 { touch(media.appendingPathComponent("d\(i % 20)/f\(i).mkv"), bytes: 1) }
        let f = LibraryFolder(id: UUID(), path: media.path, bookmark: nil, added: Date())
        let control = LibraryScanControl()
        let found = await Task.detached { LibraryScanner.scan(f, control: control) }.value
        XCTAssertEqual(found.count, 400)
        // Stopped at once: partial list, no crash.
        let stopped = LibraryScanControl(); stopped.stop()
        let partial = await Task.detached { LibraryScanner.scan(f, control: stopped) }.value
        XCTAssertLessThan(partial.count, 400)
        // Paused: nothing moves until resumed.
        let paused = LibraryScanControl(); paused.pause()
        let done = LockedCounter()
        let task = Task.detached { let r = LibraryScanner.scan(f, control: paused); done.add(1); return r.count }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(done.value, 0, "a paused scan does not finish")
        paused.resume()
        let count = await task.value
        XCTAssertEqual(count, 400)
    }

    func testRemoveFromLibraryNeverTouchesFilesAndCanBeRestored() async {
        let base = tmp(), media = tmp("rm")
        touch(media.appendingPathComponent("a.mkv")); touch(media.appendingPathComponent("b.mkv"))
        let m = model(base: base)
        m.open(); _ = m.addFolder(media)
        for _ in 0..<200 { await m.deriveNow(); if m.totalFiles == 2, !m.isScanning { break }; try? await Task.sleep(for: .milliseconds(25)) }
        let ids = m.flatIDs
        m.removeFromLibrary([ids[0]])
        await m.deriveNow()
        XCTAssertEqual(m.shownFiles, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ids[0]), "the file is untouched")
        XCTAssertEqual(m.removedCount, 1)
        // Remembered for the next window.
        XCTAssertEqual(LibraryExclusions(directory: base.appendingPathComponent("support")).snapshot, [ids[0]])
        m.restoreRemovedFiles()
        await m.deriveNow()
        XCTAssertEqual(m.shownFiles, 2)
        m.close()
    }

    func testPlayingMissingFilesSkipsThemAndMarksThem() async {
        let base = tmp(), media = tmp("miss")
        touch(media.appendingPathComponent("a.mkv"))
        let m = model(base: base)
        m.open(); _ = m.addFolder(media)
        for _ in 0..<200 { await m.deriveNow(); if m.totalFiles == 1, !m.isScanning { break }; try? await Task.sleep(for: .milliseconds(25)) }
        let id = m.flatIDs[0]
        try? FileManager.default.removeItem(atPath: id)
        let present = await m.existing([id, "/nonexistent/z.mkv"])
        XCTAssertEqual(present, [])
        XCTAssertEqual(m.statusMessage, "2 files are missing and were skipped.")
        await m.deriveNow()
        XCTAssertTrue(m.item(withID: id)?.isMissing == true)
        m.close()
    }

    func testAnEjectedFolderKeepsItsFilesAndDurationsAndComesBack() async throws {
        let base = tmp(), media = tmp("eject")
        for i in 0..<5 { touch(media.appendingPathComponent("f\(i).mkv")) }
        let m = model(base: base)
        m.open(); _ = m.addFolder(media)
        for _ in 0..<200 { await m.deriveNow(); if m.totalFiles == 5, !m.isScanning { break }; try? await Task.sleep(for: .milliseconds(25)) }
        let first = try XCTUnwrap(m.item(withID: m.flatIDs[0])?.file)
        m.durations.store(42, for: first)
        let moved = media.deletingLastPathComponent().appendingPathComponent(media.lastPathComponent + "-away")
        try FileManager.default.moveItem(at: media, to: moved)
        m.noteChanges([media.path])
        for _ in 0..<80 { await m.deriveNow(); if !m.offlineFolderIDs.isEmpty { break }; try? await Task.sleep(for: .milliseconds(25)) }
        await m.deriveNow()
        XCTAssertEqual(m.offlineFolderIDs.count, 1)
        XCTAssertEqual(m.totalFiles, 5, "an ejected disk is not five deletions")
        XCTAssertNotNil(m.durations.duration(for: first))
        XCTAssertTrue(m.item(withID: first.path)?.isMissing == true)
        try FileManager.default.moveItem(at: moved, to: media)
        m.rescan()
        for _ in 0..<200 { await m.deriveNow(); if m.offlineFolderIDs.isEmpty, !m.isScanning { break }; try? await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(m.offlineFolderIDs.isEmpty)
        XCTAssertEqual(m.totalFiles, 5)
        XCTAssertFalse(m.item(withID: first.path)?.isMissing ?? true)
        m.close()
    }

    func testSymlinkLoopsUnreadableFoldersAndFilesVanishingMidScan() throws {
        let media = tmp("hostile")
        touch(media.appendingPathComponent("ok/a.mkv"))
        try FileManager.default.createSymbolicLink(at: media.appendingPathComponent("ok/loop"), withDestinationURL: media)
        try FileManager.default.createSymbolicLink(at: media.appendingPathComponent("self"), withDestinationURL: media.appendingPathComponent("self"))
        let locked = media.appendingPathComponent("locked")
        touch(locked.appendingPathComponent("hidden.mkv"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let f = LibraryFolder(id: UUID(), path: media.path, bookmark: nil, added: Date())
        let started = Date()
        let found = LibraryScanner.scan(f)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(found.map(\.name), ["a.mkv"])
        let control = LibraryScanControl()
        _ = LibraryScanner.scan(f, control: control)
        XCTAssertEqual(control.unreadable, 1, "a folder the scan cannot open is counted, not silently skipped")
        // A file that goes away between listing and reading is simply not listed.
        XCTAssertNil(LibraryScanner.file(at: media.appendingPathComponent("ok/gone.mkv"), in: f))
    }

    func testReadingTheHeadersOfDamagedFilesDoesNotFloodTheLog() throws {
        LogStore.installFFmpegCapture()
        LogStore.shared.clear()
        let media = tmp("junk")
        for i in 0..<60 { touch(media.appendingPathComponent("j\(i).mkv"), bytes: 64) }
        for i in 0..<60 { _ = LibraryFactsReader.read(media.appendingPathComponent("j\(i).mkv")) }
        let noise = LogStore.shared.snapshot().filter { $0.subsystem.hasPrefix("FFmpeg/") }
        XCTAssertEqual(noise.count, 0, "60 damaged files pushed \(noise.count) FFmpeg lines into the log")
    }

    func testFiveThousandItemsDeriveAndListQuickly() async {
        let base = tmp(), media = tmp("big")
        for i in 0..<5000 { touch(media.appendingPathComponent("Show \(i % 20)/Episode \(i).mkv"), bytes: 1) }
        let m = model(base: base)
        m.viewMode = .list
        m.open(); _ = m.addFolder(media)
        for _ in 0..<600 { await m.deriveNow(); if m.totalFiles == 5000, !m.isScanning { break }; try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(m.totalFiles, 5000)
        XCTAssertTrue(m.layout.isList)
        XCTAssertEqual(m.layout.rows.count, 5000 + m.groups.count)
        m.activeSmartFolderID = SmartFolder.unwatched.id
        await m.deriveNow()
        XCTAssertLessThan(m.lastDeriveSeconds, 3)
        XCTAssertEqual(m.shownFiles, 5000)
        m.close()
    }
}

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func add(_ n: Int) { lock.lock(); count += n; lock.unlock() }
}

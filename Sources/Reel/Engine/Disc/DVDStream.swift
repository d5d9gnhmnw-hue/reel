import CDisc
import Foundation

/// A rectangle of a DVD menu button, in the 720 x 480 (or 576) picture's own pixels.
/// Where the disc went by itself (a button, an end command): the player opens that place afresh.
enum DVDDestination: Equatable {
    case menu
    case title(Int, part: Int)
}

struct DVDButtonRect: Equatable {
    var x0: Int, y0: Int, x1: Int, y1: Int
    var number: Int
}

/// A button color from the disc's own tables: the subpicture palette entry and its contrast (0...1).
struct DVDButtonColor: Equatable {
    var red = 1.0, green = 1.0, blue = 1.0, alpha = 0.0
}

/// What a DVD menu shows right now, for the overlay.
struct DVDMenuState: Equatable {
    var inMenu = false
    /// Every button of the picture on screen (the overlay's accessibility elements) and the selected one.
    var buttons: [DVDButtonRect] = []
    var selected = 0
    /// A button was just activated (the overlay shows the "pressed" color for a moment).
    var activated = false
    var selectColor = DVDButtonColor()
    var actionColor = DVDButtonColor()
    /// The disc is holding a still picture (a menu waiting for a choice, a slide).
    var still = false
    var domain = "title"
    /// Height of the picture the rectangles belong to (480 NTSC, 576 PAL).
    var pictureHeight = 480

    var highlight: DVDButtonRect? { buttons.first { $0.number == selected } }
    var buttonCount: Int { buttons.count }
    /// Keys and mouse go to the menu only while it has buttons to choose from.
    var interactive: Bool { inMenu && !buttons.isEmpty }
}

/// A DVD title read through libdvdnav: the byte stream is the MPEG program stream the navigation hands out block by block;
/// events (cells, stills, highlights) are handled here and never reach FFmpeg.
final class DVDStream: DiscStream {
    enum StartMode: Equatable {
        case title(Int, part: Int = 1)
        case menu(Menu)
        enum Menu: Equatable { case root, title }
    }

    let source: DiscSource
    let kind = DiscKind.dvd
    private(set) var layout: DiscLayout
    let titles: [DiscTitle]
    let mode: StartMode
    /// Which menus the disc has (from its tables).
    let menus: DVDMenuAvailability
    /// 1-based title this stream plays (0 while a menu is showing).
    private(set) var titleNumber: Int
    private let mainNumber: Int

    private var nav: OpaquePointer?
    /// Serializes calls from the interface (menu keys, mouse) with each other; the reading thread calls get_next_block
    /// without it, like every libdvdnav player (the library has its own lock for the state that both touch).
    private let navLock = NSRecursiveLock()
    /// Menu presses, arrows and hover, off the main thread: asked before `navLock`, which a slow read may hold.
    private let presses = DVDPressQueue()
    private let block = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
    private var pending = [UInt8]()
    private var pendingOffset = 0

    private let stateLock = NSLock()
    private var produced: Int64 = 0
    private var offsets: [(position: Int64, offset: Double)] = [(0, 0)]
    private var closed = false
    private var skipStill = false
    private var stillActive = false
    private var paddingBurst = 0
    private var opening = true
    private var stillDeadline: Date?
    private var menu = DVDMenuState()
    private var blocksRead = 0, navPacketsSeen = 0, cellsSeen = 0, stillsSeen = 0, readErrors = 0, consecutiveErrors = 0
    private var currentCell = 0
    /// A cell of the title is over, and libdvdnav has not said yet what follows.
    private var isBetweenCells = false
    /// Seconds into the title of the last navigation packet (one every half second or so).
    private var lastTime = 0.0
    private var currentTitleFromNav = 0
    /// The angle and how many there are, as last heard from the disc. The menu bar asks while it is built and must not wait for a read of a scratched disc.
    private var angleNow = (current: 1, total: 1)
    private var ended = false
    /// libdvdnav has stopped, see `playTitle`.
    private var stopped = false
    private var navigatedAway = false
    /// Where the disc went by itself, kept for a player that attaches after it happened.
    var departure: DVDDestination? { stateLock.lock(); defer { stateLock.unlock() }; return _departure }
    private var _departure: DVDDestination?
    /// Someone set `onNavigatedAway`: the player, which opens the new place. Every other reader has nobody to wait for.
    private var hasFollower = false
    private var pendingMenuCall: DVDMenuID_t?
    /// Called on the main queue when the disc moves to another title or menu domain by itself (a menu button chose a title):
    /// the stream layout of the new place differs, so the player opens it afresh.
    var onNavigatedAway: (@MainActor (DVDDestination) -> Void)? {
        didSet { stateLock.lock(); hasFollower = onNavigatedAway != nil; stateLock.unlock() }
    }
    var onMenuChanged: (@MainActor (DVDMenuState) -> Void)?

    init(source: DiscSource, mode: StartMode) throws {
        self.source = source
        self.mode = mode
        _ = DVDLogging.installed
        let structure: DVDStructure
        do { structure = try DVDStructure(path: source.root.path) } catch let failure as DVDStructure.Failure {
            throw DiscError.damaged(failure.message)
        }
        let all = structure.titles()
        guard !all.isEmpty else { throw DiscError.noPlayableTitle }
        titles = all
        menus = structure.menuAvailability()
        var number: Int
        switch mode {
        case .title(let n, _): number = n <= 0 ? (all.first(where: \.isMain)?.id ?? 1) : min(n, all.count)
        case .menu: number = all.first(where: \.isMain)?.id ?? 1
        }
        // Protection check on the title that is about to play (and the main one, which a menu will lead to).
        if structure.isScrambled(title: number) || structure.isScrambled(title: all.first(where: \.isMain)?.id ?? number) {
            throw DiscError.copyProtected
        }
        guard let described = structure.streams(forTitle: number) else { throw DiscError.noPlayableTitle }
        if case .title = mode { titleNumber = number } else { titleNumber = 0 }
        mainNumber = number
        guard let handle = Self.openNavigation(source) else {
            throw DiscError.damaged(DiscLog.shared.lastError ?? "libdvdnav could not open it")
        }
        nav = handle
        let discName = Self.discName(handle: handle, source: source, structure: structure)
        var title = all.first(where: { $0.id == number }) ?? all[0]
        var chapters = Self.chapters(handle: handle, title: number)
        // A menu has no length of its own (it waits for a choice) and no chapters: the title it was started beside is not what plays.
        if case .menu = mode { title.duration = 0; title.chapterCount = 0; chapters = [] }
        layout = DiscLayout(kind: .dvd, discName: discName, title: title, streams: described.streams, chapters: chapters,
                            subpicturePalette: described.palette, videoStandard: described.standard)
        // The byte stream starts with a synthetic sector for every stream the tables name (see DiscStreamBuilder).
        pending = DiscStreamBuilder.syntheticSectors(for: described.streams)
        // Start where asked.
        switch mode {
        case .title:
            // From its beginning also when a scene is named: the player goes to the scene by itself, and a converter wants the whole title.
            guard reel_dvdnav_title_play(handle, Int32(number)) == DVDNAV_STATUS_OK else {
                throw DiscError.damaged(DiscLog.shared.lastError ?? "the title does not start")
            }
        case .menu(let which):
            // libdvdnav only takes a menu call once the disc is running: start the main title and call the menu at its first cell
            // (before any data of it has been read; see `process`).
            guard reel_dvdnav_title_play(handle, Int32(number)) == DVDNAV_STATUS_OK else { throw DiscError.damaged("this disc has no menu to show") }
            pendingMenuCall = which == .root ? DVD_MENU_Root : DVD_MENU_Title
            menu.inMenu = true
            menu.pictureHeight = described.standard == "PAL" ? 576 : 480
        }
    }

    deinit {
        block.deallocate()
        if let nav { reel_dvdnav_close(nav) }
    }

    func close() {
        navLock.lock(); defer { navLock.unlock() }
        stateLock.lock(); closed = true; stateLock.unlock()
        if let n = nav { nav = nil; reel_dvdnav_close(n) }
    }

    private static func openNavigation(_ source: DiscSource) -> OpaquePointer? {
        guard let handle = reel_dvdnav_open(DVDBackupFiles.readablePath(source.root.path), reel_dvdnav_logger()) else { return nil }
        _ = reel_dvdnav_set_readahead_flag(handle, 1)
        _ = reel_dvdnav_set_PGC_positioning_flag(handle, 1)
        return handle
    }

    private var isClosed: Bool { stateLock.lock(); defer { stateLock.unlock() }; return closed }

    // MARK: - Disc facts

    private static func discName(handle: OpaquePointer, source: DiscSource, structure: DVDStructure) -> String {
        var text: UnsafePointer<CChar>?
        if reel_dvdnav_get_title_string(handle, &text) == DVDNAV_STATUS_OK, let text {
            let name = String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return Self.prettify(name) }
        }
        return source.name
    }

    /// "REEL_TEST_DVD" -> "Reel Test Dvd" is worse than keeping what the disc says; only underscores are turned into spaces.
    static func prettify(_ name: String) -> String { name.replacingOccurrences(of: "_", with: " ") }

    static func chapters(handle: OpaquePointer, title: Int) -> [DiscChapterSpec] {
        var times: UnsafeMutablePointer<UInt64>?
        var duration: UInt64 = 0
        let count = Int(reel_dvdnav_describe_title_chapters(handle, Int32(title), &times, &duration))
        guard count > 0, let times else { return [] }
        defer { free(times) }
        var result: [DiscChapterSpec] = []
        var start = 0.0
        for i in 0..<min(count, 999) {
            let end = Double(times[i]) / 90_000
            guard end >= start else { continue }
            result.append(DiscChapterSpec(start: start, end: end, title: nil))
            start = end
        }
        return result
    }

    // MARK: - Reading

    func read(into buffer: UnsafeMutablePointer<UInt8>, capacity: Int, interrupt: IOInterruptToken) -> Int {
        var written = 0
        while written < capacity {
            if pendingOffset < pending.count {
                let n = min(capacity - written, pending.count - pendingOffset)
                pending.withUnsafeBufferPointer { src in (buffer + written).update(from: src.baseAddress! + pendingOffset, count: n) }
                pendingOffset += n
                written += n
                addProduced(Int64(n))
                continue
            }
            if written > 0 && capacity - written < Int(REEL_DVD_BLOCK) { break }
            switch nextBlock(interrupt: interrupt, buffered: written > 0) {
            case .block:
                if capacity - written >= Int(REEL_DVD_BLOCK) {
                    (buffer + written).update(from: block, count: Int(REEL_DVD_BLOCK))
                    written += Int(REEL_DVD_BLOCK)
                    addProduced(Int64(REEL_DVD_BLOCK))
                } else {
                    pending = Array(UnsafeBufferPointer(start: block, count: Int(REEL_DVD_BLOCK)))
                    pendingOffset = 0
                }
            case .event:
                // A navigation event with no data: keep going, but hand back what is already in the buffer first. Not between two cells of a title: the
                // disc has gone on by then, perhaps to its menu, and a jump made before that is known would be made there.
                if written > 0, !isBetweenCells { return written }
            case .end:
                return written > 0 ? written : 0
            case .interrupted:
                return written > 0 ? written : DiscStreamResult.interrupted
            case .failed:
                return written > 0 ? written : -5
            }
        }
        return written
    }

    private func addProduced(_ n: Int64) { stateLock.lock(); produced += n; stateLock.unlock() }

    private enum Next { case block, event, end, interrupted, failed }

    private func nextBlock(interrupt: IOInterruptToken, buffered: Bool) -> Next {
        guard let handle = nav, !isClosed else { return .end }
        stateLock.lock(); let finished = ended; stateLock.unlock()
        stateLock.lock(); let left = navigatedAway, waits = hasFollower && titleNumber == 0; stateLock.unlock()
        if left {                         // nothing more comes from here
            // A title that is over is at its end, for the player (which plays out what it has read first) and for a converter alike.
            // Only the player's menu waits, while the window opens the chosen title.
            guard waits else { return .end }
            if interrupt.isCancelled { return .interrupted }
            usleep(20_000)
            return .event
        }
        if finished { return .end }       // the end stays the end until a seek or restart: FFmpeg may ask again
        var event: Int32 = 0
        var length: Int32 = 0
        let status = reel_dvdnav_get_next_block(handle, block, &event, &length)
        guard status == DVDNAV_STATUS_OK else { return stoppedByItself() ?? recoverFromReadError(handle) }
        consecutiveErrors = 0
        return process(event: event, length: length, handle: handle, interrupt: interrupt, hasBuffered: buffered)
    }

    private func process(event: Int32, length: Int32, handle: OpaquePointer, interrupt: IOInterruptToken, hasBuffered: Bool) -> Next {
        if let wanted = pendingMenuCall, event == DVDNAV_CELL_CHANGE {
            pendingMenuCall = nil
            navLock.lock(); let called = reel_dvdnav_menu_call(handle, wanted); navLock.unlock()
            if called != DVDNAV_STATUS_OK { ended = true; DiscLog.shared.add("libdvdnav: the menu call was refused"); return .end }
            return .event
        }
        if event != DVDNAV_STILL_FRAME, event != DVDNAV_NOP, stillActive { endStillState() }
        if event == DVDNAV_NOP { isBetweenCells = titleNumber != 0 } else if event != DVDNAV_HOP_CHANNEL, event != DVDNAV_VTS_CHANGE, event != DVDNAV_HIGHLIGHT { isBetweenCells = false }
        switch event {
        case DVDNAV_BLOCK_OK:
            blocksRead += 1
            return length == Int32(REEL_DVD_BLOCK) ? .block : .event
        case DVDNAV_NOP:
            return .event
        case DVDNAV_NAV_PACKET:
            navPacketsSeen += 1
            noteNavigationPacket(handle)
            return .event
        case DVDNAV_STILL_FRAME:
            // Data that is already in FFmpeg's buffer goes out first (the picture the still holds must reach the screen);
            // libdvdnav reports the same still again on the next call.
            if hasBuffered { return .event }
            return holdStill(handle, interrupt: interrupt)
        case DVDNAV_WAIT:
            // The disc asks for a moment (a seamless switch, audio finishing); a short sleep, then on.
            if interrupt.isCancelled { return .interrupted }
            usleep(20_000)
            navLock.lock(); _ = reel_dvdnav_wait_skip(handle); navLock.unlock()
            return .event
        case DVDNAV_CELL_CHANGE:
            cellsSeen += 1
            let info = block.withMemoryRebound(to: dvdnav_cell_change_event_t.self, capacity: 1) { $0.pointee }
            // A title ends when its last cell is done. A disc without an end command lets libdvdnav start the program chain again,
            // which would play the title over and over: a cell number that goes back (no seek in between) is that wrap-around.
            if titleNumber != 0, currentCell > 0, Int(info.cellN) <= currentCell, reel_dvdnav_is_domain_vts(handle) != 0 {
                ended = true
                return .end
            }
            currentCell = Int(info.cellN)
            noteCellChange(handle)
            return .event
        case DVDNAV_VTS_CHANGE:
            let info = block.withMemoryRebound(to: dvdnav_vts_change_event_t.self, capacity: 1) { $0.pointee }
            noteDomainChange(handle, newVTS: Int(info.new_vtsN), domain: info.new_domain)
            return .event
        case DVDNAV_HIGHLIGHT:
            noteHighlight(handle)
            return .event
        case DVDNAV_STOP:
            ended = true
            stopped = true
            return .end
        case DVDNAV_HOP_CHANNEL, DVDNAV_SPU_STREAM_CHANGE, DVDNAV_AUDIO_STREAM_CHANGE, DVDNAV_SPU_CLUT_CHANGE:
            return .event
        default:
            return .event
        }
    }

    /// The check in libdvdnav that stopped this disc, nil while it works.
    var stopReason: String? {
        navLock.lock(); defer { navLock.unlock() }
        var reason = [CChar](repeating: 0, count: 240)
        guard let handle = nav, reel_dvdnav_stopped(handle, &reason, Int32(reason.count)) != 0 else { return nil }
        return String(decoding: reason.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    /// libdvdnav met a command it does not accept and is no longer usable (see CDisc/guard.c). At the end of a title that was its end command: the film is
    /// over. Anywhere else the disc cannot be read on. nil when it only failed to read.
    private func stoppedByItself() -> Next? {
        guard let reason = stopReason else { return nil }
        DiscLog.shared.add("libdvdnav stopped at \(String(format: "%.1f", lastTime)) s: \(reason)")
        guard titleNumber != 0, layout.duration > 0, lastTime > layout.duration - 2 else { return .failed }
        ended = true
        return .end
    }

    /// A failed read: skip a little way ahead and try again, a bounded number of times (damaged discs, truncated files).
    private func recoverFromReadError(_ handle: OpaquePointer) -> Next {
        readErrors += 1
        consecutiveErrors += 1
        if consecutiveErrors > 8 || readErrors > 200 { return .failed }
        navLock.lock(); defer { navLock.unlock() }
        var position: UInt32 = 0, total: UInt32 = 0
        guard reel_dvdnav_get_position(handle, &position, &total) == DVDNAV_STATUS_OK else { return .failed }
        let skip: UInt32 = 32 * UInt32(consecutiveErrors)
        if position + skip >= total { ended = true; return .end }
        if reel_dvdnav_sector_search(handle, Int64(position + skip), SEEK_SET) != DVDNAV_STATUS_OK { return .failed }
        return .event
    }

    private func noteNavigationPacket(_ handle: OpaquePointer) {
        guard let pci = reel_dvdnav_get_current_nav_pci(handle) else { return }
        let start = Int64(pci.pointee.pci_gi.vobu_s_ptm)
        let time = reel_dvdnav_get_current_time(handle)
        let offset = Double(time - start) / 90_000
        lastTime = Double(time) / 90_000
        stateLock.lock()
        // Offsets are mostly the same from one VOBU to the next; keep the list short.
        if let last = offsets.last, abs(last.offset - offset) < 0.0005 {
            // unchanged
        } else {
            offsets.append((produced, offset))
            if offsets.count > 4096 { offsets.removeFirst(offsets.count - 4096) }
        }
        stateLock.unlock()
        refreshMenuButtons(handle)
    }

    private func noteAngles(_ handle: OpaquePointer) {
        var current: Int32 = 1, total: Int32 = 1
        _ = reel_dvdnav_get_angle_info(handle, &current, &total)
        stateLock.lock(); angleNow = (Int(current), max(1, Int(total))); stateLock.unlock()
    }

    private func noteCellChange(_ handle: OpaquePointer) {
        noteAngles(handle)
        var title: Int32 = 0, part: Int32 = 0
        _ = reel_dvdnav_current_title_info(handle, &title, &part)
        let inMenu = reel_dvdnav_is_domain_vtsm(handle) != 0 || reel_dvdnav_is_domain_vmgm(handle) != 0 || reel_dvdnav_is_domain_fp(handle) != 0
        stateLock.lock()
        currentTitleFromNav = Int(title)
        let playing = titleNumber
        let alreadyLeft = navigatedAway
        stateLock.unlock()
        guard !alreadyLeft else { return }
        // The stream layout (audio and subpicture tracks) of a menu differs from a title's, so a move between them, or to
        // another title, is a fresh open of that place: the player does that when told here.
        var destination: DVDDestination?
        if inMenu, playing != 0 { destination = .menu }
        else if !inMenu, title > 0, playing == 0 || Int(title) != playing { destination = .title(Int(title), part: max(1, Int(part))) }
        guard let destination else { return }
        stateLock.lock(); navigatedAway = true; _departure = destination; stateLock.unlock()
        if let callback = onNavigatedAway { Task { @MainActor in callback(destination) } }
    }

    private func noteDomainChange(_ handle: OpaquePointer, newVTS: Int, domain: DVDDomain_t) {
        let inMenu = reel_dvdnav_is_domain_vtsm(handle) != 0 || reel_dvdnav_is_domain_vmgm(handle) != 0 || reel_dvdnav_is_domain_fp(handle) != 0
        stateLock.lock()
        menu.inMenu = inMenu
        if !inMenu { menu.buttons = []; menu.selected = 0 }
        menu.domain = reel_dvdnav_is_domain_vts(handle) != 0 ? "title" : "menu"
        let state = menu
        stateLock.unlock()
        if let callback = onMenuChanged { Task { @MainActor in callback(state) } }
    }

    private func noteHighlight(_ handle: OpaquePointer) {
        refreshMenuButtons(handle)
    }

    private static func color(of word: UInt32, palette: [UInt32]) -> DVDButtonColor {
        // [Ci3 Ci2 Ci1 Ci0 A3 A2 A1 A0], four bits each: the first of emphasis 2, emphasis 1, pattern that is visible is the button's color.
        for slot in [3, 2, 1] {
            let alpha = Double((word >> UInt32(4 * slot)) & 0xF) / 15
            guard alpha > 0 else { continue }
            let index = Int((word >> UInt32(16 + 4 * slot)) & 0xF)
            guard palette.indices.contains(index) else { break }
            let value = palette[index]
            let y = Double((value >> 16) & 0xFF), cr = Double((value >> 8) & 0xFF), cb = Double(value & 0xFF)
            func clamp(_ v: Double) -> Double { max(0, min(1, v / 255)) }
            return DVDButtonColor(red: clamp(1.164 * (y - 16) + 1.596 * (cr - 128)),
                                  green: clamp(1.164 * (y - 16) - 0.813 * (cr - 128) - 0.391 * (cb - 128)),
                                  blue: clamp(1.164 * (y - 16) + 2.018 * (cb - 128)), alpha: alpha)
        }
        return DVDButtonColor()
    }

    /// Reads the buttons of the picture on screen (from the navigation pack's button table), the selected one and its colors,
    /// and tells the interface when anything changed.
    private func refreshMenuButtons(_ handle: OpaquePointer) {
        stateLock.lock(); let inMenu = menu.inMenu; stateLock.unlock()
        guard inMenu, let pci = reel_dvdnav_get_current_nav_pci(handle) else { return }
        let infoState = pci.pointee.hli.hl_gi.hli_ss & 3
        let count = infoState == 0 ? 0 : Int(pci.pointee.hli.hl_gi.btn_ns & 0x3F)
        var buttons: [DVDButtonRect] = []
        var select = DVDButtonColor(), action = DVDButtonColor()
        var current: Int32 = 0
        _ = reel_dvdnav_get_current_highlight(handle, &current)
        for n in 0..<min(count, 36) {
            var area = dvdnav_highlight_area_t()
            guard dvdnav_get_highlight_area(pci, Int32(n + 1), 0, &area) == DVDNAV_STATUS_OK, area.ex > area.sx, area.ey > area.sy else { continue }
            buttons.append(DVDButtonRect(x0: Int(area.sx), y0: Int(area.sy), x1: Int(area.ex), y1: Int(area.ey), number: n + 1))
            if Int32(n + 1) == current {
                select = Self.color(of: area.palette, palette: layout.subpicturePalette)
                var pressed = dvdnav_highlight_area_t()
                if dvdnav_get_highlight_area(pci, Int32(n + 1), 1, &pressed) == DVDNAV_STATUS_OK {
                    action = Self.color(of: pressed.palette, palette: layout.subpicturePalette)
                }
            }
        }
        stateLock.lock()
        var next = menu
        next.buttons = buttons
        next.selected = buttons.contains(where: { $0.number == Int(current) }) ? Int(current) : (buttons.first?.number ?? 0)
        if next.selected == Int(current) { next.selectColor = select; next.actionColor = action }
        let changed = next != menu
        menu = next
        stateLock.unlock()
        if changed, let callback = onMenuChanged { Task { @MainActor in callback(next) } }
    }

    /// A still picture (a menu waiting for a button, a slide with a time): while it is held the player still has to see the picture,
    /// so the byte stream gets a "sequence end" for the video decoder (it releases the last picture), then padding sectors:
    /// a burst so a player that is still opening the disc has enough bytes to finish, then a few a second.
    private func holdStill(_ handle: OpaquePointer, interrupt: IOInterruptToken) -> Next {
        stateLock.lock()
        let first = !stillActive
        if first {
            let seconds = block.withMemoryRebound(to: dvdnav_still_event_t.self, capacity: 1) { Int($0.pointee.length) }
            stillActive = true
            stillsSeen += 1
            menu.still = true
            stillDeadline = seconds >= 255 ? nil : Date().addingTimeInterval(Double(seconds))
            skipStill = false
        }
        let deadline = stillDeadline, skip = skipStill
        let state = menu
        stateLock.unlock()
        if first {
            pending = DiscStreamBuilder.stillFlushSector(); pendingOffset = 0
            if let callback = onMenuChanged { Task { @MainActor in callback(state) } }
            return .event
        }
        if interrupt.isCancelled || isClosed { return .interrupted }
        // A player that is still working out the streams is told the data ends here (the picture it needs is all there is);
        // the demuxer lifts that end once it has finished opening (`openingFinished`).
        stateLock.lock(); let probing = opening; stateLock.unlock()
        if probing { return .end }
        if skip || (deadline.map { Date() >= $0 } ?? false) {
            endStillState()
            navLock.lock(); _ = reel_dvdnav_still_skip(handle); navLock.unlock()
            return .event
        }
        var sectors = 1
        if paddingBurst > 0 { sectors = min(16, paddingBurst); paddingBurst -= sectors } else { usleep(100_000) }
        pending = Array((0..<sectors).map { _ in DiscStreamBuilder.paddingSector() }.joined()); pendingOffset = 0
        return .event
    }

    /// The player has finished working out the streams: from here a held still keeps the stream open instead of ending it.
    func openingFinished() { stateLock.lock(); opening = false; stateLock.unlock() }

    private func endStillState() {
        stateLock.lock()
        stillActive = false; menu.still = false; stillDeadline = nil
        let state = menu
        stateLock.unlock()
        if let callback = onMenuChanged { Task { @MainActor in callback(state) } }
    }

    // MARK: - Seeking

    func seek(toSeconds seconds: Double) -> Bool {
        navLock.lock(); defer { navLock.unlock() }
        let reopened = reopenIfStopped()
        guard let handle = nav else { return false }
        pending.removeAll(); pendingOffset = 0
        currentCell = 0
        lastTime = seconds
        // A title that is over (it handed over to its menu, say, or began again) is started afresh before the disc can be asked for a time in it.
        if takeBackDeparture() || reopened, !playTitle(handle, thenJumps: true) { return false }
        // With more than one angle libdvdnav leaves out the first pictures after a jump, up to a second (they may belong to another angle): so a second earlier.
        let early = titleNumber != 0 && layout.title.angleCount > 1 ? 1.0 : 0
        func find(_ time: Double) -> Bool {
            if early > 0, time <= early { return playTitle(handle) }
            // To the nearest tick: a chapter's start cut to the tick before it lies in the cell before, and a picture held there would never end.
            return reel_dvdnav_time_search(handle, UInt64((max(0, time - early) * 90_000).rounded())) == DVDNAV_STATUS_OK
        }
        var ok = find(seconds)
        if !ok {
            // No time map: jump by proportion of the title's sectors.
            var position: UInt32 = 0, total: UInt32 = 0
            if reel_dvdnav_get_position(handle, &position, &total) == DVDNAV_STATUS_OK, total > 0, layout.duration > 0 {
                ok = reel_dvdnav_sector_search(handle, Int64(Double(total) * min(1, seconds / layout.duration)), SEEK_SET) == DVDNAV_STATUS_OK
            }
        }
        // While the disc holds a picture (at the end of a title, on a slide) libdvdnav refuses every jump; it looks for the time once the title was started
        // again. A title may also say that it is longer than its cells are: then its last chapter, and at worst its start. The player reads on from there.
        if !ok, titleNumber != 0, playTitle(handle, thenJumps: true) {
            ok = true
            if !find(seconds), let last = layout.chapters.last { _ = find(last.end - 0.05) }
        }
        if ok { stateLock.lock(); ended = false; stateLock.unlock() }
        return ok
    }

    func restart() -> Bool {
        navLock.lock(); defer { navLock.unlock() }
        _ = reopenIfStopped()
        guard let handle = nav else { return false }
        pending.removeAll(); pendingOffset = 0
        currentCell = 0
        lastTime = 0
        _ = takeBackDeparture()
        stateLock.lock(); ended = false; stateLock.unlock()
        if case .title = mode { return playTitle(handle) }
        if case .menu(let which) = mode { return reel_dvdnav_menu_call(handle, which == .root ? DVD_MENU_Root : DVD_MENU_Title) == DVDNAV_STATUS_OK }
        return false
    }

    /// A title that libdvdnav stopped (see `stoppedByItself`) is opened again before it goes anywhere: a film whose end command is the fault can still be
    /// played again, looped and wound back while its last minute plays. Called with the lock held while nobody reads.
    private func reopenIfStopped() -> Bool {
        guard titleNumber != 0, let old = nav, reel_dvdnav_stopped(old, nil, 0) != 0, let fresh = Self.openNavigation(source) else { return false }
        nav = fresh
        stopped = false
        reel_dvdnav_close(old)
        return true
    }

    /// Starts the title from its beginning. Once it has stopped, libdvdnav counts its jumps from zero again and can take the new place for the one it
    /// stopped at: nothing is read then. So it forgets that place first. A picture it holds it would go on holding in the new place, without reading
    /// anything there: going to the start of the chapter lets go of it (`dvdnav_still_skip` does too, but then the next held picture is left out).
    /// The angle is kept.
    /// `thenJumps`: a jump follows before anything is read. In a title with more than one angle libdvdnav looks at the new place at once, and it opens the film
    /// only when it is read: it has to have come to the first cell, or the app ends there.
    private func playTitle(_ handle: OpaquePointer, thenJumps: Bool = false) -> Bool {
        if stopped { stopped = false; _ = reel_dvdnav_reset(handle) } else { _ = reel_dvdnav_top_pg_search(handle) }
        guard reel_dvdnav_title_play(handle, Int32(titleNumber)) == DVDNAV_STATUS_OK else { return false }
        let angle = currentAngle().current
        if angle > 1 { _ = reel_dvdnav_angle_change(handle, Int32(angle)) }
        var event: Int32 = 0, length: Int32 = 0
        for _ in 0..<8 where thenJumps && event != DVDNAV_CELL_CHANGE {
            guard reel_dvdnav_get_next_block(handle, block, &event, &length) == DVDNAV_STATUS_OK else { break }
            if event == DVDNAV_VTS_CHANGE { noteDomainChange(handle, newVTS: 0, domain: DVD_DOMAIN_VTSTitle) }   // back from the menu
        }
        return true
    }

    /// Forgets that the title ended, by going somewhere else or by itself; true when it had.
    private func takeBackDeparture() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        guard titleNumber != 0, navigatedAway || ended else { return false }
        navigatedAway = false; _departure = nil; ended = false
        return true
    }

    func timelineOffset(atBytePosition position: Int64) -> Double {
        stateLock.lock(); defer { stateLock.unlock() }
        var low = 0, high = offsets.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if offsets[mid].position <= position { low = mid } else { high = mid - 1 }
        }
        return offsets[low].offset
    }

    // MARK: - Menus and chapters (called from the interface)

    var holdsPicture: Bool { menuState.still }
    var menuState: DVDMenuState { stateLock.lock(); defer { stateLock.unlock() }; return menu }

    enum Direction { case up, down, left, right }

    func callMenu(_ which: StartMode.Menu) -> Bool {
        navLock.lock(); defer { navLock.unlock() }
        guard let handle = nav else { return false }
        return reel_dvdnav_menu_call(handle, which == .root ? DVD_MENU_Root : DVD_MENU_Title) == DVDNAV_STATUS_OK
    }

    func goUp() -> Bool {
        navLock.lock(); defer { navLock.unlock() }
        guard let handle = nav else { return false }
        return reel_dvdnav_go_up(handle) == DVDNAV_STATUS_OK
    }

    func moveSelection(_ direction: Direction) { presses.run { [self] in moveNow(direction) } }

    private func moveNow(_ direction: Direction) {
        navLock.lock(); defer { navLock.unlock() }
        guard let handle = nav, let pci = reel_dvdnav_get_current_nav_pci(handle) else { return }
        switch direction {
        case .up: _ = reel_dvdnav_upper_button_select(handle, pci)
        case .down: _ = reel_dvdnav_lower_button_select(handle, pci)
        case .left: _ = reel_dvdnav_left_button_select(handle, pci)
        case .right: _ = reel_dvdnav_right_button_select(handle, pci)
        }
    }

    func activateSelection() { activate(button: nil) }

    /// Presses `button` (selecting it first), or the selected one when nil.
    func activate(button: Int?) { presses.run(press: true) { [self] in activateNow(button) } }

    private func activateNow(_ button: Int?) {
        navLock.lock()
        guard let handle = nav, let pci = reel_dvdnav_get_current_nav_pci(handle) else { navLock.unlock(); return }
        if let button { _ = reel_dvdnav_button_select_and_activate(handle, pci, Int32(button)) } else { _ = reel_dvdnav_button_activate(handle, pci) }
        navLock.unlock()
        stateLock.lock(); skipStill = true; menu.activated = true; let state = menu; stateLock.unlock()
        if let callback = onMenuChanged { Task { @MainActor in callback(state) } }
        // The "pressed" color shows for a moment (the menu may stay when the button did nothing).
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.stateLock.lock(); self.menu.activated = false; let state = self.menu; self.stateLock.unlock()
            if let callback = self.onMenuChanged { Task { @MainActor in callback(state) } }
        }
    }

    /// Selects `button` (the mouse is over it).
    func select(button: Int) { presses.run { [self] in selectNow(button) } }

    private func selectNow(_ button: Int) {
        navLock.lock(); defer { navLock.unlock() }
        guard let handle = nav, let pci = reel_dvdnav_get_current_nav_pci(handle) else { return }
        _ = reel_dvdnav_button_select(handle, pci, Int32(button))
    }

    /// Mouse position in the picture's pixels; selects the button under it (and activates it when `activate`).
    func pointer(x: Int, y: Int, activate: Bool) {
        navLock.lock(); defer { navLock.unlock() }
        guard let handle = nav, let pci = reel_dvdnav_get_current_nav_pci(handle) else { return }
        if activate {
            _ = reel_dvdnav_mouse_activate(handle, pci, Int32(x), Int32(y))
            stateLock.lock(); skipStill = true; stateLock.unlock()
        } else {
            _ = reel_dvdnav_mouse_select(handle, pci, Int32(x), Int32(y))
        }
    }

    /// Skips a still picture that is waiting (the "Continue" a still frame needs when it has no buttons).
    func skipCurrentStill() {
        stateLock.lock(); skipStill = true; stateLock.unlock()
    }

    func angleCount(of title: Int) -> Int {
        navLock.lock(); defer { navLock.unlock() }
        guard let handle = nav else { return 1 }
        var angles: Int32 = 1
        _ = reel_dvdnav_get_number_of_angles(handle, Int32(title), &angles)
        return max(1, Int(angles))
    }

    func angles() -> (current: Int, total: Int) { currentAngle() }

    func currentAngle() -> (current: Int, total: Int) { stateLock.lock(); defer { stateLock.unlock() }; return angleNow }

    @discardableResult
    func setAngle(_ angle: Int) -> Bool {
        navLock.lock(); defer { navLock.unlock() }
        guard let handle = nav else { return false }
        guard reel_dvdnav_angle_change(handle, Int32(angle)) == DVDNAV_STATUS_OK else { return false }
        noteAngles(handle)
        return true
    }

    /// Tests only: keeps everybody else from the disc while `body` runs, as a read that takes long does.
    func holdingDisc(_ body: () -> Void) { navLock.lock(); defer { navLock.unlock() }; body() }

    // MARK: - Statistics

    func statistics() -> [String] {
        stateLock.lock(); defer { stateLock.unlock() }
        var lines = ["DVD (libdvdnav) · title \(titleNumber == 0 ? "menu" : String(titleNumber)) · \(blocksRead) sectors read · \(cellsSeen) cells · \(navPacketsSeen) navigation packs"]
        if stillsSeen > 0 { lines.append("still pictures: \(stillsSeen)") }
        if readErrors > 0 { lines.append("read errors skipped: \(readErrors)") }
        return lines
    }
}

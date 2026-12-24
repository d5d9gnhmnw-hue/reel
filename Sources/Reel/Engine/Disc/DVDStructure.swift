import CDisc
import Foundation

enum DVDLogging {
    /// Routes libdvdread's and libdvdnav's diagnostics into DiscLog (kept for the failure message and the info sheet).
    static let installed: Void = {
        reel_disc_set_log_sink { line in
            if let line { DiscLog.shared.add(String(cString: line)) }
        }
    }()
}

/// The structure of a DVD-Video disc read with libdvdread: its titles, chapters, angles, audio and subpicture streams.
/// Opening parses the IFO files, so this runs inside DiscGuard's helper process for anything that is not already trusted.
final class DVDStructure {
    let path: String
    private var reader: OpaquePointer?
    private var vmg: UnsafeMutablePointer<ifo_handle_t>?
    private var vtsHandles: [Int: UnsafeMutablePointer<ifo_handle_t>] = [:]

    /// Sentence for a disc that does not parse.
    struct Failure: Error { let message: String }

    init(path: String) throws {
        self.path = path
        _ = DVDLogging.installed
        guard let r = DVDOpen2(nil, reel_dvdread_logger(), DVDBackupFiles.readablePath(path)) else {
            throw Failure(message: DiscLog.shared.lastError ?? "it has no DVD-Video structure")
        }
        reader = r
        guard let handle = ifoOpen(r, 0) else {
            DVDClose(r); reader = nil
            throw Failure(message: "VIDEO_TS.IFO is missing or damaged")
        }
        vmg = handle
    }

    deinit {
        for (_, h) in vtsHandles { ifoClose(h) }
        if let vmg { ifoClose(vmg) }
        if let reader { DVDClose(reader) }
    }

    private var dvd: OpaquePointer { reader! }

    var titleSetCount: Int { Int(vmg?.pointee.vmgi_mat?.pointee.vmg_nr_of_title_sets ?? 0) }

    /// Region bits of the disc: bit n set means region n+1 may NOT play it. Reel plays every region; this is for the info sheet.
    var prohibitedRegions: [Int] {
        guard let cat = vmg?.pointee.vmgi_mat?.pointee.vmg_category else { return [] }
        let mask = Int((cat >> 16) & 0xFF)
        return (0..<8).filter { mask & (1 << $0) != 0 }.map { $0 + 1 }
    }

    var discTitle: String? {
        guard let mat = vmg?.pointee.vmgi_mat else { return nil }
        let id = withUnsafeBytes(of: mat.pointee.provider_identifier) { raw -> String in
            String(decoding: raw.prefix(32).prefix(while: { $0 != 0 }), as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        return id.isEmpty ? nil : id
    }

    private func vts(_ number: Int) -> UnsafeMutablePointer<ifo_handle_t>? {
        if let cached = vtsHandles[number] { return cached }
        guard number >= 1, number <= max(titleSetCount, 1) && number <= 99, let h = ifoOpen(dvd, Int32(number)) else { return nil }
        vtsHandles[number] = h
        return h
    }

    static func seconds(_ t: dvd_time_t) -> Double {
        func bcd(_ v: UInt8) -> Double { Double((v >> 4) & 0xF) * 10 + Double(v & 0xF) }
        let fps: Double = (t.frame_u >> 6) == 1 ? 25 : ((t.frame_u >> 6) == 3 ? 29.97 : 25)
        let frames = bcd(t.frame_u & 0x3F)
        // Hours above 99 or minutes above 59 are not BCD a real disc writes; treat the field as damaged rather than trusting it.
        return bcd(t.hour) * 3600 + min(bcd(t.minute), 59) * 60 + min(bcd(t.second), 59) + frames / fps
    }

    /// One entry per DVD title, with the "fake title" guards of VLC's and HandBrake's main-title heuristics.
    func titles() -> [DiscTitle] {
        guard let vmg, let table = vmg.pointee.tt_srpt else { return [] }
        let count = min(Int(table.pointee.nr_of_srpts), 99 * 99)
        var result: [DiscTitle] = []
        var seenCells = Set<UInt64>()
        for index in 0..<count {
            let info = table.pointee.title[index]
            let setNumber = Int(info.title_set_nr), ttn = Int(info.vts_ttn)
            var title = DiscTitle(id: index + 1, playlist: nil, duration: 0, chapterCount: Int(info.nr_of_ptts), angleCount: max(1, Int(info.nr_of_angles)))
            guard let ifo = vts(setNumber), let ptt = ifo.pointee.vts_ptt_srpt, let pgcit = ifo.pointee.vts_pgcit,
                  ttn >= 1, ttn <= Int(ptt.pointee.nr_of_srpts), ptt.pointee.title[ttn - 1].nr_of_ptts > 0 else {
                title.caution = "damaged"
                result.append(title)
                continue
            }
            let pgcn = Int(ptt.pointee.title[ttn - 1].ptt[0].pgcn)
            guard pgcn >= 1, pgcn <= Int(pgcit.pointee.nr_of_pgci_srp), let pgc = pgcit.pointee.pgci_srp[pgcn - 1].pgc else {
                title.caution = "damaged"
                result.append(title)
                continue
            }
            title.duration = Self.seconds(pgc.pointee.playback_time)
            // The fake-title trick: many titles that play the same cells, or cells that repeat inside one title.
            var cells = Set<UInt32>()
            var repeated = false
            var key: UInt64 = UInt64(setNumber) << 40
            for c in 0..<Int(pgc.pointee.nr_of_cells) {
                let cell = pgc.pointee.cell_playback[c]
                if cell.block_type == 1 && cell.block_mode != 1 && cell.block_mode != 0 { continue }   // other angles of a block
                if !cells.insert(cell.first_sector).inserted { repeated = true }
                key = key &* 1_099_511_628_211 &+ UInt64(cell.first_sector)
            }
            if repeated { title.caution = "repeats itself" }
            else if !seenCells.insert(key).inserted && pgc.pointee.nr_of_cells > 0 { title.caution = "plays the same video as an earlier title" }
            else if title.duration < 30 { title.caution = "very short" }
            result.append(title)
        }
        // Main title: the longest without a caution (the first of equals); when everything has a caution, the longest of all.
        // "Very short" is only a soft caution: a short disc (a trailer reel) still has a main title, but a repeat never does.
        let clean = result.filter { $0.caution == nil }
        let pool = clean.isEmpty ? result.filter { $0.caution == "very short" } : clean
        if let main = (pool.isEmpty ? result : pool).max(by: { $0.duration < $1.duration || ($0.duration == $1.duration && $0.id > $1.id) }),
           let at = result.firstIndex(where: { $0.id == main.id }) {
            result[at].isMain = true
        }
        return result
    }

    /// Streams of one title as the title set's tables describe them.
    func streams(forTitle number: Int) -> (streams: [DiscStreamSpec], standard: String, palette: [UInt32])? {
        guard let vmg, let table = vmg.pointee.tt_srpt, number >= 1, number <= Int(table.pointee.nr_of_srpts) else { return nil }
        let info = table.pointee.title[number - 1]
        guard let ifo = vts(Int(info.title_set_nr)), let mat = ifo.pointee.vtsi_mat else { return nil }
        var specs: [DiscStreamSpec] = []
        let video = mat.pointee.vts_video_attr
        let pal = video.video_format == 1
        let height = pal ? 576 : 480
        let width: Int
        switch video.picture_size {
        case 0: width = 720
        case 1: width = 704
        default: width = 352
        }
        var v = DiscStreamSpec(kind: .video, codec: video.mpeg_version == 0 ? "mpeg1video" : "mpeg2video", streamID: 0x1E0)
        v.width = width
        v.height = video.picture_size == 3 ? height / 2 : height
        v.frameRate = pal ? 25 : 29.97
        v.aspectWide = video.display_aspect_ratio == 3
        specs.append(v)

        var pgc: UnsafeMutablePointer<pgc_t>?
        if let ptt = ifo.pointee.vts_ptt_srpt, let pgcit = ifo.pointee.vts_pgcit {
            let ttn = Int(info.vts_ttn)
            if ttn >= 1, ttn <= Int(ptt.pointee.nr_of_srpts), ptt.pointee.title[ttn - 1].nr_of_ptts > 0 {
                let pgcn = Int(ptt.pointee.title[ttn - 1].ptt[0].pgcn)
                if pgcn >= 1, pgcn <= Int(pgcit.pointee.nr_of_pgci_srp) { pgc = pgcit.pointee.pgci_srp[pgcn - 1].pgc }
            }
        }
        let audioCount = min(Int(mat.pointee.nr_of_vts_audio_streams), 8)
        withUnsafePointer(to: mat.pointee.vts_audio_attr) { tuple in
            tuple.withMemoryRebound(to: audio_attr_t.self, capacity: 8) { attrs in
                for i in 0..<audioCount {
                    let a = attrs[i]
                    // The program-stream id comes from the PGC's audio control word (physical stream number), else the position.
                    var physical = i
                    if let pgc {
                        let control = withUnsafeBytes(of: pgc.pointee.audio_control) { $0.load(fromByteOffset: i * 2, as: UInt16.self) }
                        if control & 0x8000 != 0 { physical = Int((control >> 8) & 7) }
                        else if pgc.pointee.nr_of_programs > 0 { continue }   // this stream is not offered in this title
                    }
                    var spec: DiscStreamSpec
                    switch a.audio_format {
                    case 0: spec = DiscStreamSpec(kind: .audio, codec: "ac3", streamID: 0x80 + physical)
                    case 2, 3: spec = DiscStreamSpec(kind: .audio, codec: "mp2", streamID: 0x1C0 + physical)
                    case 4: spec = DiscStreamSpec(kind: .audio, codec: "pcm_dvd", streamID: 0xA0 + physical)
                    case 6: spec = DiscStreamSpec(kind: .audio, codec: "dts", streamID: 0x88 + physical)
                    default: continue
                    }
                    spec.channels = Int(a.channels) + 1
                    spec.sampleRate = a.sample_frequency == 1 ? 96000 : 48000
                    spec.language = Self.languageCode(a.lang_code)
                    if a.code_extension == 2 { spec.title = "Visually impaired" }
                    if a.code_extension == 3 || a.code_extension == 4 { spec.title = "Director's commentary" }
                    spec.isDefault = specs.filter({ $0.kind == .audio }).isEmpty
                    specs.append(spec)
                }
            }
        }
        let subpCount = min(Int(mat.pointee.nr_of_vts_subp_streams), 32)
        withUnsafePointer(to: mat.pointee.vts_subp_attr) { tuple in
            tuple.withMemoryRebound(to: subp_attr_t.self, capacity: 32) { attrs in
                for i in 0..<subpCount {
                    let s = attrs[i]
                    var physical = i
                    if let pgc {
                        let control = withUnsafeBytes(of: pgc.pointee.subp_control) { $0.load(fromByteOffset: i * 4, as: UInt32.self) }
                        if control & 0x8000_0000 != 0 {
                            physical = Int((v.aspectWide ? control >> 16 : control >> 24) & 0x1F)
                        } else if pgc.pointee.nr_of_programs > 0 { continue }
                    }
                    var spec = DiscStreamSpec(kind: .subtitle, codec: "dvd_subtitle", streamID: 0x20 + physical)
                    spec.language = Self.languageCode(s.lang_code)
                    spec.width = 720; spec.height = height
                    if s.code_extension == 9 { spec.isForced = true; spec.title = "Forced" }
                    if s.code_extension == 5 || s.code_extension == 6 || s.code_extension == 7 { spec.title = "Closed captions" }
                    if s.code_extension == 13 || s.code_extension == 14 || s.code_extension == 15 { spec.title = "Director's commentary" }
                    specs.append(spec)
                }
            }
        }
        var palette: [UInt32] = []
        if let pgc { palette = withUnsafeBytes(of: pgc.pointee.palette) { raw in (0..<16).map { raw.load(fromByteOffset: $0 * 4, as: UInt32.self) } } }
        return (specs, pal ? "PAL" : "NTSC", palette)
    }

    /// "en" for 0x656E; nil for the "not specified" code zero.
    static func languageCode(_ raw: UInt16) -> String? {
        guard raw != 0, raw != 0xFFFF else { return nil }
        let bytes = [UInt8(raw >> 8), UInt8(raw & 0xFF)]
        guard bytes.allSatisfy({ $0 >= 0x61 && $0 <= 0x7A }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Where the title's VOB data sits, to sample it for scrambling: the VTS number and the sector count.
    func titleVOB(forTitle number: Int) -> (titleSet: Int, sectors: Int64)? {
        guard let vmg, let table = vmg.pointee.tt_srpt, number >= 1, number <= Int(table.pointee.nr_of_srpts) else { return nil }
        let set = Int(table.pointee.title[number - 1].title_set_nr)
        guard let ifo = vts(set), let mat = ifo.pointee.vtsi_mat else { return nil }
        let last = Int64(mat.pointee.vts_last_sector), ifoSectors = Int64(mat.pointee.vtsi_last_sector) + 1
        return (set, max(0, last - ifoSectors * 2))
    }

    /// True when the title's VOB data carries the scrambling bits.
    func isScrambled(title number: Int) -> Bool {
        guard let (set, sectors) = titleVOB(forTitle: number), sectors > 4,
              let file = DVDOpenFile(dvd, Int32(set), DVD_READ_TITLE_VOBS) else { return false }
        defer { DVDCloseFile(file) }
        var buffer = [UInt8](repeating: 0, count: Int(REEL_DVD_BLOCK) * 4)
        let total = Int64(DVDFileSize(file))
        guard total > 4 else { return false }
        var checked = 0, scrambled = 0
        for spot in Set([0, total / 3, total / 2, (total * 5) / 6].map { max(0, min($0, total - 4)) }).sorted() {
            let got = buffer.withUnsafeMutableBufferPointer { DVDReadBlocks(file, Int32(truncatingIfNeeded: spot), 4, $0.baseAddress) }
            guard got > 0 else { continue }
            for i in 0..<Int(got) {
                let start = i * Int(REEL_DVD_BLOCK)
                let sector = Array(buffer[start..<start + Int(REEL_DVD_BLOCK)])
                guard sector[0] == 0, sector[1] == 0, sector[2] == 1, sector[3] == 0xBA else { continue }
                if sector[38] == 0, sector[39] == 0, sector[40] == 1, sector[41] == 0xBF { continue }
                checked += 1
                if reel_dvd_sector_is_scrambled(sector) != 0 { scrambled += 1 }
            }
        }
        return checked > 0 && scrambled * 2 >= checked
    }
}

/// Which menus a disc has (from the IFO tables, not by trying them).
struct DVDMenuAvailability: Equatable {
    var title = false
    var root = false
    /// Some menu chain names a "go up" chain.
    var goUp = false
    var any: Bool { title || root }
}

extension DVDStructure {
    func menuAvailability() -> DVDMenuAvailability {
        var result = DVDMenuAvailability()
        func scan(_ table: UnsafeMutablePointer<pgci_ut_t>?, vmgm: Bool) {
            guard let table else { return }
            for l in 0..<Int(min(table.pointee.nr_of_lus, 64)) {
                guard let unit = table.pointee.lu?[l].pgcit else { continue }
                for j in 0..<Int(min(unit.pointee.nr_of_pgci_srp, 255)) {
                    let entry = unit.pointee.pgci_srp[j]
                    if let pgc = entry.pgc, pgc.pointee.goup_pgc_nr != 0 { result.goUp = true }
                    guard entry.entry_id & 0x80 != 0 else { continue }
                    switch entry.entry_id & 0x0F {
                    case 2 where vmgm: result.title = true
                    case 3: result.root = true
                    default: break
                    }
                }
            }
        }
        scan(vmg?.pointee.pgci_ut, vmgm: true)
        for n in 1...max(1, min(titleSetCount, 99)) {
            if let handle = vts(n) { scan(handle.pointee.pgci_ut, vmgm: false) }
        }
        return result
    }
}

extension DVDStructure {
    /// RGB palette text libavcodec's DVD subtitle decoder reads from its extradata ("palette: rrggbb, ...").
    static func subtitleExtradata(palette: [UInt32], width: Int, height: Int) -> Data {
        func rgb(_ word: UInt32) -> String {
            let y = Double((word >> 16) & 0xFF), cr = Double((word >> 8) & 0xFF), cb = Double(word & 0xFF)
            func clamp(_ v: Double) -> Int { Int(max(0, min(255, v.rounded()))) }
            let r = 1.164 * (y - 16) + 1.596 * (cr - 128)
            let g = 1.164 * (y - 16) - 0.813 * (cr - 128) - 0.391 * (cb - 128)
            let b = 1.164 * (y - 16) + 2.018 * (cb - 128)
            return String(format: "%02x%02x%02x", clamp(r), clamp(g), clamp(b))
        }
        var text = "size: \(width)x\(height)\n"
        if palette.count == 16 { text += "palette: " + palette.map(rgb).joined(separator: ", ") + "\n" }
        return Data(text.utf8)
    }
}

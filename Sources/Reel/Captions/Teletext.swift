import Foundation

/// DVB Teletext subtitles (ETS 300 706, level 1 presentation, carried as EN 301 775 data units in PES packets), decoded without a library.
///
/// What is handled: Hamming 8/4 with single-bit correction (page, subcode, flags, magazine and row addresses), odd parity text rows, the national option
/// subsets of the Latin G0 set that the page header selects, alpha colors, start box and end box, parity errors (the character is dropped), erase page,
/// serial and parallel magazines, subtitle page selection from the program map's teletext descriptor (or the first page flagged as a subtitle).
/// What is not: packets X/26 (enhancement: accents drawn over letters, other character sets), X/27 and X/28 (links, character set designation), mosaic
/// graphics, double-size characters (drawn at normal size), flash. Pages therefore show their plain letters; a language that needs the enhancement set
/// (Cyrillic, Greek, Arabic, Hebrew) is not shown correctly.
enum TeletextHamming {
    /// Data nibble by byte value, with single-bit errors corrected; nil where two or more bits are wrong.
    static let table: [Int8] = {
        let valid: [UInt8] = [0x15, 0x02, 0x49, 0x5E, 0x64, 0x73, 0x38, 0x2F, 0xD0, 0xC7, 0x8C, 0x9B, 0xA1, 0xB6, 0xFD, 0xEA]
        var out = [Int8](repeating: -1, count: 256)
        for (nibble, code) in valid.enumerated() {
            out[Int(code)] = Int8(nibble)
            for bit in 0..<8 where out[Int(code ^ UInt8(1 << bit))] == -1 { out[Int(code ^ UInt8(1 << bit))] = Int8(nibble) }
        }
        return out
    }()

    static func decode(_ byte: UInt8) -> Int? { let v = table[Int(byte)]; return v < 0 ? nil : Int(v) }

    /// The reverse of the bit order a data unit uses on the wire (EN 301 775 sends the least significant bit first).
    static let reversed: [UInt8] = (0..<256).map { b in var r: UInt8 = 0; for k in 0..<8 where b & (1 << k) != 0 { r |= 0x80 >> UInt8(k) }; return r }
}

enum TeletextCharacters {
    /// Positions of the national option replacements in the Latin G0 set.
    static let positions: [UInt8] = [0x23, 0x24, 0x40, 0x5B, 0x5C, 0x5D, 0x5E, 0x5F, 0x60, 0x7B, 0x7C, 0x7D, 0x7E]

    /// Replacement strings by the national option bits (C12 is the least significant bit): English, German, Swedish/Finnish/Hungarian, Italian, French,
    /// Portuguese/Spanish, Czech/Slovak. Option 7 is read as English.
    static let subsets: [[Character]] = [
        ["£", "$", "@", "←", "½", "→", "↑", "#", "―", "¼", "‖", "¾", "÷"],
        ["#", "$", "§", "Ä", "Ö", "Ü", "^", "_", "°", "ä", "ö", "ü", "ß"],
        ["#", "¤", "É", "Ä", "Ö", "Å", "Ü", "_", "é", "ä", "ö", "å", "ü"],
        ["£", "$", "é", "°", "ç", "→", "↑", "#", "ù", "à", "ò", "è", "ì"],
        ["é", "ï", "à", "ë", "ê", "ù", "î", "#", "è", "â", "ô", "û", "ç"],
        ["ç", "$", "¡", "á", "é", "í", "ó", "ú", "¿", "ü", "ñ", "è", "à"],
        ["#", "ů", "č", "ť", "ž", "ý", "í", "ř", "é", "á", "ě", "ú", "š"],
    ]

    static func character(_ code: UInt8, option: Int) -> Character {
        let subset = subsets[option >= 0 && option < subsets.count ? option : 0]
        if let i = positions.firstIndex(of: code) { return subset[i] }
        if code == 0x7F { return "■" }
        return Character(UnicodeScalar(code))
    }
}

/// The pages a stream's teletext descriptor lists: entries of two bytes, (type << 3 | magazine) and the page number in BCD.
struct TeletextPageSelection: Equatable {
    var magazine: Int     // 1...8
    var page: Int         // 0x00...0xFF as the two BCD digits

    /// The first subtitle page (type 2) or hearing-impaired subtitle page (type 5) of the descriptor's bytes, nil when it lists none.
    static func firstSubtitlePage(inDescriptor bytes: [UInt8]) -> TeletextPageSelection? {
        var i = 0
        while i + 2 <= bytes.count {
            let type = Int(bytes[i] >> 3), magazine = Int(bytes[i] & 7)
            if type == 2 || type == 5 { return TeletextPageSelection(magazine: magazine == 0 ? 8 : magazine, page: Int(bytes[i + 1])) }
            i += 2
        }
        return nil
    }
}

final class TeletextDecoder {
    struct Statistics: Equatable {
        var dataUnits = 0
        var pagesShown = 0
        var parityErrors = 0
        var hammingErrors = 0
    }

    private(set) var statistics = Statistics()
    private var wanted: TeletextPageSelection?
    /// The page being received, with the time its header came.
    private var receiving = false
    private var rows = [[UInt8]](repeating: [], count: 25)
    private var pageStart = 0.0
    private var national = 0
    private var inhibited = false
    private var activeMagazine = 0
    private var shown: CaptionSnapshot?
    private var lastTime = 0.0
    var cuesMade: Int { statistics.pagesShown }

    /// `page` nil: the first page whose header has the subtitle flag (C6).
    init(page: TeletextPageSelection?) { wanted = page }

    func flush() {
        receiving = false
        rows = [[UInt8]](repeating: [], count: 25)
        shown = nil
    }

    /// One PES packet: data identifier 0x10...0x1F, then data units (id, length, payload). Units 0x02 and 0x03 carry 44 bytes of teletext.
    func decode(packet data: UnsafeBufferPointer<UInt8>, at time: Double) -> [SubtitleCue] {
        guard time.isFinite, data.count >= 3, data[0] >= 0x10, data[0] <= 0x1F else { return [] }
        lastTime = time
        var cues: [SubtitleCue] = []
        var i = 1
        var units = 0
        while i + 2 <= data.count, units < 256 {
            let id = data[i], length = Int(data[i + 1])
            let body = i + 2
            guard body + length <= data.count else { break }
            units += 1
            if (id == 0x02 || id == 0x03), length == 44 {
                statistics.dataUnits += 1
                cues += line(UnsafeBufferPointer(rebasing: data[(body + 1)..<(body + 44)]), at: time)
            }
            i = body + length
        }
        return cues
    }

    /// Anything received but not yet closed by a next header is shown now (the stream ended or a bounded read did).
    func finish(at time: Double) -> [SubtitleCue] { receiving ? closePage() : [] }

    // MARK: Lines

    /// `bytes`: the framing code and 42 more bytes, still in wire bit order.
    private func line(_ bytes: UnsafeBufferPointer<UInt8>, at time: Double) -> [SubtitleCue] {
        guard bytes.count >= 43, bytes[0] == 0xE4 else { return [] }
        let r = TeletextHamming.reversed
        guard let a1 = TeletextHamming.decode(r[Int(bytes[1])]), let a2 = TeletextHamming.decode(r[Int(bytes[2])]) else { statistics.hammingErrors += 1; return [] }
        var magazine = a1 & 7
        if magazine == 0 { magazine = 8 }
        let row = (a1 >> 3) | (a2 << 1)
        let payload = (3..<43).map { r[Int(bytes[$0])] }              // 40 bytes in natural bit order
        if row == 0 { return header(payload, magazine: magazine, at: time) }
        guard receiving, magazine == activeMagazine, row <= 23 else { return [] }
        rows[row] = payload
        return []
    }

    private func header(_ p: [UInt8], magazine: Int, at time: Double) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        // A header of the same magazine (or any header in serial mode, which is read below) ends the page being received.
        guard let units = TeletextHamming.decode(p[0]), let tens = TeletextHamming.decode(p[1]),
              let s2 = TeletextHamming.decode(p[3]), let s4 = TeletextHamming.decode(p[5]),
              let control = TeletextHamming.decode(p[6]), let option = TeletextHamming.decode(p[7]) else {
            statistics.hammingErrors += 1
            // A header that cannot be read still ends the page being received: the rows that follow belong to some other page.
            if receiving, magazine == activeMagazine { return closePage() }
            return []
        }
        let serial = option & 1 != 0                       // C11
        if receiving, magazine == activeMagazine || serial { cues += closePage() }
        let pageNumber = tens << 4 | units
        if pageNumber == 0xFF { return cues }               // time filling
        let erase = s2 & 8 != 0                             // C4
        let subtitleFlag = s4 & 8 != 0                      // C6
        if wanted == nil, subtitleFlag { wanted = TeletextPageSelection(magazine: magazine, page: pageNumber) }
        guard let wanted, wanted.magazine == magazine, wanted.page == pageNumber else { return cues }
        if !receiving || erase { rows = [[UInt8]](repeating: [], count: 25) }
        receiving = true
        activeMagazine = magazine
        pageStart = time
        national = (option >> 1) & 7                        // C12 ... C14
        inhibited = control & 8 != 0                        // C10
        return cues
    }

    /// The page is complete: build the snapshot and the cue changes at the time its header came.
    private func closePage() -> [SubtitleCue] {
        receiving = false
        let snapshot = inhibited ? CaptionSnapshot() : snapshotOfRows()
        if snapshot.isEmpty {
            guard shown != nil else { return [] }
            shown = nil
            return [.clear(at: pageStart)]
        }
        if snapshot == shown { return [] }
        let hadCue = shown != nil
        shown = snapshot
        statistics.pagesShown += 1
        var out: [SubtitleCue] = []
        if hadCue { out.append(.clear(at: pageStart)) }
        var cue = SubtitleCue(start: pageStart, end: .infinity, text: snapshot.text, bitmaps: [], canvasSize: nil)
        let runs = snapshot.runs
        if runs.contains(where: { !$0.isPlain }) { cue.runs = runs }
        out.append(cue)
        return out
    }

    private func snapshotOfRows() -> CaptionSnapshot {
        var lines: [[CaptionCell]] = []
        for row in 1...23 where rows[row].count == 40 {
            var cells: [CaptionCell] = []
            var color: CaptionColor?
            var inBox = false
            // A row that has a start box shows only what is inside the boxes; without one everything is text.
            let bytes = rows[row].map { b -> UInt8 in
                let value = b & 0x7F
                if b.nonzeroBitCount % 2 == 0 { statistics.parityErrors += 1; return 0x20 }      // odd parity: an even count is an error
                return value
            }
            let boxes = bytes.contains(0x0B)
            for code in bytes {
                switch code {
                case 0x00...0x07:
                    color = [nil, .red, .green, .yellow, .blue, .magenta, .cyan, nil][Int(code)] ?? (code == 0 ? .init(red: 0, green: 0, blue: 0) : nil)
                    if inBox || !boxes { cells.append(.blank) }
                case 0x0A: inBox = false; cells.append(.blank)
                case 0x0B: inBox = true; cells.append(.blank)
                case 0x08...0x1F: if inBox || !boxes { cells.append(.blank) }
                default:
                    guard inBox || !boxes else { continue }
                    var cell = CaptionCell()
                    cell.character = TeletextCharacters.character(code, option: national)
                    if let c = color, c != .white, c != CaptionColor(red: 0, green: 0, blue: 0) { cell.color = c }
                    cells.append(cell)
                }
            }
            lines.append(cells)
        }
        return CaptionSnapshot(lines: CaptionSnapshot.lines(from: lines))
    }
}

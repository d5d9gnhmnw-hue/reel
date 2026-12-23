import Foundation

/// Reads the CEA-608 control and character pairs of one field and shows one data channel of it (CC1/CC2 on field 1, CC3/CC4 on field 2, or the
/// text channel T1...T4 that shares the channel's number). It is the decoder for the channels FFmpeg's own caption decoder cannot show; CC1 and CC3
/// keep going through FFmpeg, and the tests check the two agree on the fixtures.
///
/// Pop-on captions are shown when they are flipped on (end of caption), roll-up and paint-on captions as the visible window changes, at most
/// every `latency` seconds while text is being typed.
final class Cea608Decoder: CaptionTripletDecoder {
    enum Mode: Equatable { case none, popOn, rollUp, paintOn, text }

    private struct Memory {
        var rows = [[CaptionCell]](repeating: [CaptionCell](repeating: .blank, count: 32), count: 15)
        var isEmpty: Bool { rows.allSatisfy { $0.allSatisfy(\.isBlank) } }
        mutating func clear() { for r in 0..<15 { rows[r] = [CaptionCell](repeating: .blank, count: 32) } }
    }

    private final class Channel {
        var displayed = Memory()
        var nonDisplayed = Memory()
        var text = Memory()
        var mode = Mode.none
        var rollRows = 2
        var row = 14, col = 0
        var textRow = 0, textCol = 0
        var color: CaptionColor?
        var italic = false
        var underline = false
        var revision = 0
    }

    let field: Int
    let channelNumber: Int
    let wantsText: Bool
    private let latency: Double
    private let channels = [Channel(), Channel()]
    private var current = 0                       // index of the channel the last control code named
    private var lastControl: (UInt8, UInt8)?
    private var xds = XDSFilter()
    private var emitter = CaptionCueEmitter()
    private var emittedRevision = -1
    private var lastEmit = -Double.infinity
    private var urgent = false
    private var lastTime = 0.0
    static let clockJumpSeconds = 1.0

    /// Damaged pairs (a byte that fails its parity check) are counted for the statistics.
    private(set) var parityErrors = 0
    var cuesMade: Int { emitter.cuesMade }

    init(field: Int, channel: Int, text: Bool, latencyMilliseconds: Int = CaptionDecoder.defaultLatencyMilliseconds) {
        self.field = field
        channelNumber = channel
        wantsText = text
        latency = Double(max(0, min(500, latencyMilliseconds))) / 1000
    }

    func flush() {
        for channel in channels {
            channel.displayed.clear(); channel.nonDisplayed.clear(); channel.text.clear()
            channel.mode = .none; channel.row = 14; channel.col = 0; channel.textRow = 0; channel.textCol = 0
            channel.color = nil; channel.italic = false; channel.underline = false
            channel.revision += 1
        }
        current = 0
        lastControl = nil
        xds = XDSFilter()
        emitter.reset()
        emittedRevision = -1
        urgent = false
        lastEmit = -.infinity
        lastTime = 0
    }

    func decode(triplets: [UInt8], at time: Double) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var i = 0
        while i + 3 <= triplets.count {
            if triplets[i] & 3 == UInt8(field) { cues += pair(triplets[i + 1], triplets[i + 2], at: time) }
            i += 3
        }
        return cues
    }

    func finish(at time: Double) -> [SubtitleCue] { emitIfChanged(at: max(time, lastTime), force: true) }

    // MARK: Pairs

    private static func stripParity(_ byte: UInt8) -> UInt8? {
        byte.nonzeroBitCount % 2 == 1 ? byte & 0x7F : nil
    }

    /// One byte pair (with their parity bits) at `time`.
    func pair(_ rawA: UInt8, _ rawB: UInt8, at time: Double) -> [SubtitleCue] {
        // The picture clock jumped back without a seek (an ad splice, a joined recording, a counter that wrapped): typed text must not wait for the old clock to catch up.
        if time < lastTime - Self.clockJumpSeconds { lastEmit = -.infinity }
        lastTime = time
        if xds.consumes(rawA, rawB) { return emitIfChanged(at: time, force: false) }
        let a = Self.stripParity(rawA), b = Self.stripParity(rawB)
        if a == nil || b == nil { parityErrors += 1 }
        let first = a ?? 0, second = b ?? 0
        if first >= 0x10 && first <= 0x1F {
            if let last = lastControl, last == (first, second) { lastControl = nil; return emitIfChanged(at: time, force: false) }
            lastControl = (first, second)
            control(first, second)
        } else {
            lastControl = nil
            if first >= 0x20 { print(character(first)); if second >= 0x20 { print(character(second)) } }
        }
        return emitIfChanged(at: time, force: false)
    }

    // MARK: Control codes

    private static let rowOfBase: [UInt8: (Int, Int)] = [0x11: (1, 2), 0x12: (3, 4), 0x15: (5, 6), 0x16: (7, 8), 0x17: (9, 10), 0x10: (11, 11), 0x13: (12, 13), 0x14: (14, 15)]
    private static let special = ["®", "°", "½", "¿", "™", "¢", "£", "♪", "à", " ", "è", "â", "ê", "î", "ô", "û"]
    private static let extended1 = Array("ÁÉÓÚÜü‘¡*’—©℠•“”ÀÂÇÈÊËëÎÏïÔÙùÛ«»")
    private static let extended2 = Array("ÃãÍÌìÒòÕõ{}\\^_|~ÄäÖöß¥¤|ÅåØø┌┐└┘")

    private func control(_ first: UInt8, _ second: UInt8) {
        let index = first & 0x08 != 0 ? 1 : 0
        let base = first & 0xF7
        current = index
        let channel = channels[index]
        if second >= 0x40 {
            guard let rows = Self.rowOfBase[base] else { return }
            if base == 0x10 && second >= 0x60 { return }
            let row = (second & 0x20 != 0 ? rows.1 : rows.0) - 1
            let style = Int(second & 0x1E) >> 1
            channel.underline = second & 1 != 0
            channel.italic = false
            channel.color = nil
            var indent = 0
            if style >= 8 { indent = (style - 8) * 4 } else if style == 7 { channel.italic = true } else if style > 0 { channel.color = .eia608(style) }
            if channel.mode == .rollUp { moveRollWindow(channel, toBase: row) } else if channel.mode != .text { channel.row = row }
            if channel.mode == .text { channel.textCol = min(31, indent) } else { channel.col = min(31, indent) }
            return
        }
        guard second >= 0x20 else { return }
        switch base {
        case 0x11:
            if second < 0x30 {                                   // mid-row code: colour or italics, and a space
                let style = Int(second & 0x0E) >> 1
                channel.underline = second & 1 != 0
                channel.italic = style == 7
                channel.color = style >= 1 && style <= 6 ? .eia608(style) : nil
                print(" ")
            } else {
                print(Self.special[Int(second - 0x30)])
            }
        case 0x12:
            if second < 0x40 { backspaceForExtended(); print(String(Self.extended1[Int(second - 0x20)])) }
        case 0x13:
            if second < 0x40 { backspaceForExtended(); print(String(Self.extended2[Int(second - 0x20)])) }
        case 0x14, 0x15:
            if second < 0x30 { miscellaneous(second, channel) }
        case 0x17:
            if second >= 0x21 && second <= 0x23 {
                if channel.mode == .text { channel.textCol = min(31, channel.textCol + Int(second - 0x20)) } else { channel.col = min(31, channel.col + Int(second - 0x20)) }
            }
        default:
            break                                                  // background and foreground attribute codes
        }
    }

    private func miscellaneous(_ code: UInt8, _ channel: Channel) {
        switch code {
        case 0x20:   // RCL: resume caption loading (pop-on)
            channel.mode = .popOn
        case 0x21:   // BS
            if channel.mode == .text {
                if channel.textCol > 0 { channel.textCol -= 1; channel.text.rows[channel.textRow][channel.textCol] = .blank; touch(channel) }
            } else if channel.col > 0 {
                channel.col -= 1
                write(.blank, channel, at: channel.row, channel.col)
            }
        case 0x24:   // DER: delete to end of row
            if channel.mode == .text {
                for c in channel.textCol..<32 { channel.text.rows[channel.textRow][c] = .blank }
            } else if channel.mode != .none {
                for c in channel.col..<32 { write(.blank, channel, at: channel.row, c, quiet: true) }
            }
            touch(channel)
        case 0x25, 0x26, 0x27:   // RU2, RU3, RU4
            let rows = Int(code - 0x23)
            if channel.mode != .rollUp {
                channel.displayed.clear()
                channel.row = 14; channel.col = 0
                touch(channel); urgent = true
            } else if rows < channel.rollRows {
                for r in (channel.row - channel.rollRows + 1)..<(channel.row - rows + 1) where r >= 0 { channel.displayed.rows[r] = [CaptionCell](repeating: .blank, count: 32) }
                touch(channel); urgent = true
            }
            channel.mode = .rollUp
            channel.rollRows = rows
        case 0x29:   // RDC: resume direct captioning (paint-on)
            channel.mode = .paintOn
        case 0x2A:   // TR: text restart
            channel.mode = .text
            channel.text.clear(); channel.textRow = 0; channel.textCol = 0
            touch(channel); urgent = true
        case 0x2B:   // RTD: resume text display
            channel.mode = .text
            touch(channel); urgent = true
        case 0x2C:   // EDM: erase displayed memory
            channel.displayed.clear()
            touch(channel); urgent = true
        case 0x2D:   // CR
            if channel.mode == .rollUp {
                scrollRollUp(channel)
            } else if channel.mode == .text {
                channel.textCol = 0
                if channel.textRow < 14 { channel.textRow += 1 } else { scrollText(channel) }
                touch(channel)
            } else if channel.row < 14 {
                channel.row += 1; channel.col = 0
            }
        case 0x2E:   // ENM: erase non-displayed memory
            channel.nonDisplayed.clear()
        case 0x2F:   // EOC: flip
            let shown = channel.displayed
            channel.displayed = channel.nonDisplayed
            channel.nonDisplayed = shown
            channel.mode = .popOn
            touch(channel); urgent = true
        default:
            break        // AOF, AON, FON: no effect on text
        }
    }

    private func scrollRollUp(_ channel: Channel) {
        let base = channel.row
        let top = max(0, base - channel.rollRows + 1)
        if top < base { for r in top..<base { channel.displayed.rows[r] = channel.displayed.rows[r + 1] } }
        channel.displayed.rows[base] = [CaptionCell](repeating: .blank, count: 32)
        channel.col = 0
        touch(channel); urgent = true
    }

    private func moveRollWindow(_ channel: Channel, toBase row: Int) {
        let oldBase = channel.row
        guard row != oldBase else { return }
        let n = channel.rollRows
        let oldTop = max(0, oldBase - n + 1)
        var moved: [[CaptionCell]] = []
        for r in oldTop...oldBase { moved.append(channel.displayed.rows[r]); channel.displayed.rows[r] = [CaptionCell](repeating: .blank, count: 32) }
        let newBase = max(n - 1, min(14, row))
        let newTop = newBase - moved.count + 1
        for (k, rowCells) in moved.enumerated() where newTop + k >= 0 && newTop + k < 15 { channel.displayed.rows[newTop + k] = rowCells }
        channel.row = newBase
        touch(channel); urgent = true
    }

    private func scrollText(_ channel: Channel) {
        for r in 0..<14 { channel.text.rows[r] = channel.text.rows[r + 1] }
        channel.text.rows[14] = [CaptionCell](repeating: .blank, count: 32)
    }

    // MARK: Characters

    private func character(_ byte: UInt8) -> String {
        switch byte {
        case 0x2A: return "á"
        case 0x5C: return "é"
        case 0x5E: return "í"
        case 0x5F: return "ó"
        case 0x60: return "ú"
        case 0x7B: return "ç"
        case 0x7C: return "÷"
        case 0x7D: return "Ñ"
        case 0x7E: return "ñ"
        case 0x7F: return "█"
        default: return String(UnicodeScalar(byte))
        }
    }

    private func backspaceForExtended() {
        let channel = channels[current]
        if channel.mode == .text { channel.textCol = max(0, channel.textCol - 1) } else { channel.col = max(0, channel.col - 1) }
    }

    private func print(_ text: String) {
        let channel = channels[current]
        guard channel.mode != .none, let character = text.first else { return }
        let cell = CaptionCell(character: character, color: channel.color, italic: channel.italic, underline: channel.underline)
        if channel.mode == .text {
            channel.text.rows[channel.textRow][channel.textCol] = cell
            channel.textCol = min(31, channel.textCol + 1)
            touch(channel)
            return
        }
        write(cell, channel, at: channel.row, channel.col)
        channel.col = min(31, channel.col + 1)
    }

    private func write(_ cell: CaptionCell, _ channel: Channel, at row: Int, _ col: Int, quiet: Bool = false) {
        guard row >= 0, row < 15, col >= 0, col < 32 else { return }
        if channel.mode == .popOn {
            channel.nonDisplayed.rows[row][col] = cell
        } else {
            channel.displayed.rows[row][col] = cell
            if !quiet { touch(channel) }
        }
    }

    private func touch(_ channel: Channel) { channel.revision += 1 }

    // MARK: Output

    private var target: Channel { channels[channelNumber - 1] }

    private func snapshot() -> CaptionSnapshot? {
        let channel = target
        if wantsText {
            guard channel.mode == .text || !channel.text.isEmpty else { return nil }
            var lines = CaptionSnapshot.lines(from: channel.text.rows)
            if lines.count > 4 { lines = Array(lines.suffix(4)) }
            return CaptionSnapshot(lines: lines)
        }
        return CaptionSnapshot(lines: CaptionSnapshot.lines(from: channel.displayed.rows))
    }

    private func emitIfChanged(at time: Double, force: Bool) -> [SubtitleCue] {
        let channel = target
        guard channel.revision != emittedRevision else { return [] }
        guard force || urgent || time - lastEmit >= latency else { return [] }
        emittedRevision = channel.revision
        urgent = false
        lastEmit = time
        return emitter.update(snapshot(), at: time)
    }
}

/// Recognises the Extended Data Service packets that share field 2 with CC3/CC4 (program name, content advisory, time of day...) so they are
/// never taken for captions. A packet starts with a control byte 0x01...0x0E, may be interrupted by caption control codes, and ends with 0x0F
/// and a checksum byte.
struct XDSFilter {
    private var inPacket = false

    /// True when the pair belongs to an XDS packet and must not reach a caption decoder.
    mutating func consumes(_ rawA: UInt8, _ rawB: UInt8) -> Bool {
        let a = rawA & 0x7F
        if a >= 0x01 && a <= 0x0F {
            inPacket = a != 0x0F
            return true
        }
        if inPacket {
            if a >= 0x10 && a <= 0x1F { inPacket = false; return false }     // a caption control code interrupts the packet
            if a == 0 && rawB & 0x7F == 0 { return false }                  // padding: nothing to take
            return true                                                       // data bytes of the packet
        }
        return false
    }
}

/// Finds out, from the pairs alone, which 608 data channels carry something (for the menu): captions on CC1...CC4, text on T1...T4.
/// XDS is skipped. Cheap enough for the first seconds of a file.
struct Cea608ChannelTracker {
    struct Key: Hashable { var field: Int; var channel: Int; var text: Bool }
    private(set) var counts: [Key: Int] = [:]
    private var channelOfField = [1, 1]
    private var textOfField = [[false, false], [false, false]]
    private var xds = [XDSFilter(), XDSFilter()]
    private var lastControl: [(UInt8, UInt8)?] = [nil, nil]

    mutating func add(field: Int, _ rawA: UInt8, _ rawB: UInt8) {
        guard field == 0 || field == 1 else { return }
        if xds[field].consumes(rawA, rawB) { return }
        let a = rawA & 0x7F, b = rawB & 0x7F
        if a == 0 && b == 0 { return }
        if a >= 0x10 && a <= 0x1F {
            if let last = lastControl[field], last == (a, b) { lastControl[field] = nil; return }
            lastControl[field] = (a, b)
            let channel = a & 0x08 != 0 ? 2 : 1
            channelOfField[field] = channel
            if (a & 0xF7) == 0x14 || (a & 0xF7) == 0x15, b >= 0x20, b < 0x30 {
                if b == 0x2A || b == 0x2B { textOfField[field][channel - 1] = true }
                else if [0x20, 0x25, 0x26, 0x27, 0x29].contains(b) { textOfField[field][channel - 1] = false }
            }
            // Only codes that put something on the screen count as data; mode changes alone do not.
            if b >= 0x40 || a & 0xF7 == 0x11 || a & 0xF7 == 0x12 || a & 0xF7 == 0x13 || (b == 0x2F) { counts[Key(field: field, channel: channel, text: textOfField[field][channel - 1]), default: 0] += 1 }
        } else if a >= 0x20 {
            lastControl[field] = nil
            let channel = channelOfField[field]
            counts[Key(field: field, channel: channel, text: textOfField[field][channel - 1]), default: 0] += 1
        }
    }

    func count(field: Int, channel: Int, text: Bool) -> Int { counts[Key(field: field, channel: channel, text: text)] ?? 0 }
}

/// Lets only the pairs of one data channel through (caption mode, channel 1 or 2 of a field) and blanks the rest. FFmpeg's caption decoder does not look at the
/// channel bit or at text mode, so CC2 text would show up as CC1 and a text channel as captions without this.
struct Cea608ChannelGate {
    let field: Int
    let channel: Int
    private var currentChannel = 1
    private var textMode = [false, false]
    private var xds = XDSFilter()

    init(field: Int, channel: Int = 1) { self.field = field; self.channel = channel }

    /// True when the pair belongs to the wanted channel in caption mode and should go on to the decoder.
    mutating func passes(_ rawA: UInt8, _ rawB: UInt8) -> Bool {
        if xds.consumes(rawA, rawB) { return false }
        let a = rawA & 0x7F, b = rawB & 0x7F
        if a >= 0x10 && a <= 0x1F {
            currentChannel = a & 0x08 != 0 ? 2 : 1
            if (a & 0xF7) == 0x14 || (a & 0xF7) == 0x15, b >= 0x20, b < 0x30 {
                if b == 0x2A || b == 0x2B { textMode[currentChannel - 1] = true }
                else if [0x20, 0x25, 0x26, 0x27, 0x29].contains(b) { textMode[currentChannel - 1] = false }
            }
        }
        return currentChannel == channel && !textMode[channel - 1]
    }

    mutating func reset() { self = Cea608ChannelGate(field: field, channel: channel) }
}

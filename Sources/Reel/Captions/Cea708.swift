import Foundation

/// Collects the CEA-708 (DTVCC) packets out of cc_data triplets. A triplet of type 3 starts a packet, type 2 continues it. A packet is a header
/// byte (two sequence bits, six size bits) followed by service blocks.
struct DTVCCPacketAssembler {
    private var buffer: [UInt8] = []
    private var expected = 0
    private var lastSequence = -1
    /// Packets that began and never finished, continuations with nothing to continue, and gaps in the sequence numbers.
    private(set) var damaged = 0

    mutating func reset() { buffer.removeAll(); expected = 0; lastSequence = -1 }

    mutating func takeDamaged() -> Int { defer { damaged = 0 }; return damaged }

    /// One triplet (`type` is the cc_type, 2 or 3); returns a finished packet (header included) when this triplet completes one.
    mutating func add(type: UInt8, _ a: UInt8, _ b: UInt8) -> [UInt8]? {
        if type == 3 {
            if !buffer.isEmpty { damaged += 1 }
            let sequence = Int(a >> 6)
            if lastSequence >= 0, sequence != (lastSequence + 1) & 3 { damaged += 1 }
            lastSequence = sequence
            let code = Int(a & 0x3F)
            expected = code == 0 ? 128 : code * 2
            buffer = [a, b]
        } else {
            guard !buffer.isEmpty else { damaged += 1; return nil }
            buffer.append(a); buffer.append(b)
        }
        guard buffer.count >= expected else { return nil }
        let packet = Array(buffer.prefix(expected))
        buffer.removeAll(keepingCapacity: true)
        expected = 0
        return packet
    }

    /// The service blocks of a packet: (service number, data). A block that announces more bytes than the packet holds ends the walk and is counted.
    static func blocks(in packet: [UInt8], damage: inout Int) -> [(service: Int, data: [UInt8])] {
        var out: [(Int, [UInt8])] = []
        var position = 1
        while position < packet.count {
            let header = packet[position]
            if header == 0 { break }                            // null block: padding to the end of the packet
            var service = Int(header >> 5)
            let size = Int(header & 0x1F)
            position += 1
            if service == 7 {
                guard position < packet.count else { damage += 1; break }
                service = Int(packet[position] & 0x3F)
                position += 1
            }
            guard position + size <= packet.count else { damage += 1; break }
            if size > 0 { out.append((service, Array(packet[position..<(position + size)]))) }
            position += size
        }
        return out
    }
}

/// One CEA-708 caption service: its eight windows, pens and the command interpreter.
final class Cea708Service {
    struct Window {
        var id: Int
        var visible = false
        var rowLock = true, columnLock = true
        var priority = 0
        var relative = false
        var anchorVertical = 0, anchorHorizontal = 0
        var anchorPoint = 0
        var rowCount = 1, columnCount = 1
        var justify = 0
        var printDirection = 0
        var scrollDirection = 3
        var wordWrap = false
        var rows: [[CaptionCell]] = [[.blank]]
        var penRow = 0, penCol = 0
        var color: CaptionColor?
        var italic = false
        var underline = false

        var isEmpty: Bool { rows.allSatisfy { $0.allSatisfy(\.isBlank) } }

        mutating func resize(rows newRows: Int, columns newColumns: Int) {
            var next = [[CaptionCell]](repeating: [CaptionCell](repeating: .blank, count: newColumns), count: newRows)
            for r in 0..<min(newRows, rows.count) { for c in 0..<min(newColumns, rows[r].count) { next[r][c] = rows[r][c] } }
            rows = next; rowCount = newRows; columnCount = newColumns
            penRow = min(penRow, newRows - 1); penCol = min(penCol, newColumns - 1)
        }

        mutating func clear() {
            rows = [[CaptionCell]](repeating: [CaptionCell](repeating: .blank, count: columnCount), count: rowCount)
        }

        /// Where the window's top edge is on the screen, as a fraction of its height, to order windows from top to bottom.
        var top: Double {
            let vertical = relative ? Double(min(99, anchorVertical)) / 99 : Double(min(74, anchorVertical)) / 74
            let rowsFraction = Double(rowCount) / 15
            switch anchorPoint / 3 { case 0: return vertical; case 1: return vertical - rowsFraction / 2; default: return vertical - rowsFraction }
        }
        var left: Double { relative ? Double(min(99, anchorHorizontal)) / 99 : Double(min(209, anchorHorizontal)) / 209 }
    }

    let number: Int
    private(set) var windows = [Window?](repeating: nil, count: 8)
    private var current: Int?
    private var queue: [UInt8] = []
    private var delayUntil: Double?
    private var clock = 0.0
    private let latency: Double
    private var lastEmit = -Double.infinity
    static let clockJumpSeconds = 1.0
    private var dirty = false
    /// Snapshots the service produced, each with the time it was reached (a delay can put it between two pictures).
    private(set) var events: [(time: Double, snapshot: CaptionSnapshot?)] = []
    private(set) var commandsRun = 0
    private(set) var ignoredBytes = 0

    init(number: Int, latency: Double) { self.number = number; self.latency = latency }

    func reset() {
        windows = [Window?](repeating: nil, count: 8)
        current = nil; queue.removeAll(); delayUntil = nil; dirty = false; lastEmit = -.infinity
        clock = 0                                              // time restarts at the seek target, which may be before where the clock got to
        events.removeAll()
    }

    func takeEvents() -> [(time: Double, snapshot: CaptionSnapshot?)] { defer { events.removeAll() }; return events }

    /// Bytes of one service block that arrived at `time`.
    func feed(_ bytes: [UInt8], at time: Double) {
        queue.append(contentsOf: bytes)
        if queue.count > 4096 { queue.removeFirst(queue.count - 4096); ignoredBytes += 1 }
        // A delay holds back everything after it, but a delay-cancel command is acted on as soon as it arrives, not when its turn in the queue comes.
        if delayUntil != nil, containsDelayCancel() { delayUntil = nil }
        run(until: time)
    }

    /// True when a DLC (0x8E) sits in the queue at a command boundary (the queue starts at one).
    private func containsDelayCancel() -> Bool {
        var i = 0
        while i < queue.count {
            let code = queue[i]
            if code == 0x8E { return true }
            var length = 1
            switch code {
            case 0x10:
                guard i + 1 < queue.count else { return false }
                switch queue[i + 1] {
                case 0x00...0x07: length = 2
                case 0x08...0x0F: length = 3
                case 0x10...0x17: length = 4
                case 0x18...0x1F: length = 5
                case 0x20...0x7F: length = 2
                case 0x80...0x87: length = 6
                case 0x88...0x8F: length = 7
                case 0x90...0x9F: guard i + 2 < queue.count else { return false }; length = 3 + Int(queue[i + 2] & 0x3F)
                default: length = 2
                }
            case 0x11...0x17: length = 2
            case 0x18...0x1F: length = 3
            case 0x88...0x8D: length = 2
            case 0x90, 0x92: length = 3
            case 0x91: length = 4
            case 0x97: length = 5
            case 0x98...0x9F: length = 7
            default: length = 1
            }
            i += length
        }
        return false
    }

    /// Time passes without data (a picture without caption bytes): a delay may end, and typed text that was held back is shown.
    func tick(at time: Double) {
        run(until: time)
        settle(at: time)
    }

    private func settle(at time: Double) {
        if dirty, time - lastEmit >= latency { publish(at: time) }
    }

    // MARK: Interpreter

    private func run(until time: Double) {
        // The picture clock jumped back without a seek (an ad splice, a joined recording, a counter that wrapped): the service goes on from the new time,
        // or its captions would be stamped with the old, later one and typed text would wait for it to come around again.
        if time < clock - Self.clockJumpSeconds { clock = time; lastEmit = -.infinity; delayUntil = nil }
        clock = max(clock, time)
        while !queue.isEmpty {
            if let until = delayUntil {
                guard until <= time else { return }
                clock = max(clock, until)
                delayUntil = nil
                settle(at: clock)
            }
            guard let used = execute() else { return }       // nil: the command is not complete yet
            queue.removeFirst(used)
            commandsRun += 1
        }
        settle(at: time)
    }

    /// Runs the command at the head of the queue; returns the number of bytes it used, nil when more bytes are needed.
    private func execute() -> Int? {
        let code = queue[0]
        switch code {
        case 0x00...0x1F: return executeC0(code)
        case 0x20...0x7F:
            put(code == 0x7F ? "♪" : String(UnicodeScalar(code)))
            return 1
        case 0x80...0x9F: return executeC1(code)
        default:
            put(String(UnicodeScalar(code)))                  // G1 is Latin-1
            return 1
        }
    }

    private func executeC0(_ code: UInt8) -> Int? {
        switch code {
        case 0x03: return 1                                        // ETX
        case 0x08:                                                 // BS
            if var w = window, w.penCol > 0 { w.penCol -= 1; w.rows[w.penRow][w.penCol] = .blank; store(w); changed(urgent: false) }
            return 1
        case 0x0C:                                                 // FF: clear the window, pen to the corner
            if var w = window { w.clear(); w.penRow = 0; w.penCol = 0; store(w); changed(urgent: true) }
            return 1
        case 0x0D:                                                 // CR
            carriageReturn(); return 1
        case 0x0E:                                                 // HCR
            if var w = window { w.rows[w.penRow] = [CaptionCell](repeating: .blank, count: w.columnCount); w.penCol = 0; store(w); changed(urgent: false) }
            return 1
        case 0x10:                                                 // EXT1: one more byte names a G2, G3, C2 or C3 code
            guard queue.count >= 2 else { return nil }
            let next = queue[1]
            switch next {
            case 0x00...0x07: return 2
            case 0x08...0x0F: return queue.count >= 3 ? 3 : nil
            case 0x10...0x17: return queue.count >= 4 ? 4 : nil
            case 0x18...0x1F: return queue.count >= 5 ? 5 : nil
            case 0x20...0x7F: put(Self.g2[next] ?? "_"); return 2
            case 0x80...0x87: return queue.count >= 6 ? 6 : nil
            case 0x88...0x8F: return queue.count >= 7 ? 7 : nil
            case 0x90...0x9F:                                      // variable length: the next byte is the length
                guard queue.count >= 3 else { return nil }
                let total = 3 + Int(queue[2] & 0x3F)
                return queue.count >= total ? total : nil
            default: put(next == 0xA0 ? "[CC]" : "▒"); return 2    // G3
            }
        case 0x18: return queue.count >= 3 ? 3 : nil               // P16: a two-byte character
        case 0x11...0x17: return queue.count >= 2 ? 2 : nil        // other two-byte C0 codes
        case 0x19...0x1F: return queue.count >= 3 ? 3 : nil
        default: return 1                                          // NUL and the unused C0 codes
        }
    }

    private func executeC1(_ code: UInt8) -> Int? {
        func need(_ n: Int) -> Bool { queue.count >= n }
        switch code {
        case 0x80...0x87:                                          // CW0-7
            let id = Int(code - 0x80)
            if windows[id] != nil { current = id }
            return 1
        case 0x88...0x8C:                                          // CLW, DSW, HDW, TGW, DLW
            guard need(2) else { return nil }
            applyToWindows(bitmap: queue[1], code: code)
            return 2
        case 0x8D:                                                 // DLY
            guard need(2) else { return nil }
            delayUntil = clock + Double(queue[1]) / 10
            return 2
        case 0x8E: delayUntil = nil; return 1                      // DLC
        case 0x8F:                                                 // RST
            windows = [Window?](repeating: nil, count: 8); current = nil; delayUntil = nil
            changed(urgent: true)
            return 1
        case 0x90:                                                 // SPA
            guard need(3) else { return nil }
            if var w = window { w.italic = queue[2] & 0x80 != 0; w.underline = queue[2] & 0x40 != 0; store(w) }
            return 3
        case 0x91:                                                 // SPC
            guard need(4) else { return nil }
            if var w = window {
                w.color = Self.foreground(queue[1])
                store(w)
            }
            return 4
        case 0x92:                                                 // SPL
            guard need(3) else { return nil }
            if var w = window { w.penRow = min(Int(queue[1] & 0x0F), w.rowCount - 1); w.penCol = min(Int(queue[2] & 0x3F), w.columnCount - 1); store(w) }
            return 3
        case 0x93...0x96: return 1
        case 0x97:                                                 // SWA
            guard need(5) else { return nil }
            if var w = window {
                let b3 = queue[3]
                w.justify = Int(b3 & 0x03)
                w.scrollDirection = Int(b3 >> 2) & 3
                w.printDirection = Int(b3 >> 4) & 3
                w.wordWrap = b3 & 0x40 != 0
                store(w)
            }
            return 5
        default:                                                   // DF0-7
            guard need(7) else { return nil }
            define(id: Int(code - 0x98), Array(queue[1...6]))
            return 7
        }
    }

    /// Colour of the foreground bytes of SPC: opacity in the top two bits, then two bits each for red, green, blue. White shows as no colour.
    private static func foreground(_ b: UInt8) -> CaptionColor? {
        let colour = CaptionColor.eia708(red: Int(b >> 4) & 3, green: Int(b >> 2) & 3, blue: Int(b) & 3)
        return colour == .white ? nil : colour
    }

    private func define(id: Int, _ p: [UInt8]) {
        var w = windows[id] ?? Window(id: id)
        let existed = windows[id] != nil
        w.visible = p[0] & 0x20 != 0
        w.rowLock = p[0] & 0x10 != 0
        w.columnLock = p[0] & 0x08 != 0
        w.priority = Int(p[0] & 0x07)
        w.relative = p[1] & 0x80 != 0
        w.anchorVertical = Int(p[1] & 0x7F)
        w.anchorHorizontal = Int(p[2])
        w.anchorPoint = Int(p[3] >> 4)
        let rows = Int(p[3] & 0x0F) + 1, columns = min(64, Int(p[4] & 0x3F) + 1)
        let windowStyle = Int(p[5] >> 3) & 7
        if !existed {
            w.rowCount = rows; w.columnCount = columns
            w.clear()
            w.penRow = 0; w.penCol = 0; w.color = nil; w.italic = false; w.underline = false
            Self.applyStyle(windowStyle == 0 ? 1 : windowStyle, to: &w)
        } else {
            if rows != w.rowCount || columns != w.columnCount { w.resize(rows: rows, columns: columns) }
            if windowStyle != 0 { Self.applyStyle(windowStyle, to: &w) }
        }
        windows[id] = w
        current = id
        changed(urgent: true)
    }

    /// The seven preset window styles (CEA-708 table 26), as far as text goes: justification, wrapping and the direction text scrolls.
    private static func applyStyle(_ style: Int, to w: inout Window) {
        w.printDirection = 0
        switch style {
        case 1, 2: w.justify = 0; w.scrollDirection = 3; w.wordWrap = false
        case 3: w.justify = 2; w.scrollDirection = 3; w.wordWrap = false
        case 4, 5: w.justify = 0; w.scrollDirection = 3; w.wordWrap = true
        case 6: w.justify = 2; w.scrollDirection = 3; w.wordWrap = true
        default: w.justify = 0; w.scrollDirection = 1; w.wordWrap = false   // ticker tape
        }
    }

    private func applyToWindows(bitmap: UInt8, code: UInt8) {
        for id in 0..<8 where bitmap & (1 << UInt8(id)) != 0 {
            guard var w = windows[id] else { continue }
            switch code {
            case 0x88: w.clear(); w.penRow = 0; w.penCol = 0
            case 0x89: w.visible = true
            case 0x8A: w.visible = false
            case 0x8B: w.visible.toggle()
            default: windows[id] = nil; if current == id { current = nil }; continue
            }
            windows[id] = w
        }
        changed(urgent: true)
    }

    // MARK: Text

    private var window: Window? { current.flatMap { windows[$0] } }
    private func store(_ w: Window) { windows[w.id] = w }

    private func put(_ text: String) {
        guard var w = window else { ignoredBytes += 1; return }
        for character in text {
            if w.penCol >= w.columnCount {
                if w.wordWrap { wrap(&w) } else { continue }
            }
            guard w.penRow < w.rowCount, w.penCol < w.columnCount else { continue }
            w.rows[w.penRow][w.penCol] = CaptionCell(character: character, color: w.color, italic: w.italic, underline: w.underline)
            w.penCol += 1
        }
        store(w)
        changed(urgent: false)
    }

    /// The row is full: the last word moves to a new row (or the text just continues on the next row when the row is one long word).
    private func wrap(_ w: inout Window) {
        var carry: [CaptionCell] = []
        if let blank = w.rows[w.penRow].lastIndex(where: { $0.isBlank }), blank + 1 < w.columnCount {
            carry = Array(w.rows[w.penRow][(blank + 1)...])
            for c in (blank + 1)..<w.columnCount { w.rows[w.penRow][c] = .blank }
        }
        newLine(&w)
        for cell in carry where w.penCol < w.columnCount { w.rows[w.penRow][w.penCol] = cell; w.penCol += 1 }
    }

    private func newLine(_ w: inout Window) {
        w.penCol = 0
        if w.penRow < w.rowCount - 1 { w.penRow += 1; return }
        if w.scrollDirection == 3 || w.scrollDirection == 2 {
            for r in 0..<(w.rowCount - 1) { w.rows[r] = w.rows[r + 1] }
            w.rows[w.rowCount - 1] = [CaptionCell](repeating: .blank, count: w.columnCount)
        }
    }

    private func carriageReturn() {
        guard var w = window else { return }
        newLine(&w)
        store(w)
        changed(urgent: true)
    }

    // MARK: Output

    private func changed(urgent: Bool) {
        dirty = true
        if urgent { publish(at: clock) }
    }

    private func publish(at time: Double) {
        dirty = false
        lastEmit = time
        events.append((time, snapshot()))
    }

    private func snapshot() -> CaptionSnapshot? {
        let shown = windows.compactMap { $0 }.filter { $0.visible && !$0.isEmpty }.sorted { ($0.top, $0.left) < ($1.top, $1.left) }
        guard !shown.isEmpty else { return nil }
        return CaptionSnapshot(lines: shown.flatMap { CaptionSnapshot.lines(from: $0.rows) })
    }

    private static let g2: [UInt8: String] = [
        0x20: " ", 0x21: "\u{A0}", 0x25: "…", 0x2A: "Š", 0x2C: "Œ", 0x30: "█", 0x31: "‘", 0x32: "’", 0x33: "“", 0x34: "”", 0x35: "•",
        0x39: "™", 0x3A: "š", 0x3C: "œ", 0x3D: "℠", 0x3F: "Ÿ", 0x76: "⅛", 0x77: "⅜", 0x78: "⅝", 0x79: "⅞", 0x7A: "│", 0x7B: "┐",
        0x7C: "└", 0x7D: "─", 0x7E: "┘", 0x7F: "┌",
    ]
}

/// A CEA-708 service as a decoder the pump can drive: cc_data triplets in, cue changes out.
final class Cea708Decoder: CaptionTripletDecoder {
    let serviceNumber: Int
    private var assembler = DTVCCPacketAssembler()
    private let service: Cea708Service
    private var emitter = CaptionCueEmitter()
    private var lastTime = 0.0
    /// Damage seen since the last `takeDamage()`: broken packets and blocks, counted for the damage total.
    private var damage = 0
    var cuesMade: Int { emitter.cuesMade }
    var commandsRun: Int { service.commandsRun }

    init(service: Int, latencyMilliseconds: Int = CaptionDecoder.defaultLatencyMilliseconds) {
        serviceNumber = service
        self.service = Cea708Service(number: service, latency: Double(max(0, min(500, latencyMilliseconds))) / 1000)
    }

    func flush() {
        assembler.reset()
        service.reset()
        emitter.reset()
        lastTime = 0
        damage = 0
    }

    func takeDamage() -> Int {
        let total = damage + assembler.takeDamaged()
        damage = 0
        return total
    }

    func decode(triplets: [UInt8], at time: Double) -> [SubtitleCue] {
        lastTime = time
        var i = 0
        while i + 3 <= triplets.count {
            let type = triplets[i] & 3
            if type >= 2, let packet = assembler.add(type: type, triplets[i + 1], triplets[i + 2]) {
                for block in DTVCCPacketAssembler.blocks(in: packet, damage: &damage) where block.service == serviceNumber {
                    service.feed(block.data, at: time)
                }
            }
            i += 3
        }
        service.tick(at: time)
        return convert()
    }

    func finish(at time: Double) -> [SubtitleCue] {
        service.tick(at: max(time, lastTime) + 1)
        return convert()
    }

    private func convert() -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        for event in service.takeEvents() { cues += emitter.update(event.snapshot, at: event.time) }
        return cues
    }
}

/// Finds out which services carry something, for the menu.
struct DTVCCServiceScanner {
    private var assembler = DTVCCPacketAssembler()
    /// Service number -> blocks with data.
    private(set) var services: [Int: Int] = [:]
    private(set) var damage = 0

    mutating func add(triplets: [UInt8]) {
        var i = 0
        while i + 3 <= triplets.count {
            let type = triplets[i] & 3
            if type >= 2, let packet = assembler.add(type: type, triplets[i + 1], triplets[i + 2]) {
                var d = 0
                for block in DTVCCPacketAssembler.blocks(in: packet, damage: &d) { services[block.service, default: 0] += 1 }
                damage += d
            }
            i += 3
        }
    }
}

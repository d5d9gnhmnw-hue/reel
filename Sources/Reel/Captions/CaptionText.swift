import Foundation

/// A colour a caption asks for (708 pen colours, 608 mid-row colours), 0...255 per channel.
struct CaptionColor: Equatable, Hashable {
    var red: UInt8
    var green: UInt8
    var blue: UInt8

    static let white = CaptionColor(red: 255, green: 255, blue: 255)
    static let green = CaptionColor(red: 0, green: 255, blue: 0)
    static let blue = CaptionColor(red: 0, green: 0, blue: 255)
    static let cyan = CaptionColor(red: 0, green: 255, blue: 255)
    static let red = CaptionColor(red: 255, green: 0, blue: 0)
    static let yellow = CaptionColor(red: 255, green: 255, blue: 0)
    static let magenta = CaptionColor(red: 255, green: 0, blue: 255)

    /// CEA-608 colour numbers 0...6 (white, green, blue, cyan, red, yellow, magenta).
    static func eia608(_ number: Int) -> CaptionColor {
        switch number {
        case 1: return .green
        case 2: return .blue
        case 3: return .cyan
        case 4: return .red
        case 5: return .yellow
        case 6: return .magenta
        default: return .white
        }
    }

    /// CEA-708 colour: two bits per channel (0, 85, 170, 255).
    static func eia708(red: Int, green: Int, blue: Int) -> CaptionColor {
        CaptionColor(red: UInt8(max(0, min(3, red)) * 85), green: UInt8(max(0, min(3, green)) * 85), blue: UInt8(max(0, min(3, blue)) * 85))
    }
}

/// A stretch of caption text with the look the broadcaster asked for. `color` is nil for white (the viewer's own text colour is used then).
struct CaptionRun: Equatable, Hashable {
    var text: String
    var color: CaptionColor? = nil
    var italic = false
    var underline = false

    var isPlain: Bool { color == nil && !italic && !underline }
}

/// What a caption decoder has on screen at one moment: lines of runs.
struct CaptionSnapshot: Equatable {
    var lines: [[CaptionRun]] = []

    var isEmpty: Bool { lines.allSatisfy { $0.allSatisfy { $0.text.isEmpty } } }
    var text: String { lines.map { $0.map(\.text).joined() }.joined(separator: "\n") }

    /// Runs of all lines with a "\n" run between lines, merged where the look is the same.
    var runs: [CaptionRun] {
        var out: [CaptionRun] = []
        for (index, line) in lines.enumerated() {
            if index > 0 { append(&out, CaptionRun(text: "\n")) }
            for run in line where !run.text.isEmpty { append(&out, run) }
        }
        return out
    }

    private func append(_ out: inout [CaptionRun], _ run: CaptionRun) {
        if var last = out.last, last.color == run.color, last.italic == run.italic, last.underline == run.underline {
            last.text += run.text
            out[out.count - 1] = last
        } else {
            out.append(run)
        }
    }

    /// Builds lines from rows of cells (a row's trailing and leading blanks are dropped; blank rows are dropped).
    static func lines(from rows: [[CaptionCell]]) -> [[CaptionRun]] {
        var lines: [[CaptionRun]] = []
        for row in rows {
            var cells = row
            while let last = cells.last, last.isBlank { cells.removeLast() }
            var start = 0
            while start < cells.count, cells[start].isBlank { start += 1 }
            guard start < cells.count else { continue }
            var runs: [CaptionRun] = []
            for cell in cells[start...] {
                let piece = CaptionRun(text: String(cell.character), color: cell.color, italic: cell.italic, underline: cell.underline)
                if var last = runs.last, last.color == piece.color, last.italic == piece.italic, last.underline == piece.underline {
                    last.text += piece.text
                    runs[runs.count - 1] = last
                } else {
                    runs.append(piece)
                }
            }
            lines.append(runs)
        }
        return lines
    }
}

/// One character position of a caption memory or window.
struct CaptionCell: Equatable {
    var character: Character = " "
    var color: CaptionColor?
    var italic = false
    var underline = false

    var isBlank: Bool { character == " " || character == "\u{A0}" }
    static let blank = CaptionCell()
}

/// Turns the successive snapshots of a caption decoder into cue-store changes: a new snapshot closes the open cue and opens its own, an empty one
/// only closes. A snapshot equal to what is showing changes nothing.
struct CaptionCueEmitter {
    private(set) var shown: CaptionSnapshot?
    private(set) var cuesMade = 0

    mutating func reset() { shown = nil }

    mutating func update(_ snapshot: CaptionSnapshot?, at time: Double) -> [SubtitleCue] {
        guard let snapshot, !snapshot.isEmpty else {
            guard shown != nil else { return [] }
            shown = nil
            return [.clear(at: time)]
        }
        if snapshot == shown { return [] }
        let hadCue = shown != nil
        shown = snapshot
        cuesMade += 1
        var out: [SubtitleCue] = []
        if hadCue { out.append(.clear(at: time)) }
        var cue = SubtitleCue(start: time, end: .infinity, text: snapshot.text, bitmaps: [], canvasSize: nil)
        let runs = snapshot.runs
        if runs.contains(where: { !$0.isPlain }) { cue.runs = runs }
        out.append(cue)
        return out
    }
}

/// What a caption decoder of any kind offers the pump: all cc_data triplets of one picture at its presentation time in, cue changes out.
protocol CaptionTripletDecoder: AnyObject {
    func decode(triplets: [UInt8], at time: Double) -> [SubtitleCue]
    /// The stream ended (or a bounded read did): anything waiting for its turn is shown.
    func finish(at time: Double) -> [SubtitleCue]
    func flush()
    var cuesMade: Int { get }
}

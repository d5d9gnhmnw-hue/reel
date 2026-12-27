import Foundation

/// The four poster sizes (design 7): the least width; the posters fill the rest.
enum PlexWallSize: Int, CaseIterable, Sendable {
    case small, standard, large, huge

    var leastWidth: CGFloat { [108, 144, 192, 256][rawValue] }
    var bigger: PlexWallSize { PlexWallSize(rawValue: rawValue + 1) ?? self }
    var smaller: PlexWallSize { PlexWallSize(rawValue: rawValue - 1) ?? self }

    /// What a server is asked for, for a display of this scale.
    func picture(scale: CGFloat) -> PlexPictureSize {
        switch self {
        case .small: .small
        case .standard: scale > 1 ? .standard : .small
        case .large, .huge: .large
        }
    }
}

/// Every place on the wall by arithmetic: all cells are equal, so nothing measures itself. Top left is the origin.
struct PlexWallGeometry: Equatable, Sendable {
    static let margin: CGFloat = 28
    static let gap: CGFloat = 20
    static let rowGap: CGFloat = 24
    /// Below the poster: 8, the title (16), 2, the year (14).
    static let words: CGFloat = 40

    let count: Int
    let width: CGFloat
    let size: PlexWallSize
    let columns: Int
    let posterWidth: CGFloat
    let posterHeight: CGFloat

    init(count: Int, width: CGFloat, size: PlexWallSize) {
        self.count = count
        self.width = width
        self.size = size
        let room = max(size.leastWidth, width - 2 * Self.margin)
        columns = max(1, Int((room + Self.gap) / (size.leastWidth + Self.gap)))
        posterWidth = ((room - CGFloat(columns - 1) * Self.gap) / CGFloat(columns)).rounded(.down)
        posterHeight = (posterWidth * 1.5).rounded()
    }

    var cellHeight: CGFloat { posterHeight + Self.words }
    var pitch: CGFloat { cellHeight + Self.rowGap }
    var rows: Int { (count + columns - 1) / columns }
    var contentHeight: CGFloat { rows == 0 ? 0 : CGFloat(rows) * pitch - Self.rowGap + 2 * Self.margin }

    func frame(_ index: Int) -> CGRect {
        CGRect(x: Self.margin + CGFloat(index % columns) * (posterWidth + Self.gap), y: Self.margin + CGFloat(index / columns) * pitch,
               width: posterWidth, height: cellHeight)
    }

    /// The titles of the rows that touch `top..<bottom`.
    func range(top: CGFloat, bottom: CGFloat) -> Range<Int> {
        guard count > 0, bottom > top else { return 0..<0 }
        let first = max(0, Int(((top - Self.margin + Self.rowGap) / pitch).rounded(.down)))
        let last = Int(((bottom - Self.margin) / pitch).rounded(.up))
        let from = min(count, first * columns)
        return from..<max(from, min(count, last * columns))
    }

    /// The cell under a point; nil in the gaps and margins.
    func index(at point: CGPoint) -> Int? {
        guard let near = nearest(to: point), frame(near).contains(point) else { return nil }
        return near
    }

    /// The title whose place is closest, also from a gap.
    func nearest(to point: CGPoint) -> Int? {
        guard count > 0 else { return nil }
        let column = min(columns - 1, max(0, Int(((point.x - Self.margin + Self.gap / 2) / (posterWidth + Self.gap)).rounded(.down))))
        let row = min(rows - 1, max(0, Int(((point.y - Self.margin + Self.rowGap / 2) / pitch).rounded(.down))))
        return min(count - 1, row * columns + column)
    }

    /// All cells that a frame drawn over the wall touches.
    func indexes(in rect: CGRect) -> [Int] {
        range(top: rect.minY, bottom: rect.maxY + 0.5).filter { frame($0).intersects(rect) }
    }

    /// Where to scroll to so that the point `inCell` (0…1 of its cell) of title `index` stays `fromTop` below the top of the view.
    func offset(holding index: Int, inCell: CGFloat, fromTop: CGFloat, viewport: CGFloat) -> CGFloat {
        let y = frame(index).minY + inCell * cellHeight - fromTop
        return min(max(0, y), max(0, contentHeight - viewport))
    }

    /// The scroll place that shows a cell whole, moving as little as possible; nil: it is already in view.
    func offset(revealing index: Int, from offset: CGFloat, viewport: CGFloat) -> CGFloat? {
        let cell = frame(index)
        if cell.minY < offset { return max(0, cell.minY - (index < columns ? Self.margin : Self.rowGap)) }
        if cell.maxY > offset + viewport { return min(max(0, contentHeight - viewport), cell.maxY + Self.rowGap - viewport) }
        return nil
    }

    /// Pictures to have ready beside what is in view: two screens ahead in the direction of the scroll, then one behind (design 15.2).
    func around(top: CGFloat, viewport: CGFloat, down: Bool) -> (ahead: Range<Int>, behind: Range<Int>) {
        let lower = range(top: top + viewport, bottom: top + 3 * viewport), upper = range(top: top - viewport, bottom: top)
        let lowerNear = range(top: top + viewport, bottom: top + 2 * viewport), upperFar = range(top: top - 2 * viewport, bottom: top)
        let visible = range(top: top, bottom: top + viewport)
        func without(_ range: Range<Int>) -> Range<Int> {
            range.lowerBound >= visible.upperBound || range.upperBound <= visible.lowerBound ? range
                : range.lowerBound >= visible.lowerBound ? min(range.upperBound, visible.upperBound)..<range.upperBound : range.lowerBound..<visible.lowerBound
        }
        return down ? (without(lower), without(upper)) : (without(upperFar), without(lowerNear))
    }
}

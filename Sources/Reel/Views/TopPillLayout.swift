import CoreGraphics

/// Where the pills at the top of the picture go, so that none of them ever covers another at any window size: the Record mark, the Live pill and the
/// Streaming pill (one column at the top right), the sleep offer (top center), and the statistics panel (top left) and the side panel they make way for.
/// The skip pill (bottom right) gets the column and the sleep offer as places to avoid in `PlayerLayout.skipPillFrame`.
/// A pure function of sizes, so the tests can sweep every window size.
enum TopPillLayout {
    static let recordSize = RecordIndicator.size
    /// The Live pill with its glass padding.
    static let liveSize = CGSize(width: 64, height: 28)
    static let streamingSize = CGSize(width: StreamingPill.width, height: 34)
    static let spacing: CGFloat = 6
    static let topMargin: CGFloat = 14
    static let trailingMargin: CGFloat = 16
    static let gap: CGFloat = 8
    /// The sleep offer's usual place: centered, this far from the top.
    static let sleepTop: CGFloat = 56

    /// The column's size for the pills that are showing (zero when none).
    static func columnSize(record: Bool, live: Bool, streaming: Bool) -> CGSize {
        var sizes: [CGSize] = []
        if record { sizes.append(recordSize) }
        if live { sizes.append(liveSize) }
        if streaming { sizes.append(streamingSize) }
        guard !sizes.isEmpty else { return .zero }
        return CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).reduce(0, +) + spacing * CGFloat(sizes.count - 1))
    }

    struct Placement: Equatable {
        /// The pill column (empty when no pill shows).
        var column: CGRect
        /// The sleep offer, or nil when it is not showing or no place is clear of the others (it shows again when there is room).
        var sleep: CGRect?
        /// The statistics panel has to give way: no place beside the pills.
        var hideStatistics: Bool
    }

    /// - Parameters:
    ///   - column: the size from `columnSize` (zero = nothing to place)
    ///   - sleep: the sleep offer's size while it shows
    ///   - statistics: the statistics panel's frame while it shows
    ///   - panel: the playlist or transcript panel's frame while it shows
    ///   - bottomReserved: height at the bottom the control bar takes
    static func place(container: CGSize, column: CGSize, sleep: CGSize?, statistics: CGRect?, panel: CGRect?, bottomReserved: CGFloat) -> Placement {
        let bounds = CGRect(origin: .zero, size: container)
        let usable = CGRect(x: 0, y: 0, width: container.width, height: max(0, container.height - bottomReserved))
        func clear(_ r: CGRect, of obstacles: [CGRect]) -> Bool {
            usable.contains(r) && !obstacles.contains { !$0.isEmpty && $0.intersects(r.insetBy(dx: -gap / 2, dy: -gap / 2)) }
        }
        var result = Placement(column: .zero, sleep: nil, hideStatistics: false)
        let panelRect = panel.flatMap { $0.isEmpty ? nil : $0 }
        let statisticsRect = statistics.flatMap { $0.isEmpty ? nil : $0 }

        if column.width > 0 {
            let right = CGRect(x: container.width - trailingMargin - column.width, y: topMargin, width: column.width, height: column.height)
            var candidates = [right]
            if let panelRect { candidates.append(right.offsetBy(dx: panelRect.minX - gap - right.maxX, dy: 0)) }
            // Below the statistics panel, in either column position.
            if let statisticsRect { candidates += candidates.map { CGRect(x: $0.minX, y: statisticsRect.maxY + gap, width: $0.width, height: $0.height) } }
            let obstacles = [statisticsRect, panelRect].compactMap { $0 }
            if let fit = candidates.first(where: { clear($0, of: obstacles) }) {
                result.column = fit
            } else {
                // No place beside the other panels: the pills keep their place and the statistics panel (a diagnostic) gives way.
                let beside = panelRect.map { right.offsetBy(dx: $0.minX - gap - right.maxX, dy: 0) } ?? right
                let place = bounds.contains(beside) && !(panelRect?.intersects(beside) ?? false) ? beside : right
                result.column = place
                result.hideStatistics = statisticsRect.map { $0.intersects(place.insetBy(dx: -gap / 2, dy: -gap / 2)) } ?? false
            }
        }

        if let sleep {
            let size = sleep
            let centered = CGRect(x: (container.width - size.width) / 2, y: sleepTop, width: size.width, height: size.height)
            var obstacles = [panelRect, result.hideStatistics ? nil : statisticsRect, result.column.isEmpty ? nil : result.column].compactMap { $0 }
            var candidates = [centered]
            if !result.column.isEmpty {
                candidates.append(CGRect(x: centered.minX, y: result.column.maxY + gap, width: size.width, height: size.height))
                candidates.append(CGRect(x: result.column.minX - gap - size.width, y: sleepTop, width: size.width, height: size.height))
            }
            if let statisticsRect {
                candidates.append(CGRect(x: centered.minX, y: statisticsRect.maxY + gap, width: size.width, height: size.height))
                candidates.append(CGRect(x: statisticsRect.maxX + gap, y: sleepTop, width: size.width, height: size.height))
            }
            // Shifted along the top row, left or right of the centered place, when something takes the middle.
            for o in obstacles { candidates.append(CGRect(x: o.maxX + gap, y: sleepTop, width: size.width, height: size.height)); candidates.append(CGRect(x: o.minX - gap - size.width, y: sleepTop, width: size.width, height: size.height)) }
            result.sleep = candidates.first(where: { clear($0, of: obstacles) })
            obstacles.removeAll()
        }
        return result
    }
}

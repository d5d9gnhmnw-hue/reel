import CoreGraphics

/// Which controls of the bar fit in a given width, and which move into the "More" menu. Pure arithmetic: it depends
/// on the width and on what the file offers, never on what is being clicked, so nothing resizes on interaction.
enum ControlBarLayout {
    enum Item: String, CaseIterable {
        case previous, skipBack, playPause, skipForward, next, mute, volumeSlider, tracks, speed, playlist, pip, airplay, fullScreen

        var width: CGFloat {
            switch self {
            case .playPause: 42
            case .volumeSlider: 84      // 80 pt slider plus its gap
            case .speed: 46
            default: 34
            }
        }

        /// Lower numbers stay on the bar longest.
        var priority: Int {
            switch self {
            case .playPause: 0
            case .skipBack: 1
            case .skipForward: 2
            case .fullScreen: 3
            case .tracks: 4
            case .next: 5
            case .previous: 6
            case .mute: 7
            case .speed: 8
            case .playlist: 9
            case .volumeSlider: 10
            case .pip: 11
            case .airplay: 12
            }
        }
    }

    static let spacing: CGFloat = 2
    static let moreWidth: CGFloat = 34
    /// Padding inside the glass on each side, and the outside margin to the window edge.
    static let innerPadding: CGFloat = 14
    static let outerMargin: CGFloat = 20
    static let maximumBarWidth: CGFloat = 980
    /// Height of the bar plus its margin to the window bottom; subtitles stay above it.
    static let reservedHeight: CGFloat = 118
    /// How far the bar's top edge is above the window bottom: 10 + 22 + 6 + 34 + 10 inside the glass plus its 18 pt margin.
    static let barHeightAboveBottom: CGFloat = 100
    /// The title column needs at least this much to be worth showing.
    static let titleMinimum: CGFloat = 110
    /// The least space the bar keeps between its left and right groups.
    static let minimumGap: CGFloat = 8

    struct Plan: Equatable {
        var visible: [Item]
        var overflow: [Item]
        var showsTitle: Bool
        var needsMore: Bool { !overflow.isEmpty }
    }

    /// Width available to the buttons inside a bar, given the window's content width and any room the playlist panel takes.
    static func innerWidth(container: CGFloat, trailingInset: CGFloat = 0) -> CGFloat {
        max(0, min(maximumBarWidth, container - 2 * outerMargin - trailingInset) - 2 * innerPadding)
    }

    static func plan(innerWidth: CGFloat, hasTracks: Bool, hasAirPlay: Bool = false) -> Plan {
        var items = Item.allCases.filter { (hasTracks || $0 != .tracks) && (hasAirPlay || $0 != .airplay) }
        var overflow: [Item] = []
        func total(_ list: [Item], more: Bool) -> CGFloat {
            let count = list.count + (more ? 1 : 0)
            return list.reduce(0) { $0 + $1.width } + (more ? moreWidth : 0) + spacing * CGFloat(max(0, count - 1))
        }
        while total(items, more: !overflow.isEmpty) + minimumGap > innerWidth, items.count > 1 {
            guard let drop = items.max(by: { $0.priority < $1.priority }) else { break }
            items.removeAll { $0 == drop }
            overflow.append(drop)
        }
        let order = Item.allCases
        overflow.sort { order.firstIndex(of: $0)! < order.firstIndex(of: $1)! }
        let room = innerWidth - total(items, more: !overflow.isEmpty) - 2 * minimumGap
        return Plan(visible: items, overflow: overflow, showsTitle: room >= titleMinimum)
    }
}

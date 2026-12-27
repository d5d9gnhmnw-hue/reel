import SwiftUI

/// Where everything stands in the list: the head, then each season's heading and its rows, all of one height. Plain arithmetic, so that 1,000
/// episodes cost what ten do.
struct PlexShowLayout: Equatable {
    static let head: CGFloat = 240
    static let heading: CGFloat = 44
    static let row: CGFloat = 97

    struct Season: Equatable {
        let number: Int
        /// Places in the episode list.
        let episodes: Range<Int>
        /// The top of its heading.
        let top: CGFloat
        var end: CGFloat { top + PlexShowLayout.heading + CGFloat(episodes.count) * PlexShowLayout.row }
        var name: String { number == 0 ? "Specials" : "Season \(number)" }
    }

    let seasons: [Season]
    let height: CGFloat

    /// The episodes come in their order, specials last.
    init(seasons numbers: [Int]) {
        var seasons: [Season] = [], top = Self.head, start = 0
        for index in numbers.indices where index == numbers.count - 1 || numbers[index + 1] != numbers[index] {
            let season = Season(number: numbers[index], episodes: start..<index + 1, top: top)
            seasons.append(season)
            (top, start) = (season.end, index + 1)
        }
        self.seasons = seasons
        height = top
    }

    func season(of index: Int) -> Int? { seasons.firstIndex { $0.episodes.contains(index) } }

    /// The top of an episode's row.
    func top(of index: Int) -> CGFloat? {
        season(of: index).map { seasons[$0].top + Self.heading + CGFloat(index - seasons[$0].episodes.lowerBound) * Self.row }
    }

    /// The seasons and, in each, the rows that are in view or near it.
    func visible(offset: CGFloat, viewport: CGFloat) -> [(season: Int, rows: Range<Int>)] {
        let top = offset - 2 * Self.row, bottom = offset + viewport + 2 * Self.row
        return seasons.indices.compactMap { index in
            let season = seasons[index]
            guard season.end > top, season.top < bottom else { return nil }
            let first = season.top + Self.heading
            let from = max(0, Int(((top - first) / Self.row).rounded(.down))), to = max(0, Int(((bottom - first) / Self.row).rounded(.up)))
            let lower = season.episodes.lowerBound + min(from, season.episodes.count)
            return (index, lower..<season.episodes.lowerBound + min(to, season.episodes.count))
        }
    }

    /// The heading that stays at the top, and how far the next one has pushed it up; nil while the head is still there.
    func pinned(offset: CGFloat) -> (season: Int, push: CGFloat)? {
        guard let index = seasons.lastIndex(where: { $0.top < offset }) else { return nil }
        return (index, min(0, seasons[index].end - offset - Self.heading))
    }

    /// The scroll position that shows a row under its season's heading.
    func offset(showing index: Int, viewport: CGFloat) -> CGFloat {
        guard let top = top(of: index) else { return 0 }
        // Near the head, the head stays, and with it Resume: the list moves only as far as it takes to see the row and a little after it.
        let little = max(0, top + Self.row * 1.4 - viewport)
        if little <= Self.head / 2 { return little }
        return max(0, min(top - Self.heading - Self.row / 2, height - viewport))
    }
}

/// One episode: picture, number and title, two lines, running time, check. All of it in one box of one height, its words drawn in one piece.
struct PlexEpisodeRow: View {
    let desk: PlexDesk
    let one: PlexDetails
    let isSelected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            PlexArt(pictures: desk.pictures, key: one.title.picture.map { PlexPictureKey(server: desk.server.id, path: $0, size: .still) })
                .frame(width: 144, height: 81)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(alignment: .bottom) { PlexProgressBar(fraction: PlexStage.fraction(one)).padding(6).opacity(one.title.place > 0 ? 1 : 0) }
            Canvas { context, size in Self.draw(&context, size: size, one: one) }
                .hdrControl()      // a Canvas ends at normal white: the finished drawing is raised
                .frame(maxWidth: .infinity)
                .frame(height: 81)
            Image(systemName: "checkmark.circle.fill").hdrSymbol().foregroundStyle(.hdr(Color(red: 0.4, green: 0.85, blue: 0.55)))
                .opacity(one.title.watched == .yes ? 1 : 0)
                .frame(width: 18, height: 81, alignment: .top)
                .padding(.top, 2)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 8)
        .frame(height: PlexShowLayout.row)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.hdrWhite(isSelected ? 0.16 : 0)).padding(.horizontal, 14))
        .overlay(alignment: .leading) { Capsule().fill(.hdr(.accentColor)).frame(width: 3, height: PlexShowLayout.row - 20).padding(.leading, 16).opacity(isSelected ? 1 : 0) }
        .contentShape(Rectangle())
    }

    private static func draw(_ context: inout GraphicsContext, size: CGSize, one: PlexDetails) {
        let number = one.episode.map { String($0.number) } ?? ""
        func line(_ text: Text, _ level: HDRForeground.Base, _ rect: CGRect) {
            context.draw(context.resolve(text.foregroundStyle(HDRForeground(level: level))), in: rect)
        }
        let length = one.title.duration > 0 ? PlexWords.time(Double(one.title.duration)) : ""
        let timeText = context.resolve(Text(length).font(.system(size: 12)).monospacedDigit().foregroundStyle(HDRForeground(level: .secondary)))
        let time = timeText.measure(in: size)
        context.draw(timeText, at: CGPoint(x: size.width, y: 1), anchor: .topTrailing)
        line(Text(number).font(.system(size: 13, weight: .semibold)).monospacedDigit(), .secondary, CGRect(x: 0, y: 0, width: 34, height: 18))
        line(Text(Self.oneLine(one.title.title, width: size.width - 46 - time.width)).font(.system(size: 13, weight: .semibold)), .primary,
             CGRect(x: 34, y: 0, width: max(10, size.width - 34 - time.width - 8), height: 18))
        line(Text(one.summary).font(.system(size: 12)), .secondary, CGRect(x: 34, y: 24, width: max(10, min(620, size.width - 34)), height: 32))
    }

    /// A title is one line: what does not fit ends in an ellipsis. (About 7 points a letter.)
    static func oneLine(_ text: String, width: CGFloat) -> String {
        let room = max(8, Int(width / 7.4))
        return text.count > room ? text.prefix(room - 1).trimmingCharacters(in: .whitespaces) + "…" : text
    }
}

/// The heading of a season: its name, and what of it is left.
struct PlexSeasonHeading: View {
    let name: String
    let count: Int
    let unwatched: Int

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(name).font(.system(size: 17, weight: .semibold)).foregroundStyle(.hdrPrimary)
            Spacer()
            Text(PlexWords.count(count, "episode") + (unwatched > 0 ? ", \(unwatched) unwatched" : ", all watched"))
                .font(.system(size: 12)).monospacedDigit().foregroundStyle(.hdrSecondary)
        }
        .padding(.horizontal, 28)
        .frame(height: PlexShowLayout.heading)
        .contentShape(Rectangle())
    }
}

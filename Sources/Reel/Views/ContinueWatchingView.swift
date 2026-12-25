import SwiftUI

/// "Continue Watching" on the welcome screen: up to eight unfinished videos as cards with a picture from the resume point, the title, a progress
/// bar and the time left. Cards have one fixed size; hover and keyboard focus show as an outline in the same box, never as a change of size.
struct ContinueWatchingSection: View {
    let model: PlayerModel
    let store: ContinueWatchingStore
    @FocusState private var focused: URL?
    @State private var hovered: URL?
    @State private var hiddenEdges = ScrollEdges(leading: false, trailing: false)

    /// Which sides of the row have more cards past the edge.
    struct ScrollEdges: Equatable {
        var leading: Bool
        var trailing: Bool

        /// The sides with a card clipped by the edge. `offset` is how far the row is scrolled, `container` the visible width, `content` the row's
        /// width, `inset` the empty padding at each end of the row: when only that padding is past the edge, no card is cut and nothing fades.
        static func make(offset: CGFloat, container: CGFloat, content: CGFloat, inset: CGFloat = rowPadding) -> ScrollEdges {
            ScrollEdges(leading: offset > inset, trailing: offset + container < content - inset)
        }
    }

    static let cardWidth: CGFloat = 168
    static let pictureHeight: CGFloat = 94
    static let spacing: CGFloat = 12
    static let fade: CGFloat = 36
    /// The empty space at each end of the row of cards.
    static let rowPadding: CGFloat = 4

    var body: some View {
        if !store.items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Continue Watching")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.hdrWhite(0.78))
                    .padding(.leading, 6)
                    .accessibilityAddTraits(.isHeader)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Self.spacing) {
                        ForEach(store.items) { item in card(item) }
                    }
                    .padding(.horizontal, Self.rowPadding)
                    .padding(.vertical, 4)
                }
                // Cards that run past an edge fade out there, so a sliver of the next card is not a hard cut through its title.
                .onScrollGeometryChange(for: ScrollEdges.self) { geometry in
                    ScrollEdges.make(offset: geometry.contentOffset.x, container: geometry.containerSize.width, content: geometry.contentSize.width)
                } action: { _, edges in
                    hiddenEdges = edges
                }
                .mask {
                    HStack(spacing: 0) {
                        LinearGradient(colors: [hiddenEdges.leading ? .clear : .black, .black], startPoint: .leading, endPoint: .trailing).frame(width: Self.fade)
                        Rectangle()
                        LinearGradient(colors: [.black, hiddenEdges.trailing ? .clear : .black], startPoint: .leading, endPoint: .trailing).frame(width: Self.fade)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Continue Watching")
            }
            .frame(maxWidth: 740)
        }
    }

    private func card(_ item: ContinueWatchingItem) -> some View {
        let lit = hovered == item.id || focused == item.id
        return Button { model.openFromStartScreen(item.url) } label: {
            VStack(alignment: .leading, spacing: 6) {
                picture(item)
                    .frame(width: Self.cardWidth, height: Self.pictureHeight)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.thumbnail + 2, style: .continuous))
                    .overlay(alignment: .bottom) { progress(item.fraction).padding(.horizontal, 6).padding(.bottom, 6) }
                    .overlay(RoundedRectangle(cornerRadius: Radius.thumbnail + 2, style: .continuous)
                        .strokeBorder(focused == item.id ? AnyShapeStyle(.hdr(.accentColor)) : AnyShapeStyle(.hdrWhite(lit ? 0.55 : 0.0)), lineWidth: focused == item.id ? 2.5 : 1.5))
                Text(item.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.hdrWhite)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: Self.cardWidth, alignment: .leading)
                Text(item.remainingText)
                    .font(.system(size: 11))
                    .foregroundStyle(.hdrWhite(0.7))
                    .lineLimit(1)
                    .frame(width: Self.cardWidth, alignment: .leading)
            }
            .frame(width: Self.cardWidth, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused, equals: item.id)
        .focusEffectDisabled()
        .onHover { inside in
            if inside { hovered = item.id } else if hovered == item.id { hovered = nil }
        }
        .onKeyPress(.leftArrow) { move(from: item, by: -1) }
        .onKeyPress(.rightArrow) { move(from: item, by: 1) }
        .contextMenu {
            Button("Start from Beginning") { startOver(item) }
            Divider()
            Button("Remove from Continue Watching") { store.remove(item) }
        }
        .accessibilityLabel(item.accessibilityLabel)
        .accessibilityHint("Resumes at \(item.positionText)")
        .accessibilityAction(named: "Start from Beginning") { startOver(item) }
        .accessibilityAction(named: "Remove from Continue Watching") { store.remove(item) }
    }

    @ViewBuilder
    private func picture(_ item: ContinueWatchingItem) -> some View {
        if let image = store.picture(for: item) {
            // HDR-exempt: the picture is video content, shown as it is
            Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
        } else {
            ZStack {
                Rectangle().fill(.hdrWhite(0.10))
                Image(systemName: "film").hdrSymbol()
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(.hdrWhite(0.45))
                    .accessibilityHidden(true)
            }
        }
    }

    /// The share watched: a thin bar along the bottom of the picture.
    private func progress(_ fraction: Double) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.hdrWhite(0.35))
                Capsule().fill(.hdrWhite).frame(width: max(3, geometry.size.width * fraction))
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }

    private func startOver(_ item: ContinueWatchingItem) {
        store.forgetPosition(of: item)
        model.openFromStartScreen(item.url)
    }

    private func move(from item: ContinueWatchingItem, by step: Int) -> KeyPress.Result {
        guard let index = store.items.firstIndex(where: { $0.id == item.id }) else { return .ignored }
        let next = index + step
        guard store.items.indices.contains(next) else { return .handled }
        focused = store.items[next].id
        return .handled
    }
}

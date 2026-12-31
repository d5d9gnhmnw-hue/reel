import SwiftUI

/// The picture of a title, in a box of fixed size that is there before it.
struct PlexResultPicture: View {
    let desk: PlexDesk
    let title: PlexTitle?
    let size: CGSize
    @State private var image: CGImage?
    /// Goes up when the server is back and this picture never came.
    @State private var again = 0

    private struct Want: Equatable { let key: PlexPictureKey?, again: Int }

    private var key: PlexPictureKey? { title?.picture.map { PlexPictureKey(server: desk.server.id, path: $0, size: title?.kind == .episode ? .still : .small) } }

    var body: some View {
        ZStack {
            Rectangle().fill(.hdrWhite(0.08))
            if let image = image ?? key.flatMap(desk.pictures.ready) {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)   // HDR-exempt: the picture is content, shown as it is
            } else {
                Image(systemName: "film").hdrSymbol().foregroundStyle(.hdrTertiary)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .task(id: Want(key: key, again: again)) { if let key { image = await desk.pictures.load(key, urgency: .inView) } }
        .onReceive(NotificationCenter.default.publisher(for: .plexBack)) { _ in if image == nil, key != nil { again += 1 } }
    }
}

private struct PlexResultOutline: ViewModifier {
    let isOn: Bool
    func body(content: Content) -> some View {
        content.overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(isOn ? AnyShapeStyle(.hdr(.accentColor)) : AnyShapeStyle(.hdrWhite(0.12)), lineWidth: isOn ? 3 : 1) }
    }
}

/// A film or a show: its poster, its name, its year.
struct PlexResultCard: View {
    static let width = 120.0
    static let space = 20.0
    /// How many stand side by side in a page this wide: what the grid of the page makes of it.
    static func columns(in width: Double) -> Int { max(1, Int((width + space) / (Self.width + space))) }
    let desk: PlexDesk
    let found: PlexFound
    let isOn: Bool

    var body: some View {
        if case .title(let title) = found {
            VStack(alignment: .leading, spacing: 4) {
                PlexResultPicture(desk: desk, title: title, size: CGSize(width: Self.width, height: 180)).modifier(PlexResultOutline(isOn: isOn))
                Text(title.title).font(.system(size: 12)).foregroundStyle(isOn ? AnyShapeStyle(.hdrPrimary) : AnyShapeStyle(PlexPosterWords(line: .title))).lineLimit(1).truncationMode(.tail)
                Text(title.year > 0 ? String(title.year) : " ").font(.system(size: 11)).foregroundStyle(PlexPosterWords(line: .under)).monospacedDigit()
            }
            .frame(width: Self.width, alignment: .leading)
            .help(title.title)
        }
    }
}

/// An episode or a file: a line.
struct PlexResultRow: View {
    let desk: PlexDesk
    let found: PlexFound
    let isOn: Bool

    private var words: (name: String, under: String) {
        switch found {
        case .title(let title):
            (title.title, title.duration > 0 ? "\(max(1, Int(title.duration / 60))) min" : "")
        case .file(let url):
            (url.deletingPathExtension().lastPathComponent, url.deletingLastPathComponent().lastPathComponent)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            if case .title(let title) = found {
                PlexResultPicture(desk: desk, title: title, size: CGSize(width: 76, height: 43))
            } else {
                PlexResultPicture(desk: desk, title: nil, size: CGSize(width: 76, height: 43))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(words.name).font(.system(size: 13)).foregroundStyle(.hdrPrimary).lineLimit(1).truncationMode(.tail)
                Text(words.under).font(.system(size: 11)).foregroundStyle(.hdrSecondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(6)
        .modifier(PlexResultOutline(isOn: isOn))
        .help(words.name)
    }
}

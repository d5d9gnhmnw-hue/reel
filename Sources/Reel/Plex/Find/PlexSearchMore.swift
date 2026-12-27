import SwiftUI

/// Over a wall that was narrowed: what only the server can know (episodes, another spelling), a moment after the last letter. An overlay, so nothing changes its size.
struct PlexSearchMore: View {
    let desk: PlexDesk
    let navigation: PlexNavigation
    let library: PlexLibrary
    @State private var more = 0

    /// What the titles of the wall cannot show: an episode, or a title whose name does not hold the words.
    static func beyond(_ found: [PlexTitle], words: String, kind: PlexKind) -> Int {
        let key = PlexArrangement.folded(words)
        return found.filter { $0.kind != kind || !PlexArrangement.folded($0.title).contains(key) }.count
    }

    var body: some View {
        let words = navigation.wallSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        Button {
            navigation.go(to: .search(words))
        } label: {
            HStack(spacing: 10) {
                Text("\(more) more on your server").font(.system(size: 13)).monospacedDigit().foregroundStyle(.hdrPrimary)
                Text("Show").font(.system(size: 13, weight: .medium)).foregroundStyle(.hdr(.accentColor))
            }
            .padding(.horizontal, 16)
            .frame(width: 260, height: 40)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .reelGlass(cornerRadius: 20)
        .padding(.bottom, 20)
        .opacity(more > 0 && navigation.isOnWall ? 1 : 0)
        .allowsHitTesting(more > 0 && navigation.isOnWall)
        .task(id: words) {
            more = 0
            guard !words.isEmpty, navigation.isOnWall else { return }
            do { try await Task.sleep(for: .seconds(PlexFind.pause)) } catch { return }
            guard let found = try? await desk.queries.search(words, in: library), !Task.isCancelled else { return }
            more = Self.beyond(found, words: words, kind: library.kind)
        }
    }
}

import AppKit
import Foundation

/// How the pages start playback: always in Reel's normal player window.
@MainActor
enum PlexPlayer {
    /// Tests and the report use one of their own.
    static var provider = PlexProvider.shared
    /// An evening's worth of a show.
    static let longestList = 500
    private static weak var deskSeen: PlexDesk?

    /// Somebody is signed in: when Reel has started, and after a sign-in. The Keychain and the server are asked when a window or a title of it opens.
    static func launched() { SourceItems.register(provider) }

    /// `model` nil: the player window in front, or a new one. An episode brings the rest of its show along.
    static func play(_ titles: [PlexPlayable], startingAt index: Int = 0, from start: PlexStart, server: PlexServerKey, in model: PlayerModel? = nil) {
        guard !titles.isEmpty, connect(server, provider) else { return }
        let first = max(0, min(index, titles.count - 1))
        let offered = provider.offer(Array(titles[first...].prefix(longestList)), server: server, start: start)
        SourceItems.register(provider)
        PlaylistMetadata.shared.declare(Dictionary(offered.map { ($0.url, PlaylistMetadata.Declared(title: $0.title.title, duration: $0.title.parts > 1 ? nil : $0.title.duration > 0 ? $0.title.duration : nil)) },
                                                   uniquingKeysWith: { a, _ in a }))
        let target = model ?? WindowManager.shared.windowForOpening()
        target.open(offered[0].url, playlist: .explicit(offered.map(\.url)))
        // One session for each time a film is played. (Only now: opening has just said "stopped" for what was here, under its own session.)
        provider.newSessions(for: offered.map(\.url), besides: target)
        if model == nil { NSApp?.activate() }
    }

    /// The way to the server of the desk: the window's own client and reporter. Made anew after another sign-in.
    @discardableResult
    static func connect(_ server: PlexServerKey, _ provider: PlexProvider, house given: PlexHouse? = nil) -> Bool {
        let house = given ?? .shared
        if let desk = house.desk, desk.server.id == server, deskSeen !== desk || provider.link(server) == nil {
            deskSeen = desk
            // (The desk of a window of last time knows no address of its server, but the way to it.)
            let info = desk.server, make = house.services.client, known = house.client(of: server) ?? PlexRestoration.way(of: desk)
            let client = Task { () -> any PlexServing in
                if let known { return known }
                return await make(info, false)
            }
            provider.connect(PlexLink(server: server, client: client, queries: desk.queries, pictures: desk.pictures, reports: desk.reports))
        }
        return provider.link(server) != nil
    }

    /// For a title that is opened anew after another sign-in, or while no window of the server is open: only now the saved sign-in is read. nil: nobody is signed in.
    static func way(to server: PlexServerKey, for provider: PlexProvider) async throws(PlexError) -> PlexLink? {
        if connect(server, provider) { return provider.link(server) }
        let house = PlexHouse.shared
        guard house.wasSignedIn, let info = try await house.services.account.servers().first(where: { $0.id == server }) else { return nil }
        let client = await house.services.client(info, false)
        guard house.wasSignedIn else { return nil }
        let desk = house.services.desk(info, client)
        provider.connect(PlexLink(server: server, client: Task { client }, queries: desk.queries, pictures: desk.pictures, reports: desk.reports))
        return provider.link(server)
    }

    /// From a reporter: the server wants this session stopped.
    nonisolated static func serverEnded(_ server: PlexServerKey, _ item: PlexItemID, session: String, words: String?) {
        Task { @MainActor in provider.serverEnded(server, item, session: session, words: words) }
    }
}

import Foundation

@MainActor
enum PlexFilmPlay {
    /// Plays what a page or the look shows, with the chosen file.
    static func play(_ model: PlexFilmModel, from start: PlexStart, in player: PlayerModel? = nil) {
        guard let title = model.title, let version = model.version else { return }
        let server = model.desk.server.id
        PlexPlayer.provider.pick(model.pick, server, model.id)
        let total = version.parts.reduce(0) { $0 + max(0, $1.duration) }
        let playable = PlexPlayable(item: model.id, title: PlexFilmWords.playTitle(title, model.details), duration: total > 0 ? total : model.duration, parts: max(1, version.parts.count))
        PlexPlayer.play([playable], from: start, server: server, in: player)
    }
}

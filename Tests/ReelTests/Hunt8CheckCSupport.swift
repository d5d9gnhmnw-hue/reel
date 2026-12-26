import XCTest
@testable import Reel

/// HUNT8, check of part C: what the tests of the hunter (Hunt8CSupport and the four Hunt8C classes) do not decide. Loopback only, nothing is encoded.
/// Each test says whether it fails before the cure ("decides") or must hold before and after it ("stays").
@MainActor
enum H8K {
    static func player(_ urls: [URL], place: Double? = nil) -> PlayerModel {
        let model = PlayerModel(preferences: K6.preferences())
        model.volume = 0
        if let place { model.preferences.savePosition(place, for: urls[0], duration: 60) }
        model.open(urls[0], playlist: Playlist.explicit(urls), autoplay: true)
        return model
    }

    static func failure(_ model: PlayerModel) -> String? { if case .failed(let text) = model.status { return text }; return nil }

    /// Waits, at most `limit` seconds, and gives back how long it took and every line that stood on the picture meanwhile.
    static func watch(_ model: PlayerModel, _ limit: Double, until: () -> Bool = { false }) -> (seconds: Double, words: [String]) {
        let began = Date()
        var words: [String] = []
        K6.spin(limit) {
            if let t = model.hud?.text, words.last != t { words.append(t) }
            return until()
        }
        return (Date().timeIntervalSince(began), words)
    }

    /// All the waits of the five tries (30 s), the opening of each, and room for a busy Mac.
    static let allTries = 80.0

    static func film(_ server: StubServer, _ path: String, _ data: Data, _ fault: H8C.Fault = H8C.Fault()) -> URL {
        server.route(path) { [server] request, conn in
            if let way = fault.way { fault.hit(); H8C.fail(way, conn); return }
            guard let from = request.headers["range"].flatMap({ Int($0.dropFirst(6).prefix { $0.isNumber }) }), from < data.count else { server.respond(conn, type: "video/x-matroska", body: data); return }
            conn.send("HTTP/1.1 206 Partial Content\r\nContent-Type: video/x-matroska\r\nAccept-Ranges: bytes\r\nContent-Length: \(data.count - from)\r\nContent-Range: bytes \(from)-\(data.count - 1)/\(data.count)\r\nConnection: close\r\n\r\n")
            conn.send(data.suffix(from: data.startIndex + from))
            conn.close()
        }
        return server.base(path)
    }
}

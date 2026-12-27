import Foundation

extension PlexBench {
    /// The numbers of playing: A5 (Play to the first frame, the middle one of three) and F1 (conversions the server was asked for).
    /// F2 needs a minute of a film on screen; the statistics panel shows it.
    @MainActor static func measurePlay(_ server: URL) async -> [String: Result] {
        guard let session = try? await PlexReport.Session(server), let item = PlexItemID("100000") else { return [:] }
        defer { session.end() }
        let model = session.model
        var times: [Double] = []
        for _ in 0..<3 {
            let begun = ContinuousClock.now
            PlexPlayer.play([PlexPlayable(item: item, title: "Stand-in Film")], from: .beginning, server: session.key, in: model)
            while !(model.isPlaying && model.currentTime > 0), begun.duration(to: .now) < .seconds(20) {
                try? await Task.sleep(for: .milliseconds(5))
            }
            guard model.isPlaying else { return [:] }
            times.append(begun.duration(to: .now) / .milliseconds(1))
            model.close()
        }
        var results = ["A5": Result(value: times.sorted()[1].rounded(), note: "first \(Int(times[0])) ms")]
        if let body = try? await session.stand.data("/stand-in/counts"),
           let counts = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let conversions = counts["conversions"] as? Int {
            results["F1"] = Result(value: Double(conversions))
        }
        return results
    }
}

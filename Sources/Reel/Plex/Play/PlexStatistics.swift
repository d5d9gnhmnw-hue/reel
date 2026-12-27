import Foundation

/// The two rows of the statistics panel: what is played, and how the server is reached. No name and no address.
enum PlexStatistics {
    static func rows(version: Int, of versions: Int, reach: PlexConnection.Reach?, encrypted: Bool, bitrate: Int) -> [(String, String)] {
        var file = "Original file · not converted"
        if versions > 1 { file += " · version \(version) of \(versions)" }
        var way = reach.map(\.words) ?? "Not known"
        if reach != nil { way += encrypted ? " · encrypted" : " · not encrypted" }
        if bitrate > 0 { way += " · needs " + (bitrate >= 1_000 ? String(format: "%.0f Mbps", Double(bitrate) / 1_000) : "\(bitrate) kbps") }
        return [(PlexFeature.shortName, file), ("Reached", way)]
    }
}

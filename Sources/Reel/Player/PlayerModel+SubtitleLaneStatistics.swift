import Foundation

extension PlayerModel {
    /// One statistics row for what the subtitle lanes are doing: the second track, the text encoding of the subtitle file, the playlist search.
    /// "Second: English, top · Text: Windows-1251 (detected)". Nil when none of it is in use.
    var subtitleLaneStatisticsText: String? {
        var parts: [String] = []
        if let second = secondSubtitleStatisticsText { parts.append("Second: " + second) }
        if let decoded = activeSubtitleFile?.decoded {
            parts.append("Text: \(decoded.encoding.title)" + (chosenTextEncoding != nil ? " (chosen)" : decoded.wasDetected ? " (detected)" : ""))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

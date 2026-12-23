import Foundation

extension Demuxer {
    /// Seeks to `seconds` minus `preroll`. When that is before the start of the file the seek goes to the first packet
    /// including any priming frames an AAC or MP3 stream keeps there (a negative target); demuxers that refuse a negative
    /// target get the plain start of the file.
    func seek(to seconds: Double, preroll: Double, onFileClock: Bool = false) throws {
        let early = seconds - preroll
        guard preroll > 0, early < 0 else { return try seek(to: max(0, early), onFileClock: onFileClock) }
        do { try seek(to: early, onFileClock: onFileClock) } catch { try seek(to: 0, onFileClock: onFileClock) }
    }
}

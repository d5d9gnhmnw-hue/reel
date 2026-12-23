import Foundation

/// `Reel --disc-report PATH`: what Reel makes of an Audio CD or Video CD folder (or mounted volume): kind, track list with titles and lengths, where
/// the titles came from, and for the first track of a Video CD the streams found through the sector layer and the number of damaged sectors.
enum OpticalReport {
    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let path = SourceReports.value(after: "--disc-report", in: args) else { return false }
        DispatchQueue.global().async {
            let lines = run(URL(fileURLWithPath: path))
            print(lines.joined(separator: "\n"))
            exit(lines.last == "result: OK" ? 0 : 1)
        }
        return true
    }

    static func run(_ url: URL) -> [String] {
        guard let disc = OpticalMedia.detect(url) else { return ["disc: none (not an Audio CD or Video CD)", "result: not a disc"] }
        var lines = ["disc: \(disc.kind.label)", "tracks: \(disc.tracks.count)", "titles from: \(disc.titleSource)"]
        for t in disc.tracks { lines.append("  " + OpticalTracksMenu.line(t)) }
        if let first = disc.tracks.first {
            let token = IOInterruptToken()
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) { token.cancel() }
            guard let demuxer = try? Demuxer(url: first.url, interrupt: token) else { return lines + ["result: first track did not open"] }
            lines.append("first track: \(demuxer.info.primaryVideo.map { "\($0.codecName) \($0.width)x\($0.height)" } ?? "no video"), \(demuxer.info.audioStreams.first?.codecName ?? "no audio"), \(String(format: "%.1f", demuxer.info.duration)) s")
            if let sectors = demuxer.sectorSource {
                var packets = 0
                loop: while true { switch demuxer.readPacket() { case .packet: packets += 1; default: break loop } }
                lines.append("sectors: \(sectors.sectorCount) read through the CD-XA layer, \(sectors.damagedSectors) damaged, \(packets) packets")
            }
        }
        return lines + ["result: OK"]
    }
}

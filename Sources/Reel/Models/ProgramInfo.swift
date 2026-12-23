import CFFmpeg
import Foundation

/// One program (service) of an MPEG transport stream: the numbered list a broadcast capture carries, each with its own picture, sound and
/// subtitles. The name comes from the service table (SDT) when the capture has one.
struct ProgramInfo: Equatable, Identifiable {
    /// The program number (service id) as the stream numbers it.
    var number: Int
    var name: String?
    var provider: String?
    /// The streams (by index into `MediaInfo.streams`) that belong to it.
    var streamIndexes: [Int]
    var id: Int { number }

    /// What the menu shows.
    var title: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? "Program \(number)" }

    /// The programs of an opened transport stream. Programs with none of the file's streams are left out (a service table that lists
    /// channels the capture does not carry); nothing is read from other containers (HLS makes a "program" per quality level, which is not a
    /// choice of channel).
    static func read(from ctx: UnsafeMutablePointer<AVFormatContext>, streamCount: Int) -> [ProgramInfo] {
        guard let name = ctx.pointee.iformat?.pointee.name, ["mpegts", "mpegtsraw"].contains(String(cString: name)) else { return [] }
        let count = Int(ctx.pointee.nb_programs)
        guard count > 0, let list = ctx.pointee.programs else { return [] }
        var out: [ProgramInfo] = []
        for i in 0..<count {
            guard let p = list[i] else { continue }
            var indexes: [Int] = []
            if let members = p.pointee.stream_index {
                for k in 0..<Int(p.pointee.nb_stream_indexes) {
                    let index = Int(members[k])
                    if index < streamCount, !indexes.contains(index) { indexes.append(index) }
                }
            }
            guard !indexes.isEmpty else { continue }
            let number = Int(p.pointee.program_num)
            guard !out.contains(where: { $0.number == number }) else { continue }
            out.append(ProgramInfo(number: number,
                                   name: FFmpeg.dictionaryValue(p.pointee.metadata, "service_name")?.trimmingCharacters(in: .whitespacesAndNewlines),
                                   provider: FFmpeg.dictionaryValue(p.pointee.metadata, "service_provider")?.trimmingCharacters(in: .whitespacesAndNewlines),
                                   streamIndexes: indexes.sorted()))
        }
        return out.sorted { $0.number < $1.number }
    }
}

extension MediaInfo {
    /// The file narrowed to one program's streams (the programs list stays whole). Unknown number: unchanged.
    func restricted(toProgram number: Int) -> MediaInfo {
        guard let program = programs.first(where: { $0.number == number }) else { return self }
        var copy = self
        let keep = Set(program.streamIndexes)
        copy.streams = streams.filter { keep.contains($0.index) }
        copy.selectedProgram = number
        copy.chosenVideoIndex = nil
        return copy
    }

    /// The program an engine starts in: the one with the file's first picture, else the first with sound, else the first.
    var startingProgram: ProgramInfo? {
        guard programs.count > 1 else { return nil }
        if let video = videoStreams.first, let p = programs.first(where: { $0.streamIndexes.contains(video.index) }) { return p }
        if let audio = audioStreams.first, let p = programs.first(where: { $0.streamIndexes.contains(audio.index) }) { return p }
        return programs.first
    }
}

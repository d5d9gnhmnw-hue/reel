import Foundation

/// The streams of one quality of an HLS master playlist: its picture, its sound and the renditions it names.
struct VariantGroup: Equatable {
    var bandwidth: Int64
    var streamIndexes: [Int]
}

/// Which program of a broadcast, or which quality of a list, the window shows. A recording, a conversion and a clip keep that one.
struct ShownProgram: Equatable, Sendable {
    /// The program number of a transport stream (nil: not one with several programs).
    var program: Int?
    /// The advertised bandwidth and the size of the picture of an HLS quality (0: unknown).
    var bandwidth: Int64 = 0
    var width = 0
    var height = 0
}

extension MediaInfo {
    /// The one rule for "which streams belong to what is watched": the indexes of the streams that belong only to other programs of a transport
    /// stream, or to other qualities of an HLS list. Shared renditions and streams of no program stay. Empty when nothing tells them apart.
    /// - Parameter shown: what the window shows; nil (or unknown in this file) takes the program a player starts in, or the best quality.
    func streamsOfOtherPrograms(_ shown: ShownProgram?) -> Set<Int> {
        if programs.count > 1 {
            guard let chosen = program(shown) else { return [] }
            return Set(programs.flatMap(\.streamIndexes)).subtracting(chosen.streamIndexes)
        }
        guard variantGroups.count > 1 else { return [] }
        func picture(of group: VariantGroup) -> StreamInfo? { videoStreams.first { group.streamIndexes.contains($0.index) } }
        func rank(_ group: VariantGroup) -> (Int, Int64, Int) {
            let p = picture(of: group)
            return (p == nil ? 0 : 1, group.bandwidth, (p?.width ?? 0) * (p?.height ?? 0))
        }
        var matching: [VariantGroup] = []
        if let shown, shown.bandwidth > 0 {
            // A quality whose own list could not be read is still named, without a picture: it does not count where the window showed one.
            matching = variantGroups.filter { $0.bandwidth == shown.bandwidth && (shown.width == 0 || picture(of: $0) != nil) }
            let sameSize = matching.filter { picture(of: $0).map { $0.width == shown.width && $0.height == shown.height } ?? false }
            if !sameSize.isEmpty { matching = sameSize }
        }
        // The first of the best, as the list names it.
        var chosen = matching.first
        if chosen == nil { for group in variantGroups where chosen == nil || rank(group) > rank(chosen!) { chosen = group } }
        guard let chosen else { return [] }
        var out = Set(variantGroups.flatMap(\.streamIndexes)).subtracting(chosen.streamIndexes)
        // A quality without sound of its own (pictures alone, the sound an entry by itself): the sound of the entries that have no picture goes
        // with it, and when there is none, all sound stays.
        let sounds = Set(audioStreams.map(\.index))
        if sounds.isDisjoint(with: chosen.streamIndexes) {
            let alone = sounds.intersection(variantGroups.filter { picture(of: $0) == nil }.flatMap(\.streamIndexes))
            out.subtract(alone.isEmpty ? sounds : alone)
        }
        return out
    }

    /// The program of a transport stream with several that the window shows; unknown: the one a player starts in.
    func program(_ shown: ShownProgram?) -> ProgramInfo? {
        guard programs.count > 1 else { return nil }
        return programs.first { $0.number == shown?.program }
            ?? primaryVideo.flatMap { picture in chosenVideoIndex == picture.index ? programs.first { $0.streamIndexes.contains(picture.index) } : nil }
            ?? startingProgram
    }

    /// The sound that stands for stream `index` among the streams that stay: itself; else the one of the same language at the same place in
    /// its quality or program; else the default; else the first.
    func counterpart(ofSound index: Int, leavingOut elsewhere: Set<Int>) -> Int? {
        let kept = audioStreams.filter { !elsewhere.contains($0.index) }
        if kept.contains(where: { $0.index == index }) { return index }
        if let wanted = audioStreams.first(where: { $0.index == index }) {
            let own = variantGroups.first { $0.streamIndexes.contains(index) }?.streamIndexes ?? programs.first { $0.streamIndexes.contains(index) }?.streamIndexes ?? []
            let place = audioStreams.filter { own.contains($0.index) && $0.language == wanted.language }.firstIndex { $0.index == index } ?? 0
            let same = kept.filter { $0.language == wanted.language }
            if !same.isEmpty { return same[min(place, same.count - 1)].index }
        }
        return (kept.first(where: \.isDefault) ?? kept.first)?.index
    }

    /// Where the kept picture and sound begin on the file's clock, for a transport stream with several programs, each perhaps with a clock of its own.
    func programStart(of indexes: [Int]) -> Double? {
        guard programs.count > 1 else { return nil }
        return streams.filter { indexes.contains($0.index) && ($0.kind == .video || $0.kind == .audio) && !$0.isAttachedPicture }.compactMap(\.startTime).min()
    }
}

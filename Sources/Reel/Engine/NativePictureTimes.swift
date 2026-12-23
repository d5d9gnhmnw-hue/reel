import AVFoundation
import Foundation

/// Where a file's pictures are, in item time. The only proof that a picture was lost.
///
/// The player reports when a picture is to be shown, which is its own time moved to the display's next refresh (a 24 fps picture at 0.125 s is
/// reported at 0.1333 s on a 60 Hz display). So a reported time stands for the last picture at or before it.
protocol PictureTimes: Sendable {
    /// The times of the pictures between the one on screen at `first` and the one on screen at `second`, neither included, in order; nil when
    /// that cannot be told.
    func pictures(between first: Double, and second: Double) -> [Double]?
}

/// The picture times of a local file's video track, read from its sample table with a sample cursor (no media data is read).
/// Cursors speak media time; the player speaks track time, so the track's edit segments translate between the two.
final class NativePictureTimes: PictureTimes, @unchecked Sendable {
    /// Above this a picture lasts hardly longer than the 4 ms between two looks at the output: a picture that was shown can be missed by us, so
    /// nothing is claimed (measured: 4 of 583 at 120 fps with nothing lost).
    static let fastestCountable: Float = 100
    /// Two times this close are the same picture.
    private static let same = 0.0005
    /// More pictures than this between two shown ones is not an ordinary gap.
    private static let most = 400
    /// The kept cursor is stepped on to a place up to this many seconds after it; farther, or behind that, a new one is made.
    private static let reach = 1.5

    private let track: AVAssetTrack
    private let segments: [CMTimeMapping]
    private let lock = NSLock()
    /// Where the last lookup ended. Making a cursor costs more the later the place is in the file (2.5 ms near the end of three hours); a step does not.
    private var kept: AVSampleCursor?

    private init(track: AVAssetTrack, segments: [CMTimeMapping]) {
        self.track = track
        self.segments = segments
    }

    /// Nil for a stream, a track without sample cursors, or one too fast to count.
    static func load(_ asset: AVAsset) async -> NativePictureTimes? {
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), let track = tracks.first,
              let (cursors, segments, fps) = try? await track.load(.canProvideSampleCursors, .segments, .nominalFrameRate),
              cursors, fps <= fastestCountable else { return nil }
        let mappings = segments.filter { !$0.isEmpty }.map(\.timeMapping)
        return mappings.isEmpty ? nil : NativePictureTimes(track: track, segments: mappings)
    }

    func pictures(between first: Double, and second: Double) -> [Double]? {
        // Both ends inside one edit segment; across an edit the times do not run on, so nothing is claimed.
        guard second > first, let mapping = segments.first(where: {
            first >= $0.target.start.seconds - Self.same && second <= $0.target.end.seconds + Self.same
        }) else { return nil }
        let source = mapping.source, target = mapping.target
        guard source.duration.seconds > 0, target.duration.seconds > 0 else { return nil }
        let scale = source.duration.seconds / target.duration.seconds
        func media(_ t: Double) -> Double { source.start.seconds + (t - target.start.seconds) * scale }
        let from = media(first), to = media(second)
        lock.lock(); defer { lock.unlock() }
        let cursor: AVSampleCursor
        if let kept, abs(kept.presentationTimeStamp.seconds - from) <= Self.reach {
            cursor = kept
        } else {
            guard let made = track.makeSampleCursor(presentationTimeStamp: CMTime(seconds: from, preferredTimescale: 1_000_000)) else { return nil }
            cursor = made
        }
        kept = nil
        // From the picture on screen at `first` to the one on screen at `second`: the ones in between are what the file has and was not shown.
        var steps = 0
        while cursor.presentationTimeStamp.seconds > from + Self.same, cursor.stepInPresentationOrder(byCount: -1) != 0 {
            steps += 1
            if steps > Self.most { return nil }
        }
        var found: [Double] = []
        var atEnd = false
        while cursor.presentationTimeStamp.seconds <= to + Self.same {
            let time = cursor.presentationTimeStamp.seconds
            // Well before `from` only when the kept cursor was behind: of those, the last one is all that is wanted.
            if time <= from + Self.same { found.removeAll(keepingCapacity: true) }
            found.append(target.start.seconds + (time - source.start.seconds) / scale)
            steps += 1
            if steps > Self.most { return nil }
            if cursor.stepInPresentationOrder(byCount: 1) == 0 { atEnd = true; break }
        }
        // At the end of what the cursor knows it is let go: a file may still be growing.
        if !atEnd { kept = cursor }
        // The cursor may have started a picture or two early: keep what lies after the last one at or before `from`, up to the one before the last.
        guard let shown = found.lastIndex(where: { $0 <= first + Self.same }), shown + 1 < found.count - 1 else { return [] }
        return Array(found[(shown + 1)..<(found.count - 1)])
    }
}

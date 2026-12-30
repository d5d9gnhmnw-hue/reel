import Foundation

/// How far a run's reading thread has come in the file, and whether it is waiting for the drive or the server right now. The engine asks when the sound or the
/// pictures handed over are nearly used up: only a reader that waits may stop the clock (`HybridEngine.waitForSource`), and only for something the file may
/// still hold there. Where the reader is past a moment and a track has nothing for it, there is nothing to wait for: a hole in the sound, a track that ended
/// earlier, a cover, slides. Times are the file's. Written on the reading thread, read on the main thread.
final class ReadProgress: @unchecked Sendable {
    enum Track { case picture, sound }

    /// The least one track lies behind the other in a file.
    static let interleave = 0.25
    /// The most that is believed. Sound is waited for that long (see `Session`); a picture further behind than what is read ahead comes too late to be shown
    /// at all: slides and the last pictures of a track that ends early are often stored many seconds late.
    static let soundMostBehind = 5.0, pictureMostBehind = 1.5
    /// A track without a packet for this long has a hole, or has ended: nothing is expected of it until it goes on.
    static let hole = 0.5

    private let lock = NSLock()
    private struct Read { var newest = -Double.infinity, behind = ReadProgress.interleave }
    private var picture = Read(), sound = Read()
    private var asking = false
    private var answers = 0
    private var ended = false

    /// The file was asked for its next packet, and has not answered.
    var isWaiting: Bool { lock.withLock { asking } }
    func asks() { lock.withLock { asking = true } }
    func answered() { lock.withLock { asking = false; answers += 1 } }
    /// The latest moment anything read belongs to (-infinity: nothing yet).
    var furthest: Double { lock.withLock { max(picture.newest, sound.newest) } }
    /// How many packets the file has given.
    var reads: Int { lock.withLock { answers } }
    func finished() { lock.withLock { asking = false; ended = true } }

    /// A packet of `track` that begins at `time`. How far each track lies behind the other is learned here: a broadcast has its sound seconds behind its picture.
    func note(_ track: Track, at time: Double) {
        lock.withLock {
            switch track {
            case .picture:
                picture.newest = max(picture.newest, time)
                if sound.newest - time <= Self.pictureMostBehind { picture.behind = max(picture.behind, sound.newest - time) }
            case .sound:
                sound.newest = max(sound.newest, time)
                if picture.newest - time <= Self.soundMostBehind { sound.behind = max(sound.behind, picture.newest - time) }
            }
        }
    }

    /// Up to where the file has been read for a track (with the lock held).
    private func read(_ track: Read) -> Double { max(picture.newest, sound.newest) - track.behind }

    /// Nothing more of `track` is expected up to `time`: that part has been read, or the track has a hole there.
    func isPast(_ time: Double, for track: Track) -> Bool {
        lock.withLock {
            let track = track == .picture ? picture : sound
            return ended || read(track) >= time || read(track) > track.newest + Self.hole
        }
    }

    /// Pictures were read that the decoder still holds, because it needs later ones first: the ones for `time`, `end` being where those it gave end.
    func decoderHolds(pictureFor time: Double, after end: Double) -> Bool {
        lock.withLock { picture.newest >= end - 0.001 && picture.newest - end < 2 && time <= picture.newest + 0.1 && read(picture) <= picture.newest + Self.hole }
    }
}

/// Whether a reader whose queue looks full has really no more to ask. Between two packets of a slow server it can look so for a moment: a piece of sound has come,
/// its decoder has not taken it yet, and nobody waits for the file. A film that went on then stood again half a second later.
struct FullQueueWatch {
    /// This long the reader must not have come any further.
    static let least = 0.1
    private var held: (reads: Int, since: TimeInterval)?

    mutating func look(isFull: Bool, reads: Int, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard isFull else { held = nil; return false }
        guard let held, held.reads == reads else { held = (reads, now); return false }
        return now - held.since >= Self.least
    }
}

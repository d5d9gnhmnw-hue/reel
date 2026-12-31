/// A film from a server that is meant to play and stands. The system player waits for its server without a word, and once the server was away for about 40
/// seconds it asks no more, although the server is back. Only the clock tells: `timeControlStatus` says "playing" for a moment at every attempt to wake it.
struct Standstill {
    /// The player is woken after standing this long, and then every `interval` seconds.
    static let patience = 15.0, interval = 10.0

    /// How long the clock has stood.
    private(set) var seconds = 0.0
    private var place = 0.0, loaded = 0.0
    private var moved: Double?
    /// When the server last sent something, or the player was last woken.
    private var active = 0.0
    /// How long nothing new has come from the server while the clock stood.
    private(set) var silence = 0.0
    private var heard = 0.0, farthest = 0.0

    /// Asked about once a second (`now`: the system's uptime). True when the player is to be woken. `loaded`: seconds of the film the player has. As long as
    /// that grows the server is only slow, and the player waits for enough to play on without a stop.
    mutating func look(place new: Double, loaded newLoaded: Double, end: Double = 0, rate: Float, plays: Bool, jumps: Bool, now: Double) -> Bool {
        if moved == nil || !plays || abs(new - place) > 0.25 * Double(rate) { moved = now }
        if newLoaded != loaded { active = now }
        // (A player that waits throws away what lies behind it and asks for that again: only what is new counts.)
        if end > farthest + 0.5 || moved == now || jumps { heard = now; farthest = end }
        place = new
        loaded = newLoaded
        seconds = now - (moved ?? now)
        silence = now - heard
        guard seconds >= Self.patience, now - active >= Self.interval, !jumps else { return false }
        active = now
        return true
    }
}

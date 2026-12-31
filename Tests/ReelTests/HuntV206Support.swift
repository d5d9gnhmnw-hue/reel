import AVFoundation
import CoreImage
import XCTest
@testable import Reel

/// Lane V206: films from a server. A way between the server and the Mac with one rate and a round trip (tools/stand-in-plex/link.py), and an eye on the window.
/// The films are made by V206/media/make.sh; every picture carries its number (HuntX205Support.swift reads it).
@MainActor
enum V206 {
    nonisolated static let folder = X5.root.deletingLastPathComponent().appendingPathComponent("media")
    nonisolated static func film(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "run V206/media/make.sh first")
        return url
    }

    /// A network: the time of one answer, and how many times faster it is than the film needs.
    struct Net { let name: String, rtt: Double, times: Double }
    static let home = Net(name: "home 5 ms 3x", rtt: 5, times: 3)
    static let far = Net(name: "far 60 ms 1.3x", rtt: 60, times: 1.3)

    static func bits(of url: URL, seconds: Double) -> Double {
        Double((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0) * 8 / seconds
    }

    struct Part { let path: String, from: Int, sent: Int, ago: Double, took: Double, client: Int, kind: String }

    static func say(_ text: String) { print("V206 " + text) }
    static func f(_ x: Double) -> String { String(format: "%.2f", x) }
}

/// A player in a window of its own, a server at the other end of a slow way, and what the person sees and hears.
@MainActor
final class V206Room {
    let px: PXPlay
    let model: PlayerModel
    let window: NSWindow
    let host = LayerHostView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
    let film: URL
    let seconds: Double
    private let began = ProcessInfo.processInfo.systemUptime
    var now: Double { ProcessInfo.processInfo.systemUptime - began }

    /// What stood in the window at one moment; written down when anything but the clock changes.
    struct Look: Equatable {
        var at = 0.0
        var status = "", playing = false, rate: Float = 0, clock = 0.0
        /// The number of the picture that stands (only while the clock does), and whether the layer has any picture.
        var picture: Int?, has = false
        var hud: String?, spinner = false, cues = ""
        func same(_ o: Look) -> Bool { status == o.status && playing == o.playing && rate == o.rate && picture == o.picture && has == o.has && spinner == o.spinner && hud == o.hud && cues == o.cues }
        var text: String {
            String(format: "%8.3f ", at) + "\(status)\(playing ? " plays" : "") rate \(rate) clock \(String(format: "%.3f", clock)) \(has ? "picture \(picture.map(String.init) ?? "?")" : "BLACK")" + (hud.map { " [\($0)]" } ?? "") + (spinner ? " (curtain)" : "") + (cues.isEmpty ? "" : " \"\(cues)\"")
        }
    }
    private(set) var looks: [Look] = []
    /// Every look of the clock: when, what it said, how fast it goes.
    private(set) var clocks: [(at: Double, clock: Double, rate: Float)] = []

    init(_ name: String, seconds: Double, at copy: URL? = nil, _ change: (Preferences) -> Void = { _ in }) throws {
        film = try copy ?? V206.film(name)
        self.seconds = seconds
        setenv("V206_WEB", V206.folder.path, 1)
        // (The stand-in does not start with a file that is not there: without the lane's folder it takes its own.)
        let beside = V206.folder.appendingPathComponent("beside.srt").path
        if FileManager.default.fileExists(atPath: beside) { setenv("V206_SUBTITLE", beside, 1) } else { unsetenv("V206_SUBTITLE") }
        px = try PXPlay(clock: 10, realDurations: true, media: [film])
        model = px.player()
        change(model.preferences)
        window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
    }

    func end() {
        host.hostedLayer = nil
        px.end()
        window.orderOut(nil)
        window.close()
    }

    func net(_ net: V206.Net) throws { try control("link?bits=\(V206.bits(of: film, seconds: seconds) * net.times)&rtt=\(net.rtt)") }
    func control(_ what: String) throws { XCTAssertEqual(try px.standIn.get("/stand-in/" + what, tv: true).status, 200) }

    var hybrid: HybridEngine? { model.engine as? HybridEngine }
    var native: NativeEngine? { model.engine as? NativeEngine }

    func look() -> Look {
        var l = Look()
        l.at = now
        switch model.status {
        case .empty: l.status = "empty"
        case .loading: l.status = "loading"
        case .ready: l.status = "ready"
        case .failed(let m): l.status = "FAILED \(m)"
        }
        l.playing = model.isPlaying
        l.hud = model.hud?.text
        l.cues = model.activeCues.compactMap(\.text).joined(separator: "|")
        if model.status == .loading, model.sourceCurtain != nil { l.spinner = true }
        if let e = hybrid {
            l.rate = e.clockRate; l.clock = e.currentTime
            l.has = e.displayLayer.isReadyForDisplay
            if l.rate == 0 { l.picture = W205.shown(e) }
        } else if let e = native {
            l.rate = Float(e.item?.timebase.map { CMTimebaseGetRate($0) } ?? 0); l.clock = e.currentTime
            l.has = e.playerLayer.isReadyForDisplay
        }
        return l
    }

    /// Turns the run loop, keeps the engine's layer in the window, and writes down what changes.
    @discardableResult
    func watch(_ limit: Double, until: () -> Bool = { false }) -> Bool {
        let start = now
        while now - start < limit {
            if until() { return true }
            if host.hostedLayer !== model.engine?.layer { host.hostedLayer = model.engine?.layer }
            let l = look()
            if looks.isEmpty || !looks[looks.count - 1].same(l) { looks.append(l) }
            clocks.append((l.at, l.clock, l.rate))
            RunLoop.current.run(until: Date().addingTimeInterval(0.003))
        }
        return until()
    }

    func looks(since at: Double) -> String { looks.filter { $0.at >= at }.map(\.text).joined(separator: "\n") }

    /// Everything the clock did not do as it should: stood (longer than 40 ms) or jumped, since `at`.
    func seams(since at: Double) -> [(at: Double, stood: Double, from: Double, to: Double)] {
        let l = clocks.filter { $0.at >= at }
        var all: [(at: Double, stood: Double, from: Double, to: Double)] = []
        var i = 1
        while i < l.count {
            if l[i].rate == 0 {
                var j = i
                while j < l.count, l[j].rate == 0 { j += 1 }
                all.append((l[i].at, l[min(j, l.count - 1)].at - l[i].at, l[i - 1].clock, l[min(j, l.count - 1)].clock))
                i = j + 1
                continue
            }
            let d = l[i].clock - l[i - 1].clock, t = l[i].at - l[i - 1].at
            if l[i - 1].rate == l[i].rate, abs(d - t * Double(l[i].rate)) > 0.06 { all.append((l[i - 1].at, 0, l[i - 1].clock, l[i].clock)) }
            i += 1
        }
        return all
    }
    static func text(_ s: [(at: Double, stood: Double, from: Double, to: Double)]) -> String {
        s.map { String(format: "stood %.2f s (%.2f -> %.2f)", $0.stood, $0.from, $0.to) }.joined(separator: "; ")
    }

    /// What the server gave out since the last time this was asked, file requests first.
    private var asked = 0
    func traffic() throws -> (bytes: Int, parts: [V206.Part], other: [String]) {
        let all = try XCTUnwrap(px.standIn.get("/stand-in/parts", tv: true).json["parts"] as? [[String: Any]])
        let new = all.dropFirst(asked)
        asked = all.count
        var parts: [V206.Part] = [], other: [String] = []
        for r in new {
            let path = r["path"] as? String ?? "", kind = r["kind"] as? String ?? ""
            if kind == "part" || kind == "stream" || path.hasPrefix("/web/") {
                let range = (r["range"] as? String ?? "").replacingOccurrences(of: "bytes=", with: "").split(separator: "-").first.flatMap { Int($0) } ?? 0
                parts.append(V206.Part(path: path, from: range, sent: r["sent"] as? Int ?? 0, ago: r["ago"] as? Double ?? 0, took: r["took"] as? Double ?? 0, client: r["client"] as? Int ?? 0, kind: kind))
            } else { other.append(kind) }
        }
        return (parts.reduce(0) { $0 + $1.sent }, parts, other)
    }
    /// All bytes of file requests so far (also of one that goes on).
    func bytes() throws -> Int {
        let all = try XCTUnwrap(px.standIn.get("/stand-in/parts", tv: true).json["parts"] as? [[String: Any]])
        return all.filter { ["part", "stream"].contains($0["kind"] as? String ?? "") || ($0["path"] as? String ?? "").hasPrefix("/web/") }.reduce(0) { $0 + ($1["sent"] as? Int ?? 0) }
    }

    /// Watches until picture and sound have gone on for `least` seconds without a stop.
    @discardableResult
    func watchUntilItGoesOn(_ limit: Double, least: Double = 1) -> Double? {
        let start = now
        var since: Double?
        watch(0.1)
        watch(limit) {
            if let l = clocks.last, l.rate > 0, model.status == .ready { since = since ?? l.at } else { since = nil }
            return since.map { now - $0 >= least } ?? false || failed()
        }
        return failed() ? nil : since.map { $0 - start }
    }

    func plays(past seconds: Double = 0.05) -> Bool {
        let l = look()
        return l.rate > 0 && l.has && l.clock > seconds
    }
    func failed() -> Bool { if case .failed = model.status { true } else { false } }

    /// Opens a title of the server as the person does, and waits until picture and sound run.
    func play(_ number: String = "100002", from start: PlexStart = .beginning, title: String? = nil, limit: Double = 40) -> Double {
        let t = now
        PlexPlayer.play([PlexPlayable(item: PlexItemID(number)!, title: title ?? "Film \(number)", duration: seconds)], from: start, server: px.server.id, in: model)
        watch(limit) { plays() && model.status == .ready || failed() }
        return now - t
    }
}

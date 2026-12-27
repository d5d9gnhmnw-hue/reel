import AppKit
import Foundation

/// `Reel --plex-bench http://127.0.0.1:PORT [--idle SECONDS] [--gate TIMES]`: the wall, the pictures and the pages measured with the stand-in server (tools/stand-in-plex),
/// in a release build. Every number of design.md 18.1 has its line; each lane fills its own in PlexBench+<Lane>.swift. Ends with 1 when a target is missed,
/// with 2 when nothing could be measured. `--gate 3`: only the scrolling (B1, B2), three times over, in the standard window and in the widest.
enum PlexBench {
    /// One line of design 18.3. `limit` is what the number must not exceed (`strictly`: must stay under).
    struct Target: Sendable {
        let id: String
        let what: String
        let limit: Double
        let unit: String
        var strictly = false
    }

    struct Result: Sendable {
        let value: Double
        var note = ""
    }

    static let targets: [Target] = [
        Target(id: "A1", what: "window, all posters in view (disk)", limit: 250, unit: "ms"),
        Target(id: "A2", what: "the same without any cache", limit: 1200, unit: "ms"),
        Target(id: "A3", what: "click on a film to the flight", limit: 16, unit: "ms"),
        Target(id: "A4", what: "Space to the finished look", limit: 250, unit: "ms"),
        Target(id: "A5", what: "Play to the first frame", limit: 1000, unit: "ms"),
        Target(id: "B1", what: "main thread per frame, 99 of 100", limit: 4, unit: "ms", strictly: true),
        Target(id: "B2", what: "repeated frames", limit: 0.5, unit: "%", strictly: true),
        Target(id: "B3", what: "longest standstill", limit: 16, unit: "ms"),
        Target(id: "B4", what: "cells without picture 300 ms after stopping", limit: 0, unit: ""),
        Target(id: "B5", what: "a letter typed to the changed wall", limit: 16, unit: "ms"),
        Target(id: "C1", what: "whole app after all titles, with pictures", limit: 350, unit: "MB", strictly: true),
        Target(id: "C2", what: "more after the second pass", limit: 10, unit: "MB"),
        Target(id: "C3", what: "full screen on 5K", limit: 550, unit: "MB", strictly: true),
        Target(id: "C4", what: "decoded posters and disk cache", limit: 400, unit: "MB"),
        Target(id: "D1", what: "requests in 60 s idle", limit: 0, unit: ""),
        Target(id: "D2", what: "processor time in 60 s idle", limit: 0.05, unit: "s", strictly: true),
        Target(id: "D3", what: "wake-ups in 60 s idle", limit: 60, unit: ""),
        Target(id: "D4", what: "window hidden: requests, wake-ups", limit: 0, unit: ""),
        Target(id: "E1", what: "requests at the same time", limit: 6, unit: ""),
        Target(id: "E2", what: "pictures asked in a fling", limit: 0, unit: ""),
        Target(id: "E3", what: "opening the same library again", limit: 5, unit: "", strictly: true),
        Target(id: "F1", what: "conversions", limit: 0, unit: ""),
        Target(id: "F2", what: "pictures dropped in 60 s", limit: 0, unit: ""),
    ]

    static func isMet(_ target: Target, _ value: Double) -> Bool { target.strictly ? value < target.limit : value <= target.limit }

    private static func number(_ value: Double) -> String {
        value == value.rounded() ? String(format: "%.0f", value) : String(format: value < 1 ? "%.3f" : "%.1f", value)
    }

    /// The report's lines and the number of targets missed.
    static func report(_ results: [String: Result]) -> (lines: [String], missed: [String]) {
        var lines: [String] = [], missed: [String] = []
        for target in targets {
            let head = target.id.padding(toLength: 4, withPad: " ", startingAt: 0) + target.what.padding(toLength: 46, withPad: " ", startingAt: 0)
            guard let result = results[target.id] else { lines.append(head + "not built yet"); continue }
            let met = isMet(target, result.value)
            if !met { missed.append("\(target.id), \(number(result.value)) \(target.unit)") }
            let value = "\(number(result.value)) \(target.unit)".padding(toLength: 12, withPad: " ", startingAt: 0)
            let limit = "(\(number(target.limit)))".padding(toLength: 9, withPad: " ", startingAt: 0)
            lines.append(head + value + limit + (met ? "ok    " : "MISSED") + (result.note.isEmpty ? "" : "  " + result.note))
        }
        return (lines, missed)
    }

    /// The stand-in only: an address of this Mac at a port that no real server uses.
    static func address(in args: [String]) -> URL? {
        guard let url = PlexLoopback.address(after: "--plex-bench", in: args), let port = url.port, !(32410...32414).contains(port), port != 32469 else { return nil }
        return url
    }

    @MainActor static func runIfRequested(_ args: [String]) -> Bool {
        guard args.contains("--plex-bench") else { return false }
        guard let server = address(in: args) else { print(PlexLoopback.refusal); exit(2) }
        let idle = args.firstIndex(of: "--idle").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 60
        NSApplication.shared.setActivationPolicy(.regular)
        Task { @MainActor in exit(await run(server, idle: idle)) }
        return true
    }

    static var isScreenLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    @MainActor private static func run(_ server: URL, idle: Double) async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        if isScreenLocked { print("The screen is locked: nothing is drawn, so nothing can be measured."); return 2 }
        do {
            let stand = PlexBenchStand(server: server)
            try await stand.identify()
            if let at = CommandLine.arguments.firstIndex(of: "--gate"), at + 1 < CommandLine.arguments.count {
                return try await gate(stand, times: Int(CommandLine.arguments[at + 1]) ?? 3) ? 0 : 1
            }
            var results: [String: Result] = [:]
            let facts = try await measureWall(stand, idle: idle, into: &results)
            print(facts)
            // After the wall, so that what it measures of memory and idling is its own.
            results.merge(await measurePlay(server)) { _, new in new }
            let made = report(results)
            made.lines.forEach { print($0) }
            print(made.missed.isEmpty ? "no target missed of \(results.count) measured" : "\(made.missed.count) of \(results.count) missed: \(made.missed.joined(separator: "; "))")
            return made.missed.isEmpty ? 0 : 1
        } catch {
            print("could not measure: \(error)")
            return 2
        }
    }
}

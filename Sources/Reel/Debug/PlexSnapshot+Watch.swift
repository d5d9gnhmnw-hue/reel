import AppKit
import SwiftUI

#if DEBUG
/// Drawn pictures: a sky, two hills and a sun, each path its own colors. `missing` are paths the server has no picture for.
private final class PlexWatchPictures: PlexPictureSource, @unchecked Sendable {
    private let lock = NSLock()
    private var made: [PlexPictureKey: CGImage] = [:]

    func ready(_ key: PlexPictureKey) -> CGImage? { lock.withLock { made[key] } }
    func leave(_ key: PlexPictureKey) {}

    func load(_ key: PlexPictureKey, urgency: PlexUrgency) async -> CGImage? {
        if let known = ready(key) { return known }
        // Every third film has no preview pictures.
        if key.path.contains("/indexes/"), key.path.contains("/parts/1002/") { return nil }
        guard let image = Self.draw(key.path, size: key.size.pixels) else { return nil }
        lock.withLock { made[key] = image }
        return image
    }

    static func draw(_ name: String, size: (width: Int, height: Int)) -> CGImage? {
        let (w, h) = (CGFloat(size.width), CGFloat(size.height))
        guard let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        let hash = name.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        let hue = CGFloat(hash % 360) / 360
        func color(_ shift: CGFloat, _ saturation: CGFloat, _ light: CGFloat) -> CGColor {
            NSColor(hue: (hue + shift).truncatingRemainder(dividingBy: 1), saturation: saturation, brightness: light, alpha: 1).cgColor
        }
        let sky = CGGradient(colorsSpace: nil, colors: [color(0.08, 0.45, 0.85), color(0, 0.7, 0.35)] as CFArray, locations: [0, 1])!
        context.drawLinearGradient(sky, start: CGPoint(x: 0, y: h * 0.2), end: CGPoint(x: 0, y: h), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        let across = CGFloat(hash >> 9 % 100) / 100
        context.setFillColor(color(0.1, 0.35, 0.98))
        context.fillEllipse(in: CGRect(x: w * (0.15 + 0.6 * across), y: h * 0.58, width: min(w, h) * 0.2, height: min(w, h) * 0.2))
        for (index, level) in [(0, 0.45), (1, 0.28)] {
            context.setFillColor(color(CGFloat(index) * 0.06, 0.65, 0.3 - CGFloat(index) * 0.14))
            context.move(to: CGPoint(x: 0, y: 0))
            context.addLine(to: CGPoint(x: 0, y: h * level))
            context.addCurve(to: CGPoint(x: w, y: h * level * 0.8), control1: CGPoint(x: w * (0.2 + 0.2 * CGFloat(index)), y: h * (level + 0.22)), control2: CGPoint(x: w * 0.7, y: h * (level - 0.2)))
            context.addLine(to: CGPoint(x: w, y: 0))
            context.fillPath()
        }
        return context.makeImage()
    }
}

private final class PlexWatchQueries: PlexQuerying, @unchecked Sendable {
    var startedCount = 8
    var hasWide = true
    var seasons = 2
    var perSeason = 10
    var specials = 0
    var isEmpty = false
    var failure: PlexError?
    /// A show nobody has begun: the page stands at its head.
    var isNewShow = false

    private static let films = ["The Harbor", "Tin Roof", "Old Maps", "The Glass Orchard", "Winter Signal", "A Paper Bridge", "North Meadow", "The Last Station",
                                "Blue Lantern", "A Distant Garden", "The Second Island", "Quiet Letters", "Salt and Cedar", "The Long Way Round", "Small Hours"]
    private static let shows = ["Northline", "Harbor Street", "Copper Hill", "The Ferry House"]

    private func check() throws(PlexError) { if let failure { throw failure } }

    private func film(_ number: Int, place: Bool = false) -> PlexDetails {
        let name = Self.films[number % Self.films.count]
        let title = PlexTitle(id: PlexItemID("\(1_000 + number)")!, title: name, sortTitle: name, year: Int16(1998 + number % 27), addedAt: UInt32(Date().timeIntervalSince1970 - Double(number) * 40_000),
                              duration: 6_600 + Float(number % 5) * 600, place: place ? 4_500 - Float(number % 4) * 600 : 0, watched: place ? .partly(left: 0) : number % 7 == 3 ? .yes : .no,
                              picture: "/library/metadata/\(1_000 + number)/thumb/1", ground: UInt32(0x40_60_80 + number * 0x12_07_03) & 0xFFFFFF)
        return PlexDetails(title: title, wide: hasWide ? "/library/metadata/\(1_000 + number)/art/1" : nil,
                           versions: [PlexVersion(id: number, index: 0, parts: [.init(id: 1_000 + number, key: "/library/parts/\(1_000 + number)/1/a.mkv", size: 1, duration: 9_000)])])
    }

    private func episodeOf(_ show: Int, season: Int, number: Int, place: Float = 0, watched: PlexWatched = .no) -> PlexDetails {
        let id = 50_000 + show * 10_000 + season * 100 + number
        let names = ["Low Water", "The Long Way", "A Door Left Open", "Night Ferry", "The Ledger", "Thaw", "What the Tide Brought"]
        let title = PlexTitle(id: PlexItemID("\(id)")!, kind: .episode, title: names[(season * 3 + number) % names.count], sortTitle: "", duration: 2_880 + Float(number % 3) * 90, place: place,
                              watched: place > 0 ? .partly(left: 0) : watched, picture: "/library/metadata/\(id)/thumb/1")
        return PlexDetails(title: title, summary: "Ida finds the harbor office locked and the books gone. Somebody has been there before her, and left the lamp burning on the desk by the window.",
                           wide: hasWide ? "/library/metadata/\(900 + show)/art/1" : nil,
                           episode: PlexEpisodePlace(show: PlexItemID("\(900 + show)")!, showTitle: Self.shows[show % Self.shows.count], season: season, number: number))
    }

    func libraries() async throws(PlexError) -> [PlexLibrary] { try check(); return PlexSample.libraries }

    func started(limit: Int) async throws(PlexError) -> [PlexDetails] {
        try check()
        if isEmpty { return [] }
        return (0..<startedCount).prefix(limit).map { index in
            index % 3 == 1 ? episodeOf(index % 4, season: 2, number: 4 + index % 5, place: index % 2 == 1 ? 1_200 : 0) : film(index, place: true)
        }
    }

    func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] {
        try check()
        if isEmpty { return [] }
        if library.kind == .movie { return (0..<30).map { film($0 + 3).title } }
        return (0..<4).map { number in
            PlexTitle(id: PlexItemID("\(900 + number)")!, kind: .show, title: Self.shows[number], sortTitle: Self.shows[number], year: 2021, addedAt: UInt32(Date().timeIntervalSince1970 - Double(number) * 90_000),
                      watched: .partly(left: 9), picture: "/library/metadata/\(900 + number)/thumb/1")
        }
    }

    func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
        try check()
        return PlexDetails(title: PlexTitle(id: item, kind: .show, title: "Northline", sortTitle: "Northline", year: 2021, picture: "/library/metadata/900/thumb/1", ground: 0x30_50_60),
                           summary: "A harbor town keeps its accounts badly, and the woman who is sent to put them right finds that somebody wants them so.", genres: ["Crime"],
                           wide: hasWide ? "/library/metadata/900/art/1" : nil)
    }

    func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] {
        try check()
        // At the fifth episode of the second season, or of the only one.
        let here = min(2, seasons)
        var all: [PlexDetails] = []
        for season in 1...max(1, seasons) {
            for number in 1...perSeason {
                let before = !isNewShow && (season < here || season == here && number < 5)
                all.append(episodeOf(0, season: season, number: number, place: !isNewShow && season == here && number == 5 ? 1_020 : 0, watched: before ? .yes : .no))
            }
        }
        for number in 0..<specials { all.append(episodeOf(0, season: 0, number: number + 1)) }
        return all
    }

    func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { [] }
}
#endif

extension DebugCommands {
    /// The Watch page and a show's page with invented titles, in three sizes of window. (`--snapshot DIR --plex-only`)
    static func capturePlexWatch(into dir: URL) async {
        #if DEBUG
        PlexFeature.forced = true
        let house = PlexHouse.shared
        Preferences.shared.interfaceHDR = .off
        let queries = PlexWatchQueries(), account = PlexFakeAccount(), reports = PlexSampleReports(), pictures = PlexWatchPictures()
        house.services = PlexHouseServices(
            account: account,
            client: { server, _ in PlexFakeClient(server: server.id) },
            desk: { server, _ in PlexDesk(server: server, queries: queries, pictures: pictures, reports: reports) { PlexSampleStore(PlexSample.titles(in: $0, films: 40)) } },
            browse: { _ in },
            retryWaits: [60])
        let normal = PlexWindow.defaultSize, wide = NSSize(width: 1_800, height: 1_000), small = PlexWindow.smallestSize

        func pause(_ seconds: Double = 0.9) async { try? await Task.sleep(for: .seconds(seconds)) }
        func shot(_ name: String, _ window: NSWindow?) async {
            window?.makeKeyAndOrderFront(nil)
            await pause()
            await capture(window, to: dir.appendingPathComponent("plex-watch-\(name).png"))
        }
        func fresh(_ place: PlexPlace = .watch, size: NSSize, visitDaysAgo: Double = 4) async -> PlexWindow? {
            house.windows.forEach { $0.close() }
            house.forget()
            // (Signing out goes on in a task of its own.)
            await pause(0.2)
            account.signInState = .signedIn
            Preferences.shared.defaults.set(Date().timeIntervalSince1970 - visitDaysAgo * 86_400, forKey: PlexWatchModel.visitKey + PlexSample.server.id.raw)
            house.show(place)
            await pause(0.6)
            let window = house.windows.first
            window?.setContentSize(size)
            window?.center()
            await pause(1.4)
            return window
        }
        func key(_ code: UInt16, _ characters: String, in window: NSWindow?) async {
            guard let window, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                          context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return }
            window.sendEvent(event)
            await pause(0.4)
        }
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)

        for (name, size) in [("normal", normal), ("wide", wide), ("small", small)] {
            queries.startedCount = 20
            var window = await fresh(size: size)
            await shot("twenty-\(name)", window)
            await key(125, down, in: window)
            await key(125, down, in: window)
            await shot("twenty-poster-selected-\(name)", window)
            queries.startedCount = 1
            window = await fresh(size: size)
            await shot("one-\(name)", window)
            queries.startedCount = 0
            window = await fresh(size: size)
            await shot("nothing-started-\(name)", window)
            queries.startedCount = 8
            queries.hasWide = false
            window = await fresh(size: size)
            await shot("no-wide-\(name)", window)
            queries.hasWide = true
            (queries.seasons, queries.perSeason, queries.specials) = (1, 10, 0)
            queries.isNewShow = true
            window = await fresh(.show(PlexItemID("900")!), size: size)
            await shot("show-new-\(name)", window)
            queries.isNewShow = false
            window = await fresh(.show(PlexItemID("900")!), size: size)
            await shot("show-one-season-\(name)", window)
            (queries.seasons, queries.perSeason, queries.specials) = (20, 50, 3)
            window = await fresh(.show(PlexItemID("900")!), size: size)
            await shot("show-twenty-seasons-\(name)", window)
            await key(119, String(UnicodeScalar(NSEndFunctionKey)!), in: window)
            await shot("show-specials-\(name)", window)
        }
        queries.startedCount = 8
        // A server that falls asleep while the page is there.
        var window = await fresh(size: normal)
        await pause(1)
        queries.failure = .unreachable(server: "Den Server")
        await house.refresh()
        await house.refresh()
        await shot("asleep-seen", window)
        window = await fresh(size: normal)
        await shot("asleep-never-seen", window)
        // The house is there, the show was never opened.
        queries.failure = nil
        window = await fresh(size: normal)
        queries.failure = .unreachable(server: "Den Server")
        window?.navigation.go(to: .show(PlexItemID("901")!))
        await shot("show-asleep-never-seen", window)
        queries.failure = nil
        queries.isEmpty = true
        window = await fresh(size: normal)
        await shot("empty", window)
        queries.isEmpty = false
        Preferences.shared.interfaceHDR = .bright
        window = await fresh(size: normal)
        await shot("bright", window)
        window = await fresh(.show(PlexItemID("900")!), size: normal)
        await shot("show-bright", window)
        Preferences.shared.interfaceHDR = .off
        house.windows.forEach { $0.close() }
        house.forget()
        PlexWatchPages.forget(servers: [PlexSample.server.id])
        PlexShowPages.forget()
        #else
        print("--plex-only needs a debug build (the invented server is not part of a release build)")
        #endif
    }
}

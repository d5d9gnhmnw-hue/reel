import AppKit
import SwiftUI

#if DEBUG
/// Invented films for the pictures of the film's page and the look: long titles, no summary, no wide picture, several files, half watched.
enum PlexFilmStageFilms {
    struct Film {
        let name: String
        var year: Int16 = 1998
        var minutes: Float = 117
        var place: Float = 0
        var watched = PlexWatched.no
        var summary = "After a long winter the keeper of a small harbor finds a letter that was never opened. Reading it sends her across the water, to a town that remembers her differently than she remembers it."
        var hasWide = true
        var files = 1
        var parts = 1
    }

    static let list: [Film] = [
        Film(name: "The Harbor", place: 4_500, watched: .partly(left: 0), files: 2),
        Film(name: "The Extraordinary and Altogether Improbable Second Voyage of the Lantern Keeper's Youngest Daughter", year: 2011, minutes: 164,
             summary: String(repeating: "A very long account of a voyage that goes on far past any reasonable length, with many stops on the way. ", count: 8)),
        Film(name: "Winter Garden", year: 2024, minutes: 96, watched: .yes, summary: ""),
        Film(name: "North Signal", year: 1974, minutes: 88, hasWide: false),
        Film(name: "Paper Orchard", year: 2003, minutes: 141, files: 3, parts: 2),
        Film(name: "The Glass Bridge", year: 2020, minutes: 102),
        Film(name: "Blue Meadow", year: 1987, minutes: 94, watched: .yes),
        Film(name: "A Distant Station", year: 2016, minutes: 128),
        Film(name: "Old Letter", year: 1961, minutes: 79),
        Film(name: "The Quiet Island", year: 2008, minutes: 110),
    ]

    static func id(_ number: Int) -> PlexItemID { PlexSample.id(7_000 + number) }

    static func title(_ number: Int) -> PlexTitle {
        let film = list[number % list.count]
        let name = number < list.count ? film.name : "\(film.name) \(number / list.count + 1)"
        return PlexTitle(id: id(number), title: name, sortTitle: String(format: "%05d", number), year: film.year, addedAt: UInt32(1_760_000_000 + number), duration: film.minutes * 60,
                         place: film.place, watched: film.watched, picture: "/library/metadata/\(7_000 + number)/thumb/1", ground: PlexFilmStagePictures.ground(number))
    }

    static func details(_ number: Int) -> PlexDetails {
        let film = list[number % list.count]
        let title = title(number)
        var details = PlexDetails(title: title, summary: film.summary, contentRating: "PG-13", genres: ["Drama"], directors: ["Alva Lindqvist"],
                                  cast: ["Bruno Sato", "Clara Mbeki", "Dario Fenn", "Edith Kowal"], wide: film.hasWide ? "/library/metadata/\(7_000 + number)/art/1" : nil)
        let streams = [PlexVersion.Stream(id: 1, kind: .subtitle, codec: "srt", language: "eng"), PlexVersion.Stream(id: 2, kind: .subtitle, codec: "srt", language: "deu")]
        let kinds: [(Int, Int, String, HDRFormat, Int, String, Int)] = [(3840, 2160, "hevc", .dolbyVision, 62_000, "truehd", 8), (1920, 1080, "h264", .sdr, 9_800, "ac3", 6), (720, 480, "mpeg2video", .sdr, 4_200, "aac", 2)]
        details.versions = kinds.prefix(film.files).enumerated().map { index, kind in
            let parts = (0..<film.parts).map { part in
                PlexVersion.Part(id: index * 10 + part + 1, key: "/library/parts/\(7_000 + number)\(index)\(part)/1/file.mkv", size: 4_000_000_000, duration: Double(film.minutes) * 60 / Double(film.parts))
            }
            return PlexVersion(id: index + 1, index: index, container: "mkv", width: kind.0, height: kind.1, bitrate: kind.4, videoCodec: kind.2, bitDepth: kind.3 == .sdr ? 8 : 10, range: kind.3,
                               audioCodec: kind.5, audioChannels: kind.6, parts: parts, streams: streams)
        }
        return details
    }
}

struct PlexFilmStageQueries: PlexQuerying {
    let count: Int
    var failure: PlexError?

    func libraries() async throws(PlexError) -> [PlexLibrary] { PlexSample.libraries }
    func started(limit: Int) async throws(PlexError) -> [PlexDetails] { [] }
    func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { [] }
    func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { [] }
    func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { [] }

    func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
        if let failure { throw failure }
        guard let number = Int(item.raw).map({ $0 - 7_000 }), (0..<count).contains(number) else { throw .gone }
        return PlexFilmStageFilms.details(number)
    }
}

/// Drawn pictures: a sky, a sun and hills, one mood for each film; a poster carries its title.
final class PlexFilmStagePictures: PlexPictureSource, @unchecked Sendable {
    private let lock = NSLock()
    private var made: [PlexPictureKey: CGImage] = [:]

    func ready(_ key: PlexPictureKey) -> CGImage? { lock.withLock { made[key] } }

    func load(_ key: PlexPictureKey, urgency: PlexUrgency) async -> CGImage? {
        if let known = ready(key) { return known }
        let number = key.path.split(separator: "/").compactMap { Int($0) }.first.map { $0 - 7_000 } ?? 0
        guard let image = Self.draw(number, size: key.size.pixels, isPoster: !key.path.contains("/art/")) else { return nil }
        lock.withLock { made[key] = image }
        return image
    }

    func leave(_ key: PlexPictureKey) {}

    private static func hue(_ number: Int) -> CGFloat { CGFloat((number * 137 + 205) % 360) / 360 }
    private static func color(_ number: Int, _ brightness: CGFloat, _ saturation: CGFloat = 0.55, turn: CGFloat = 0) -> CGColor {
        NSColor(hue: (hue(number) + turn).truncatingRemainder(dividingBy: 1), saturation: saturation, brightness: brightness, alpha: 1).usingColorSpace(.sRGB)!.cgColor   // HDR-exempt: a drawn picture
    }

    static func ground(_ number: Int) -> UInt32 {
        let parts = color(number, 0.55).components ?? [0, 0, 0]
        return UInt32(parts[0] * 255) << 16 | UInt32(parts[1] * 255) << 8 | UInt32(parts[2] * 255)
    }

    static func draw(_ number: Int, size: (width: Int, height: Int), isPoster: Bool) -> CGImage? {
        let width = CGFloat(size.width), height = CGFloat(size.height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue),
              let sky = CGGradient(colorsSpace: space, colors: [color(number, 0.95, 0.35, turn: 0.08), color(number, 0.55, 0.65), color(number, 0.16, 0.7, turn: -0.06)] as CFArray, locations: [0, 0.55, 1]) else { return nil }
        context.drawLinearGradient(sky, start: CGPoint(x: 0, y: height * 0.25), end: CGPoint(x: 0, y: height), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.setFillColor(color(number, 1, 0.18, turn: 0.12))
        let sun = min(width, height) * 0.28
        context.fillEllipse(in: CGRect(x: width * (0.55 + CGFloat(number % 3) * 0.1), y: height * 0.55, width: sun, height: sun))
        for layer in 0..<3 {
            let base = height * (0.42 - CGFloat(layer) * 0.12)
            context.move(to: CGPoint(x: 0, y: 0))
            context.addLine(to: CGPoint(x: 0, y: base))
            for step in 1...6 {
                let x = width * CGFloat(step) / 6
                context.addQuadCurve(to: CGPoint(x: x, y: base + height * 0.07 * sin(CGFloat(step * (layer + 2) + number))), control: CGPoint(x: x - width / 12, y: base + height * 0.12 * cos(CGFloat(step + number + layer))))
            }
            context.addLine(to: CGPoint(x: width, y: 0))
            context.closePath()
            context.setFillColor(color(number, 0.34 - CGFloat(layer) * 0.09, 0.6, turn: CGFloat(layer) * 0.03))
            context.fillPath()
        }
        if isPoster {
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            let words = NSAttributedString(string: PlexFilmStageFilms.title(number).title.uppercased(), attributes: [
                .font: NSFont.systemFont(ofSize: width * 0.085, weight: .bold), .foregroundColor: NSColor(white: 1, alpha: 0.95), .paragraphStyle: style])   // HDR-exempt: a drawn picture
            words.draw(with: CGRect(x: width * 0.08, y: height * 0.05, width: width * 0.84, height: height * 0.28), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            NSGraphicsContext.restoreGraphicsState()
        }
        return context.makeImage()
    }
}

/// The window's services with these films.
@MainActor
struct PlexFilmStageWorld {
    let world = PlexFakeWorld()
    var count = 60
    var failure: PlexError?

    var services: PlexHouseServices {
        var services = world.services
        let (reports, count, failure) = (world.reports, count, failure)
        services.desk = { server, _ in
            PlexDesk(server: server, queries: PlexFilmStageQueries(count: count, failure: failure), pictures: PlexFilmStagePictures(), reports: reports) { library in
                PlexSampleStore(library.kind == .show ? [] : (0..<count).map(PlexFilmStageFilms.title))
            }
        }
        return services
    }
}

extension DebugCommands {
    /// Called by `--snapshot DIR --plex-only`: the film's page and the look.
    static func capturePlexFilm(into dir: URL) async {
        PlexFeature.forced = true
        let house = PlexHouse.shared
        Preferences.shared.interfaceHDR = .off
        func pause(_ seconds: Double = 0.9) async { try? await Task.sleep(for: .seconds(seconds)) }
        func shot(_ name: String, _ window: NSWindow?) async {
            window?.makeKeyAndOrderFront(nil)
            await pause()
            await capture(window, to: dir.appendingPathComponent("plex-film-\(name).png"))
        }
        func fresh(_ stage: PlexFilmStageWorld, size: NSSize? = nil) async -> PlexWindow? {
            house.windows.forEach { $0.close() }
            house.forget()
            PlexSeen.shared.forget()
            house.services = stage.services
            stage.world.account.signInState = .signedIn
            house.show(.library("1"))
            await pause(1.2)
            house.windows.first?.setContentSize(size ?? PlexWindow.defaultSize)
            await pause(0.8)
            return house.windows.first
        }
        func title(_ number: Int) -> PlexTitle { PlexFilmStageFilms.title(number) }
        func page(_ window: PlexWindow?, _ number: Int) async {
            window?.navigation.go(to: .film(PlexFilmStageFilms.id(number)))
            await pause(1.2)
        }

        let sizes: [(String, NSSize)] = [("", PlexWindow.defaultSize), ("wide-", NSSize(width: 1720, height: 1040)), ("small-", PlexWindow.smallestSize)]
        for (size, measure) in sizes {
            guard let window = await fresh(PlexFilmStageWorld(), size: measure) else { continue }
            let films = size.isEmpty ? [0, 1, 2, 3, 4] : [0, 1, 3]
            for number in films {
                PlexLookOverlay.open(title(number), in: window)
                await pause(1)
                await shot("\(size)look-\(number)", window)
                PlexLookOverlay.current(in: window)?.close(flying: false)
                await pause(0.4)
                await page(window, number)
                await shot("\(size)page-\(number)", window)
                window.navigation.back()
                await pause(0.8)
            }
        }
        // Arrows in the look, on a page, and back on the wall.
        if let window = await fresh(PlexFilmStageWorld()) {
            PlexLookOverlay.open(title(0), in: window)
            await pause(1)
            PlexLookOverlay.current(in: window)?.move(.right)
            await pause(0.8)
            await shot("look-next", window)
            PlexLookOverlay.current(in: window)?.close()
            await pause(0.6)
            await shot("look-closed", window)
            // The flight, in pictures.
            // (Ten times slower: a picture takes longer than the flight.)
            PlexFlight.shared.pace = 10
            window.navigation.go(to: .film(PlexFilmStageFilms.id(7)))
            for step in 1...5 {
                try? await Task.sleep(for: .milliseconds(350))
                await capture(window, to: dir.appendingPathComponent("plex-film-flight-in-\(step).png"))
            }
            await pause(3)
            window.navigation.back()
            for step in 1...5 {
                try? await Task.sleep(for: .milliseconds(250))
                await capture(window, to: dir.appendingPathComponent("plex-film-flight-back-\(step).png"))
            }
            await pause(3)
            PlexFlight.shared.pace = 1
            await shot("flight-landed", window)
            Preferences.shared.interfaceHDR = .bright
            await page(window, 0)
            await shot("bright-page", window)
            window.navigation.back()
            await pause(0.8)
            PlexLookOverlay.open(title(0), in: window)
            await pause(1)
            await shot("bright-look", window)
            PlexLookOverlay.current(in: window)?.close()
            Preferences.shared.interfaceHDR = .off
        }
        // Gone, and a server that sleeps.
        if let window = await fresh(PlexFilmStageWorld()) {
            window.navigation.go(to: .film(PlexSample.id(1)))
            await pause(1.2)
            await shot("gone", window)
        }
        var asleep = PlexFilmStageWorld()
        asleep.failure = .unreachable(server: "Den Server")
        if let window = await fresh(asleep) {
            await page(window, 0)
            await shot("asleep", window)
        }
        house.windows.forEach { $0.close() }
        house.forget()
    }
}
#endif

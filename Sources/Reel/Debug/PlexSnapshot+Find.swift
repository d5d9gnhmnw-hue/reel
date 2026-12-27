import AppKit
import SwiftUI

#if DEBUG
/// Invented results: films and shows from the sample, two episodes and two files.
private struct PlexFindShotQueries: PlexQuerying {
    let answers = PlexSampleQueries(films: 60)
    var failure: PlexError?
    func libraries() async throws(PlexError) -> [PlexLibrary] { try await answers.libraries() }
    func started(limit: Int) async throws(PlexError) -> [PlexDetails] { try await answers.started(limit: limit) }
    func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { try await answers.newest(in: library, limit: limit) }
    func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails { try await answers.details(item) }
    func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { try await answers.episodes(of: show) }
    func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] {
        if let failure { throw failure }
        var found = try await answers.search(text, in: library)
        if text == "st" || text.hasPrefix("Llan") {
            found += [1, 2].map { PlexTitle(id: PlexSample.id(3_000_000 + $0), kind: .episode, title: $0 == 1 ? "The Station at Night" : "A Very Long Title of an Episode That Goes On and On Until It Has to Be Cut Somewhere Sensible",
                                            sortTitle: "e\($0)", duration: 2_700, picture: "/library/metadata/\(3_000_000 + $0)/thumb/1") }
        }
        if text == "lantren" { found = [PlexSample.film(21)] }
        return found
    }
}
#endif

extension DebugCommands {
    /// The search pages, with invented titles: called from `capturePlex`.
    static func capturePlexFind(into dir: URL) async {
        #if DEBUG
        let house = PlexHouse.shared
        func pause(_ seconds: Double = 0.9) async { try? await Task.sleep(for: .seconds(seconds)) }
        func shot(_ name: String) async {
            house.windows.first?.makeKeyAndOrderFront(nil)
            await pause()
            await capture(house.windows.first, to: dir.appendingPathComponent("plex-find-\(name).png"))
        }
        func fresh(_ queries: PlexFindShotQueries, place: PlexPlace = .watch) async -> PlexWindow? {
            house.windows.forEach { $0.close() }
            house.forget()
            let world = PlexFakeWorld(films: 60)
            var services = world.services
            services.desk = { server, _ in
                PlexDesk(server: server, queries: queries, pictures: PlexSamplePictures(), reports: world.reports) { PlexSampleStore(PlexSample.titles(in: $0, films: 60)) }
            }
            house.services = services
            world.account.signInState = .signedIn
            house.show(place)
            await pause(1.4)
            return house.windows.first
        }
        PlexFind.localFiles = { words in words == "st" ? [URL(fileURLWithPath: "/Films/Stand-in/Street Fair.mkv"), URL(fileURLWithPath: "/Films/Holidays/A Station in Winter.mov")] : [] }
        defer { PlexFind.localFiles = PlexLocalFiles.shared.find }

        var window = await fresh(PlexFindShotQueries())
        window?.bar.typed("st")
        await pause(1.6)
        await shot("all-groups")
        window?.setContentSize(PlexWindow.smallestSize)
        await shot("all-groups-smallest")
        window?.setContentSize(PlexWindow.defaultSize)
        if let window { _ = PlexSearchKeys.goToResults(in: window) }
        await shot("keys")
        window?.bar.typed("harbor")
        await pause(1.6)
        await shot("one-group")
        window?.bar.typed("zzzz")
        await pause(1.6)
        await shot("none")
        window?.bar.typed("Llanfairpwllgwyngyllgogerychwyrndrobwllllantysiliogogogoch")
        await pause(1.6)
        await shot("long-word")
        window = await fresh(PlexFindShotQueries(failure: .unreachable(server: "Den Server")))
        window?.bar.typed("st")
        await pause(1.6)
        await shot("sleeping")
        window = await fresh(PlexFindShotQueries(failure: .refused(code: 500, serverSays: nil)))
        window?.bar.typed("st")
        await pause(1.6)
        await shot("not-asked")
        window = await fresh(PlexFindShotQueries(), place: .library("1"))
        window?.bar.typed("lantern")
        await pause(1.6)
        await shot("wall")
        window?.bar.typed("lantren")
        await pause(1.6)
        await shot("wall-spelling")
        // (In the base a closed window goes on narrowing its wall. The next pictures start without it.)
        window?.bar.typed("")
        await pause(0.5)
        Preferences.shared.interfaceHDR = .bright
        window = await fresh(PlexFindShotQueries())
        window?.bar.typed("st")
        await pause(1.6)
        await shot("all-groups-bright")
        Preferences.shared.interfaceHDR = .off
        #endif
    }
}

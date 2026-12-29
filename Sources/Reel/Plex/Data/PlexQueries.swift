import Foundation

/// What was answered the last time, for a page of a server that does not answer now. Read from disk away from the caller's thread.
protocol PlexRemembering: Sendable {
    @concurrent func seenLibraries() async -> [PlexLibrary]?
    @concurrent func seenStarted() async -> [PlexDetails]?
    @concurrent func seenNewest(in library: PlexLibrary) async -> [PlexTitle]?
}

/// The questions of the pages, asked of a server (api.md 3.2). What the Watch page and the sidebar show is kept on disk.
struct PlexQueries: PlexQuerying, PlexRemembering {
    let client: any PlexServing
    let disk: PlexDisk
    private let generation: Int

    init(client: any PlexServing, disk: PlexDisk = .shared) {
        self.client = client
        self.disk = disk
        generation = disk.generation(client.server)
    }

    private func items(_ path: String, _ query: [(String, String)] = [], start: Int? = nil, size: Int = 0) async throws(PlexError) -> PlexAnswer.Container {
        var request = PlexRequest<PlexAnswer>(path: path, query: query, maxBytes: 16 << 20, seconds: 30)
        if let start { request = request.page(start: start, size: size) }
        return try await client.send(request).MediaContainer
    }

    func libraries() async throws(PlexError) -> [PlexLibrary] {
        let answer = try await items("/library/sections/all").directories
        let found = answer.items.compactMap { one -> PlexLibrary? in
            guard let kind = one.kind, kind == .movie || kind == .show else { return nil }
            return PlexLibrary(id: one.key, title: one.title, kind: kind, changedAt: one.changedAt)
        }
        PlexTrace.shared.note(.libraries, "\(answer.items.count + answer.leftOut) libraries, \(found.count) with films or shows" + (answer.leftOut > 0 ? ", \(answer.leftOut) not readable" : ""))
        keep(found, as: "libraries") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try? encoder.encode($0)
        }
        return found
    }

    func started(limit: Int) async throws(PlexError) -> [PlexDetails] {
        let hubs = try await items("/hubs/continueWatching", [("count", "\(limit)")]).hubs.items
        let found = Array(hubs.flatMap(\.items).prefix(limit)).map(\.details)
        keep(found, as: "started", Self.pack)
        return found
    }

    func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] {
        let container = try await items("/library/sections/\(library.id)/all", [("type", library.kind == .show ? "2" : "1"), ("sort", "addedAt:desc"),
                                                                               ("excludeElements", "Media,Genre,Country,Director,Writer,Role")], start: 0, size: limit)
        var found = Array(container.items.items.prefix(limit)).map(\.title)
        if library.kind == .show, limit > 1 { found = await withNewEpisodes(found, in: library, limit: limit) }
        keep(found.map { PlexDetails(title: $0) }, as: "newest-\(library.id)", Self.pack)
        return found
    }

    /// The server orders shows by when the show came. For a person a show is new again with every new episode: it takes the date of its newest one, and is still one poster.
    /// What fails here leaves the shows as they are.
    private func withNewEpisodes(_ shows: [PlexTitle], in library: PlexLibrary, limit: Int) async -> [PlexTitle] {
        let short = [("excludeElements", "Media,Genre,Country,Director,Writer,Role")]
        guard let late = try? await items("/library/sections/\(library.id)/all", [("type", "4"), ("sort", "addedAt:desc")] + short, start: 0, size: 200).items.items else { return shows }
        var dates: [PlexItemID: UInt32] = [:]
        for one in late.prefix(200) { if let show = one.episode?.show { dates[show] = max(dates[show] ?? 0, one.title.addedAt) } }
        var found = shows
        let known = Set(shows.map(\.id)), oldest = shows.count < limit ? 0 : shows.map(\.addedAt).min() ?? 0
        let missing = dates.filter { !known.contains($0.key) && $0.value > oldest }.sorted { $0.value > $1.value }.prefix(limit).map(\.key)
        if !missing.isEmpty, let more = try? await items("/library/metadata/" + missing.map(\.raw).joined(separator: ","), short) {
            found += more.items.items.map(\.title).filter { $0.kind == .show && dates[$0.id] != nil }
        }
        for index in found.indices { found[index].addedAt = max(found[index].addedAt, dates[found[index].id] ?? 0) }
        return Array(found.sorted { $0.addedAt > $1.addedAt }.prefix(limit))
    }

    func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
        guard PlexClean.id(item.raw) != nil else { throw .gone }
        // not documented: the two parameters that ask for chapters and markers (python-plexapi).
        let found = try await items("/library/metadata/\(item.raw)", [("includeChapters", "1"), ("includeMarkers", "1")]).items.items
        guard let one = found.first(where: { $0.title.id == item }) else { throw .gone }
        return one.details
    }

    func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] {
        guard PlexClean.id(show.raw) != nil else { throw .gone }
        var found: [PlexDetails] = [], ids: Set<PlexItemID> = []
        var start = 0
        while found.count < 20_000 {
            let container = try await items("/library/metadata/\(show.raw)/allLeaves", start: start, size: 1_000)
            let new = container.items.items.filter { ids.insert($0.title.id).inserted }
            found += new.map(\.details)
            let came = container.items.items.count + container.items.leftOut
            start += came
            if new.isEmpty || came == 0 { break }
            if let total = container.totalSize, start >= total, came < 1_000 { break }
        }
        func order(_ one: PlexDetails) -> (Int, Int, Int) {
            let season = one.episode?.season ?? 0
            return (season == 0 ? 1 : 0, season, one.episode?.number ?? 0)   // specials last
        }
        return found.sorted { order($0) < order($1) }
    }

    func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] {
        let words = String(text.prefix(200)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return [] }
        var query = [("query", words), ("limit", "30")]
        if let library { query.append(("sectionId", library.id)) }
        var ids: Set<PlexItemID> = []
        return try await items("/hubs/search", query).hubs.items.flatMap(\.items).map(\.title)
            .filter { $0.kind != .season && ids.insert($0.id).inserted }
    }

    // MARK: Seen last

    private func pageName(_ page: String) -> String { PlexDisk.name([client.server.raw, page]) }

    private func keep<Value>(_ value: Value, as page: String, _ pack: (Value) -> Data?) {
        let name = pageName(page)
        // (Written only when it says something else than the last time.)
        guard let data = pack(value), disk.read(client.server, name, .page, limit: PlexDisk.pagesLimit) != data else { return }
        disk.write(data, client.server, name, .page, generation: generation)
    }

    private func page(_ name: String) -> Data? { disk.read(client.server, pageName(name), .page, limit: PlexDisk.pagesLimit) }

    @concurrent func seenLibraries() async -> [PlexLibrary]? { page("libraries").flatMap { try? JSONDecoder().decode([PlexLibrary].self, from: $0) } }
    @concurrent func seenStarted() async -> [PlexDetails]? { page("started").flatMap(Self.unpack) }
    @concurrent func seenNewest(in library: PlexLibrary) async -> [PlexTitle]? { page("newest-\(library.id)").flatMap(Self.unpack)?.map(\.title) }

    /// What a card shows: the title, the words under it, the wide picture and an episode's place.
    private static func pack(_ pages: [PlexDetails]) -> Data? {
        var out = PlexBytes()
        out.add(PlexTitleFile.version)
        out.add(UInt32(pages.count))
        for one in pages {
            out.add(one.title)
            out.add(String(one.summary.prefix(1_000)))
            out.add(one.wide ?? "")
            out.add(one.episode?.show.raw ?? "")
            out.add(one.episode?.showTitle ?? "")
            out.add(UInt32(clamping: one.episode?.season ?? 0))
            out.add(UInt32(clamping: one.episode?.number ?? 0))
        }
        return out.data
    }

    private static func unpack(_ data: Data) -> [PlexDetails]? {
        var from = PlexByteReader(data)
        guard let version = from.integer(UInt16.self), (PlexTitleFile.oldest...PlexTitleFile.version).contains(version), let count = from.integer(UInt32.self), count <= 500 else { return nil }
        var found: [PlexDetails] = []
        for _ in 0..<count {
            guard let title = from.title(version), let summary = from.text(), let wide = from.text(), let show = from.text(), let showTitle = from.text(),
                  let season = from.integer(UInt32.self), let number = from.integer(UInt32.self) else { return nil }
            var one = PlexDetails(title: title, summary: summary, wide: PlexClean.path(wide))
            if let show = PlexItemID(show) { one.episode = PlexEpisodePlace(show: show, showTitle: showTitle, season: Int(season), number: Int(number)) }
            found.append(one)
        }
        return found
    }
}

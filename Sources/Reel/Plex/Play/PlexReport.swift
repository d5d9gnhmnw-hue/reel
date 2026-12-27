import AppKit
import Foundation

/// `Reel --plex-report http://127.0.0.1:PORT`: plays one invented film from the stand-in server and prints what the statistics panel says.
enum PlexReport {
    @MainActor static func runIfRequested(_ args: [String]) -> Bool {
        guard args.contains("--plex-report") else { return false }
        guard let server = PlexLoopback.address(after: "--plex-report", in: args), PlexBench.address(in: ["--plex-bench", server.absoluteString]) != nil else {
            print(PlexLoopback.refusal)
            exit(2)
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        Task { @MainActor in
            let report = await run(server)
            report.lines.forEach { print($0) }
            exit(report.played ? 0 : 1)
        }
        return true
    }

    private struct Identity: Decodable {
        struct Container: Decodable { let machineIdentifier: String }
        let MediaContainer: Container
    }

    /// A player of its own at the stand-in: settings, secrets and unsent reports in memory, so nothing of the person's is read or written. `end` afterwards.
    @MainActor struct Session {
        let key: PlexServerKey
        let model: PlayerModel
        let reporter: PlexReporter
        let stand: PlexBenchStand
        private let transport = PlexURLTransport()
        private let usual: PlexProvider

        init(_ server: URL) async throws {
            stand = PlexBenchStand(server: server)
            try await stand.identify()
            let identity = try JSONDecoder().decode(Identity.self, from: await stand.data("/identity"))
            key = PlexServerKey(machineIdentifier: identity.MediaContainer.machineIdentifier)
            let secrets = PlexMemorySecrets(PlexSecrets(clientIdentifier: "stand-in-client", accountToken: "STAND-IN-TOKEN-1",
                                                        serverTokens: [key.raw: "STAND-IN-TOKEN-2", PlexSecrets.unencryptedEntry(key): "yes"]))
            let info = PlexServerInfo(id: key, name: "Stand-in", isOwned: true, connections: [
                PlexConnection(uri: server, address: "127.0.0.1", port: server.port ?? 0, reach: .home, isEncrypted: false),
            ])
            let account = PlexAccount(transport: transport, secrets: secrets, tv: server, clients: server)
            let client = await PlexNet.client(for: info, transport: transport, secrets: secrets, account: account)
            reporter = PlexReporter(client: client, outbox: PlexOutbox(folder: nil))
            let provider = PlexProvider()
            provider.connect(PlexLink(server: key, client: Task { client as any PlexServing }, queries: PlexQueries(client: client),
                                      pictures: PlexPictures(client: client), reports: reporter))
            usual = PlexPlayer.provider
            PlexPlayer.provider = provider
            model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            model.volume = 0
        }

        func end() {
            model.close()
            reporter.flush(within: 1)
            model.shutdown()
            SourceItems.remove()
            PlexPlayer.provider = usual
            transport.close()
        }
    }

    /// `film`: the stand-in's first one.
    @MainActor static func run(_ server: URL, film: String = "100000") async -> (lines: [String], played: Bool) {
        let session: Session
        do { session = try await Session(server) } catch { return (["could not report: \(error)"], false) }
        defer { session.end() }
        let model = session.model, key = session.key
        model.showsStatistics = true
        guard let item = PlexItemID(film) else { return (["could not report: no such film"], false) }
        PlexPlayer.play([PlexPlayable(item: item, title: "Stand-in Film")], from: .beginning, server: key, in: model)
        let end = Date().addingTimeInterval(30)
        var played = false
        while Date() < end {
            if model.isPlaying, model.currentTime > 0.5, model.statistics?.decoder != nil { played = true; break }
            if case .failed(let why) = model.status { return (["could not play: \(why)"], false) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard played, let statistics = model.statistics else { return (["could not play: nothing after 30 seconds (\(model.status))"], false) }
        var lines = ["Engine: \(statistics.engine == .native ? "system player" : "FFmpeg and VideoToolbox")"]
        lines += model.sourceRows.map { "\($0.0): \($0.1)" }
        if let video = statistics.videoCodec { lines.append("Video: \(video)") }
        if let decoder = statistics.decoder { lines.append("Decoder: \(decoder) \(statistics.hardwareDecoding.map { $0 ? "[HW]" : "[SW]" } ?? "")") }
        return (lines, true)
    }
}

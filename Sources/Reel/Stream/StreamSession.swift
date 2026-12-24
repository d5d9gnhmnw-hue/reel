import Foundation

/// One running stream: the store, the server and whatever fills the store. Created by `start`, gone after `stop`.
final class StreamSession: @unchecked Sendable {
    let store: StreamStore
    let server: StreamServer
    let viewers: StreamViewers
    /// The address of this Mac the stream is offered at.
    private(set) var host = ""
    private(set) var fileProducer: FileStreamProducer?
    private(set) var liveProducer: LiveStreamProducer?
    let startedAt = Date()
    let plan: StreamPlan?
    /// Where in the file this stream began (a stream's own clock starts at zero there).
    private(set) var startAt = 0.0

    private init(store: StreamStore, server: StreamServer, viewers: StreamViewers, plan: StreamPlan?) {
        self.store = store
        self.server = server
        self.viewers = viewers
        self.plan = plan
    }

    var pageURL: URL? { server.pageURL }
    var playlistURLForTests: URL? { server.playlistURL }
    var isListening: Bool { server.isListening }
    var productionStats: StreamProductionStats { fileProducer?.stats ?? liveProducer?.stats ?? StreamProductionStats() }

    /// Streams a file. The server starts first (so a failure to listen costs nothing), then production.
    static func startFile(url: URL, plan: StreamPlan, host: String, startAt: Double, paced: Bool = true, port: UInt16? = nil) async throws -> StreamSession {
        let store = StreamStore()
        let viewers = StreamViewers()
        let server = StreamServer(store: store, viewers: viewers)
        try await server.start(host: host, port: port)
        let session = StreamSession(store: store, server: server, viewers: viewers, plan: plan)
        session.host = host
        let producer = FileStreamProducer(url: url, plan: plan, store: store, startAt: startAt, paced: paced)
        session.fileProducer = producer
        session.startAt = startAt
        producer.start()
        return session
    }

    /// Streams a live source: its pictures and its sound.
    static func startLive(host: String, port: UInt16? = nil, hasAudio: Bool = false, hasVideo: Bool = true) async throws -> StreamSession {
        let store = StreamStore()
        let viewers = StreamViewers()
        let server = StreamServer(store: store, viewers: viewers)
        try await server.start(host: host, port: port)
        let session = StreamSession(store: store, server: server, viewers: viewers, plan: nil)
        session.host = host
        session.liveProducer = LiveStreamProducer(store: store, expectsAudio: hasAudio, hasVideo: hasVideo)
        return session
    }

    /// A paused Chromecast or TV: the file is not read further until it goes on (a live source cannot wait).
    func setHeld(_ on: Bool) { fileProducer?.setHeld(on) }
    var isHeld: Bool { fileProducer?.isHeld ?? false }

    func stop() {
        server.stop()
        fileProducer?.stop()
        liveProducer?.stop()
    }
}

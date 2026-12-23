import AVFoundation
import Network
import XCTest
@testable import Reel

/// What the server really sends out, decoded back: is the sound there, in the right format, and in step with the picture. Plus what a Chromecast
/// and a TV are told, and when. Everything on 127.0.0.1, generated files only.
// The reader API this reads back with is deprecated in favor of providers that need an async context; the judge stays the simple one.
@available(macOS, deprecated: 27.0)
final class HuntO2StreamTests: XCTestCase {
    // MARK: Fixtures

    static var fixtures: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
    }

    /// A white flash and a beep for a tenth of a second, once a second.
    static let flash = "color=c=black:s=320x180:r=30,drawbox=c=white:t=fill:enable='lt(mod(t\\,1)\\,0.1)'"
    static let beep = "aevalsrc='if(lt(mod(t\\,1)\\,0.1)\\,0.6*sin(2*PI*1000*t)\\,0)':s=48000"

    func ffmpeg(_ name: String, _ args: [String]) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-o2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent(name)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-v", "error", "-y"] + args + [out.path]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "ffmpeg could not build \(name)")
        try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: out.path)
        return out
    }

    func beepClip(_ name: String, seconds: Double = 6, gop: Int = 30, video: [String] = ["-c:v", "libx264", "-bf", "2", "-pix_fmt", "yuv420p"],
                          audio: [String] = ["-c:a", "aac"], extra: [String] = []) throws -> URL {
        try ffmpeg(name, ["-f", "lavfi", "-i", Self.flash, "-f", "lavfi", "-i", Self.beep, "-t", "\(seconds)", "-g", "\(gop)", "-keyint_min", "\(gop)"] + video + audio + extra)
    }

    // MARK: Producing and reading back

    struct Heard {
        var videoCodec = ""
        var audioCodec = ""
        var channels = 0
        var peak = 0.0
        var audioStart = -1.0
        var audioEnd = 0.0
        var videoStart = -1.0
        var videoFrames = 0
        var flashes: [Double] = []
        var beeps: [Double] = []
        /// The largest distance between a flash and the nearest beep, in seconds.
        var worstSync: Double {
            flashes.compactMap { f in beeps.map { abs($0 - f) }.min() }.max() ?? 99
        }
        /// The same seen from the beeps, for sound that starts late and so has no beep for the first flash. A beep after the last picture's
        /// flash has none either.
        var worstBeep: Double {
            beeps.filter { $0 < (flashes.last ?? 0) + 0.5 }.compactMap { b in flashes.map { abs($0 - b) }.min() }.max() ?? 99
        }
    }

    /// Streams `url` with the plan Reel itself would make, waits, and returns init + segments joined.
    func produce(_ url: URL, forceEncode: Bool = false, startAt: Double = 0) async throws -> (joined: URL, stats: StreamProductionStats, plan: StreamPlan) {
        let plan = StreamPlan.make(info: try Demuxer(url: url).info, forceEncode: forceEncode)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: startAt, paced: false)
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(50)) }
        let stats = session.productionStats
        XCTAssertTrue(stats.finished, "producer did not finish")
        XCTAssertNil(stats.failure)
        var data = try XCTUnwrap(session.store.initializationData, stats.failure ?? "no header")
        for i in 0..<session.store.segmentCount { data.append(try XCTUnwrap(session.store.segment(i), "segment \(i)")) }
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-o2-out-\(UUID().uuidString).mp4")
        try data.write(to: out)
        addTeardownBlock { try? FileManager.default.removeItem(at: out) }
        return (out, stats, plan)
    }

    func hear(_ url: URL, flashes wantFlashes: Bool = true) async throws -> Heard {
        var heard = Heard()
        let asset = AVURLAsset(url: url)
        if let video = try await asset.loadTracks(withMediaType: .video).first {
            if let d = try await video.load(.formatDescriptions).first { heard.videoCodec = d.mediaSubType.rawValue.fourCCText }
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            reader.add(out)
            reader.startReading()
            var wasWhite = false
            while let sample = out.copyNextSampleBuffer() {
                guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
                let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                if heard.videoStart < 0 { heard.videoStart = time }
                heard.videoFrames += 1
                guard wantFlashes else { continue }
                CVPixelBufferLockBaseAddress(pixels, .readOnly)
                let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
                let white = base[(CVPixelBufferGetHeight(pixels) / 2) * CVPixelBufferGetBytesPerRow(pixels) + CVPixelBufferGetWidth(pixels) / 2 * 4 + 1] > 180
                CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
                if white, !wasWhite { heard.flashes.append(time) }
                wasWhite = white
            }
        }
        if let audio = try await asset.loadTracks(withMediaType: .audio).first {
            if let d = try await audio.load(.formatDescriptions).first {
                heard.audioCodec = d.mediaSubType.rawValue.fourCCText
                heard.channels = Int(CMAudioFormatDescriptionGetStreamBasicDescription(d)?.pointee.mChannelsPerFrame ?? 0)
            }
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: audio, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                                                                              AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: 1, AVSampleRateKey: 48_000])
            reader.add(out)
            reader.startReading()
            var lastLoud = -10.0
            while let sample = out.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
                let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                let length = CMBlockBufferGetDataLength(block)
                var data = Data(count: length)
                data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
                if heard.audioStart < 0 { heard.audioStart = start }
                heard.audioEnd = start + Double(length / 2) / 48_000
                data.withUnsafeBytes { raw in
                    for (i, s) in raw.bindMemory(to: Int16.self).enumerated() {
                        let level = abs(Double(s)) / 32768
                        heard.peak = max(heard.peak, level)
                        guard level > 0.1 else { continue }
                        let time = start + Double(i) / 48_000
                        if time - lastLoud > 0.3 { heard.beeps.append(time) }
                        lastLoud = time
                    }
                }
            }
        }
        return heard
    }

    // MARK: A converted video has its sound (audit 2)

    func testAConvertedStreamCarriesTheSoundInStepWithThePicture() async throws {
        let url = try beepClip("converted.mkv", video: ["-c:v", "libvpx-vp9", "-b:v", "400k"], audio: ["-c:a", "libopus"])
        let r = try await produce(url)
        XCTAssertTrue(r.plan.needsVideoEncoder)
        let h = try await hear(r.joined)
        XCTAssertEqual(h.audioCodec, "aac ")
        XCTAssertGreaterThan(h.peak, 0.3, "the sound must not be silent")
        XCTAssertGreaterThan(h.audioEnd - h.audioStart, 5.5, "the whole length of the sound")
        XCTAssertGreaterThanOrEqual(h.beeps.count, 5)
        XCTAssertLessThan(h.worstSync, 0.045, "flashes \(h.flashes) beeps \(h.beeps)")
    }

    func testAConvertedStreamWithCopiedSoundKeepsItInStep() async throws {
        let url = try beepClip("forced.mp4")
        let r = try await produce(url, forceEncode: true)
        let h = try await hear(r.joined)
        XCTAssertGreaterThan(h.peak, 0.3)
        XCTAssertGreaterThanOrEqual(h.beeps.count, 5)
        XCTAssertLessThan(h.worstSync, 0.045, "flashes \(h.flashes) beeps \(h.beeps)")
    }

    // MARK: Dolby Digital and AAC from a transport stream (audit 3)

    private func assertSound(_ url: URL, codec: String, channels: Int, seconds: Double = 2.8, file: StaticString = #filePath, line: UInt = #line) async throws {
        let r = try await produce(url)
        XCTAssertTrue(r.plan.isCopy, "nothing is converted: \(r.plan.summary)", file: file, line: line)
        let h = try await hear(r.joined, flashes: false)
        XCTAssertEqual(h.audioCodec, codec, file: file, line: line)
        XCTAssertEqual(h.channels, channels, file: file, line: line)
        XCTAssertGreaterThan(h.peak, 0.02, "the sound must not be silent", file: file, line: line)
        XCTAssertGreaterThan(h.audioEnd - h.audioStart, seconds, file: file, line: line)
        XCTAssertGreaterThan(h.videoFrames, 60, file: file, line: line)
    }

    func testAC3FivePointOneIsStreamed() async throws { try await assertSound(Self.fixtures.appendingPathComponent("dolby-ac3-51.mkv"), codec: "ac-3", channels: 6) }
    func testEAC3FivePointOneIsStreamed() async throws { try await assertSound(Self.fixtures.appendingPathComponent("dolby-eac3-51.mkv"), codec: "ec-3", channels: 6) }
    func testEAC3StereoFromATransportStreamIsStreamed() async throws { try await assertSound(Self.fixtures.appendingPathComponent("dolby-eac3-20.ts"), codec: "ec-3", channels: 2) }
    func testAACFromATransportStreamIsStreamed() async throws {
        let url = try beepClip("broadcast.ts", seconds: 4)
        try await assertSound(url, codec: "aac ", channels: 1, seconds: 3.5)
    }

    // MARK: Sound that starts later than the picture (audit 9)

    /// Sound that starts half a second into the file; its beeps fall on the same times as the flashes.
    private func lateSound(_ name: String, seconds: Double = 6, audio: [String] = ["-c:a", "aac"], extra: [String] = [], gop: Int = 30) throws -> URL {
        let late = "aevalsrc='if(lt(mod(t+0.5\\,1)\\,0.1)\\,0.6*sin(2*PI*1000*t)\\,0)':s=48000"
        return try ffmpeg(name, ["-f", "lavfi", "-i", Self.flash, "-itsoffset", "0.5", "-f", "lavfi", "-i", late, "-t", "\(seconds)", "-g", "\(gop)", "-keyint_min", "\(gop)",
                                 "-c:v", "libx264", "-bf", "2", "-pix_fmt", "yuv420p"] + audio + extra)
    }

    /// A copy cannot say "this track starts later" in a way Apple's players read, so the sound is converted and silence put in front.
    func testSoundThatStartsLaterStaysLaterAndTheVideoIsStillCopied() async throws {
        let r = try await produce(try lateSound("late.mkv"))
        XCTAssertEqual(r.plan.video, .copy)
        if case .encode = r.plan.audio {} else { XCTFail("the sound is converted: \(r.plan.summary)") }
        XCTAssertTrue(r.plan.summary.contains("starts later than the picture"), r.plan.summary)
        let h = try await hear(r.joined)
        XCTAssertGreaterThanOrEqual(h.beeps.count, 4)
        XCTAssertLessThan(h.worstBeep, 0.045, "flashes \(h.flashes) beeps \(h.beeps)")
    }

    func testConvertedSoundThatStartsLaterStaysLater() async throws {
        let r = try await produce(try lateSound("late2.mkv"), forceEncode: true)
        let h = try await hear(r.joined)
        XCTAssertGreaterThanOrEqual(h.beeps.count, 4)
        XCTAssertGreaterThan(h.beeps.first ?? 0, 0.8, "the first half second is silent")
        XCTAssertLessThan(h.worstBeep, 0.045, "flashes \(h.flashes) beeps \(h.beeps)")
    }

    func testAStartInTheMiddleOfOneSecondBlocksKeepsSoundAndPictureTogether() async throws {
        let url = try beepClip("blocks.mov", seconds: 10, extra: ["-chunk_duration", "1000000"])
        let r = try await produce(url, startAt: 3.5)
        let h = try await hear(r.joined)
        XCTAssertGreaterThanOrEqual(h.beeps.count, 5)
        XCTAssertLessThan(h.worstSync, 0.045, "flashes \(h.flashes) beeps \(h.beeps)")
        XCTAssertLessThan(abs(h.audioStart - h.videoStart), 0.1, "sound and picture start together: \(h.audioStart) \(h.videoStart)")
    }

    // MARK: Few key pictures

    /// A file with one key picture every 10 s: a converted stream that starts at 7 s must begin at 7 s, not at the key picture before it.
    func testAConvertedStreamStartsWhereItWasAskedToNotAtTheKeyPictureBefore() async throws {
        let url = try beepClip("longgap.mp4", seconds: 14, gop: 300)
        let r = try await produce(url, forceEncode: true, startAt: 7)
        let h = try await hear(r.joined)
        XCTAssertEqual(Double(h.videoFrames) / 30, 7, accuracy: 0.3, "seven of the fourteen seconds are left")
        XCTAssertEqual(r.stats.producedSeconds, 7, accuracy: 0.4)
        XCTAssertEqual(h.audioEnd - h.audioStart, 7, accuracy: 0.4)
        XCTAssertGreaterThanOrEqual(h.beeps.count, 6)
        XCTAssertLessThan(h.worstSync, 0.045, "flashes \(h.flashes) beeps \(h.beeps)")
    }

    /// The paced producer counted the seconds it had to skip as seconds made ahead of the viewer, so it waited them out before the first piece.
    func testAPacedConvertedStreamDeepInAFileWithFewKeyPicturesStartsAtOnce() async throws {
        let url = try beepClip("longgap2.mp4", seconds: 45, gop: 900)
        let plan = StreamPlan.make(info: try Demuxer(url: url).info, forceEncode: true)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 27, paced: true)
        defer { session.stop() }
        let start = Date()
        while session.store.segmentCount == 0, Date().timeIntervalSince(start) < 30 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 8, "nothing to wait for: skipped pictures are not sent")
    }

    // MARK: More than six channels

    func testTheSheetSaysSoundWithMoreThanSixChannelsIsMixedDown() {
        var video = StreamInfo(index: 0, kind: .video, codecName: "h264"); video.pixelFormat = "yuv420p"
        var audio = StreamInfo(index: 1, kind: .audio, codecName: "truehd", isDefault: true); audio.channels = 8
        let info = MediaInfo(url: URL(fileURLWithPath: "/x.mkv"), container: "mkv", containerLongName: "", duration: 10, bitRate: 0, title: nil, streams: [video, audio], chapters: [])
        XCTAssertTrue(StreamPlan.make(info: info).notes.contains("Sound with more than six channels is mixed down to 5.1."))
        audio.channels = 6
        let six = MediaInfo(url: info.url, container: "mkv", containerLongName: "", duration: 10, bitRate: 0, title: nil, streams: [video, audio], chapters: [])
        XCTAssertFalse(StreamPlan.make(info: six).notes.contains("Sound with more than six channels is mixed down to 5.1."))
    }

    // MARK: Chromecast and TV

    private func waitFor(_ timeout: Double = 15, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Notes what the stream held at the moment each LOAD left.
    private final class Spy: CastTransport, @unchecked Sendable {
        let inner: CastTransport
        let onLoad: @Sendable () -> Void
        init(_ inner: CastTransport, onLoad: @escaping @Sendable () -> Void) { self.inner = inner; self.onLoad = onLoad }
        func open(timeout: TimeInterval) async throws { try await inner.open(timeout: timeout) }
        func send(_ data: Data) {
            var buffer = data
            if let frames = try? CastWire.extractFrames(from: &buffer), frames.contains(where: { (try? CastWire.decode($0)).map { CastWire.parse($0.payload)?["type"] as? String == "LOAD" } ?? false }) { onLoad() }
            inner.send(data)
        }
        func setHandlers(onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void) { inner.setHandlers(onData: onData, onClose: onClose) }
        func close() { inner.close() }
    }

    private final class Counts: @unchecked Sendable {
        private let lock = NSLock()
        private var _values: [Int] = []
        func add(_ v: Int) { lock.withLock { _values.append(v) } }
        var values: [Int] { lock.withLock { _values } }
    }

    private static func onMain<T: Sendable>(_ body: @MainActor () -> T) -> T {
        Thread.isMainThread ? MainActor.assumeIsolated(body) : DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }

    @MainActor
    private func model(_ urls: [URL]) async throws -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(urls[0], playlist: .explicit(urls))
        await waitFor { model.status == .ready }
        model.pause()
        let stream = model.streamState
        stream.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        stream.selectedAddress = "127.0.0.1"
        return model
    }

    @MainActor
    private func prepare(_ cast: CastWindowState, fake: CastTests.FakeReceiver, model deviceModel: String, stream: StreamWindowState, counts: Counts) {
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: deviceModel, endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
        cast.makeClient = { device in
            CastClient(transport: Spy(NWCastTransport(endpoint: device.endpoint, tls: false)) {
                counts.add(HuntO2StreamTests.onMain { stream.session?.store.segmentCount ?? -1 })
            })
        }
    }

    /// Audit 16: the receiver must not be told to load before there is a first piece.
    @MainActor
    func testTheChromecastIsToldToLoadOnlyWhenTheFirstPieceExists() async throws {
        let url = try beepClip("cast.mp4", seconds: 30, video: ["-vf", "scale=1920:1080", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"])
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let model = try await model([url])
        defer { model.close() }
        let stream = model.streamState
        stream.forceEncode = true
        let counts = Counts()
        prepare(stream.cast, fake: fake, model: "Chromecast Ultra", stream: stream, counts: counts)
        await stream.cast.cast(model: model)
        XCTAssertEqual(stream.cast.phase, .casting, stream.cast.failure ?? "")
        XCTAssertGreaterThan(try XCTUnwrap(counts.values.first), 0, "the playlist would have answered 503")
        await stream.cast.seek(to: 20, model: model)
        XCTAssertEqual(counts.values.count, 2)
        XCTAssertGreaterThan(try XCTUnwrap(counts.values.last), 0, "also after the slider was moved")
        model.stopStreaming()
    }

    @MainActor
    func testStoppingWhileTheStreamIsPreparedEndsTheCast() async throws {
        let url = try beepClip("cast-stop.mp4", seconds: 30, video: ["-vf", "scale=1920:1080", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"])
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let model = try await model([url])
        defer { model.close() }
        let stream = model.streamState
        stream.forceEncode = true
        let counts = Counts()
        prepare(stream.cast, fake: fake, model: "Chromecast Ultra", stream: stream, counts: counts)
        let task = Task { await stream.cast.cast(model: model) }
        await waitFor { stream.session != nil }
        model.stopStreaming()
        await task.value
        XCTAssertEqual(stream.cast.phase, .idle)
        XCTAssertNil(stream.session)
        XCTAssertTrue(counts.values.isEmpty, "nothing is loaded after Stop")
    }

    /// Audit 16, the TV.
    @MainActor
    func testTheTVIsGivenTheAddressOnlyWhenTheFirstPieceExists() async throws {
        let url = try beepClip("tv.mp4", seconds: 30, video: ["-vf", "scale=1920:1080", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"])
        let renderer = try DLNATests.Renderer()
        defer { renderer.stop() }
        let model = try await model([url])
        defer { model.close() }
        let stream = model.streamState
        stream.forceEncode = true
        let counts = Counts()
        renderer.server.route("/ctl/AVT") { request, c in
            let action = (request.headers["soapaction"] ?? "").split(separator: "#").last.map { String($0.dropLast()) } ?? "?"
            if action == "SetAVTransportURI" { counts.add(HuntO2StreamTests.onMain { stream.session?.store.segmentCount ?? -1 }) }
            let inner = action == "GetTransportInfo" ? "<CurrentTransportState>PLAYING</CurrentTransportState>" : ""
            let body = Data("<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><u:\(action)Response xmlns:u=\"urn:schemas-upnp-org:service:AVTransport:1\">\(inner)</u:\(action)Response></s:Body></s:Envelope>".utf8)
            c.send("HTTP/1.1 200 OK\r\nContent-Type: text/xml\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"); c.send(body); c.close()
        }
        let dlna = stream.dlna
        dlna.apply([renderer.device])
        await dlna.send(model: model)
        XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
        await dlna.seek(to: 20, model: model)
        XCTAssertEqual(counts.values.count, 2)
        XCTAssertTrue(counts.values.allSatisfy { $0 > 0 }, "pieces at each SetAVTransportURI: \(counts.values)")
        model.stopStreaming()
    }

    /// Audit 13: each file of the queue is judged for the receiver, and Stop forgets the receiver.
    @MainActor
    func testEveryFileOfTheQueueIsJudgedForTheReceiver() async throws {
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let h264 = Self.fixtures.appendingPathComponent("pattern-h264-aac.mp4"), hevc = Self.fixtures.appendingPathComponent("pattern-hevc-aac.mp4")
        let model = try await model([h264, hevc])
        defer { model.close() }
        let stream = model.streamState
        let counts = Counts()
        prepare(stream.cast, fake: fake, model: "Chromecast", stream: stream, counts: counts)
        await stream.cast.cast(model: model)
        XCTAssertEqual(stream.session?.plan?.video, .copy)
        let first = stream.session
        fake.finishMedia()
        await waitFor { stream.session != nil && stream.session !== first && fake.messages(in: CastNamespace.media, type: "LOAD").count == 2 }
        let second = try XCTUnwrap(stream.session?.plan)
        guard case .encode(let codec, _) = second.video else { return XCTFail("HEVC must be converted for a plain Chromecast: \(second.summary)") }
        XCTAssertEqual(codec, .h264)
        XCTAssertTrue(stream.cast.previewNote(model: model).contains("H.264"), stream.cast.previewNote(model: model))
        model.stopStreaming()
        await stream.start(model: model, startAt: 0, file: hevc)
        XCTAssertEqual(stream.session?.plan?.video, .copy, "after the cast the web address copies HEVC again")
        stream.stopSession()
    }
}

/// Stop pressed while the cast is still being set up (from the check of lane H2): it must stay stopped, say nothing and leave the next cast alone.
@MainActor
final class HuntO2CastStopTests: XCTestCase {
    /// Answers the launch, and the load after `loadDelay`; with `answers` off it says nothing at all.
    final class Receiver: @unchecked Sendable {
        let listener: NWListener
        let queue = DispatchQueue(label: "o2.receiver")
        private let lock = NSLock()
        private var buffer = Data()
        private var kept: [NWConnection] = []
        private var _loads = 0
        var loads: Int { lock.withLock { _loads } }
        private var _launches = 0, _stops = 0
        private var current: NWConnection?
        var launches: Int { lock.withLock { _launches } }
        var stops: Int { lock.withLock { _stops } }
        var loadDelay = 0.0
        var launchDelay = 0.0
        var answers = true

        /// A status the receiver sends by itself (the end of a file, a pause from its remote).
        func report(_ state: String, reason: String? = nil) {
            guard let c = lock.withLock({ current }) else { return }
            var entry: [String: Any] = ["mediaSessionId": 1, "playerState": state, "currentTime": 0.0]
            if let reason { entry["idleReason"] = reason }
            queue.async { self.send(c, "web-5", CastNamespace.media, ["type": "MEDIA_STATUS", "requestId": 0, "status": [entry]]) }
        }

        init() throws {
            let p = NWParameters.tcp
            p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: p)
        }
        var endpoint: NWEndpoint { .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: listener.port?.rawValue ?? 0)!) }
        func start() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let once = Once()
                listener.stateUpdateHandler = { if case .ready = $0, once.take() { c.resume() } }
                listener.newConnectionHandler = { [weak self] n in
                    guard let self else { return }
                    self.lock.withLock { self.kept.append(n) }
                    n.start(queue: self.queue); self.read(n)
                }
                listener.start(queue: queue)
            }
        }
        private func read(_ c: NWConnection) {
            c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
                guard let self else { return }
                if let data, self.answers { self.buffer.append(data); self.drain(c) }
                if done || error != nil { return }
                self.read(c)
            }
        }
        private func drain(_ c: NWConnection) {
            guard let frames = try? CastWire.extractFrames(from: &buffer) else { return }
            for f in frames {
                guard let m = try? CastWire.decode(f), let json = CastWire.parse(m.payload), let type = json["type"] as? String else { continue }
                let id = json["requestId"] as? Int ?? 0
                lock.withLock { current = c }
                if type == "STOP", m.namespace == CastNamespace.receiver { lock.withLock { _stops += 1 } }
                if type == "LAUNCH" {
                    lock.withLock { _launches += 1 }
                    let app = json["appId"] as? String ?? ""
                    queue.asyncAfter(deadline: .now() + launchDelay) {
                        self.send(c, "receiver-0", CastNamespace.receiver, ["type": "RECEIVER_STATUS", "requestId": id, "status": ["applications": [["appId": app, "transportId": "web-5", "sessionId": "sess-9"]]]])
                    }
                }
                if type == "LOAD" {
                    lock.withLock { _loads += 1 }
                    queue.asyncAfter(deadline: .now() + loadDelay) { self.send(c, "web-5", CastNamespace.media, ["type": "MEDIA_STATUS", "requestId": id, "status": [["mediaSessionId": 1, "playerState": "PLAYING", "currentTime": 0.0]]]) }
                }
            }
        }
        private func send(_ c: NWConnection, _ from: String, _ namespace: String, _ object: [String: Any]) {
            c.send(content: CastWire.frame(CastMessage(source: from, destination: CastIDs.sender, namespace: namespace, payload: CastWire.json(object))), completion: .contentProcessed { _ in })
        }
        func end() { listener.cancel(); lock.withLock { kept.forEach { $0.cancel() } } }
    }

    private func model() async throws -> (PlayerModel, CastWindowState) {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/pattern-h264-aac.mp4"))
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        model.pause()
        model.streamState.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        model.streamState.selectedAddress = "127.0.0.1"
        return (model, model.streamState.cast)
    }

    private func device(_ endpoint: NWEndpoint) -> CastDevice { CastDevice(id: "d1", name: "Living Room", model: "Chromecast", endpoint: endpoint) }

    func testStopWhileTheLoadIsAnsweredStaysStopped() async throws {
        let r = try Receiver(); r.loadDelay = 0.4; await r.start(); defer { r.end() }
        let (model, cast) = try await model()
        defer { model.close() }
        cast.apply([device(r.endpoint)])
        cast.makeClient = { CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: false)) }
        let first = Task { await cast.cast(model: model) }
        for _ in 0..<2000 where r.loads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(250))
        model.stopStreaming()
        await first.value
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(cast.phase, .idle, cast.playerText)
        XCTAssertNil(cast.failure)
        XCTAssertFalse(model.streamState.isActive)
    }

    func testStopWhileConnectingLeavesNoError() async throws {
        let mute = try Receiver(); mute.answers = false; await mute.start(); defer { mute.end() }
        let (model, cast) = try await model()
        defer { model.close() }
        cast.apply([device(mute.endpoint)])
        var made = 0
        cast.makeClient = { made += 1; return CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: true)) }
        let first = Task { await cast.cast(model: model) }
        for _ in 0..<500 where made == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(200))
        model.stopStreaming()
        await first.value
        XCTAssertEqual(cast.phase, .idle)
        XCTAssertNil(cast.failure, "the owner stopped it: nothing went wrong")
    }

    func testCastingAgainAtOnceIsNotEndedByTheStoppedAttempt() async throws {
        let mute = try Receiver(); mute.answers = false; await mute.start(); defer { mute.end() }
        let good = try Receiver(); await good.start(); defer { good.end() }
        let (model, cast) = try await model()
        defer { model.close() }
        cast.apply([device(mute.endpoint)])
        var made = 0
        let goodEndpoint = good.endpoint
        cast.makeClient = { made += 1; return made == 1 ? CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: true)) : CastClient(transport: NWCastTransport(endpoint: goodEndpoint, tls: false)) }
        let first = Task { await cast.cast(model: model) }
        for _ in 0..<500 where made == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(200))
        model.stopStreaming()
        let second = Task { await cast.cast(model: model) }
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        XCTAssertNil(cast.failure)
        XCTAssertTrue(model.streamState.isActive)
        model.stopStreaming()
        await first.value; await second.value
    }
}

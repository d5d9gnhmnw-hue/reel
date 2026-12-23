import XCTest
@testable import Reel

/// Lane P1: damaged times and lengths on their way out of Reel: to a TV, into a recording, through Convert. The converted streams are four seconds of a
/// small picture each, one at a time.
final class HuntP1ExportTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("p1export")
    }
    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    // MARK: Convert

    func testTheSizeOfAFilmWithANonsenseLengthIsWorkedOutForEveryFormat() throws {
        var info = try MediaProbe.probe(X5.fixture("pattern-h264-aac.mkv"))
        // What FFmpeg makes of a Matroska length with one flipped bit.
        info.duration = 9_223_372_036_854.775
        let video = try XCTUnwrap(info.streams.firstIndex { $0.kind == .video })
        info.streams[video].width = 1920; info.streams[video].height = 1080; info.streams[video].frameRate = 24
        for preset in ConvertPreset.allCases {
            for clip in [false, true] {
                var request = ConvertRequest(source: info.url, destination: scratch.appendingPathComponent("out"), preset: preset)
                request.isClip = clip
                let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: 5_000_000)
                XCTAssertGreaterThanOrEqual(plan.estimatedBytes, 0, preset.rawValue)
                XCTAssertFalse(ConvertEstimate.describe(bytes: plan.estimatedBytes).isEmpty)
            }
        }
        // An ordinary length is estimated as before.
        info.duration = 3600
        let prores = ConvertPlanner.plan(info: info, request: ConvertRequest(source: info.url, destination: scratch, preset: .editing), sourceBytes: nil)
        XCTAssertGreaterThan(prores.estimatedBytes, 40_000_000_000)
        XCTAssertLessThan(prores.estimatedBytes, 80_000_000_000)
    }

    private func copy(_ source: URL, from: Double? = nil, to: Double? = nil) throws -> URL {
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("copy-\(UUID().uuidString.prefix(6)).mkv"), preset: .keepQuality)
        request.container = .matroska
        request.from = from; request.to = to
        request.isClip = from != nil || to != nil
        let info = try MediaProbe.probe(source, sharesNetworkSession: false)
        return try MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)).run().url
    }

    /// Keep Quality puts one wild time in order today, also where the pictures are stored in another order than they are shown.
    func testKeepQualityStillCopiesAFilmWithOneWildTime() throws {
        for bPictures in [0, 2] {
            let film = try P1.film("film\(bPictures).mkv", in: scratch, bPictures: bPictures)
            for time in [-8_200_000_000_000_000_000, -4_000_000_000, Int64.min + 400] {
                let made = try copy(try P1.damaged(film, cluster: 3, time: time))
                XCTAssertGreaterThanOrEqual(try P1.pictures(made).count, 98, "\(bPictures) B-pictures, \(time)")
            }
        }
    }

    /// One picture that says it lasts for ages: sums with its length must not end the app.
    func testAFilmWithAPictureOfImpossibleLengthIsCopiedAndRecorded() throws {
        let film = try P1.film(in: scratch)
        for length in [Int64.max, 1 << 61] {
            let made = try copy(try P1.damaged(film, cluster: 2, pictureLasts: length))
            XCTAssertGreaterThanOrEqual(try P1.pictures(made).count, 98, "\(length)")
            let recorder = LiveRecorder(source: try P1.damaged(film, cluster: 2, pictureLasts: length, keepsLength: false), folder: scratch, baseName: "long")
            recorder.start()
            let recorded = try XCTUnwrap(recorder.waitUntilFinished(timeout: 30) ?? recorder.stop(timeout: 10), "hang").get()
            XCTAssertGreaterThanOrEqual(try P1.pictures(recorded.url).count, 98, "\(length)")
        }
    }

    /// A cut whose first key picture has a time within the cut's start of the smallest number there is.
    func testACutThatStartsOnAWildTimeDoesNotEndTheApp() throws {
        let film = try P1.film(in: scratch)
        for cluster in [0, 1] {
            let source = try P1.damaged(film, cluster: cluster, time: Int64.min + 400)
            for from in [0.7, 1.5] {
                do { print("P1 cut from \(from), cluster \(cluster): \(try P1.pictures(try copy(source, from: from, to: 3.5)).count) pictures") } catch { print("P1 cut from \(from), cluster \(cluster): \(error.localizedDescription)") }
            }
        }
    }

    // MARK: Recording

    /// A recording that was cut off has no length: Record reads it as it reads a live stream.
    func testAnUnfinishedFilmWithOneWildTimeIsRecorded() throws {
        for bPictures in [0, 2] {
            let film = try P1.film("film\(bPictures).mkv", in: scratch, bPictures: bPictures)
            for time in P1.wild {
                let source = try P1.damaged(film, cluster: 3, time: time, keepsLength: false)
                XCTAssertLessThanOrEqual(try MediaProbe.probe(source).duration, 0, "it has no length")
                let recorder = LiveRecorder(source: source, folder: scratch, baseName: "rec")
                recorder.start()
                let made = try XCTUnwrap(recorder.waitUntilFinished(timeout: 30) ?? recorder.stop(timeout: 10), "hang").get()
                let pictures = try P1.pictures(made.url)
                print("P1 recorded \(bPictures) B-pictures, \(time): \(pictures.count) pictures to \(pictures.last ?? 0), sound to \(try P1.soundEnd(made.url))")
                XCTAssertGreaterThan(pictures.count, 60)
                XCTAssertEqual(pictures.last ?? 0, 4, accuracy: 0.3)
                XCTAssertEqual(P1.unevenAfter(2.2, pictures), 0, "pictures jump after the damaged place")
                XCTAssertEqual(try P1.soundEnd(made.url), 4, accuracy: 0.3)
            }
        }
    }

    // MARK: To a TV

    /// Streams the film as a TV would get it, and joins what the TV would load.
    private func stream(_ url: URL, convert: Bool, startAt: Double = 0) throws -> URL {
        let plan = StreamPlan.make(info: try Demuxer(url: url).info, forceEncode: convert), store = StreamStore()
        XCTAssertEqual(plan.needsVideoEncoder, convert, plan.summary)
        // Paced: a time far in the future must not make it wait for that time either.
        let producer = FileStreamProducer(url: url, plan: plan, store: store, startAt: startAt)
        producer.start()
        let ended = producer.waitUntilFinished(timeout: 30)
        if !ended { producer.stop() }
        XCTAssertTrue(ended, "the stream stands still")
        XCTAssertNil(producer.stats.failure)
        var data = try XCTUnwrap(store.initializationData)
        for i in 0..<store.segmentCount { data.append(try XCTUnwrap(store.segment(i))) }
        let out = scratch.appendingPathComponent("tv-\(UUID().uuidString.prefix(6)).mp4")
        try data.write(to: out)
        return out
    }

    private func checkStreams(convert: Bool) throws {
        for bPictures in [0, 2] {
            let film = try P1.film("film\(bPictures).mkv", in: scratch, bPictures: bPictures)
            for time in P1.wild {
                let made = try stream(try P1.damaged(film, cluster: 3, time: time), convert: convert)
                let pictures = try P1.pictures(made)
                print("P1 streamed, converted \(convert), \(bPictures) B-pictures, \(time): \(pictures.count) pictures to \(pictures.last ?? 0), sound to \(try P1.soundEnd(made))")
                XCTAssertGreaterThan(pictures.count, 60)
                // Two pictures of the damaged part keep a decode time only and come where that is.
                XCTAssertEqual(pictures.filter { $0 > 1.6 }, pictures.filter { $0 > 1.6 }.sorted())
                XCTAssertEqual(pictures.last ?? 0, 4, accuracy: 0.4)
                XCTAssertEqual(P1.unevenAfter(2.2, pictures), 0, "pictures jump after the damaged place")
                XCTAssertEqual(try P1.soundEnd(made), 4, accuracy: 0.4)
            }
        }
    }

    func testAFilmWithOneWildTimeIsCopiedToATV() throws { try checkStreams(convert: false) }
    func testAFilmWithOneWildTimeIsConvertedForATV() throws { try checkStreams(convert: true) }

    /// The damaged time is in the first part, or in the part the stream is asked to begin in: it begins with a key picture that has a time.
    func testAFilmWhoseFirstPartHasAWildTimeIsCopiedToATV() throws {
        for bPictures in [0, 2] {
            let film = try P1.film("film\(bPictures).mkv", in: scratch, bPictures: bPictures)
            for time in P1.wild {
                for (cluster, startAt) in [(0, 0), (2, 1.5)] {
                    let made = try stream(try P1.damaged(film, cluster: cluster, time: time, indexed: true), convert: false, startAt: startAt)
                    let pictures = try P1.pictures(made), what = "\(bPictures) B-pictures, \(time), part \(cluster)"
                    print("P1 streamed from \(startAt), \(what): \(pictures.count) pictures \(pictures.first ?? 0) to \(pictures.last ?? 0), uneven \(P1.unevenAfter(0, pictures)), sound to \(try P1.soundEnd(made))")
                    // Of 100: from the second key picture on, or (below zero, where the jump itself passes over the damaged part) from the third.
                    XCTAssertGreaterThanOrEqual(pictures.count, cluster == 0 || time > 0 ? 75 : 50, what)
                    XCTAssertEqual(P1.unevenAfter(bPictures > 0 && cluster == 0 ? 0 : 2.2, pictures), 0, "pictures jump: " + what)
                    XCTAssertEqual(try P1.soundEnd(made) - (pictures.last ?? 0), 0, accuracy: 0.2, "sound and picture end together: " + what)
                }
            }
        }
    }

    /// The same converted: the sound without a time from in front of the picture does not push the rest back.
    func testAFilmWhoseFirstPartHasAWildTimeIsConvertedForATV() throws {
        let film = try P1.film(in: scratch, bPictures: 2)
        for (cluster, startAt) in [(0, 0), (2, 1.5)] {
            let made = try stream(try P1.damaged(film, cluster: cluster, time: P1.wild[0], indexed: true), convert: true, startAt: startAt)
            let pictures = try P1.pictures(made)
            print("P1 converted from \(startAt), part \(cluster): \(pictures.count) pictures \(pictures.first ?? 0) to \(pictures.last ?? 0), uneven \(P1.unevenAfter(0, pictures)), sound to \(try P1.soundEnd(made))")
            XCTAssertGreaterThanOrEqual(pictures.count, 60)
            XCTAssertEqual(try P1.soundEnd(made) - (pictures.last ?? 0), 0, accuracy: 0.2, "sound and picture end together, part \(cluster)")
        }
    }

    /// Nothing is damaged here: a picture without a time is left out only where Reel took the time away. The others hang on it, so a copy without it falls
    /// apart on the TV. The writer cannot place it, and the person is told.
    func testAnUndamagedStreamWithPicturesWithoutTimesIsRefusedNotBroken() throws {
        let source = try P1.twoPicturesInEachPacket(in: scratch, bPictures: 2)
        let plan = StreamPlan.make(info: try Demuxer(url: source).info), store = StreamStore()
        XCTAssertFalse(plan.needsVideoEncoder, plan.summary)
        let producer = FileStreamProducer(url: source, plan: plan, store: store)
        producer.start()
        let ended = producer.waitUntilFinished(timeout: 30)
        if !ended { producer.stop() }
        XCTAssertTrue(ended, "the stream stands still")
        print("P1 two pictures in each packet: \(producer.stats.failure ?? "no failure"), \(store.segmentCount) pieces")
        XCTAssertNotNil(producer.stats.failure, "a broken picture went out without a word")
        XCTAssertEqual(store.segmentCount, 0)
    }

    /// Silence stands in until the sound begins, up to the picture's time.
    func testAWildTimeBeforeTheSoundBeginsDoesNotEndTheApp() throws {
        let film = try P1.film(in: scratch, sound: ["-c:a", "flac"], soundFrom: 2.5)
        for time in P1.wild {
            let made = try stream(try P1.damaged(film, cluster: 2, time: time), convert: false)
            XCTAssertGreaterThan(try P1.pictures(made).count, 60)
        }
    }

    /// A picture that says it belongs ten days later (one wrong byte is enough): the silence up to there takes hours to make. Stop must end it.
    func testStopEndsTheSilenceInFrontOfAPictureTenDaysAway() throws {
        let film = try P1.film(in: scratch, sound: ["-c:a", "flac"], soundFrom: 2.5)
        let source = try P1.damaged(film, cluster: 2, time: 864_000_000)
        let producer = FileStreamProducer(url: source, plan: StreamPlan.make(info: try Demuxer(url: source).info), store: StreamStore())
        producer.start()
        Thread.sleep(forTimeInterval: 1.5)
        producer.stop()
        XCTAssertTrue(StreamTeardown.wait(limit: 5), "it went on after Stop")
    }
}

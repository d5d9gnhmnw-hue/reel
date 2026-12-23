import XCTest
@testable import Reel

/// Lane P2: what a conversion writes is in step with its source. Subtitles drawn into the picture, films whose picture rate changes on the way, broadcasts whose clock
/// starts over, and the line that is on screen where a clip begins. The pictures of the timing tests are encoded in software (one of them on the video chip, 2.5 s).
final class HuntP2ConvertTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("p2") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    // MARK: Subtitles drawn into the picture

    /// A gray film of ten seconds with a line in its first second and one from 6 to 9 s.
    private func grayFilm() throws -> URL {
        let lines = scratch.appendingPathComponent("lines.srt"), film = scratch.appendingPathComponent("gray.mkv")
        try "1\n00:00:00,000 --> 00:00:01,000\nSTART OF THE FILM\n\n2\n00:00:06,000 --> 00:00:09,000\nMUCH LATER\n".write(to: lines, atomically: true, encoding: .utf8)
        try X5.ffmpeg(["-f", "lavfi", "-i", "color=gray:size=320x180:rate=25:duration=10", "-i", lines.path, "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:s", "srt", "-y", film.path])
        return film
    }

    /// Converts with the subtitle drawn in and says for each picture of the new file whether there is something on the gray.
    private func drawn(_ source: URL, from: Double? = nil, to: Double? = nil) throws -> [Bool] {
        let info = try MediaProbe.probe(source)
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("drawn-\(UUID().uuidString.prefix(6)).mov"), preset: .editing)
        request.container = .mov
        request.burnSubtitle = try XCTUnwrap(info.subtitleStreams.first?.index)
        request.from = from; request.to = to
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        let made = try MediaConverter(request: request, info: info, plan: plan).run().url
        let raw = scratch.appendingPathComponent("raw.gray")
        try X5.ffmpeg(["-i", made.path, "-map", "0:v:0", "-fps_mode", "passthrough", "-pix_fmt", "gray", "-f", "rawvideo", "-y", raw.path])
        let bytes = [UInt8](try Data(contentsOf: raw)), size = 320 * 180
        return stride(from: 0, to: bytes.count - size + 1, by: size).map { start in
            let picture = bytes[start..<start + size]
            return Int(picture.max()!) - Int(picture.min()!) > 40
        }
    }

    func testAClipShowsTheLinesOfItsOwnPartOfTheFilm() throws {
        let film = try grayFilm()
        let inside = try drawn(film, from: 7.4, to: 8.8)
        XCTAssertEqual(inside.count, 35)
        XCTAssertEqual(inside, Array(repeating: true, count: inside.count), "the line from 6 to 9 s is on screen in the whole clip")
        let between = try drawn(film, from: 3, to: 3.6)
        XCTAssertEqual(between, Array(repeating: false, count: 15), "nothing is said at 3 s; the first line of the film does not belong here")
        let across = try drawn(film, from: 5.6, to: 6.4)
        XCTAssertEqual(across, Array(repeating: false, count: 10) + Array(repeating: true, count: 10), "the line begins 0.4 s into the clip")
    }

    /// Picture subtitles of a transport stream: its clock starts at 1.4 s, or anywhere (a broadcast). The same stream in a file that starts at 0 is the measure.
    func testARecordingWhoseClockStartsLaterShowsEachLineAtItsTime() throws {
        func film(_ name: String, offset: Int) throws -> URL {
            let url = scratch.appendingPathComponent(name)
            try X5.ffmpeg(["-f", "lavfi", "-i", "color=gray:size=320x180:rate=25:duration=6", "-i", X5.fixture("bitmap-dvbsub.ts").path, "-map", "0:v", "-map", "1:s", "-c:v", "libx264",
                           "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:s", "copy", "-output_ts_offset", "\(offset)", "-y", url.path])
            return url
        }
        let ordinary = try film("ordinary.ts", offset: 0), broadcast = try film("broadcast.ts", offset: 40_000)
        let fromZero = scratch.appendingPathComponent("zero.mkv")
        try X5.ffmpeg(["-i", ordinary.path, "-map", "0", "-c", "copy", "-y", fromZero.path])
        let expected = try drawn(fromZero)
        XCTAssertEqual(expected.count, 150)
        XCTAssertTrue(expected[10], "the first line is there from the start")
        XCTAssertEqual(try drawn(ordinary), expected)
        XCTAssertEqual(try drawn(broadcast), expected)
    }

    // MARK: Picture times

    /// Converts with the software encoder in place of the hardware one, everything else as planned.
    private func convertInSoftware(_ source: URL, container: OutputContainer = .mov, change: (inout ConvertRequest) -> Void = { _ in }, picture: (inout VideoEncode) -> Void = { _ in },
                                   copySound: Bool = false) throws -> URL {
        let info = try MediaProbe.probe(source)
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("made-\(UUID().uuidString.prefix(6)).\(container == .mov ? "mov" : "mp4")"), preset: .appleH264)
        request.container = container
        change(&request)
        var plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        for i in plan.tracks.indices {
            if case .encodeVideo(var encode) = plan.tracks[i].action {
                encode.encoder = "libx264"
                picture(&encode)
                plan.tracks[i].action = .encodeVideo(encode)
            }
            if copySound, plan.tracks[i].kind == .audio { plan.tracks[i].action = .copy }
        }
        return try MediaConverter(request: request, info: info, plan: plan).run().url
    }

    /// The times of a stream's packets in display order: seconds, and the ticks they are written in.
    private func times(_ url: URL, _ kind: StreamInfo.Kind = .video) throws -> (seconds: [Double], ticks: [Int64]) {
        let demuxer = try Demuxer(url: url)
        let index = try XCTUnwrap(demuxer.info.streams.first { $0.kind == kind }?.index)
        var ticks: [Int64] = []
        while case .packet(let packet) = demuxer.readPacket() { if packet.streamIndex == index { ticks.append(packet.pointer.pointee.pts) } }
        ticks.sort()
        return (ticks.map { FFmpeg.seconds($0, demuxer.timeBase(index)) ?? .nan }, ticks)
    }

    private func gaps(_ ticks: [Int64]) -> Set<Int64> { Set(zip(ticks.dropFirst(), ticks).map { $0 - $1 }) }

    /// 4 s at 23.976, 4 s at 29.97, then 23.976 again, in an MKV that states 23.976 (as a film with parts from television does).
    func testAFilmWhoseRateChangesStaysInStep() throws {
        let film = scratch.appendingPathComponent("mixed.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24000/1001", "-frames:v", "390", "-c:v", "ffv1", "-pix_fmt", "yuv420p", "-enc_time_base", "1:90000",
                       "-bsf:v", "setts=ts='if(lt(N\\,96)\\,N*1001/24000\\,if(lt(N\\,216)\\,4.004+(N-96)*1001/30000\\,8.008+(N-216)*1001/24000))/TB'", "-y", film.path])
        let source = try times(film).seconds, made = try times(convertInSoftware(film)).seconds
        XCTAssertEqual(source.count, 390)
        XCTAssertEqual(made.count, source.count)
        XCTAssertEqual(made.last ?? 0, source.last ?? -1, accuracy: 0.002, "the last picture is late against the sound")
        XCTAssertLessThan(zip(made, source).map { abs($0 - $1) }.max() ?? 9, 0.0011)
    }

    /// The same on the video chip, which works out decode times of its own.
    func testTheVideoChipKeepsTheTimesOfAFilmWhoseRateChanges() throws {
        let film = scratch.appendingPathComponent("short.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24000/1001", "-frames:v", "66", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-enc_time_base", "1:90000",
                       "-bsf:v", "setts=ts='if(lt(N\\,24)\\,N*1001/24000\\,if(lt(N\\,54)\\,1.001+(N-24)*1001/30000\\,2.002+(N-54)*1001/24000))/TB'", "-y", film.path])
        let info = try MediaProbe.probe(film)
        let request = ConvertRequest(source: film, destination: scratch.appendingPathComponent("chip.mov"), preset: .appleHEVC, container: .mov)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        let made = try times(MediaConverter(request: request, info: info, plan: plan).run().url).seconds, source = try times(film).seconds
        XCTAssertEqual(made.count, 66)
        XCTAssertEqual(made.count, source.count)
        XCTAssertLessThan(zip(made, source).map { abs($0 - $1) }.max() ?? 9, 0.0011)
    }

    /// An MKV keeps whole milliseconds (42, 41, 42 …). What is made from it is even all the same, also when the picture begins a little after the sound, and in a clip.
    func testAnOrdinaryFilmComesOutEven() throws {
        for (rate, picture) in [("24000/1001", 1001.0 / 24000), ("60000/1001", 1001.0 / 60000), ("25", 0.04)] {
            let film = scratch.appendingPathComponent("even.mkv"), late = scratch.appendingPathComponent("late.mkv")
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=\(rate)", "-frames:v", "200", "-c:v", "ffv1", "-pix_fmt", "yuv420p", "-y", film.path])
            let whole = try convertInSoftware(film), made = try times(whole)
            XCTAssertEqual(try MediaProbe.probe(whole).primaryVideo?.frameRate ?? 0, 1 / picture, accuracy: 0.001, "the rate the new file states")
            XCTAssertEqual(made.ticks.count, 200, rate)
            XCTAssertEqual(gaps(made.ticks).count, 1, "\(rate): the pictures are not even: \(gaps(made.ticks))")
            XCTAssertEqual(made.seconds.last ?? 0, 199 * picture, accuracy: 0.00001, rate)

            try X5.ffmpeg(["-itsoffset", "0.0213", "-i", film.path, "-f", "lavfi", "-i", "sine=d=2", "-map", "0:v", "-map", "1:a", "-c:v", "copy", "-c:a", "flac", "-y", late.path])
            let begun = try times(convertInSoftware(late))
            XCTAssertEqual(gaps(begun.ticks).count, 1, "\(rate), beginning after the sound: \(gaps(begun.ticks))")
            XCTAssertEqual(begun.seconds.first ?? 0, 0.021, accuracy: 0.0011, "\(rate): the picture keeps its distance to the sound")

            let part = try times(convertInSoftware(film, change: { $0.from = 1.2345; $0.to = 2.5 }))
            XCTAssertEqual(gaps(part.ticks).count, 1, "\(rate), a clip: \(gaps(part.ticks))")
        }
    }

    func testALimitedPictureRateStaysEven() throws {
        let film = scratch.appendingPathComponent("fast.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=60000/1001", "-frames:v", "120", "-c:v", "ffv1", "-pix_fmt", "yuv420p", "-y", film.path])
        let made = try times(convertInSoftware(film, change: { $0.maxFrameRate = 30 }))
        XCTAssertEqual(gaps(made.ticks).count, 1)
        XCTAssertEqual(made.seconds.count, 60, accuracy: 1)
    }

    // MARK: A broadcast's clock that starts over

    /// The clock of a transport stream starts again after 26.5 hours. Here it does 18.6 s into the recording, whose start then lies below zero.
    func testARecordingAcrossTheClocksTurnIsWholeAndInStep() throws {
        let recording = scratch.appendingPathComponent("turn.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=24", "-f", "lavfi", "-i", "sine=d=24", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p",
                       "-c:a", "ac3", "-output_ts_offset", "95423.7177", "-y", recording.path])
        XCTAssertLessThan(try Demuxer(url: recording).startOffsetSeconds, -10, "the test needs a start below zero")
        for copySound in [true, false] {
            // (Deinterlacing takes the pictures off the video chip, for the software encoder.)
            let made = try convertInSoftware(recording, picture: { $0.deinterlace = true }, copySound: copySound)
            let picture = try times(made).seconds, sound = try times(made, .audio).seconds
            XCTAssertEqual(picture.count, 600)
            XCTAssertEqual(picture.first ?? -99, 0, accuracy: 0.1, "sound copied: \(copySound)")
            XCTAssertEqual(sound.first ?? 99, picture.first ?? -99, accuracy: 0.1, "sound copied: \(copySound): picture and sound are apart")
            XCTAssertEqual(picture.last ?? 0, 23.96, accuracy: 0.1)
            XCTAssertEqual(sound.last ?? 0, 23.9, accuracy: 0.15)
        }
    }

    // MARK: The line on screen where a clip begins

    func testAClipKeepsTheLineThatIsOnScreenWhereItBegins() throws {
        let lines = scratch.appendingPathComponent("long.srt"), film = scratch.appendingPathComponent("long.mp4")
        try "1\n00:00:01,000 --> 00:00:06,000\nLONG\n\n2\n00:00:07,000 --> 00:00:09,500\nNEXT\n".write(to: lines, atomically: true, encoding: .utf8)
        try X5.ffmpeg(["-f", "lavfi", "-i", "color=gray:size=160x90:rate=25:duration=10", "-f", "lavfi", "-i", "sine=d=10", "-i", lines.path, "-map", "0", "-map", "1", "-map", "2", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25",
                       "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "mov_text", "-y", film.path])
        func clip(_ from: Double, _ to: Double) throws -> [SubtitleCue] {
            var request = ConvertRequest(source: film, destination: scratch.appendingPathComponent("clip-\(from).mp4"), preset: .keepQuality)
            request.from = from; request.to = to; request.isClip = true
            let info = try MediaProbe.probe(film)
            let made = try MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)).run().url
            let stream = try XCTUnwrap(MediaProbe.probe(made).subtitleStreams.first?.index)
            return try SubtitleFile.loadEmbedded(of: made, streamIndex: stream)
        }
        // The copy begins at the key picture at 4 s.
        let cues = try clip(4.5, 9)
        XCTAssertEqual(cues.map(\.text), ["LONG", "NEXT"])
        XCTAssertEqual(cues.first?.start ?? -1, 0, accuracy: 0.05)
        XCTAssertEqual(cues.first?.end ?? -1, 2, accuracy: 0.05, "it goes when it goes in the film")
        XCTAssertEqual(cues.last?.start ?? -1, 3, accuracy: 0.05)
        // The line begins before the clip and goes on past its end.
        let whole = try clip(2.5, 4.5)
        XCTAssertEqual(whole.map(\.text), ["LONG"])
        XCTAssertEqual(whole.first?.start ?? -1, 0, accuracy: 0.05)
        XCTAssertEqual(whole.first?.end ?? -1, 2.5, accuracy: 0.05)
        // No line where it begins.
        XCTAssertEqual(try clip(6.2, 9).map(\.text), ["NEXT"])
    }
}

private func XCTAssertEqual(_ a: Int, _ b: Int, accuracy: Int, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertLessThanOrEqual(abs(a - b), accuracy, "\(a) is not \(b)", file: file, line: line)
}

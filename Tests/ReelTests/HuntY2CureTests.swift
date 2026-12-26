import XCTest
@testable import Reel

/// Transport streams with programs made to measure (the checker's helper): the tables say what is wanted, when it is wanted.
enum HuntY2Mux {
    typealias Program = (number: Int, version: Int, streams: [(type: UInt8, pid: Int)])

    static func crc(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            c ^= UInt32(b) << 24
            for _ in 0..<8 { c = c & 0x8000_0000 != 0 ? (c << 1) ^ 0x04C1_1DB7 : c << 1 }
        }
        return c
    }

    static func section(pid: Int, counter: Int, _ body: [UInt8]) -> Data {
        // body: from table_id to before the CRC, the length bytes filled in here
        var s = body
        let length = s.count - 3 + 4
        s[1] = 0xB0 | UInt8(length >> 8)
        s[2] = UInt8(length & 0xFF)
        let c = crc(s)
        s += [UInt8(c >> 24), UInt8(c >> 16 & 0xFF), UInt8(c >> 8 & 0xFF), UInt8(c & 0xFF)]
        var p: [UInt8] = [0x47, 0x40 | UInt8(pid >> 8), UInt8(pid & 0xFF), 0x10 | UInt8(counter & 15), 0]
        p += s
        p += [UInt8](repeating: 0xFF, count: 188 - p.count)
        return Data(p)
    }

    static func tables(_ programs: [Program], counter: Int) -> Data {
        var pat: [UInt8] = [0, 0, 0, 0, 1, 0xC1, 0, 0]
        for p in programs.sorted(by: { $0.number < $1.number }) { let pmt = 0x1000 + p.number; pat += [UInt8(p.number >> 8), UInt8(p.number & 0xFF), 0xE0 | UInt8(pmt >> 8), UInt8(pmt & 0xFF)] }
        var out = section(pid: 0, counter: counter, pat)
        for p in programs {
            let pcr = p.streams[0].pid
            var pmt: [UInt8] = [2, 0, 0, UInt8(p.number >> 8), UInt8(p.number & 0xFF), 0xC1 | UInt8(p.version << 1), 0, 0, 0xE0 | UInt8(pcr >> 8), UInt8(pcr & 0xFF), 0xF0, 0]
            for s in p.streams { pmt += [s.type, 0xE0 | UInt8(s.pid >> 8), UInt8(s.pid & 0xFF), 0xF0, 0] }
            out += section(pid: 0x1000 + p.number, counter: counter, pmt)
        }
        return out
    }

    /// One program's packets: picture on `pid`, sound on `pid + 1`.
    static func source(_ dir: URL, size: String, tone: Int, pid: Int, offset: Double = 0, seconds: Int = 12, extra: [String] = []) throws -> [Data] {
        let url = dir.appendingPathComponent("src-\(pid)-\(tone).ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=25:duration=\(seconds)", "-f", "lavfi", "-i", "sine=f=\(tone):d=\(seconds)"] + HuntY2Media.encode + extra
                      + ["-c:a", "aac", "-mpegts_start_pid", "\(pid)", "-output_ts_offset", "\(offset)", "-muxdelay", "0", "-f", "mpegts", "-y", url.path])
        let data = try Data(contentsOf: url)
        var out: [Data] = []
        for at in stride(from: 0, to: data.count - 187, by: 188) {
            let p = data.subdata(in: at..<(at + 188))
            let id = Int(p[1] & 0x1F) << 8 | Int(p[2])
            if id == pid || id == pid + 1 { out.append(p) }
        }
        return out
    }

    static func mux(_ sources: [[Data]], from: Double = 0, to: Double = 1, programs: (Double) -> [Program], keep: (Double, Int) -> Bool = { _, _ in true }) -> Data {
        var all: [(Double, Data)] = []
        for s in sources { for (i, p) in s.enumerated() { all.append((Double(i) / Double(s.count), p)) } }
        all.sort { $0.0 < $1.0 }
        var out = Data()
        var n = 0
        for (f, p) in all where f >= from && f < to {
            if n % 40 == 0 { out += tables(programs(f), counter: n / 40) }
            n += 1
            let id = Int(p[1] & 0x1F) << 8 | Int(p[2])
            if keep(f, id) { out += p }
        }
        return out
    }
    static func av(_ pid: Int) -> [(type: UInt8, pid: Int)] { [(0x1B, pid), (0x0F, pid + 1)] }
}


/// The cures of the check of this lane: each of these lost something the version before still had.
final class HuntY2CureTests: XCTestCase {
    private var scratch: URL!
    private var folder: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("y2cure")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    private func served(_ dir: URL) throws -> StubServer {
        let server = try StubServer()
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            server.serve("/hls/\(name)", data: try Data(contentsOf: dir.appendingPathComponent(name)))
        }
        return server
    }

    /// `data` as a live feed without a length, sent once; the connection number `next` gets `again`, every other one nothing. (FFmpeg asks once
    /// more by itself when a connection ends: with `next` 3 that one fails, and the recorder opens the address anew.)
    private func feed(_ data: Data, again: Data? = nil, next: Int = 2, hold: Bool = false) throws -> StubServer {
        let server = try StubServer()
        let count = HuntY2Counter()
        server.route("/live.ts") { _, c in
            let n = count.next()
            guard let body = n == 1 ? data : (n == next ? again : nil) else { c.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); c.close(); return }
            c.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n")
            c.send(body)
            if hold, n == 1 { Thread.sleep(forTimeInterval: 8) }
            c.close()
        }
        return server
    }

    private func record(_ source: URL, shown: ShownProgram? = nil, _ setup: (LiveRecorder) -> Void = { _ in }) throws -> LiveRecorder.Summary {
        let recorder = LiveRecorder(source: source, folder: folder, baseName: "rec-\(UUID().uuidString.prefix(6))")
        recorder.shownProgram = shown
        setup(recorder)
        recorder.start()
        return try XCTUnwrap(recorder.waitUntilFinished(timeout: 120) ?? recorder.stop(timeout: 30), "hang").get()
    }

    /// The widths the pictures of a file really have, in order, each run once (a header may say something else than the pictures).
    private func widths(_ file: URL) throws -> [Int] {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        p.arguments = ["-v", "error", "-threads", "1", "-select_streams", "v", "-show_entries", "frame=width", "-of", "default=nw=1:nk=1", file.path]
        p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var runs: [Int] = []
        for width in String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap({ Int($0) }) where width != runs.last { runs.append(width) }
        return runs
    }

    private func convert(_ source: URL, program: ShownProgram? = nil, from: Double? = nil, to: Double? = nil) throws -> (info: MediaInfo, url: URL) {
        var request = ConvertRequest(source: source, destination: folder.appendingPathComponent("\(UUID().uuidString.prefix(6)).mkv"), preset: .keepQuality)
        request.container = .matroska
        request.program = program
        request.from = from
        request.to = to
        let info = try MediaProbe.forConverting(source)
        let plan = ConvertPlanner.plan(info: info, request: request)
        XCTAssertNil(plan.blocker)
        let result = try MediaConverter(request: request, info: info, plan: plan, interrupt: IOInterruptToken()).run()
        XCTAssertEqual(ConvertVerify.verify(plan: plan, source: info, request: request, output: result.url, measuredSeconds: result.mediaSeconds).filter { !$0.passed }.map { "\($0.name): \($0.detail)" }, [])
        return (try MediaProbe.forConverting(result.url), result.url)
    }

    // MARK: Extract Audio from a list

    @MainActor
    private func extract(_ url: URL, language: String?) async throws -> MediaInfo {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        defer { model.shutdown() }
        model.open(url, autoplay: false)
        var end = Date().addingTimeInterval(60)
        while model.status != .ready, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.status, .ready)
        if let language {
            let track = try XCTUnwrap(model.audioTracks.first { $0.title.hasPrefix(language == "fr" ? "French" : "English") })
            model.selectAudioTrack(track.id)
            end = Date().addingTimeInterval(30)
            while model.selectedAudioTrackID != track.id, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        }
        let sheet = ConvertSheetModel(mode: .extractAudio, source: url, context: model.convertContext(mode: .extractAudio), defaults: ExportPreferences(defaults: MemoryDefaults()))
        await sheet.probe()
        let plan = try XCTUnwrap(sheet.currentPlan)
        XCTAssertNil(plan.blocker)
        XCTAssertEqual(sheet.audioSelection.count, 1)
        XCTAssertTrue(sheet.audioSelection.isSubset(of: Set(sheet.info?.audioStreams.map(\.index) ?? [])), "the ticked sound is one of those offered")
        if let language { XCTAssertEqual(sheet.info?.audioStreams.filter { sheet.audioSelection.contains($0.index) }.map { LanguageCodes.normalize($0.language) }, [language]) }
        let info = try XCTUnwrap(sheet.info)
        let request = sheet.request(destination: folder.appendingPathComponent("\(UUID().uuidString.prefix(6)).\(plan.container.fileExtension)"))
        return try await Task.detached {
            let result = try MediaConverter(request: request, info: info, plan: plan, interrupt: IOInterruptToken()).run()
            return try MediaProbe.forConverting(result.url)
        }.value
    }

    @MainActor
    func testSoundIsExtractedFromAListWithTwoQualities() async throws {
        let dir = scratch.appendingPathComponent("hls")
        try HuntY2Media.twoQualities(in: dir)
        let server = try served(dir)
        defer { server.stop() }
        let saved = try await extract(server.base("/hls/master.m3u8"), language: nil)
        XCTAssertEqual(saved.audioStreams.count, 1)
        XCTAssertEqual(saved.duration, 8, accuracy: 0.6)
    }

    @MainActor
    func testTheChosenLanguageIsExtractedWhenEachQualityHasItsOwnSound() async throws {
        let dir = scratch.appendingPathComponent("hls")
        try HuntY2Media.renditions(in: dir, shared: false)
        let server = try served(dir)
        defer { server.stop() }
        let saved = try await extract(server.base("/hls/master.m3u8"), language: "fr")
        XCTAssertEqual(saved.audioStreams.count, 1)
        XCTAssertEqual(saved.duration, 8, accuracy: 0.6)
    }

    // MARK: The sound as an entry of its own

    func testSoundThatIsAnEntryOfItsOwnGoesWithThePicture() throws {
        let dir = scratch.appendingPathComponent("hls")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=8", "-f", "lavfi", "-i", "sine=f=600:d=8", "-map", "0:v", "-map", "0:v", "-map", "1:a",
                       "-s:v:0", "640x360", "-s:v:1", "320x180", "-b:v:0", "900k", "-b:v:1", "200k", "-b:a", "96k"] + HuntY2Media.encode
                      + ["-c:a", "aac", "-f", "hls", "-hls_time", "2", "-hls_list_size", "0", "-hls_playlist_type", "vod", "-var_stream_map", "v:0 v:1 a:0", "-master_pl_name", "master.m3u8",
                         "-hls_segment_filename", dir.appendingPathComponent("s%v-%d.ts").path, "-y", dir.appendingPathComponent("v%v.m3u8").path])
        let master = dir.appendingPathComponent("master.m3u8")
        let recorded = try MediaProbe.forConverting(try record(master).url)
        XCTAssertEqual(recorded.videoStreams.map(\.width), [640])
        XCTAssertEqual(recorded.audioStreams.count, 1)
        let converted = try convert(master).info
        XCTAssertEqual(converted.videoStreams.map(\.width), [640])
        XCTAssertEqual(converted.audioStreams.count, 1)
    }

    // MARK: A quality whose list cannot be read

    func testAQualityThatCannotBeReadGivesWayToTheOneThatCan() throws {
        let dir = scratch.appendingPathComponent("hls")
        try HuntY2Media.twoQualities(in: dir)
        let server = try served(dir)
        defer { server.stop() }
        server.route("/hls/high.m3u8") { _, c in c.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); c.close() }
        let shown = ShownProgram(bandwidth: 900_000, width: 640, height: 360)
        let recorded = try MediaProbe.forConverting(try record(server.base("/hls/master.m3u8"), shown: shown).url)
        XCTAssertEqual(recorded.videoStreams.map(\.width), [320])
        XCTAssertEqual(recorded.audioStreams.count, 1)
        XCTAssertEqual(try convert(server.base("/hls/master.m3u8"), program: shown).info.videoStreams.map(\.width), [320])
    }

    // MARK: Keep the Last 30 Seconds

    @MainActor
    func testKeepingTheLastSecondsKeepsTheQualityTheWindowShows() async throws {
        let dir = scratch.appendingPathComponent("hls")
        try HuntY2Media.twoQualities(in: dir)
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasSuffix(".m3u8") {
            let url = dir.appendingPathComponent(name)
            try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "#EXT-X-ENDLIST\n", with: "").replacingOccurrences(of: "#EXT-X-PLAYLIST-TYPE:VOD\n", with: "")
                .write(to: url, atomically: true, encoding: .utf8)
        }
        let server = try served(dir)
        defer { server.stop() }
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        defer { model.shutdown() }
        model.open(server.base("/hls/master.m3u8"), autoplay: false)
        let end = Date().addingTimeInterval(60)
        while model.status != .ready, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        model.selectVideoVariant(try XCTUnwrap(model.videoVariants.first).index)
        let recordings = BackgroundRecordings()
        let export = ExportPreferences(defaults: MemoryDefaults())
        export.chooseRecordingFolder(folder)
        recordings.preferences = export
        recordings.tell = { _, _ in }
        let why = await recordings.keepLastSeconds(of: model)
        XCTAssertNil(why)
        XCTAssertEqual(recordings.entries.first?.recorder.shownProgram?.width, 320)
        recordings.stopAllForQuit(timeout: 30)
    }

    // MARK: A broadcast that changes while it is recorded

    private func twoSources(seconds: Int = 12) throws -> ([Data], [Data]) {
        (try HuntY2Mux.source(scratch, size: "320x180", tone: 300, pid: 0x100, seconds: seconds),
         try HuntY2Mux.source(scratch, size: "640x360", tone: 600, pid: 0x200, seconds: seconds))
    }

    func testAProgramThatGoesOverToAnotherOnesStreamsIsRecordedOn() throws {
        let (a, b) = try twoSources(seconds: 40)
        // At half time program 1 names the streams program 2 has had all along, and its own stop.
        let data = HuntY2Mux.mux([a, b], programs: { f in [(1, f < 0.5 ? 0 : 1, f < 0.5 ? HuntY2Mux.av(0x100) : HuntY2Mux.av(0x200)), (2, 0, HuntY2Mux.av(0x200))] },
                                 keep: { f, id in f < 0.5 || id >= 0x200 })
        let server = try feed(data)
        defer { server.stop() }
        let summary = try record(server.base("/live.ts"), shown: ShownProgram(program: 1)) { $0.endRetrySeconds = 3 }
        let seconds = try summary.parts.reduce(0) { $0 + (try MediaProbe.forConverting($1).duration) }
        XCTAssertEqual(seconds, 40, accuracy: 3, "the second half is in it")
        XCTAssertEqual(try summary.parts.flatMap(widths).last, 640)
    }

    private func otherProgramFirstAfter(readError: Bool) throws {
        let (a, b) = try twoSources()
        let first = HuntY2Mux.mux([a, b], from: 0, to: 0.5, programs: { _ in [(1, 0, HuntY2Mux.av(0x100)), (2, 0, HuntY2Mux.av(0x200))] })
        let second = HuntY2Mux.mux([a, b], from: 0.5, to: 1, programs: { _ in [(2, 0, HuntY2Mux.av(0x200)), (1, 0, HuntY2Mux.av(0x100))] })
        let server = try feed(first, again: second, next: readError ? 2 : 3, hold: readError)
        defer { server.stop() }
        let summary = try record(server.base("/live.ts"), shown: ShownProgram(program: 1)) {
            $0.endRetrySeconds = 4
            if readError { $0.simulatedReadFailuresAfter = [250] }
        }
        XCTAssertEqual(summary.reconnects, 1)
        XCTAssertEqual(summary.parts.count, 1)
        XCTAssertEqual(try summary.parts.flatMap(widths), [320], "program 1 all the way")
        let info = try MediaProbe.forConverting(summary.url)
        XCTAssertEqual(info.audioStreams.count, 1)
        XCTAssertGreaterThan(info.duration, readError ? 7 : 10)
    }

    func testAfterANewConnectionThatNamesTheOtherProgramFirstTheSameOneIsRecorded() throws { try otherProgramFirstAfter(readError: false) }
    func testAfterAReadErrorThatNamesTheOtherProgramFirstTheSameOneIsRecorded() throws { try otherProgramFirstAfter(readError: true) }

    // MARK: A second program with a clock of its own

    private func checkSecondProgram(_ file: URL) throws {
        let shown = ShownProgram(program: 2)
        let whole = try convert(file, program: shown).info
        XCTAssertEqual(whole.videoStreams.map(\.width), [640])
        XCTAssertEqual(whole.duration, 12, accuracy: 0.6)
        let clip = try convert(file, program: shown, from: 2, to: 8).info
        XCTAssertEqual(clip.duration, 6, accuracy: 1.5)
    }

    func testTheSecondProgramWithAClockOfItsOwnIsConvertedAndCut() throws {
        let file = scratch.appendingPathComponent("two.ts")
        // How this file is interleaved varies from one making to the next, and more than half (35 of 60) hide the second picture's size from FFmpeg's
        // first look (an older limit, and not what is tested here): made again until it shows. Ten tries were not enough in one run of 1.1.0.
        var shows = false
        for _ in 0..<80 where !shows {
            try HuntY2Media.twoPrograms(at: file)
            shows = try MediaProbe.forConverting(file).videoStreams.allSatisfy { $0.width > 0 }
        }
        XCTAssertTrue(shows, "no usable file in 80 tries")
        try checkSecondProgram(file)
    }

    func testTheSecondProgramSentAlongsideTheFirstOnAClockOfItsOwnIsConvertedAndCut() throws {
        let a = try HuntY2Mux.source(scratch, size: "320x180", tone: 300, pid: 0x100), b = try HuntY2Mux.source(scratch, size: "640x360", tone: 600, pid: 0x200, offset: 5000)
        let file = scratch.appendingPathComponent("side.ts")
        try HuntY2Mux.mux([a, b], programs: { _ in [(1, 0, HuntY2Mux.av(0x100)), (2, 0, HuntY2Mux.av(0x200))] }).write(to: file)
        try checkSecondProgram(file)
    }

    // MARK: Captions and interlacing of the picture that is kept

    func testCaptionsAreLookedForInTheProgramThatIsConverted() throws {
        let cut = scratch.appendingPathComponent("cap.ts")
        try X5.ffmpeg(["-i", X5.fixture("cc-h264.ts").path, "-map", "0:v:0", "-c", "copy", "-mpegts_start_pid", "256", "-f", "mpegts", "-y", cut.path])
        let data = try Data(contentsOf: cut)
        var cc: [Data] = []
        for at in stride(from: 0, to: data.count - 187, by: 188) { let p = data.subdata(in: at..<(at + 188)); if Int(p[1] & 0x1F) << 8 | Int(p[2]) == 0x100 { cc.append(p) } }
        let b = try HuntY2Mux.source(scratch, size: "640x360", tone: 600, pid: 0x200)
        for captionsIn in [1, 2] {
            let file = scratch.appendingPathComponent("cc\(captionsIn).ts")
            let with: [(type: UInt8, pid: Int)] = [(0x1B, 0x100)]
            try HuntY2Mux.mux([cc, b], programs: { _ in captionsIn == 1 ? [(1, 0, with), (2, 0, HuntY2Mux.av(0x200))] : [(1, 0, HuntY2Mux.av(0x200)), (2, 0, with)] }).write(to: file)
            for number in [1, 2] {
                var request = ConvertRequest(source: file, destination: folder.appendingPathComponent("cc\(captionsIn)-\(number).mkv"), preset: .keepQuality)
                request.container = .matroska
                request.program = ShownProgram(program: number)
                let info = try MediaProbe.forConverting(file)
                let plan = ConvertPlanner.plan(info: info, request: request)
                let result = try MediaConverter(request: request, info: info, plan: plan, interrupt: IOInterruptToken()).run()
                let check = ConvertCaptions.finish(info: info, convertPlan: plan, request: request, output: result.url).check
                if number == captionsIn {
                    XCTAssertEqual(check?.passed, true, "captions in program \(captionsIn), converted: \(check?.detail ?? "no check")")
                } else {
                    XCTAssertNil(check, "captions in program \(captionsIn), program \(number) converted: \(check?.detail ?? "")")
                }
            }
        }
    }

    @MainActor
    func testAutomaticDeinterlacingJudgesTheProgramThatIsConverted() async throws {
        let a = try HuntY2Mux.source(scratch, size: "320x180", tone: 300, pid: 0x100)
        let b = try HuntY2Mux.source(scratch, size: "640x360", tone: 600, pid: 0x200, extra: ["-vf", "tinterlace=interleave_top,setfield=tff", "-flags", "+ildct+ilme", "-x264opts", "tff=1"])
        let file = scratch.appendingPathComponent("inter.ts")
        try HuntY2Mux.mux([a, b], programs: { _ in [(1, 0, HuntY2Mux.av(0x100)), (2, 0, HuntY2Mux.av(0x200))] }).write(to: file)
        for number in [2, 1] {
            var context = ConvertSheetModel.Context()
            context.program = ShownProgram(program: number)
            let sheet = ConvertSheetModel(mode: .convert, source: file, context: context, defaults: ExportPreferences(defaults: MemoryDefaults()))
            await sheet.probe()
            let flags = sheet.currentPlan?.tracks.compactMap { t -> Bool? in if case .encodeVideo(let e) = t.action { return e.deinterlace } else { return nil } }
            XCTAssertEqual(flags, [number == 2], "program \(number)")
        }
    }
}

private final class HuntY2Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}

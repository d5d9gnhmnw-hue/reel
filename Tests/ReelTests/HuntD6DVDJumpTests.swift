import AppKit
import CFFmpeg
import XCTest
@testable import Reel

/// Jumps in a DVD title. Title 2 of the generated menu disc holds its last picture for two seconds, and it is so short that Reel has read all of it before
/// the first picture shows: libdvdnav then refuses every jump ("Cannot seek in a still frame"), and starting the title again gave the held picture, not the title.
final class HuntD6DVDJumpTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var scratch: URL!

    override func setUpWithError() throws {
        DiscGuard.helperExecutable = nil
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("reel-d6-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func fixture(_ name: String) throws -> URL {
        let url = Self.root.appendingPathComponent("Fixtures/disc/\(name)")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "the disc fixture \(name) is missing (tools/make-disc-fixtures.py)")
        return url
    }

    /// A copy of the menu disc whose titles are written differently: `change` gets the title set's table and where the program chain of `title` begins in it.
    private func menuDisc(title: Int, _ change: (inout [UInt8], Int) -> Void) throws -> URL {
        let copy = scratch.appendingPathComponent("disc-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: try fixture("dvd-menu"), to: copy)
        for name in ["VTS_01_0.IFO", "VTS_01_0.BUP"] {
            let url = copy.appendingPathComponent("VIDEO_TS/\(name)")
            guard var bytes = try? [UInt8](Data(contentsOf: url)) else { continue }
            func long(_ at: Int) -> Int { bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
            let table = long(0xCC) * 2048
            change(&bytes, table + long(table + 8 + 8 * (title - 1) + 4))
            try Data(bytes).write(to: url)
        }
        return copy
    }

    private func until(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        return condition()
    }

    // MARK: - One disc, read as the player reads it

    private final class Reader {
        let demuxer: Demuxer
        let video: Int
        var length: Double { demuxer.info.duration }

        init(_ url: URL, title: Int) throws {
            demuxer = try Demuxer(url: DiscSelection.url(url, choosing: title))
            video = try XCTUnwrap(demuxer.info.primaryVideo).index
            demuxer.setActiveStreams([video])
        }

        /// The next picture's time; nil when there is none within `seconds` (the read is then broken off, as the player does when it leaves a run).
        func picture(within seconds: Double = 0.7) -> Double? {
            let stop = Stop(demuxer.interrupt)
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { stop.fire() }
            defer { stop.disarm() }
            let base = demuxer.timeBase(video)
            while true {
                guard case .packet(let p) = demuxer.readPacket() else { return nil }
                guard p.streamIndex == video, p.pts != REEL_AV_NOPTS_VALUE else { continue }
                return Double(p.pts) * Double(base.num) / Double(base.den)
            }
        }

        /// Reads on for as long as pictures come; the latest time.
        func readOut() -> Double {
            var last = -Double.infinity
            while let t = picture(within: 0.3) { last = max(last, t) }
            return last
        }
    }

    private enum State: CaseIterable {
        case justOpened, justJumped, allRead, brokenOff, startedAgain
    }

    /// Brings a disc into the state a jump can meet.
    private func reader(_ url: URL, title: Int, _ state: State) throws -> Reader {
        let r = try Reader(url, title: title)
        switch state {
        case .justOpened: break
        case .justJumped: try? r.demuxer.seek(to: r.length / 2)
        case .allRead: _ = r.readOut()
        case .brokenOff:
            _ = r.picture()
            r.demuxer.interrupt.cancel()
            _ = r.demuxer.readPacket()
            _ = r.demuxer.readPacket()
            r.demuxer.interrupt.reset()
        case .startedAgain: try? r.demuxer.rewind()
        }
        return r
    }

    /// Every jump in every title: it is made, the first picture lies at the place or shortly before it, and the pictures go on to the place.
    private func check(_ url: URL, title: Int, before: Double, lateAtTheStartAfterAJump: Double = 0, file: StaticString = #filePath, line: UInt = #line) throws {
        let name = "\(url.lastPathComponent) title \(title)"
        for state in State.allCases {
            let r = try reader(url, title: title, state)
            let length = r.length
            var places = [0, -5, length / 2, length - 0.4, length - 0.05, length, length + 100]
            places += r.demuxer.info.chapters.map(\.start)
            for place in places {
                let what = "\(name), \(state), to \(String(format: "%.2f", place)) of \(String(format: "%.2f", length))"
                XCTAssertNoThrow(try r.demuxer.seek(to: place), what, file: file, line: line)
                let wanted = min(max(0, place), length)
                guard let first = r.picture() else { XCTFail("no picture: \(what)", file: file, line: line); continue }
                let late = state == .justJumped && wanted == 0 ? lateAtTheStartAfterAJump : 0
                XCTAssertLessThanOrEqual(first, wanted + 0.11 + late, "too late: \(what)", file: file, line: line)     // the first packet is a key picture, up to three pictures after one shown before it
                XCTAssertGreaterThan(first, wanted - before, "too early: \(what)", file: file, line: line)
                var last = first
                // (The last picture lies up to half a second before the length these discs give.)
                for _ in 0..<200 where last < wanted - 0.5 { guard let t = r.picture() else { break }; last = max(last, t) }
                XCTAssertGreaterThanOrEqual(last, wanted - 0.5, "does not reach the place: \(what)", file: file, line: line)
                // The next jump meets the same state, not one that this jump has cleared.
                switch state {
                case .allRead: _ = r.readOut()
                case .justJumped: try? r.demuxer.seek(to: length / 3)
                case .startedAgain: try? r.demuxer.rewind()
                case .justOpened, .brokenOff: break
                }
            }
        }
    }

    func testEveryJumpLandsInATitleThatHoldsItsLastPicture() throws {
        for name in ["dvd-menu", "dvd-menu.iso", "dvd-menu-end"] { try check(try fixture(name), title: 2, before: 1) }
    }

    func testEveryJumpLandsInTheOtherTitles() throws {
        for name in ["dvd-menu", "dvd-menu.iso", "dvd-menu-end", "dvd-basic", "dvd-basic.iso", "dvd-late-sub"] { try check(try fixture(name), title: 1, before: 1.6) }
    }

    /// The same question for a Blu-ray, which another library reads.
    func testEveryJumpLandsOnABluray() throws {
        for name in ["bluray-basic", "bluray-basic.iso"] { try check(try fixture(name), title: 1, before: 2.5) }
    }

    /// A picture that is held in the middle of a title until someone goes on (a gallery): no jump could be made from it.
    func testAJumpFromAPictureHeldInTheMiddle() throws {
        let url = try menuDisc(title: 1) { bytes, chain in
            let cell = chain + (Int(bytes[chain + 0xE8]) << 8 | Int(bytes[chain + 0xE9]))
            XCTAssertEqual(bytes[cell + 2], 0, "nothing is held so far")
            bytes[cell + 2] = 255
        }
        let r = try Reader(url, title: 1)
        XCTAssertEqual(r.readOut(), 3, accuracy: 0.2, "the picture is held")
        for (place, end) in [(0, 3.0), (1.5, 3), (4.5, 6), (2.0, 3)] {
            XCTAssertNoThrow(try r.demuxer.seek(to: place))
            XCTAssertEqual(try XCTUnwrap(r.picture(), "no picture at \(place)"), place, accuracy: 0.8)
            XCTAssertEqual(r.readOut(), end, accuracy: 0.2, "from \(place)")
            XCTAssertEqual((r.demuxer.disc as? DVDStream)?.menuState.still, end == 3, "from \(place)")
        }
    }

    /// The disc with two angles written into its table of titles.
    private func twoAngles() throws -> URL {
        let copy = scratch.appendingPathComponent("two-angles")
        try FileManager.default.copyItem(at: try fixture("dvd-basic"), to: copy)
        for name in ["VIDEO_TS.IFO", "VIDEO_TS.BUP"] {
            let url = copy.appendingPathComponent("VIDEO_TS/\(name)")
            guard var bytes = try? [UInt8](Data(contentsOf: url)) else { continue }
            let table = bytes[0xC4..<0xC8].reduce(0) { $0 << 8 | Int($1) } * 2048
            XCTAssertEqual(bytes[table + 9], 1, "one angle so far")
            bytes[table + 9] = 2
            try Data(bytes).write(to: url)
        }
        return copy
    }

    /// A title with more than one angle that is over: the first jump after that ended the app (libdvdnav read from a file it had not opened yet), and the
    /// angle was forgotten.
    func testAJumpAfterTheEndOfATitleWithTwoAngles() throws {
        let r = try Reader(try twoAngles(), title: 1)
        let disc = try XCTUnwrap(r.demuxer.disc)
        XCTAssertNotNil(r.picture())
        XCTAssertTrue(disc.setAngle(2))
        for round in 1...3 {
            XCTAssertEqual(r.readOut(), 12, accuracy: 0.3, "round \(round)")
            if round == 2 { XCTAssertNoThrow(try r.demuxer.rewind()) } else { XCTAssertNoThrow(try r.demuxer.seek(to: 7), "round \(round)") }
            XCTAssertEqual(try XCTUnwrap(r.picture(), "round \(round)"), round == 2 ? 0 : 7, accuracy: 1, "round \(round)")
            XCTAssertEqual(disc.angles().current, 2, "round \(round)")
            XCTAssertEqual(disc.angles().total, 2)
        }
    }

    /// (libdvdnav leaves out the first pictures after a jump in such a title. Known and left: a jump to the start right behind another one still loses 0.4 s.)
    func testEveryJumpLandsInATitleWithTwoAngles() throws { try check(try twoAngles(), title: 1, before: 2.6, lateAtTheStartAfterAJump: 0.35) }

    /// A jump back while the last sectors of a title have been read and the disc has not yet said where it goes from there: it had gone already, so the jump
    /// was made in the menu, or the title was over at the first read after it.
    func testAJumpBackFromTheVeryLastSectors() throws {
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 32_768)
        defer { buffer.deallocate() }
        for name in ["dvd-menu", "dvd-menu.iso", "dvd-menu-end", "dvd-basic", "dvd-basic.iso", "dvd-late-sub"] {
            let source = try XCTUnwrap(DiscDetector.detect(try fixture(name)))
            func read(_ stream: DVDStream) -> Int { stream.read(into: buffer, capacity: 32_768, interrupt: IOInterruptToken()) }
            let whole = try DVDStream(source: source, mode: .title(1))
            var reads = 0, bytes = 0
            while case let n = read(whole), n > 0 { reads += 1; bytes += n }
            whole.close()
            XCTAssertGreaterThan(reads, 10)
            for left in 0..<4 {
                let stream = try DVDStream(source: source, mode: .title(1))
                defer { stream.close() }
                for _ in 0..<reads - left { XCTAssertGreaterThan(read(stream), 0) }
                XCTAssertTrue(stream.seek(toSeconds: 1), "\(name), \(left) reads before the end")
                var again = 0
                while case let n = read(stream), n > 0 { again += n }
                XCTAssertGreaterThan(again, bytes / 2, "\(name), \(left) reads before the end: the title goes on from the place")
            }
        }
    }

    /// Jumping back from the held picture and playing on: it is held again, for as long as the disc says.
    func testTheLastPictureIsHeldAgainAfterAJump() throws {
        let r = try Reader(try fixture("dvd-menu"), title: 2)
        let disc = try XCTUnwrap(r.demuxer.disc as? DVDStream)
        XCTAssertEqual(r.readOut(), 3, accuracy: 0.2)
        for round in 1...3 {
            XCTAssertNoThrow(try r.demuxer.seek(to: 1), "round \(round)")
            XCTAssertNotNil(r.picture(), "round \(round)")
            XCTAssertFalse(disc.menuState.still, "round \(round)")
            XCTAssertEqual(r.readOut(), 3, accuracy: 0.2, "round \(round)")
            XCTAssertTrue(disc.menuState.still, "round \(round)")
        }
        // ... and then the title is over; it does not begin again by itself.
        XCTAssertNoThrow(try r.demuxer.seek(to: 1))
        let base = r.demuxer.timeBase(r.video), began = Date()
        var last = -Double.infinity, isOver = false
        while !isOver, Date().timeIntervalSince(began) < 5 {
            switch r.demuxer.readPacket() {
            case .packet(let p) where p.pts != REEL_AV_NOPTS_VALUE:
                let t = Double(p.pts) * Double(base.num) / Double(base.den)
                XCTAssertGreaterThan(t, last - 0.2, "begins again")
                last = max(last, t)
            case .packet: break
            case .endOfStream: isOver = true
            case .failure(let code): return XCTFail("\(code)")
            }
        }
        XCTAssertTrue(isOver)
        XCTAssertEqual(last, 3, accuracy: 0.2)
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 1.8, "held for two seconds")
        XCTAssertNoThrow(try r.demuxer.seek(to: 1))
        XCTAssertEqual(try XCTUnwrap(r.picture()), 1, accuracy: 0.8)
    }

    /// A title that says it is longer than its pictures are: a jump into what is missing shows its last pictures, also twice in a row.
    func testATitleThatIsShorterThanItSays() throws {
        let url = try menuDisc(title: 2) { bytes, chain in
            XCTAssertEqual(bytes[chain + 6], 3, "three seconds")
            bytes[chain + 6] = 6
        }
        for state in State.allCases {
            let r = try reader(url, title: 2, state)
            XCTAssertEqual(r.length, 6.1, accuracy: 0.1)
            for place in [5.9, 4.0, 1.0, 5.9] {
                XCTAssertNoThrow(try r.demuxer.seek(to: place), "\(state) \(place)")
                let once = try XCTUnwrap(r.picture(), "\(state) \(place)")
                if place > 5 { XCTAssertGreaterThan(once, 2, "\(state) \(place): the last pictures, not the whole title again") }
                XCTAssertNoThrow(try r.demuxer.seek(to: place), "\(state) \(place) again")
                let first = try XCTUnwrap(r.picture(), "\(state) \(place) again")
                XCTAssertLessThanOrEqual(first, min(place, 3.1), "\(state) \(place)")
                XCTAssertEqual(r.readOut(), 3, accuracy: 0.2, "\(state) \(place)")
            }
        }
    }

    /// A menu holds its picture too, and there everything stays as it was: a jump is refused, and the menu goes on with its buttons.
    func testAMenuStaysWhereItIs() throws {
        for which in [DVDStream.StartMode.Menu.root, .title] {
            let stream = try DVDStream(source: try XCTUnwrap(DiscDetector.detect(try fixture("dvd-menu"))), mode: .menu(which))
            defer { stream.close() }
            stream.openingFinished()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            defer { buffer.deallocate() }
            for _ in 0..<60 where !stream.menuState.still { _ = stream.read(into: buffer, capacity: 65_536, interrupt: IOInterruptToken()) }
            let held = stream.menuState
            XCTAssertTrue(held.still && held.inMenu && !held.buttons.isEmpty, "\(which)")
            for place in [0.0, 1, 50] { XCTAssertFalse(stream.seek(toSeconds: place), "\(which) \(place)") }
            for _ in 0..<5 { XCTAssertGreaterThan(stream.read(into: buffer, capacity: 65_536, interrupt: IOInterruptToken()), 0, "\(which)") }
            XCTAssertEqual(stream.menuState, held, "\(which)")
            XCTAssertNil(stream.departure, "\(which)")
        }
    }

    // MARK: - In the window

    @MainActor
    private func pictures(_ model: PlayerModel) -> Int { (model.engine as? HybridEngine)?.diagnostics.videoFrames ?? 0 }

    /// The steps that ended with "This file has no picture or sound that can be played. It may be cut short or damaged." on a good disc.
    @MainActor
    func testJumpsInTheSecondTitleShowItsPictures() throws {
        for pause in [0.05, 0.3, 1.0, 3.0] {
            let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            let controller = PlayerWindowController(model: model)
            defer { model.shutdown(); controller.window?.close() }
            model.open(try fixture("dvd-menu.iso"))
            XCTAssertTrue(until(10) { model.status == .ready && model.discTitles.count > 1 && model.duration > 0 })
            XCTAssertTrue(until(5) { self.pictures(model) > 0 })
            model.play()
            model.stepDiscTitle(by: 1)
            XCTAssertTrue(until(5) { model.discTitleNumber == 2 && model.status == .ready })
            _ = until(pause) { false }
            func jump(_ what: String, to place: Double, _ make: () -> Void) {
                make()
                _ = until(0.15) { false }
                XCTAssertTrue(until(1.5) { self.pictures(model) > 0 }, "\(what) after \(pause) s: no picture")
                XCTAssertEqual(model.currentTime, place, accuracy: model.isPlaying ? 1.2 : 0.1, "\(what) after \(pause) s")
                if case .failed(let message) = model.status { XCTFail("\(what) after \(pause) s: \(message)") }
            }
            jump("near the end", to: 3.05) { model.seek(to: 3.09) }
            model.pause()
            jump("the middle", to: 1.5) { model.seek(to: 1.5) }
            jump("a frame back", to: 1.47) { model.stepFrame(forward: false) }
            jump("near the end, paused", to: 3.05) { model.seek(to: 3.09) }
            jump("before the start", to: 0) { model.seek(to: -4.82) }
            jump("back", to: 0) { model.skipBackward() }
            model.play()
            XCTAssertTrue(until(3) { model.currentTime > 0.5 }, "plays on after \(pause) s")
            XCTAssertEqual(model.status, .ready)
        }
    }

    /// A jump to a place after the last picture of a cell whose picture is held until someone goes on (a slide): that picture shows, and not only when it is over.
    @MainActor
    func testAJumpToAHeldPictureShowsIt() throws {
        let url = try menuDisc(title: 1) { bytes, chain in
            let cell = chain + (Int(bytes[chain + 0xE8]) << 8 | Int(bytes[chain + 0xE9]))
            bytes[cell + 2] = 255                                        // held until someone goes on
            XCTAssertEqual(bytes[cell + 6], 3, "three seconds")
            bytes[cell + 6] = 5; bytes[chain + 6] = 8                    // two seconds longer than its pictures
        }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        model.open(DiscSelection.url(url, choosing: 1), autoplay: false)
        XCTAssertTrue(until(6) { model.status == .ready && self.pictures(model) > 0 })
        XCTAssertEqual(model.duration, 8.1, accuracy: 0.1)
        for place in [4.0, 1.0, 4.5] {
            model.seek(to: place)
            _ = until(0.15) { false }
            XCTAssertTrue(until(1.5) { self.pictures(model) > 0 }, "no picture at \(place)")
            XCTAssertEqual(model.currentTime, place, accuracy: 0.1)
            if place > 3.1 { XCTAssertEqual(pictures(model), 1, "only the held picture, none from before it, at \(place)") }
        }
        XCTAssertEqual(model.status, .ready)
    }

    /// The second title showed its first picture only when the time was over for which it holds its last one.
    @MainActor
    func testTheSecondTitleStartsAtOnce() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        let began = Date()
        model.open(DiscSelection.url(try fixture("dvd-menu"), choosing: 2), autoplay: true)
        XCTAssertTrue(until(6) { self.pictures(model) > 0 })
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.5)
        XCTAssertTrue(until(6) { model.currentTime > 1 })
        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
    }

    /// At the end of the title everything has been read and its last picture is held: Loop, Play after the end, and a jump back.
    @MainActor
    func testAJumpBackFromTheEndOfTheSecondTitle() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        model.open(DiscSelection.url(try fixture("dvd-menu"), choosing: 2), autoplay: true)
        XCTAssertTrue(until(8) { model.currentTime > 2.3 })
        model.seek(to: 0.5)
        _ = until(0.15) { false }
        XCTAssertTrue(until(1.5) { self.pictures(model) > 0 && model.currentTime > 0.6 }, "goes on at the place")
        XCTAssertLessThan(model.currentTime, 2.3)
        XCTAssertTrue(until(12) { !model.isPlaying }, "the title ends")
        model.togglePlayPause()
        XCTAssertTrue(until(3) { model.isPlaying && model.currentTime > 0.3 && model.currentTime < 2.5 }, "Play begins it again")
        XCTAssertEqual(model.status, .ready)
    }
}

/// Breaks a read off after a while, and never after it was put away.
private final class Stop: @unchecked Sendable {
    private let lock = NSLock(), token: IOInterruptToken
    private var armed = true
    init(_ token: IOInterruptToken) { self.token = token }
    func fire() { lock.lock(); defer { lock.unlock() }; if armed { token.cancel() } }
    func disarm() { lock.lock(); defer { lock.unlock() }; armed = false; token.reset() }
}

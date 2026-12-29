import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The brightness chosen in Reel, in the window of the server (the owner, Dec 28 2026).
final class PlexBrightnessTests: PlexHouseCase {
    /// The brightest pixel of a line of words under the first poster of the wall. (The words are drawn upside down when a wall is drawn outside the window server.)
    private func words(_ picture: HDR1Picture, under frame: CGRect) -> Float {
        var best: Float = 0
        for y in Int(frame.maxY) + 6..<Int(frame.maxY) + 42 { for x in Int(frame.minX)..<Int(frame.maxX) { best = max(best, picture.top(y * picture.width + x)) } }
        return best
    }

    func testEveryPageAsksTheDisplayAndTheTitlesUnderPostersHaveTheBrightnessThatWasChosen() async throws {
        HDRInterface.simulatedHeadroom = 4
        defer { HDRInterface.simulatedHeadroom = nil }
        world.account.signInState = .signedIn
        for (strength, peak) in [(InterfaceHDRStrength.off, Float(1)), (.subtle, 1.6), (.bright, 2.5), (.maximum, 4)] {
            Preferences.shared.interfaceHDR = strength
            let window = try await open(.watch)
            window.makeKeyAndOrderFront(nil)
            for place in [PlexPlace.watch, .library("1"), .library("2"), .film(PlexSample.film(3).id)] {
                window.navigation.go(to: place)
                await wait({ (strength == .off) == (window.light.hdr == .off) }, "the light")
                if strength == .off {
                    XCTAssertEqual(HDR1Light.requests(in: window).count, 0, "\(place): nothing is asked for")
                } else {
                    await wait({ HDR1Light.living(in: window).count == 1 }, "the request on \(place)")
                }
            }
            window.navigation.go(to: .library("1"))
            await wait({ window.wall?.visible.isEmpty == false && window.isOnWall }, "the wall")
            await pause(0.8)
            let wall = try XCTUnwrap(window.wall), content = try XCTUnwrap(window.contentView)
            var poster = wall.convert(wall.geometry.frame(0), to: content)
            if !content.isFlipped { poster.origin.y = content.bounds.height - poster.maxY }
            poster.size.height = poster.width * 1.5
            let found = words(try HDR1Light.read(window), under: poster)
            HDR1Light.note("PX title under a poster at \(strength): \(found)")
            if strength == .off { XCTAssertLessThan(found, 0.6, "quiet at normal white") } else { XCTAssertEqual(found, peak, accuracy: peak * 0.12, "\(strength)") }
            window.close()
        }
    }

    func testTheWordsUnderAPosterKeepTheirOrderAtEveryBrightness() {
        for hdr in [HDRInterface.off, HDRInterface(peak: 1.6), HDRInterface(peak: 4, fullPeak: true)] {
            var environment = EnvironmentValues()
            environment.hdrInterface = hdr
            let style = PlexWallStyle.make(environment)
            XCTAssertEqual(style.title, hdr.isActive ? style.primary : style.secondary)
            XCTAssertEqual(style.under, hdr.isActive ? style.secondary : style.tertiary)
        }
    }
}

/// A film of the server is known to be HDR like the same file on disk.
@MainActor
final class PlexHDRFactsTests: XCTestCase {
    /// Files whose container says nothing of their transfer, or not all: only the picture does.
    func testAFilmOfTheServerIsAsMuchHDRAsItsFile() throws {
        for file in ["hdr10-pq.mkv", "hlg.mkv", "dv-p81-rpu.mkv", "hdr10-vp9.webm", "hdr10-pq.mp4"] {
            let media = try PXSeam.fixture(file), px = try PXPlay(media: [media])
            defer { px.end() }
            let disk = px.player()
            disk.open(media)
            K6.spin(20) { disk.status == .ready }
            let expected = try XCTUnwrap(disk.info?.primaryVideo, file)
            XCTAssertTrue(expected.isHDR, file)
            disk.close()
            let began = Date()
            let model = px.play(["100000"], from: .beginning)
            let took = Date().timeIntervalSince(began)
            let video = try XCTUnwrap(model.info?.primaryVideo, "\(file): \(model.status)")
            XCTAssertEqual(video.hdr, expected.hdr, file)
            XCTAssertEqual(model.engine?.statistics().hdr.format, expected.hdr.format, file)
            XCTAssertLessThan(took, 6, "\(file): the look at the first picture holds nothing up")
            let parts = try px.standIn.requests(last: 500).filter { $0.path.hasPrefix("/library/parts/") }.count
            print("PXHDR \(file): \(parts) requests, \(String(format: "%.2f", took)) s, \(video.hdr.formatLabel)")
            model.close()
        }
    }

    /// The look reads some of the film before the player does. The system player reads for itself, so what the look had read must not count as "read ahead":
    /// "Waiting for the stream…" stood there for good while the film played (the release run of Dec 28 2026).
    func testNobodyWaitsForAFilmThatPlaysAfterTheLook() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let film = try Fixtures.make("p202-untagged-hevc.mp4", ["-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=error", "-pix_fmt", "yuv420p10le", "-tag:v", "hvc1", "-c:a", "aac",
                                                                "-movflags", "+faststart"], seconds: 14)
        let px = try PXPlay(media: [film])
        defer { px.end() }
        let model = px.play(["100000"], from: .beginning)
        XCTAssertEqual(model.engineKind, .native)
        XCTAssertNil(model.networkSession?.snapshot(playhead: model.currentTime).readAheadSeconds, "nothing is known of what the system player has read")
        var said = false
        K6.spin(7) { if model.hud?.text == "Waiting for the stream…" { said = true }; return said }
        XCTAssertFalse(said, "at \(model.currentTime)")
        XCTAssertGreaterThan(model.currentTime, 5)
        model.close()
    }

    /// A film that cannot be HDR is opened as before: nothing is read twice.
    func testAnOrdinaryFilmOfTheServerIsNotLookedAt() throws {
        for (file, looks) in [("chapters-titled.mkv", false), ("hdr10-pq.mkv", true)] {
            let px = try PXPlay(media: [try PXSeam.fixture(file)])
            defer { px.end() }
            let model = px.play(["100000"], from: .beginning), url = try XCTUnwrap(model.url)
            model.close()
            K6.spin(0.5)
            func parts() throws -> Int { try px.standIn.requests(last: 500).filter { $0.path.hasPrefix("/library/parts/") }.count }
            let demuxer = try Demuxer(url: url), before = try parts()
            let info = MediaProbe.refined(demuxer.info, using: demuxer), after = try parts()
            if looks { XCTAssertGreaterThan(after, before, file); XCTAssertEqual(info.primaryVideo?.hdr.format, .hdr10) } else { XCTAssertEqual(after, before, file) }
        }
    }

    /// The same file through a plain address; and one that cannot be read twice is left alone.
    func testOnlyAFilmThatCanBeReadTwiceIsLookedAt() throws {
        let file = try PXSeam.fixture("hdr10-pq.mkv")
        let demuxer = try Demuxer(url: file)
        XCTAssertFalse(demuxer.isFilmFromServer)
        XCTAssertEqual(MediaProbe.refined(demuxer.info, using: demuxer).primaryVideo?.hdr.format, .hdr10)
    }
}

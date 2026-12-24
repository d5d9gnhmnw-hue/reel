import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import Reel

/// Interface HDR highlights: the strength → headroom math, the off conditions, the colors (above 1.0 only when headroom
/// exists) and what a rendered view really reaches. How a window asks the display is in the HuntHDR1 files. The display's
/// headroom is always injected; nothing here depends on the real screen.
@MainActor
final class HDRInterfaceTests: XCTestCase {
    private func resolve(_ s: InterfaceHDRStrength, headroom: Double) -> HDRInterface {
        HDRInterface.resolve(strength: s, displayHeadroom: headroom)
    }

    // MARK: Math

    func testStrengthsRequestTheirPeaks() {
        XCTAssertEqual(InterfaceHDRStrength.off.requestedPeak, 1)
        XCTAssertEqual(InterfaceHDRStrength.subtle.requestedPeak, 1.6, accuracy: 1e-9)
        XCTAssertEqual(InterfaceHDRStrength.bright.requestedPeak, 2.5, accuracy: 1e-9)
        XCTAssertEqual(InterfaceHDRStrength.allCases.map(\.label), ["Off", "Subtle", "Bright", "Maximum"])
    }

    // MARK: Maximum

    func testMaximumPutsEveryMarkAtTheDisplaysPeak() {
        for headroom in [2.0, 3.2, 8.0, 16.0] {
            let hdr = resolve(.maximum, headroom: headroom)
            XCTAssertEqual(hdr.peak, headroom, accuracy: 1e-9)
            XCTAssertTrue(hdr.isActive)
            for element in HDRElement.allCases {
                XCTAssertEqual(hdr.requestedPeak(for: element), headroom, accuracy: 1e-6, "\(element) at \(headroom)")
            }
        }
    }

    /// Every level is its own peak, all the time: there is no fade and no system setting left that turns one down. (Until 1.0.8 Subtle and Bright
    /// went off with Reduce Motion, Reduce Transparency, Increase Contrast and Low Power Mode, and faded in with the controls. That windows keep
    /// their brightness with those settings on is in HuntHDR1WindowTests.)
    func testNoLevelIsEverTurnedDown() {
        for (strength, peak) in [(InterfaceHDRStrength.subtle, 1.6), (.bright, 2.5), (.maximum, 4)] {
            let hdr = resolve(strength, headroom: 4)
            XCTAssertEqual(hdr.effectivePeak, peak, accuracy: 1e-9)
            XCTAssertEqual(hdr.requestedPeak(for: .timelineKnob), peak, accuracy: 1e-6)
            XCTAssertEqual(HDRInterface.offReasons(strength: strength, displayHeadroom: 4), [])
        }
    }

    func testMaximumFollowsWhatTheDisplayDeliversNowAndStaysOffWithoutHeadroom() {
        let live = HDRInterface.resolve(strength: .maximum, displayHeadroom: 16, liveHeadroom: 3.2)
        XCTAssertEqual(live.peak, 3.2, accuracy: 1e-9)
        let notYet = HDRInterface.resolve(strength: .maximum, displayHeadroom: 16, liveHeadroom: 1)
        XCTAssertEqual(notYet.peak, 16, accuracy: 1e-9)
        let bright = HDRInterface.resolve(strength: .bright, displayHeadroom: 16, liveHeadroom: 1.4)
        XCTAssertEqual(bright.peak, 2.5, accuracy: 1e-9)
        XCTAssertEqual(resolve(.maximum, headroom: 1), .off)
        XCTAssertEqual(resolve(.maximum, headroom: 1).color(.hdrBadge), HDRTone.purple.sdr)
    }

    func testAnEarlierChoiceMovesToMaximumOnceAndALaterChoiceIsKept() {
        let old = MemoryDefaults()
        old.set("subtle", forKey: "interfaceHDR")
        XCTAssertEqual(Preferences(defaults: old).interfaceHDR, .maximum)
        let prefs = Preferences(defaults: old)
        prefs.interfaceHDR = .off
        XCTAssertEqual(Preferences(defaults: old).interfaceHDR, .off)
        let fresh = MemoryDefaults()
        XCTAssertEqual(Preferences(defaults: fresh).interfaceHDR, .maximum)
        XCTAssertNil(fresh.object(forKey: "interfaceHDR"), "reading the default writes nothing")
    }

    func testPeakIsCappedByTheDisplaysHeadroom() {
        XCTAssertEqual(resolve(.subtle, headroom: 8).peak, 1.6, accuracy: 1e-9)
        XCTAssertEqual(resolve(.bright, headroom: 8).peak, 2.5, accuracy: 1e-9)
        XCTAssertEqual(resolve(.bright, headroom: 2.0).peak, 2.0, accuracy: 1e-9, "never more than the display offers")
        XCTAssertEqual(resolve(.subtle, headroom: 1.3).peak, 1.3, accuracy: 1e-9)
        XCTAssertEqual(resolve(.bright, headroom: 16).peak, 2.5, accuracy: 1e-9)
    }

    func testNoHeadroomOrOffMeansNothingAboveWhite() {
        XCTAssertEqual(resolve(.bright, headroom: 1.0).peak, 1)
        XCTAssertEqual(resolve(.bright, headroom: 1.005).peak, 1)
        XCTAssertEqual(resolve(.off, headroom: 8).peak, 1)
        XCTAssertFalse(resolve(.bright, headroom: 1.0).isActive)
        XCTAssertFalse(resolve(.off, headroom: 8).isActive)
        XCTAssertTrue(resolve(.subtle, headroom: 8).isActive)
    }

    func testOnlyTheSettingAndTheDisplayAreReasonsToBeAtWhite() {
        XCTAssertEqual(HDRInterface.offReasons(strength: .off, displayHeadroom: 1).count, 2)
        XCTAssertEqual(HDRInterface.offReasons(strength: .off, displayHeadroom: 8), ["the setting is Off"])
        XCTAssertEqual(HDRInterface.offReasons(strength: .subtle, displayHeadroom: 1), ["this display has no HDR headroom"])
        XCTAssertTrue(HDRInterface.offReasons(strength: .subtle, displayHeadroom: 8).isEmpty)
    }

    func testNoElementExceedsThePeakAndAllTakeTheFullShare() {
        for s in [InterfaceHDRStrength.subtle, .bright] {
            let hdr = resolve(s, headroom: 8)
            for element in HDRElement.allCases {
                XCTAssertLessThanOrEqual(hdr.requestedPeak(for: element), hdr.peak + 1e-9, element.title)
                XCTAssertGreaterThan(hdr.requestedPeak(for: element), 1, element.title)
            }
            XCTAssertEqual(hdr.requestedPeak(for: .timelineKnob), hdr.peak, accuracy: 1e-9)
            XCTAssertEqual(hdr.requestedPeak(for: .playGlyph), hdr.peak, accuracy: 1e-9)
            XCTAssertLessThanOrEqual(hdr.requestedPeak(for: .nowPlayingTitle), hdr.requestedPeak(for: .timelineKnob), "every element takes the full share; the accent is just not pure white")
        }
    }

    // MARK: Colors

    func testResolvedComponentsAreAboveOneOnlyWithHeadroom() {
        let env = EnvironmentValues()
        let hdr = resolve(.bright, headroom: 8)
        let knob = hdr.color(.timelineKnob).resolve(in: env)
        XCTAssertEqual(Double(knob.linearRed), 2.5, accuracy: 0.01)
        XCTAssertEqual(Double(knob.linearGreen), 2.5, accuracy: 0.01)
        let accent = hdr.color(.activeButton).resolve(in: env)
        XCTAssertGreaterThan(max(accent.linearRed, accent.linearGreen, accent.linearBlue), 1.5)

        let sdr = resolve(.bright, headroom: 1.0)
        for element in HDRElement.allCases {
            XCTAssertEqual(sdr.color(element), element.tone.sdr, "\(element.title): exactly the SDR color")
        }
        XCTAssertEqual(sdr.color(.timelineKnob), Color.white)
        XCTAssertEqual(sdr.color(.timelineKnob).resolve(in: env).linearRed, Color.white.resolve(in: env).linearRed)
    }

    // MARK: What really renders

    func testRenderedPeakMatchesTheRequest() throws {
        for (strength, expected) in [(InterfaceHDRStrength.subtle, 1.6), (.bright, 2.5)] {
            let hdr = resolve(strength, headroom: 8)
            let peak = try XCTUnwrap(HDRInterfaceProbe.peak(of: Rectangle().fill(hdr.color(.timelineKnob)), hdr: hdr))
            XCTAssertEqual(peak, expected, accuracy: 0.02)
        }
        let flat = try XCTUnwrap(HDRInterfaceProbe.peak(of: Rectangle().fill(resolve(.bright, headroom: 1).color(.timelineKnob))))
        XCTAssertEqual(flat, 1, accuracy: 0.005, "an SDR display renders plain white")
    }

    func testBarButtonRendersAboveWhiteOnlyWhenActive() throws {
        let boosted = resolve(.bright, headroom: 8)
        func button(_ highlight: HDRElement?, active: Bool = false) -> some View {
            BarButton(symbol: "play.fill", help: "Play", size: 60, iconSize: 40, isActive: active, highlight: highlight, action: {})
        }
        let play = try XCTUnwrap(HDRInterfaceProbe.peak(of: button(.playGlyph), size: CGSize(width: 60, height: 60), hdr: boosted))
        XCTAssertGreaterThan(play, 1.5, "the play glyph rises above SDR white")
        let active = try XCTUnwrap(HDRInterfaceProbe.peak(of: button(nil, active: true), size: CGSize(width: 60, height: 60), hdr: boosted))
        XCTAssertGreaterThan(active, 1.5)
        let plain = try XCTUnwrap(HDRInterfaceProbe.peak(of: button(nil), size: CGSize(width: 60, height: 60), hdr: boosted))
        XCTAssertGreaterThan(plain, 2.0, "ordinary buttons follow the setting too (white at 85 % of the 2.5× peak, drawn over black)")
        XCTAssertLessThanOrEqual(plain, 2.5 + 0.02)
    }

    func testSDRDisplayRendersExactlyWhatItAlwaysDid() throws {
        func pixels<V: View>(_ view: V, _ hdr: HDRInterface) throws -> Data {
            let renderer = ImageRenderer(content: view.environment(\.hdrInterface, hdr).frame(width: 60, height: 60).background(Color.black))
            renderer.scale = 2
            return try XCTUnwrap(renderer.cgImage?.dataProvider?.data as Data?)
        }
        let noHeadroom = resolve(.bright, headroom: 1.0)
        let off = resolve(.off, headroom: 8)
        func play(_ highlight: HDRElement?) -> some View {
            BarButton(symbol: "play.fill", help: "Play", size: 60, iconSize: 40, highlight: highlight, action: {})
        }
        func active() -> some View { BarButton(symbol: "list.bullet", help: "List", size: 60, iconSize: 30, isActive: true, action: {}) }
        let legacyPlay = try pixels(play(nil), .off)
        XCTAssertEqual(try pixels(play(.playGlyph), noHeadroom), legacyPlay, "no headroom: the play button is pixel-identical")
        XCTAssertEqual(try pixels(play(.playGlyph), off), legacyPlay, "setting Off: pixel-identical")
        XCTAssertEqual(try pixels(active(), noHeadroom), try pixels(active(), .off))
        XCTAssertNotEqual(try pixels(play(.playGlyph), resolve(.bright, headroom: 8)), legacyPlay, "with headroom it does change")
    }

    // MARK: Window request and video

    /// The window asks through a small layer of its own; no other layer is touched. (Until 1.0.8 the range was asked of the content view's layer,
    /// which has no picture of its own, so nothing came of it.)
    func testWindowRequestIsMadeOnlyWhileActiveAndNeverTouchesOtherLayers() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Color.black)
        window.contentView = host
        let layer = try XCTUnwrap(host.layer)
        let video = AVSampleBufferDisplayLayer()
        EDR.requestFullRange(on: video)
        layer.addSublayer(video)
        let sdrSibling = CALayer()
        layer.addSublayer(sdrSibling)

        let request = HDRRequestView(frame: NSRect(x: 14, y: 14, width: 2, height: 2))
        host.addSubview(request)
        let watcher = HDRDisplayWatcher()
        watcher.request = request
        watcher.attach(window)
        XCTAssertFalse(request.isAlive, "nothing is asked until the interface is on")
        watcher.want(4)
        let end = Date().addingTimeInterval(5)
        while !request.isAlive, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(request.isAlive)
        XCTAssertEqual(layer.preferredDynamicRange, .standard, "the window's own layer stays as the system made it")
        XCTAssertEqual(video.preferredDynamicRange, .high, "the video layer keeps its own request")
        XCTAssertEqual(sdrSibling.preferredDynamicRange, .standard, "other layers are not changed")
        watcher.want(nil)
        XCTAssertFalse(request.isAlive)
        XCTAssertTrue(request.layer?.sublayers?.isEmpty ?? true, "the request leaves nothing behind")
        XCTAssertEqual(video.preferredDynamicRange, .high)
        XCTAssertTrue(EDR.requestsFullRange(video))
        window.close()
    }

    func testSimulatedHeadroomIsUsedByTheWatcher() {
        HDRInterface.simulatedHeadroom = 8
        defer { HDRInterface.simulatedHeadroom = nil }
        let watcher = HDRDisplayWatcher()
        watcher.refresh()
        XCTAssertEqual(watcher.headroom, 8)
    }

    // MARK: Setting and report

    func testSettingDefaultsToMaximumAndPersists() throws {
        let suite = "local.reel.test.\(UUID().uuidString)"
        let defaults = MemoryDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        XCTAssertEqual(prefs.interfaceHDR, .maximum)
        prefs.interfaceHDR = .bright
        XCTAssertEqual(Preferences(defaults: defaults).interfaceHDR, .bright)
        defaults.set("nonsense", forKey: "interfaceHDR")
        XCTAssertEqual(Preferences(defaults: defaults).interfaceHDR, .maximum)
    }

    func testReportShowsSettingHeadroomAndPeak() {
        var input = HDRReportInput()
        input.interface = HDRReportInput.interfaceHighlights(on: nil, headroom: 8, strength: .bright)
        var text = HDRReport.text(input)
        XCTAssertTrue(text.contains("Interface highlights: Bright · display headroom 8.00× · interface asks for up to 2.50× SDR white"), text)
        input.interface = HDRReportInput.interfaceHighlights(on: nil, headroom: 1, strength: .subtle)
        text = HDRReport.text(input)
        XCTAssertTrue(text.contains("up to 1.00× SDR white (off: this display has no HDR headroom)"), text)
        XCTAssertFalse(HDRReport.text(HDRReportInput()).contains("Interface highlights"), "older inputs print no line")
    }

    func testUIReportListsEveryElementForBothScreens() {
        let text = HDRInterfaceReport.text()
        XCTAssertTrue(text.contains("Simulated screen · headroom 8.00×"))
        for element in HDRElement.allCases { XCTAssertTrue(text.contains(element.title), element.title) }
        XCTAssertTrue(text.contains("interface peak 2.50× SDR white"))
    }
}

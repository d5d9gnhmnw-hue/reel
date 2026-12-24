import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The owner, Dec 23 2026: the interface is bright only while a film plays. Every window must ask the display for extended range by itself, and every
/// mark in it must reach the brightness that was chosen.
final class HuntHDR1RequestTests: HDR1Case {
    /// Each window, opened without a film (or with one only paused), holds a request that counts; Off and a display without HDR take it away and it comes back.
    func testEveryWindowAsksForExtendedRangeWithoutAFilm() throws {
        for kind in Self.kinds {
            try autoreleasepool {
                let window = try XCTUnwrap(try kind.open(self), "\(kind.name) did not open")
                defer { kind.close(); spin(0.05) }
                XCTAssertTrue(wait(upTo: 5) { !HDR1Light.living(in: window).isEmpty },
                              "\(kind.name): no request (\(HDR1Light.requests(in: window).map { HDR1Light.fault(of: $0, in: window) ?? "fine" }))")
                Preferences.shared.interfaceHDR = .off
                XCTAssertTrue(wait(upTo: 5) { HDR1Light.requests(in: window).isEmpty }, "\(kind.name): the request stays with Off")
                Preferences.shared.interfaceHDR = .subtle
                XCTAssertTrue(wait(upTo: 5) { HDR1Light.living(in: window).contains { abs($0.contentsHeadroom - 1.6) < 0.001 } }, "\(kind.name): Subtle asks for 1.6")
                displayChanged(to: 1)
                XCTAssertTrue(wait(upTo: 5) { HDR1Light.requests(in: window).isEmpty }, "\(kind.name): a request on a display without HDR")
                Preferences.shared.interfaceHDR = .maximum
                displayChanged(to: Self.headroom)
                XCTAssertTrue(wait(upTo: 5) { HDR1Light.living(in: window).contains { abs($0.contentsHeadroom - Self.headroom) < 0.001 } }, "\(kind.name): the request did not come back")
            }
        }
    }

    /// It does not depend on a film: there before one, while it plays, and after it was closed.
    func testTheRequestIsThereBeforeDuringAndAfterAFilm() throws {
        let controller = PlayerWindowController(model: model())
        let window = try XCTUnwrap(controller.window)
        window.orderFrontRegardless()
        defer { controller.model.shutdown(); window.close() }
        XCTAssertTrue(wait(upTo: 5) { !HDR1Light.living(in: window).isEmpty }, "the welcome window asks for nothing")
        try play(controller.model)
        XCTAssertTrue(wait(upTo: 20) { controller.model.isPlaying && controller.model.currentTime > 0.2 })
        XCTAssertFalse(HDR1Light.living(in: window).isEmpty, "while a film plays")
        controller.model.close()
        XCTAssertTrue(wait { !controller.model.hasMedia })
        spin(0.3)
        XCTAssertFalse(HDR1Light.living(in: window).isEmpty, "after the film was closed")
    }

    func testClosingOneWindowLeavesTheOthersRequest() throws {
        let first = PlayerWindowController(model: model()), second = PlayerWindowController(model: model())
        first.window?.orderFrontRegardless(); second.window?.orderFrontRegardless()
        defer { second.model.shutdown(); second.window?.close() }
        let kept = try XCTUnwrap(second.window)
        XCTAssertTrue(wait(upTo: 5) { !HDR1Light.living(in: kept).isEmpty && !HDR1Light.living(in: first.window!).isEmpty })
        first.model.shutdown(); first.window?.close()
        spin(0.4)
        XCTAssertFalse(HDR1Light.living(in: kept).isEmpty)
    }
}

/// What each window really draws at the chosen level (see `HDR1Light.read`).
final class HuntHDR1LightTests: HDR1Case {
    func testEveryMarkInEveryWindowFollowsTheSetting() throws {
        try check(Self.kinds.filter { !$0.name.hasPrefix("Settings") && $0.name != "HDR Test Pattern" })
    }

    /// Settings and the test pattern follow the Mac's light or dark look; here both are asked for.
    func testEveryMarkInSettingsFollowsTheSettingInADarkWindow() throws {
        let before = NSApp.appearance
        NSApp.appearance = NSAppearance(named: .darkAqua)
        defer { NSApp.appearance = before }
        try check(Self.kinds.filter { $0.name.hasPrefix("Settings") || $0.name == "HDR Test Pattern" })
    }

    /// The window in front has the accent color in its switches, default buttons and selections; those marks go up as well.
    func testEveryMarkInTheFrontWindowFollowsTheSetting() throws {
        HDR1Front.set(true)
        let before = NSApp.appearance
        NSApp.appearance = NSAppearance(named: .darkAqua)
        defer { NSApp.appearance = before }
        // The system's tinted glass under "Open…" on the welcome screen only comes out right in the window server (here it is pink with Off, too).
        let glass = CGRect(x: 240, y: 356, width: 160, height: 42)
        try check(Self.kinds.map { kind in
            var kind = kind
            if kind.name == "Player, welcome" { kind.pictures.append(glass) }
            if kind.name.hasPrefix("Settings") {
                // The selected row's background is a background; the words and the symbol on it are looked at below.
                kind.backgrounds = { off in
                    let rows = (0..<off.height).filter { Self.isAccent(off, 194, $0) }
                    return rows.isEmpty ? [] : [CGRect(x: 0, y: rows.first! - 2, width: 210, height: rows.count + 4)]
                }
            }
            // The picker of the setting itself shows another choice in the two pictures.
            if kind.name == "Settings, Window and Controls" { kind.pictures.append(CGRect(x: 460, y: 429, width: 330, height: 60)) }
            return kind
        }, look: ", in front")
    }

    private static func isAccent(_ picture: HDR1Picture, _ x: Int, _ y: Int) -> Bool {
        let i = y * picture.width + x
        return picture.top(i) > 0.8 && picture.top(i) - picture.pixels[i * 4] > 0.6
    }

    /// The selected row of the sidebar in front: white words and a white symbol on the accent color, which stays as it is.
    func testTheSelectedRowOfTheSidebarFollowsTheSetting() throws {
        HDR1Front.set(true)
        let before = NSApp.appearance
        defer { NSApp.appearance = before }
        for look in [NSAppearance.Name.darkAqua, .aqua] {
            NSApp.appearance = NSAppearance(named: look)
            let kind = try XCTUnwrap(Self.kinds.first { $0.name == "Settings, Playback" })
            let off = try read(kind, .off), on = try read(kind, .maximum)
            let rows = (0..<off.height).filter { Self.isAccent(off, 194, $0) }
            XCTAssertGreaterThan(rows.count, 20)
            var white = [0, 0], up = [0, 0], glowing = 0
            for y in rows {
                for x in 14..<190 {
                    let i = y * off.width + x
                    if off.pixels[i * 4] > 0.8 { let part = x < 40 ? 0 : 1; white[part] += 1; if on.pixels[i * 4] > 2.8 { up[part] += 1 } }
                    if Self.isAccent(off, x, y), off.pixels[i * 4] < 0.02, on.top(i) > 1.4 { glowing += 1 }
                }
            }
            HDR1Light.note("Selected row, \(look.rawValue): symbol \(up[0]) of \(white[0]), words \(up[1]) of \(white[1]), background raised \(glowing)")
            XCTAssertGreaterThan(white[0], 20)
            XCTAssertGreaterThan(white[1], 40)
            XCTAssertGreaterThan(Double(up[0]), Double(white[0]) * 0.9, "symbol")
            XCTAssertGreaterThan(Double(up[1]), Double(white[1]) * 0.9, "words")
            XCTAssertLessThan(glowing, rows.count * 176 / 20, "background")
        }
    }

    /// Settings, its popover and the test pattern follow the Mac's look. In a light window black text stays black, gray stays gray, and the window stays as light as it is; what is
    /// white or colored (knobs, color dots) goes up.
    func testALightSettingsWindowKeepsItsTextAndItsBackground() throws { try readLight(", light") }

    func testALightSettingsWindowInFrontKeepsItsTextAndItsBackground() throws {
        HDR1Front.set(true)
        try readLight(", light, in front")
    }

    private func readLight(_ look: String) throws {
        let before = NSApp.appearance
        NSApp.appearance = NSAppearance(named: .aqua)
        defer { NSApp.appearance = before }
        let popover = Self.hosted("Audio effects popover", CGSize(width: 480, height: 440), dark: false) {
            AnyView(AudioEffectsSettingsSection(audio: AudioSettings(defaults: MemoryDefaults())).editor.frame(width: 460).padding(.vertical, 6))
        }
        for kind in Self.kinds.filter({ $0.name.hasPrefix("Settings") || $0.name == "HDR Test Pattern" }) + [popover] {
            try autoreleasepool {
                let off = try read(kind, .off), on = try read(kind, .maximum)
                HDR1Light.save(off, kind.name + look + " off", peak: 1)
                HDR1Light.save(on, kind.name + look + " on", peak: 4)
                XCTAssertEqual(off.pixels.count, on.pixels.count)
                var dark = 0, faded = 0, light = 0, raised = 0
                for y in 0..<off.height {
                    for x in 0..<off.width where !kind.pictures.contains(where: { $0.contains(CGPoint(x: x, y: y)) }) {
                        let i = y * off.width + x, was = off.top(i), colorful = was - min(off.pixels[i * 4], off.pixels[i * 4 + 1], off.pixels[i * 4 + 2]) > 0.1
                        if was < 0.6, !colorful { dark += 1; if on.top(i) > was * 1.4 + 0.1 { faded += 1 } }
                        if was > 0.8 { light += 1; if on.top(i) > 1.05 { raised += 1 } }
                    }
                }
                HDR1Light.note("\(kind.name)\(look): dark \(dark), of these faded \(faded); light \(light), raised \(raised); peaks \(off.peak) \(on.peak)")
                if HDR1Front.isOn, kind.name.hasPrefix("Settings") {
                    // In front the sidebar's symbols have the accent color (the selected row is all accent, its background stays as it is).
                    var symbols = 0, up = 0
                    for y in 0..<off.height where !Self.isAccent(off, 194, y) {
                        for x in 14..<40 {
                            let i = y * off.width + x
                            // Only pixels the symbol covers wholly: at its edges the light background shows through.
                            guard Self.isAccent(off, x, y), off.pixels[i * 4] < 0.05 else { continue }
                            symbols += 1
                            if on.top(i) > off.top(i) * 3 { up += 1 }
                        }
                    }
                    HDR1Light.note("\(kind.name)\(look): sidebar symbols \(symbols), raised \(up)")
                    XCTAssertGreaterThan(symbols, 60, kind.name)
                    XCTAssertGreaterThan(Double(up), Double(symbols) * 0.9, "\(kind.name): the sidebar's symbols do not follow")
                }
                XCTAssertGreaterThan(dark, 200, kind.name)
                XCTAssertLessThan(Double(faded), Double(dark) * 0.05, "\(kind.name): text faded")
                XCTAssertLessThan(Double(raised), Double(light) * 0.03, "\(kind.name): the background glows")
            }
        }
    }
}

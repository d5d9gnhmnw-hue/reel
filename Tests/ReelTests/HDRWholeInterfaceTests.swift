import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// "Everything in the app follows the HDR setting": the foreground style's math, what every player view really renders
/// at a simulated display with headroom (read back in extended linear light), that the off state is exactly what it was,
/// and a scan that keeps raw white and colors out of the player's view files. Tests never use the real defaults.
@MainActor
final class HDRWholeInterfaceTests: XCTestCase {
    private let calm = ReelA11y()

    private func resolve(_ s: InterfaceHDRStrength, headroom: Double, a11y: ReelA11y? = nil, low: Bool = false) -> HDRInterface {
        HDRInterface.resolve(strength: s, displayHeadroom: headroom, a11y: a11y ?? calm, lowPowerMode: low)
    }

    private func environment(_ hdr: HDRInterface) -> EnvironmentValues {
        var env = EnvironmentValues()
        env.hdrInterface = hdr
        env.colorScheme = .dark
        return env
    }

    private func linear(_ color: Color, _ env: EnvironmentValues) -> (r: Double, g: Double, b: Double, a: Double) {
        let c = color.resolve(in: env)
        return (Double(c.linearRed), Double(c.linearGreen), Double(c.linearBlue), Double(c.opacity))
    }

    // MARK: Style math

    func testInactiveInterfaceKeepsEveryStyleExactly() {
        for hdr in [HDRInterface.off, resolve(.off, headroom: 8), resolve(.maximum, headroom: 1), resolve(.bright, headroom: 8, a11y: ReelA11y(reduceMotion: true)),
                    resolve(.bright, headroom: 8, low: true)] {
            let env = environment(hdr)
            XCTAssertNil(HDRForeground(.white).boostedColor(in: env), "\(hdr)")
            XCTAssertNil(HDRForeground(Color.white.opacity(0.6)).boostedColor(in: env))
            XCTAssertNil(HDRForeground(level: .secondary).boostedColor(in: env))
        }
    }

    func testActiveStyleMultipliesLinearChannelsAndKeepsAlpha() throws {
        let hdr = resolve(.maximum, headroom: 4)
        let env = environment(hdr)
        let base = Color(.sRGB, red: 0.9, green: 0.4, blue: 0.1, opacity: 0.5)
        let plain = linear(base, env)
        let boosted = linear(try XCTUnwrap(HDRForeground(base).boostedColor(in: env)), env)
        XCTAssertEqual(boosted.r, plain.r * 4, accuracy: 1e-3)
        XCTAssertEqual(boosted.g, plain.g * 4, accuracy: 1e-3)
        XCTAssertEqual(boosted.b, plain.b * 4, accuracy: 1e-3)
        XCTAssertEqual(boosted.a, 0.5, accuracy: 1e-4, "alpha is untouched")
        XCTAssertEqual(boosted.g / boosted.r, plain.g / plain.r, accuracy: 1e-3, "the hue stays")
        XCTAssertEqual(boosted.b / boosted.r, plain.b / plain.r, accuracy: 1e-3)
    }

    func testOpacityHierarchyAndDimGraysStayProportional() throws {
        let env = environment(resolve(.maximum, headroom: 8))
        let white = linear(try XCTUnwrap(HDRForeground(.white).boostedColor(in: env)), env)
        let sixty = linear(try XCTUnwrap(HDRForeground(Color.white.opacity(0.6)).boostedColor(in: env)), env)
        XCTAssertEqual(white.r, 8, accuracy: 1e-3)
        XCTAssertEqual(sixty.r, 8, accuracy: 1e-3, "white at 60 % is the boosted white drawn at 60 % alpha")
        XCTAssertEqual(sixty.a, 0.6, accuracy: 1e-4)
        let gray = linear(try XCTUnwrap(HDRForeground(Color(white: 0.2)).boostedColor(in: env)), env)
        XCTAssertEqual(gray.r, HDRTone.linear(0.2) * 8, accuracy: 1e-3, "a dim gray is multiplied, not normalized")
        XCTAssertLessThan(gray.r, 0.3)
    }

    func testMaximumIgnoresLevelAndSuppressionWhileSubtleAndBrightHonorThem() throws {
        var max = resolve(.maximum, headroom: 4)
        max.level = 0
        XCTAssertNotNil(HDRForeground(.white).boostedColor(in: environment(max)), "Maximum ignores the fade")
        let loud = ReelA11y(reduceMotion: true, reduceTransparency: true, increaseContrast: true)
        XCTAssertNotNil(HDRForeground(.white).boostedColor(in: environment(resolve(.maximum, headroom: 4, a11y: loud, low: true))))

        var subtle = resolve(.subtle, headroom: 8)
        subtle.level = 0.5
        let half = linear(try XCTUnwrap(HDRForeground(.white).boostedColor(in: environment(subtle))), environment(subtle))
        XCTAssertEqual(half.r, 1.3, accuracy: 1e-3, "Subtle eases with level")
        subtle.level = 0
        XCTAssertNil(HDRForeground(.white).boostedColor(in: environment(subtle)))
        for strength in [InterfaceHDRStrength.subtle, .bright] {
            XCTAssertNil(HDRForeground(.white).boostedColor(in: environment(resolve(strength, headroom: 8, a11y: ReelA11y(increaseContrast: true)))), "\(strength)")
            XCTAssertNil(HDRForeground(.white).boostedColor(in: environment(resolve(strength, headroom: 8, low: true))))
        }
        let bright = environment(resolve(.bright, headroom: 8))
        XCTAssertEqual(linear(try XCTUnwrap(HDRForeground(.white).boostedColor(in: bright)), bright).r, 2.5, accuracy: 1e-3)
    }

    func testEveryNamedElementTakesTheFullShare() {
        for element in HDRElement.allCases { XCTAssertEqual(element.share, 1, element.title) }
        let hdr = resolve(.bright, headroom: 8)
        XCTAssertEqual(hdr.gain(for: .nowPlayingTitle), 2.5, accuracy: 1e-9, "running text is as bright as the knob's gain")
        XCTAssertEqual(hdr.gain(for: .welcomeTitle), hdr.gain(for: .timelineKnob), accuracy: 1e-9)
    }

    func testHelpersForColorsAndAppKit() throws {
        let hdr = resolve(.maximum, headroom: 4)
        let env = environment(hdr)
        XCTAssertEqual(linear(hdr.white(0.5), env).r, 4, accuracy: 1e-3)
        XCTAssertEqual(linear(hdr.white(0.5), env).a, 0.5, accuracy: 1e-4)
        XCTAssertEqual(hdr.color(red: 1, green: 1, blue: 1), hdr.white())
        XCTAssertEqual(HDRInterface.off.white(0.7), Color.white.opacity(0.7))
        let cg = hdr.cgColor(red: 1, green: 0.5, blue: 0, alpha: 0.8)
        XCTAssertEqual(cg.colorSpace?.name, CGColorSpace.extendedLinearSRGB)
        XCTAssertEqual(Double(cg.components![0]), 4, accuracy: 1e-3)
        XCTAssertEqual(Double(cg.components![1]), HDRTone.linear(0.5) * 4, accuracy: 1e-3)
        XCTAssertEqual(Double(cg.components![3]), 0.8, accuracy: 1e-4)
        let ns = hdr.nsColor(red: 1, green: 1, blue: 1)
        XCTAssertEqual(Double(try XCTUnwrap(ns.cgColor.components)[0]), 4, accuracy: 1e-3)
        XCTAssertEqual(ns.cgColor.colorSpace?.name, CGColorSpace.extendedLinearSRGB)
        let plain = HDRInterface.off.cgColor(red: 1, green: 1, blue: 1)
        XCTAssertEqual(plain.colorSpace?.name, CGColorSpace.sRGB)
    }

    // MARK: What renders (probe)

    private func render<V: View>(_ view: V, _ hdr: HDRInterface, size: CGSize = CGSize(width: 160, height: 80)) throws -> [Float16] {
        let content = view
            .environment(\.colorScheme, .dark)
            .environment(\.hdrInterface, hdr)
            .environment(\.hdrSettled, true)
            .frame(width: size.width, height: size.height)
            .background(Color.black)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        renderer.colorMode = .extendedLinear
        return try XCTUnwrap(HDRInterfaceProbe.halfFloatPixels(try XCTUnwrap(renderer.cgImage)))
    }

    /// The largest channel difference between two renders. Repeated renders of the same view in one process already differ by up
    /// to 0.0005 (glyph rasterization warming up; half-float rounding), so "identical" means within 0.002 of SDR white.
    private func maxDifference(_ a: [Float16], _ b: [Float16]) -> Float {
        zip(a, b).reduce(Float(0)) { Swift.max($0, abs(Float($1.0) - Float($1.1))) }
    }

    private func peak(_ pixels: [Float16]) -> Float { stride(from: 0, to: pixels.count, by: 4).map { max(pixels[$0], pixels[$0 + 1], pixels[$0 + 2]) }.max().map(Float.init) ?? 0 }

    func testStyleKeepsExtendedRangeForTextSymbolsShapesStrokesAndHierarchy() throws {
        let hdr = HDRInterface(peak: 4, level: 1)
        let big = Font.system(size: 50, weight: .black)
        XCTAssertEqual(peak(try render(Text("Hi").font(big).foregroundStyle(.hdrWhite), hdr)), 4, accuracy: 0.05)
        XCTAssertEqual(peak(try render(Image(systemName: "play.fill").font(big).foregroundStyle(.hdrWhite), hdr)), 4, accuracy: 0.05)
        XCTAssertEqual(peak(try render(Rectangle().fill(.hdrWhite), hdr)), 4, accuracy: 0.05)
        XCTAssertEqual(peak(try render(Rectangle().strokeBorder(.hdrWhite, lineWidth: 8), hdr)), 4, accuracy: 0.05)
        // Hierarchical levels derived from a root foreground style are fractions of the boosted white.
        let secondary = try render(VStack { Text("Hi").font(big).foregroundStyle(.secondary) }.foregroundStyle(.hdrWhite), hdr)
        XCTAssertEqual(peak(secondary), 2, accuracy: 0.1, ".secondary under a root style is half of the boosted white")
        let tertiary = try render(VStack { Text("Hi").font(big).foregroundStyle(.tertiary) }.foregroundStyle(.hdrWhite), hdr)
        XCTAssertEqual(peak(tertiary), 1, accuracy: 0.1, ".tertiary is a quarter")
        XCTAssertEqual(peak(try render(Text("Hi").font(big).foregroundStyle(.hdr(.red)), hdr)), 4, accuracy: 0.1, "a colored mark keeps its hue at the full peak")
    }

    func testEveryStyleDrawsExactlyTheSameWhenInactive() throws {
        let big = Font.system(size: 30, weight: .bold)
        let off = HDRInterface.off
        func same<A: View, B: View>(_ plain: A, _ styled: B, _ label: String) throws {
            let a = try render(plain, off), b = try render(styled, off)
            XCTAssertEqual(a.count, b.count, label)
            XCTAssertLessThanOrEqual(maxDifference(a, b), 0.002, label)
        }
        try same(Text("Hi").font(big).foregroundStyle(.white), Text("Hi").font(big).foregroundStyle(.hdrWhite), "white")
        try same(Text("Hi").font(big).foregroundStyle(.white.opacity(0.78)), Text("Hi").font(big).foregroundStyle(.hdrWhite(0.78)), "white 78 %")
        try same(Rectangle().fill(.white.opacity(0.25)), Rectangle().fill(.hdrWhite(0.25)), "fill")
        try same(Rectangle().strokeBorder(Color.white.opacity(0.35), lineWidth: 2), Rectangle().strokeBorder(.hdrWhite(0.35), lineWidth: 2), "stroke")
        try same(Text("Hi").font(big), Text("Hi").font(big).foregroundStyle(.hdrPrimary), "default primary")
        try same(Text("Hi").font(big).foregroundStyle(.secondary), Text("Hi").font(big).foregroundStyle(.hdrSecondary), "secondary")
        try same(Text("Hi").font(big).foregroundStyle(.tertiary), Text("Hi").font(big).foregroundStyle(.hdrTertiary), "tertiary")
        try same(VStack { Text("Hi").font(big).foregroundStyle(.secondary) }.foregroundStyle(.white),
                 VStack { Text("Hi").font(big).foregroundStyle(.hdrSecondary) }.foregroundStyle(.hdrWhite), "secondary under white")
        try same(VStack { Text("Hi").font(big).foregroundStyle(.secondary) }.foregroundStyle(.primary),
                 VStack { Text("Hi").font(big).foregroundStyle(.hdrSecondary) }.foregroundStyle(.hdrPrimary), "secondary under primary")
        try same(Text("Hi").font(big).foregroundStyle(Color.secondary), Text("Hi").font(big).foregroundStyle(.hdr(.secondary)), "Color.secondary")
        try same(Text("Hi").font(big).foregroundStyle(Color.primary), Text("Hi").font(big).foregroundStyle(.hdr(.primary)), "Color.primary")
        try same(Text("Hi").font(big).foregroundStyle(.yellow), Text("Hi").font(big).foregroundStyle(.hdr(.yellow)), "yellow")
        try same(Rectangle().fill(Color.accentColor), Rectangle().fill(.hdr(.accentColor)), "accent")
        try same(Label("Drop", systemImage: "arrow.down.circle.fill").font(big), Label("Drop", systemImage: "arrow.down.circle.fill").font(big).foregroundStyle(.hdrPrimary), "label")
    }

    /// A view the app draws itself never reads above SDR white with the interface off. A view with a system-drawn control (a glass button,
    /// a pop-up, a switch) can: once the system's glass renderer has warmed up in the process (any earlier test that drew an HDR scene), the
    /// control's highlight reads up to about 1.09 off screen, and before that it reads 0. That made "Error card" fail depending on which
    /// tests ran before it. Those scenes get a small cap that still catches any real boost (the lowest active peak is 1.5).
    static let systemDrawnScenes: Set<String> = ["Error card", "Live source failure"]
    static let systemHighlightCap: Float = 1.15
    static func offPeakLimit(for scene: HDRWholeInterface.Scene) -> Float {
        scene.note != nil || systemDrawnScenes.contains(scene.name) ? systemHighlightCap : 1.0001
    }

    /// Regression: the same check gives the same answer however warm the system renderer is. Draw every scene with the interface on first
    /// (this is what warms the glass renderer), then check each scene off.
    func testNothingAboveWhiteWhenOffDoesNotDependOnWhichTestsRanFirst() throws {
        let hdr = resolve(.maximum, headroom: 4)
        for scene in HDRWholeInterface.scenes { _ = try render(scene.make(HDRWholeInterface.sampleModel()).environment(\.reelA11y, ReelA11y(reduceTransparency: true)), hdr, size: scene.size) }
        for scene in HDRWholeInterface.scenes where scene.name != "Welcome view" {
            let view = scene.make(HDRWholeInterface.sampleModel()).environment(\.reelA11y, ReelA11y(reduceTransparency: true))
            _ = try render(view, .off, size: scene.size)
            let off = peak(try render(view, .off, size: scene.size))
            XCTAssertLessThanOrEqual(off, Self.offPeakLimit(for: scene), "\(scene.name): off peak \(off)")
        }
        XCTAssertLessThan(Self.systemHighlightCap, 1.5)
    }

    func testEverySceneIsPixelIdenticalWhenOffNoHeadroomOrSuppressed() throws {
        let inactive = [resolve(.off, headroom: 8), resolve(.maximum, headroom: 1), resolve(.bright, headroom: 8, a11y: ReelA11y(reduceMotion: true)),
                        resolve(.subtle, headroom: 8, low: true), resolve(.bright, headroom: 1)]
        for scene in HDRWholeInterface.scenes {
            let model = HDRWholeInterface.sampleModel()
            let view = scene.make(model)
            _ = try render(view.environment(\.reelA11y, ReelA11y(reduceTransparency: true)), .off, size: scene.size)
            let plain = try render(view.environment(\.reelA11y, ReelA11y(reduceTransparency: true)), .off, size: scene.size)
            for hdr in inactive {
                XCTAssertFalse(hdr.isActive)
                let pixels = try render(view.environment(\.reelA11y, ReelA11y(reduceTransparency: true)), hdr, size: scene.size)
                XCTAssertEqual(pixels.count, plain.count)
                XCTAssertLessThanOrEqual(maxDifference(pixels, plain), 0.002, "\(scene.name): differs from the plain render with \(hdr)")
            }
            // (The welcome view's two system buttons are accent-filled, and that blue is outside sRGB, so it reads slightly above 1.)
            if scene.name != "Welcome view" { XCTAssertLessThanOrEqual(peak(plain), Self.offPeakLimit(for: scene), "\(scene.name): nothing above SDR white when off") }
        }
    }

    /// The measured threshold: a pixel that is at least 0.7 of SDR white with the interface off must read at least 1.05 with
    /// it on at a simulated peak of 4. Antialiased edges blend with black, so they are partial coverage of a boosted value
    /// (never below the off value); in practice every scene except the one noted reads 100 %.
    func testEveryPlayerViewIsBrighterThanWhiteWherePixelsWereNearWhite() throws {
        let hdr = resolve(.maximum, headroom: 4)
        XCTAssertEqual(hdr.peak, 4)
        for scene in HDRWholeInterface.scenes {
            let reading = try XCTUnwrap(HDRWholeInterface.read(scene, hdr: hdr), scene.name)
            XCTAssertGreaterThan(reading.nearWhite, 50, "\(scene.name): the scene has something to measure")
            XCTAssertGreaterThanOrEqual(reading.share, scene.note == nil ? 0.99 : (scene.minimumShare ?? 0.8), "\(scene.name): \(reading.boosted) of \(reading.nearWhite)")
            XCTAssertGreaterThan(reading.onPeak, 3.5, "\(scene.name): reaches the peak")
            XCTAssertLessThanOrEqual(reading.onPeak, 4.2, "\(scene.name): never beyond the peak")
        }
    }

    func testBrightHonorsItsPeakAcrossTheInterface() throws {
        let hdr = resolve(.bright, headroom: 8)
        for name in ["Control bar", "Statistics overlay", "Welcome view"] {
            let scene = try XCTUnwrap(HDRWholeInterface.scenes.first { $0.name == name })
            let reading = try XCTUnwrap(HDRWholeInterface.read(scene, hdr: hdr))
            XCTAssertEqual(reading.onPeak, 2.5, accuracy: 0.1, name)
            XCTAssertGreaterThanOrEqual(reading.share, scene.note == nil ? 0.99 : (scene.minimumShare ?? 0.8), name)
        }
    }

    func testPictureAndSubtitlesAreNotBoosted() throws {
        let hdr = HDRInterface(peak: 4, level: 1, fullPeak: true)
        let cue = [SubtitleCue(start: 0, end: 5, text: "Hello there")]
        let overlay = SubtitleOverlay(cues: cue, videoRect: CGRect(x: 0, y: 0, width: 400, height: 200), scale: 1, style: SubtitleStyle())
        XCTAssertLessThanOrEqual(peak(try render(overlay, hdr, size: CGSize(width: 400, height: 200))), 1.0001, "subtitles stay at SDR white")
    }

    // MARK: Settings wording

    func testSettingsWordingFollowsTheWiderScope() throws {
        let source = try String(contentsOf: Self.sources.appendingPathComponent("Views/SettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("Interface HDR brightness"))
        XCTAssertFalse(source.contains("Interface HDR highlights"))
        XCTAssertTrue(source.contains("whole player interface"))
        XCTAssertTrue(source.contains("Subtitles, the video and the system's own menus are not affected"))
        XCTAssertEqual(source.components(separatedBy: "Interface HDR brightness").count - 1, 3, "label, picker and accessibility label agree")
    }

    func testReportHasAWholeInterfaceSection() {
        let text = HDRInterfaceReport.text()
        XCTAssertTrue(text.contains("Whole interface · Maximum on a simulated 8× display"))
        for scene in HDRWholeInterface.scenes { XCTAssertTrue(text.contains(scene.name), scene.name) }
        XCTAssertTrue(text.contains("(100.0%)"))
    }

    // MARK: Source scan

    static let sources: URL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel")

    /// Files in Views/ that are not part of the player window's interface, and why.
    private static let exemptFiles: [String: String] = [
        "HDRAccent.swift": "the HDR machinery itself",
        "HDRStyle.swift": "the HDR machinery itself",
        "SubtitleStyle.swift": "subtitles are part of the picture and have their own Style tab",
        "SubtitleOverlay.swift": "subtitles are part of the picture",
        "VideoSurface.swift": "the video layer",
        "SettingsView.swift": "the standard Settings window",
        "AudioSettingsPane.swift": "the Audio tab of the standard Settings window",
        "AudioEffectsSettingsSection.swift": "the effects row of the Audio tab of the standard Settings window",
        "OnlineSubtitlesSettings.swift": "a section of the standard Settings window",
        "WhatsNewView.swift": "the standard What's New window",
        "MediaInfoView.swift": "a standard information sheet drawn with system controls",
    ]

    func testPlayerViewsHaveNoRawWhiteOrColorOutsideTheAllowlist() throws {
        let views = Self.sources.appendingPathComponent("Views")
        // The music page (Music/) is part of the player window's interface too.
        let files = try [views, Self.sources.appendingPathComponent("Music")].flatMap { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 10)
        let color = try NSRegularExpression(pattern: #"(?<![\w])\.(white|yellow|red|green|orange|purple|blue|gray|cyan|pink|mint|teal|indigo|brown)\b"#)
        let raw = try NSRegularExpression(pattern: #"\.foregroundColor\(|\.tint\(\.|accentColor|foregroundStyle\(\s*(\.|Color\.)(primary|secondary|tertiary|quaternary)|Color\.(primary|secondary)|NSColor\.|CGColor\("#)
        var problems: [String] = []
        var exempted = 0
        for file in files where Self.exemptFiles[file.lastPathComponent] == nil {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                let code = line.components(separatedBy: " // ").first ?? line
                let range = NSRange(code.startIndex..., in: code)
                guard color.firstMatch(in: code, range: range) != nil || raw.firstMatch(in: code, range: range) != nil else { continue }
                if code.contains(".hdr(") || code.contains("hdr.") || code.contains("HDRForeground") || code.contains(".hdrWhite") || code.contains("HDRTone") { continue }
                if let marker = line.range(of: "HDR-exempt:") {
                    XCTAssertGreaterThan(line[marker.upperBound...].trimmingCharacters(in: .whitespaces).count, 8, "\(file.lastPathComponent):\(i + 1) needs a reason")
                    exempted += 1
                    continue
                }
                problems.append("\(file.lastPathComponent):\(i + 1): \(trimmed)")
            }
        }
        XCTAssertEqual(problems, [], "Raw white or colors in a player view. Use .hdrWhite / .hdr(...) / hdr.white(), or add `// HDR-exempt: <reason>` for a background, scrim, picture or subtitle.")
        XCTAssertLessThan(exempted, 6, "the allowlist stays short")
        for (name, reason) in Self.exemptFiles {
            XCTAssertTrue(FileManager.default.fileExists(atPath: views.appendingPathComponent(name).path), "\(name) (\(reason)) still exists")
        }
    }
}

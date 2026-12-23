import AppKit
import AVFoundation
import CFFmpeg
import CoreMedia
import ImageIO
import XCTest
@testable import Reel

/// Round 7: menus and shortcuts, hover previews, frame export, A–B loop, delays, rotation.
@MainActor
final class BugHunt7Tests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    // MARK: - 1. Menus (the real menu bar, read through `Reel --menus`)

    struct MenuLine { let path: String, shortcut: String, enabled: Bool
        var title: String { path.components(separatedBy: " ▸ ").last ?? path }
        var menu: String { path.components(separatedBy: " ▸ ").first ?? path }
    }

    private static var cachedMenu: [MenuLine]?

    private func menuLines() throws -> [MenuLine] {
        if let cached = Self.cachedMenu { return cached }
        let products = Bundle(for: BugHunt7Tests.self).bundleURL.deletingLastPathComponent()
        let binary = products.appendingPathComponent("Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "no Reel binary next to the tests")
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--menus"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map { line -> MenuLine in
            let parts = line.components(separatedBy: "\t")
            return MenuLine(path: parts[0], shortcut: parts.count > 1 ? parts[1] : "-", enabled: parts.count > 2 && parts[2] == "yes")
        }
        XCTAssertGreaterThan(lines.count, 40, "the menu bar printed too little")
        Self.cachedMenu = lines
        return lines
    }

    func testNoTwoMenuItemsShareAShortcut() throws {
        var seen: [String: String] = [:]
        for line in try menuLines() where line.shortcut != "-" {
            if let other = seen[line.shortcut] { XCTFail("\(line.shortcut) is used by both \(other) and \(line.path)") }
            seen[line.shortcut] = line.path
        }
    }

    func testReelShortcutsDoNotShadowSystemOnes() throws {
        let system: [String: String] = ["⌘W": "Close", "⌘Q": "Quit", "⌘H": "Hide", "⌘M": "Minimize", "⌘F": "Find", "⌘`": "Next Window", "⌘,": "Settings"]
        let lines = try menuLines()
        for line in lines {
            if let name = system[line.shortcut] {
                XCTAssertTrue(line.title.contains(name), "\(line.shortcut) belongs to \(name) but is on \(line.path)")
            }
        }
        // The new shortcuts are where the notes say they are.
        func shortcut(_ title: String) -> String? { lines.first { $0.title == title }?.shortcut }
        XCTAssertEqual(shortcut("Save Current Frame As…"), "⌘S")
        XCTAssertEqual(shortcut("Set Loop Start (A)"), "⌘[")
        XCTAssertEqual(shortcut("Set Loop End (B)"), "⌘]")
        XCTAssertEqual(shortcut("Clear A–B Loop"), "⌘\\")
        XCTAssertEqual(shortcut("Audio Earlier"), "⌥[")
        XCTAssertEqual(shortcut("Audio Later"), "⌥]")
        XCTAssertEqual(shortcut("Reset Audio Delay"), "⌥\\")
        XCTAssertEqual(shortcut("Subtitles Earlier"), "Z")
        XCTAssertEqual(shortcut("Subtitles Later"), "X")
        XCTAssertEqual(shortcut("Reset Subtitle Delay"), "⇧Z")
    }

    func testItemsAreDisabledWithNothingOpen() throws {
        let alwaysOn: Set<String> = ["New Window", "Open…", "Open URL…", "Podcast Feed…", "Browse Network…", "Playlist File…", "Float on Top", "Close", "Close All", "Open Disc…", "Convert…", "Convert Several Files…", "Capture Device…", "From Clipboard"]
        // Open Recent holds the user's own recent files; its rows are theirs, not ours.
        for line in try menuLines() where line.enabled && !line.path.contains("Open Recent") {
            let ours = ["File", "View", "Playback", "Audio", "Subtitles"].contains(line.menu)
            if ours { XCTAssertTrue(alwaysOn.contains(line.title), "\(line.path) is enabled with nothing open") }
        }
    }

    func testMenuTitlesAreUSEnglishTitleCaseWithEllipsisOnlyForDialogs() throws {
        let small: Set<String> = ["a", "an", "and", "in", "on", "of", "to", "the", "for", "or", "at", "with", "from"]
        let dialogs: Set<String> = ["Open…", "Open URL…", "Podcast Feed…", "Browse Network…", "Load Subtitle File…", "Save Current Frame As…", "Generate Subtitles…", "Save Generated Subtitles As…", "Translate Subtitles…", "Save Translated Subtitles As…", "Sync Subtitles to Sound…", "Save Synced Subtitles As…", "Export Captions…", "Go to Time…", "Add Bookmark with Name…", "Export Bookmarks…", "Remove All Bookmarks…", "Video Adjustments…", "Playlist File…", "Open Disc…", "Save Playlist As…", "Find Subtitles Online…", "Equalizer…", "Convert…", "Export Clip…", "Extract Audio…", "Capture Device…", "Stream to Network…", "Cast to Chromecast…", "Animated GIF…", "Find in Transcript…", "Edit Details…", "Install Command Line Tool…", "Choose AirPlay Destination…", "Convert for AirPlay…", "Convert Several Files…", "Convert Playlist…", "Choose Title…"]
        let britishToUS = ["colour", "behaviour", "centre", "grey", "favourite", "metre", "programme", "analyse", "utilisation", "labelled"]
        for line in try menuLines() where line.menu != "Edit" && line.menu != "Window" && line.menu != "Reel" && !line.path.contains("Open Recent") {
            let title = line.title
            if title.hasPrefix("Audio Delay:") || title.hasPrefix("Subtitle Delay:") || title.hasPrefix("Open a video") || title.hasPrefix("Status:") { continue }
            if title.contains("×") || title.first?.isNumber == true { continue }
            for word in britishToUS { XCTAssertFalse(title.lowercased().contains(word), title) }
            if title.hasSuffix("…") { XCTAssertTrue(dialogs.contains(title), "\(title) has an ellipsis but opens no dialog") }
            if dialogs.contains(title) { XCTAssertTrue(title.hasSuffix("…")) }
            let words = title.replacingOccurrences(of: "…", with: "").split(separator: " ").map(String.init)
            for (i, w) in words.enumerated() where i > 0 && !small.contains(w.lowercased()) && !(w == "s" && words[i - 1].first?.isNumber == true) {
                if let first = w.first, first.isLetter { XCTAssertTrue(first.isUppercase, "\"\(title)\" is not title case at \"\(w)\"") }
            }
        }
    }

    final class Counter: NSObject { var hits = 0; @objc func hit(_ sender: Any?) { hits += 1 } }

    /// Typing Z in a text field must type a Z, not fire the bare-letter menu shortcut.
    func testBareLetterShortcutsDoNotFireWhileTyping() throws {
        let app = NSApplication.shared
        let counter = Counter()
        let menu = NSMenu()
        let top = NSMenuItem(); menu.addItem(top)
        let sub = NSMenu(title: "T"); top.submenu = sub
        let item = NSMenuItem(title: "Z", action: #selector(Counter.hit(_:)), keyEquivalent: "z")
        item.keyEquivalentModifierMask = []
        item.target = counter
        sub.addItem(item)
        app.mainMenu = menu
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        window.contentView?.addSubview(field)
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertNotNil(field.currentEditor())
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil, characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6)!
        app.sendEvent(event)
        XCTAssertEqual(counter.hits, 0)
        XCTAssertEqual(field.currentEditor()?.string, "z")
        window.orderOut(nil)
    }

    // MARK: - helpers for files

    private func ffmpeg(_ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "ffmpeg \(args.joined(separator: " "))")
    }

    private func generated(_ name: String, size: String = "320x180", seconds: Double = 6, extra: [String] = [], vf: String? = nil) throws -> URL {
        let url = Fixtures.dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var args = ["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000"]
        if let vf { args += ["-vf", vf] }
        args += ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-keyint_min", "30", "-sc_threshold", "0", "-c:a", "aac"]
        args += extra + ["-t", "\(seconds)", url.path]
        try ffmpeg(args)
        return url
    }

    // MARK: - 2/3. Anamorphic (non-square pixels)

    func testAnamorphicFilesUseTheDisplayAspect() async throws {
        let url = try generated("anamorphic-720x480.mp4", size: "720x480", vf: "setsar=32/27")
        let info = try MediaProbe.probe(url)
        let natural = try XCTUnwrap(info.naturalSize)
        XCTAssertEqual(natural.width / natural.height, 16.0 / 9.0, accuracy: 0.01, "probe's display size")
        for engine in [EngineKind.native, .extended] {
            let full = try await FrameExporter.render(url: url, info: info, engine: engine, seconds: 1)
            XCTAssertEqual(Double(full.image.width) / Double(full.image.height), 16.0 / 9.0, accuracy: 0.02, "saved frame, \(engine)")
            let small = try await FrameExporter.thumbnail(url: url, info: info, engine: engine, seconds: 1)
            XCTAssertEqual(Double(small.image.width) / Double(small.image.height), 16.0 / 9.0, accuracy: 0.03, "preview, \(engine)")
            XCTAssertEqual(max(small.image.width, small.image.height), ThumbnailProvider.previewDimension, "\(engine)")
        }
    }

    private func prefs(_ mode: EngineSelector.Mode) -> Preferences {
        let name = "ReelHunt7-\(UUID().uuidString)"
        let defaults = MemoryDefaults()
        defaults.removePersistentDomain(forName: name)
        let p = Preferences(defaults: defaults)
        p.engineMode = mode
        p.resumePlayback = false
        return p
    }

    private func ready(_ url: URL, _ mode: EngineSelector.Mode) -> PlayerModel {
        let model = PlayerModel(preferences: prefs(mode))
        model.open(url, autoplay: false)
        spin(10) { model.status == .ready }
        return model
    }

    // MARK: - 6. Rotation keeps color tags

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func rotated(_ source: URL, degrees: Int, name: String) throws -> URL {
        let out = Fixtures.dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: out.path) {
            try ffmpeg(["-display_rotation", "\(degrees)", "-i", source.path, "-c", "copy", out.path])
        }
        return out
    }

    /// First decoded buffer of the file through the same demuxer + decoder the extended engine uses.
    private func firstBuffer(_ url: URL, hardware: Bool = true) throws -> CVPixelBuffer {
        let demuxer = try Demuxer(url: url)
        let info = MediaProbe.refined(demuxer.info, using: demuxer)
        let video = try XCTUnwrap(info.primaryVideo)
        demuxer.setActiveStreams([video.index])
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(video.index), timeBase: demuxer.timeBase(video.index),
                                       frameRate: demuxer.averageFrameRate(video.index), startOffsetSeconds: demuxer.startOffsetSeconds,
                                       hardware: hardware, containerColor: video.hdr)
        for _ in 0..<400 {
            guard case .packet(let packet) = demuxer.readPacket() else { break }
            guard packet.streamIndex == video.index else { continue }
            _ = decoder.send(packet)
            while case .frame(let output) = decoder.receive() {
                return try XCTUnwrap(CMSampleBufferGetImageBuffer(output.sampleBuffer))
            }
        }
        XCTFail("no frame decoded from \(url.lastPathComponent)")
        throw CancellationError()
    }

    func testRotatedHDRFramesKeepTheirColorTags() throws {
        for (name, transfer) in [("hdr10-pq.mp4", kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ), ("bands-hlg.mp4", kCVImageBufferTransferFunction_ITU_R_2100_HLG)] {
            for degrees in [90, 180, 270, -90] {
                let url = try rotated(fixture(name), degrees: degrees, name: "hunt7-\(degrees)-\(name)")
                let plain = try firstBuffer(fixture(name))
                let buffer = try firstBuffer(url)
                let sideways = abs(degrees) % 180 == 90
                XCTAssertEqual(CVPixelBufferGetWidth(buffer), sideways ? CVPixelBufferGetHeight(plain) : CVPixelBufferGetWidth(plain), "\(name) \(degrees)")
                for key in [kCVImageBufferTransferFunctionKey, kCVImageBufferColorPrimariesKey, kCVImageBufferYCbCrMatrixKey] {
                    let a = CVBufferCopyAttachment(plain, key, nil) as? String
                    let b = CVBufferCopyAttachment(buffer, key, nil) as? String
                    XCTAssertNotNil(a)
                    XCTAssertEqual(b, a, "\(name) rotated \(degrees): \(key)")
                }
                XCTAssertEqual(CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String, transfer as String)
                XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), CVPixelBufferGetPixelFormatType(plain), "10-bit stays 10-bit")
                XCTAssertEqual(CVBufferCopyAttachment(buffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil) as? Data,
                               CVBufferCopyAttachment(plain, kCVImageBufferMasteringDisplayColorVolumeKey, nil) as? Data, "mastering display \(name) \(degrees)")
                XCTAssertEqual(CVBufferCopyAttachment(buffer, kCVImageBufferContentLightLevelInfoKey, nil) as? Data,
                               CVBufferCopyAttachment(plain, kCVImageBufferContentLightLevelInfoKey, nil) as? Data, "light level \(name) \(degrees)")
            }
        }
    }

    func testRotatedSoftwareDecodedFramesKeepTheirTags() throws {
        // hdr10-pq.mkv through the software path: hardware: false.
        let url = try rotated(fixture("hdr10-tagged.mkv"), degrees: 90, name: "hunt7-90-hdr10-tagged.mkv")
        let plain = try firstBuffer(fixture("hdr10-tagged.mkv"), hardware: false)
        let buffer = try firstBuffer(url, hardware: false)
        XCTAssertEqual(CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(plain))
        XCTAssertEqual(CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String,
                       CVBufferCopyAttachment(plain, kCVImageBufferTransferFunctionKey, nil) as? String)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), CVPixelBufferGetPixelFormatType(plain))
    }

    // MARK: - 5. Delays

    func testRememberedAudioDelaySurvivesTheNativeToExtendedFallback() throws {
        let url = try generated("hunt7-fallback.mkv", seconds: 4)
        let preferences = prefs(.native)    // AVFoundation cannot open Matroska: the model falls back to the extended engine
        preferences.rememberTracks = true
        preferences.updateRememberedTracks(for: url) { $0.audioDelay = 0.2; $0.subtitleDelay = 0.5 }
        let model = PlayerModel(preferences: preferences)
        model.open(url, autoplay: false)
        spin(15) { model.status == .ready && model.engine is HybridEngine }
        XCTAssertTrue(model.engine is HybridEngine, "fell back to the extended engine")
        XCTAssertEqual(model.audioDelay, 0.2, accuracy: 0.001, "remembered audio delay")
        XCTAssertEqual((model.engine as? HybridEngine)?.audioDelay ?? 0, 0.2, accuracy: 0.001, "applied by the engine that plays")
        XCTAssertEqual(model.subtitleDelay, 0.5, accuracy: 0.001)
        model.shutdown()
    }

    func testDelaysDoNotLeakToTheNextFile() throws {
        let a = try generated("hunt7-leak-a.mkv", seconds: 4), b = try generated("hunt7-leak-b.mkv", seconds: 4)
        let preferences = prefs(.extended)
        preferences.rememberTracks = true
        preferences.carrySeriesChoices = false   // the per-video rule; carrying to the next episode of a folder is tested in SeriesMemoryTests
        let model = PlayerModel(preferences: preferences)
        model.open(a, autoplay: false)
        spin(10) { model.status == .ready }
        model.setAudioDelay(0.35); model.setSubtitleDelay(-1.2)
        XCTAssertEqual(model.audioDelay, 0.35, accuracy: 0.001)
        XCTAssertEqual(model.subtitleDelay, -1.2, accuracy: 0.001)
        model.open(b, autoplay: false)
        XCTAssertEqual(model.audioDelay, 0)
        XCTAssertEqual(model.subtitleDelay, 0)
        spin(10) { model.status == .ready }
        XCTAssertEqual((model.engine as? HybridEngine)?.audioDelay, 0, "the engine of the new file starts without delay")
        model.open(a, autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertEqual((model.engine as? HybridEngine)?.audioDelay ?? -1, 0.35, accuracy: 0.001, "a comes back with its own delay")
        // Limits and grid.
        model.setAudioDelay(99); XCTAssertEqual(model.audioDelay, 5)
        model.setAudioDelay(-99); XCTAssertEqual(model.audioDelay, -5)
        model.setSubtitleDelay(1e6); XCTAssertEqual(model.subtitleDelay, 60)
        model.shutdown()
    }

    // MARK: - 3. Frames at the edges

    func testFramesAtTheVeryStartAndVeryEnd() async throws {
        for (name, engine) in [("hunt7-edge.mp4", EngineKind.native), ("hunt7-edge.mkv", .extended)] {
            let url = try generated(name, seconds: 5)
            let info = try MediaProbe.probe(url)
            for t in [-3.0, 0.0, info.duration - 0.01, info.duration, info.duration + 5] {
                do {
                    let frame = try await FrameExporter.render(url: url, info: info, engine: engine, seconds: t)
                    XCTAssertEqual(frame.image.width, 320, "\(engine) at \(t)")
                    if t >= info.duration - 0.01 { XCTAssertGreaterThan(frame.time ?? 0, info.duration - 0.2, "last frame, \(engine) at \(t)") }
                } catch { XCTFail("\(engine) at \(t): \(error)") }
                do {
                    let small = try await FrameExporter.thumbnail(url: url, info: info, engine: engine, seconds: t)
                    XCTAssertEqual(small.image.width, 320, "preview \(engine) at \(t)")
                } catch { XCTFail("preview \(engine) at \(t): \(error)") }
            }
        }
    }

    func testFrameFileNamesAreAlwaysUsable() {
        let long = String(repeating: "A very long title ", count: 30)
        let name = FrameExporter.fileName(title: long, seconds: 3723.5, ext: "heic")
        XCTAssertLessThanOrEqual(name.utf8.count, 255, "file names longer than 255 bytes cannot be saved")
        XCTAssertTrue(name.hasSuffix(" 1-02-03.500.heic"), "the timecode and extension survive: \(name)")
        let cjk = FrameExporter.fileName(title: String(repeating: "映画のタイトル", count: 30), seconds: 5, ext: "png")
        XCTAssertLessThanOrEqual(cjk.utf8.count, 255)
        XCTAssertNotNil(cjk.data(using: .utf8).flatMap { String(data: $0, encoding: .utf8) })
        XCTAssertFalse(FrameExporter.fileName(title: ".hidden movie", seconds: 5, ext: "png").hasPrefix("."), "no hidden files")
        XCTAssertFalse(FrameExporter.fileName(title: "Line\nbreak\u{0}", seconds: 5, ext: "png").contains(where: { $0.isNewline || $0 == "\u{0}" }))
        XCTAssertEqual(FrameExporter.fileName(title: "..", seconds: 5, ext: "png"), "Frame 00-05.000.png")
    }

    func testHDRHEICIsTenBitAndTaggedPQ() async throws {
        for name in ["hdr10-pq.mp4", "bands-hlg.mp4"] {
            let url = fixture(name)
            let info = try MediaProbe.probe(url)
            let frame = try await FrameExporter.render(url: url, info: info, engine: EngineSelector.choose(for: info), seconds: 1, wantsHDRData: true)
            let heic = try XCTUnwrap(frame.hdrHEIC, name)
            let file = Fixtures.dir.appendingPathComponent("hunt7-\(name).heic")
            try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
            try heic.write(to: file)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
            process.arguments = ["-g", "all", file.path]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            let source = CGImageSourceCreateWithURL(file as CFURL, nil)
            let props = CGImageSourceCopyPropertiesAtIndex(source!, 0, nil) as? [CFString: Any]
            XCTAssertEqual(props?[kCGImagePropertyDepth] as? Int, 10, "\(name) must be 10-bit: \(props ?? [:])")
            XCTAssertTrue(text.contains("BT.2020 Primaries; PQ"), "\(name) must be tagged BT.2020 PQ:\n\(text)")
        }
    }

    private func quadrants(_ image: CGImage) -> [Double] {
        let w = 8, h = 8
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        func mean(_ xs: Range<Int>, _ ys: Range<Int>) -> Double {
            var sum = 0.0
            for y in ys { for x in xs { let i = (y * w + x) * 4; sum += 0.2126 * Double(bytes[i]) + 0.7152 * Double(bytes[i + 1]) + 0.0722 * Double(bytes[i + 2]) } }
            return sum / Double(xs.count * ys.count)
        }
        return [mean(0..<4, 0..<4), mean(4..<8, 0..<4), mean(0..<4, 4..<8), mean(4..<8, 4..<8)]
    }

    func testRotatedFramesAgreeBetweenBackendsForEveryAngle() async throws {
        let source = try generated("hunt7-rotsrc.mp4", seconds: 4)
        for degrees in [90, 180, 270, -90] {
            let url = try rotated(source, degrees: degrees, name: "hunt7-rotframe\(degrees).mp4")
            let info = try MediaProbe.probe(url)
            let native = try await FrameExporter.render(url: url, info: info, engine: .native, seconds: 1)
            let ffmpeg = try await FrameExporter.render(url: url, info: info, engine: .extended, seconds: 1)
            XCTAssertEqual(native.image.width, ffmpeg.image.width, "\(degrees)")
            XCTAssertEqual(native.image.height, ffmpeg.image.height, "\(degrees)")
            let n = quadrants(native.image), f = quadrants(ffmpeg.image)
            for i in 0..<4 { XCTAssertEqual(n[i], f[i], accuracy: 30, "\(degrees)° quadrant \(i): native \(n) vs extended \(f)") }
            // The window uses the same turned size.
            XCTAssertEqual(info.naturalSize?.width, abs(degrees) % 180 == 90 ? 180 : 320, "\(degrees)")
        }
    }

    func testTinyAndHugeVideosGetPreviewsAndFrames() async throws {
        for (size, wide) in [("16x16", 16), ("7680x4320", 7680)] {
            for ext in ["mp4", "mkv"] {
                let url = try generated("hunt7-\(size).\(ext)", size: size, seconds: 2, extra: ["-r", "10"])
                let info = try MediaProbe.probe(url)
                // AVFoundation refuses a 16x16 picture and 8K H.264; the player falls back to the extended engine for them.
                for engine in [EngineKind.extended] {
                    let small = try await FrameExporter.thumbnail(url: url, info: info, engine: engine, seconds: 0.5)
                    XCTAssertEqual(small.image.width, min(wide, ThumbnailProvider.previewDimension), "preview \(size) \(ext) \(engine)")
                    let full = try await FrameExporter.render(url: url, info: info, engine: engine, seconds: 1)
                    XCTAssertEqual(full.image.width, wide, "frame \(size) \(ext) \(engine)")
                }
            }
        }
    }

    func testShutdownSilencesAnInFlightPreview() throws {
        let url = try generated("hunt7-shut.mkv", seconds: 8)
        let info = try MediaProbe.probe(url)
        for engine in [EngineKind.native, .extended] {
            let provider = try XCTUnwrap(ThumbnailProvider(url: url, info: info, engine: engine, duration: 8))
            var calls = 0
            provider.request(at: 4) { _ in calls += 1 }
            spin(0.1)
            provider.shutdown()
            let delivered = calls, generated = provider.generatedCount   // a fast machine may have answered already
            spin(2)
            XCTAssertEqual(calls, delivered, "\(engine): a preview must not arrive after the provider was shut down")
            XCTAssertEqual(provider.generatedCount, generated, "\(engine)")
        }
    }

    func testPreviewOfAFileDeletedMidRequestFailsQuietly() throws {
        for ext in ["mp4", "mkv"] {
            let original = try generated("hunt7-del.\(ext)", seconds: 6)
            let copy = Fixtures.dir.appendingPathComponent("hunt7-del-copy.\(ext)")
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: original, to: copy)
            let info = try MediaProbe.probe(copy)
            let provider = try XCTUnwrap(ThumbnailProvider(url: copy, info: info, engine: ext == "mp4" ? .native : .extended, duration: 6))
            try FileManager.default.removeItem(at: copy)
            var calls = 0
            provider.request(at: 3) { _ in calls += 1 }
            spin(2)
            XCTAssertEqual(calls, 0)
            // A request for the same spot is retried later (pointer leaves and comes back), not stuck forever.
            provider.cancel()
            try FileManager.default.copyItem(at: original, to: copy)
            provider.request(at: 3) { _ in calls += 1 }
            spin(6) { calls == 1 }
            XCTAssertEqual(calls, 1, "\(ext): once the file is back, the preview works again")
            provider.shutdown()
        }
    }

    func testWindowSizeFollowsTheDisplayAspectOfAnamorphicFiles() throws {
        let url = try generated("anamorphic-720x480.mp4", size: "720x480", vf: "setsar=32/27")
        let remuxed = try Fixtures.transcode(url, to: "anamorphic-720x480.mkv", ["-c", "copy"])
        for (file, mode) in [(url, EngineSelector.Mode.native), (remuxed, .extended)] {
            let model = ready(file, mode)
            spin(2) { model.naturalSize != .zero }
            XCTAssertEqual(model.naturalSize.width / model.naturalSize.height, 16.0 / 9.0, accuracy: 0.02, "\(mode): window aspect")
            model.shutdown()
        }
    }

    func testRotatedAnamorphicWindowAspect() throws {
        let source = try generated("anamorphic-720x480.mp4", size: "720x480", vf: "setsar=32/27")
        let turned = try rotated(source, degrees: 90, name: "hunt7-anamorphic-rot90.mp4")
        let remuxed = try Fixtures.transcode(turned, to: "hunt7-anamorphic-rot90.mkv", ["-c", "copy"])
        for (file, mode) in [(turned, EngineSelector.Mode.native), (remuxed, .extended)] {
            let model = ready(file, mode)
            spin(2) { model.naturalSize != .zero }
            XCTAssertEqual(model.naturalSize.width / model.naturalSize.height, 9.0 / 16.0, accuracy: 0.02, "\(mode): a turned 16:9 picture is 9:16 on screen")
            model.shutdown()
        }
    }

    func testRotatedWindowShapeIsRightBeforeAndAfterTheFirstFrame() throws {
        let plain = try rotated(try generated("hunt7-rotsrc.mp4", seconds: 4), degrees: 90, name: "hunt7-rotshape.mp4")
        let mkv = try Fixtures.transcode(plain, to: "hunt7-rotshape.mkv", ["-c", "copy"])
        let model = ready(mkv, .extended)
        XCTAssertEqual(model.naturalSize.width, 180, accuracy: 0.5, "a 320x180 clip turned 90 degrees opens in a portrait window")
        XCTAssertEqual(model.naturalSize.height, 320, accuracy: 0.5)
        model.seek(to: 1); model.play(); spin(1)
        XCTAssertEqual(model.engine?.naturalSize.width ?? 0, 180, accuracy: 0.5, "and stays that way once frames are decoded")
        model.shutdown()
    }

    func testPreviewOfThePreviousVideoNeverShowsOnTheNextOne() throws {
        let a = try generated("hunt7-prev-a.mkv", seconds: 8), b = try generated("hunt7-prev-b.mkv", seconds: 8, extra: ["-vf", "negate"])
        for mode in [EngineSelector.Mode.extended, .native] {
            let model = ready(mode == .native ? try Fixtures.transcode(a, to: "hunt7-prev-a.mp4", ["-c", "copy"]) : a, mode)
            model.hoverTimeline(at: 4)
            spin(6) { model.hoverThumbnail != nil }
            XCTAssertNotNil(model.hoverThumbnail, "\(mode)")
            // A request is in flight for a new spot when the next file opens.
            model.hoverTimeline(at: 6)
            model.open(mode == .native ? try Fixtures.transcode(b, to: "hunt7-prev-b.mp4", ["-c", "copy"]) : b, autoplay: false)
            XCTAssertNil(model.hoverThumbnail, "\(mode): the old picture goes away with the old file")
            spin(3)
            XCTAssertNil(model.hoverThumbnail, "\(mode): a late preview of the old file must not appear on the new one")
            model.shutdown()
        }
    }
}

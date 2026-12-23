import CFFmpeg
import CoreGraphics
import ImageIO
import Network
import XCTest
@testable import Reel

/// Lane C2: what Reel writes and sends has values and labels that agree (audit-HDR findings 4, 5, 2, 9, 8). Every check is a number: known
/// patches go in, the decoded codes and the tags of what comes out are read with the ffmpeg command line.
final class HuntC2ColorTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func bundled(_ name: String) -> URL { root.appendingPathComponent("Fixtures/\(name)") }
    private var scratch: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-huntc2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    // MARK: Tools

    @discardableResult
    private func tool(_ path: String, _ args: [String]) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, args.joined(separator: " "))
        return data
    }

    private func ffmpeg(_ args: [String]) throws { try tool(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y"] + args) }

    /// A short video made from a lavfi source.
    private func make(_ name: String, source: String, _ args: [String], seconds: Double = 2) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try ffmpeg(["-f", "lavfi", "-i", source] + args + ["-t", "\(seconds)", url.path])
        // A file written a moment ago looks like a recording in progress.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }

    private struct Tags { var pix = "", matrix = "", transfer = "", primaries = "", range = "", codec = "", width = 0, height = 0 }

    private func tags(_ url: URL) throws -> Tags {
        let text = String(decoding: try tool(Fixtures.ffmpeg.replacingOccurrences(of: "ffmpeg", with: "ffprobe"),
                                             ["-v", "error", "-select_streams", "v:0", "-show_entries",
                                              "stream=codec_name,pix_fmt,color_space,color_transfer,color_primaries,color_range,width,height", "-of", "default=nw=1", url.path]), as: UTF8.self)
        var v: [String: String] = [:]
        for line in text.split(separator: "\n") { let p = line.split(separator: "=", maxSplits: 1); if p.count == 2 { v[String(p[0])] = String(p[1]) } }
        return Tags(pix: v["pix_fmt"] ?? "", matrix: v["color_space"] ?? "unknown", transfer: v["color_transfer"] ?? "unknown", primaries: v["color_primaries"] ?? "unknown",
                    range: v["color_range"] ?? "unknown", codec: v["codec_name"] ?? "", width: Int(v["width"] ?? "") ?? 0, height: Int(v["height"] ?? "") ?? 0)
    }

    /// One decoded picture in the file's own pixel format (nothing is converted), as planes of codes scaled to the 8-bit scale.
    private struct Picture {
        var tags: Tags
        var luma: [Double], cb: [Double], cr: [Double]
        var width: Int, height: Int
        var full: Bool { tags.range == "pc" || tags.pix.hasPrefix("yuvj") }
        func y(_ fx: Double, _ fy: Double) -> Double { luma[Int(fy * Double(height)) * width + Int(fx * Double(width))] }
        func yuv(_ fx: Double, _ fy: Double) -> (Double, Double, Double) {
            let at = Int(fy * Double(height / 2)) * (width / 2) + Int(fx * Double(width / 2))
            return (y(fx, fy), cb[at], cr[at])
        }
        /// Luma on the 0...255 scale the file's own range label gives it: what a player shows.
        func shown(_ fx: Double, _ fy: Double) -> Double { full ? y(fx, fy) : (y(fx, fy) - 16) * 255 / 219 }
    }

    private func picture(_ url: URL, at seconds: Double = 0.5) throws -> Picture {
        let t = try tags(url)
        let deep = t.pix.contains("10")
        let data = [UInt8](try tool(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-ss", "\(seconds)", "-i", url.path, "-frames:v", "1", "-pix_fmt", t.pix, "-f", "rawvideo", "-"]))
        let n = t.width * t.height, c = (t.width / 2) * (t.height / 2)
        let bytes = deep ? 2 : 1
        try reelSkipIf(data.count < (n + 2 * c) * bytes, "ffmpeg gave no picture")
        func plane(_ start: Int, _ count: Int) -> [Double] {
            (0..<count).map { i in deep ? Double(Int(data[(start + i) * 2]) | Int(data[(start + i) * 2 + 1]) << 8) / 4 : Double(data[start + i]) }
        }
        return Picture(tags: t, luma: plane(0, n), cb: plane(n, c), cr: plane(n + c, c), width: t.width, height: t.height)
    }

    private func convert(_ source: URL, _ preset: ConvertPreset, tweak: (inout ConvertRequest) -> Void = { _ in }) throws -> URL {
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("out-\(UUID().uuidString.prefix(8)).mp4"), preset: preset)
        request.container = .mp4
        tweak(&request)
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        return try MediaConverter(request: request, info: info, plan: plan).run().url
    }

    private func stream(_ url: URL, look: OutputPictureStage.Look = .init(), h264Only: Bool = false, forceEncode: Bool = false) async throws -> (URL, StreamPlan) {
        let info = try MediaProbe.probe(url)
        let plan = StreamPlan.make(info: info, forceEncode: forceEncode, look: look, h264Only: h264Only)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: false)
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        try reelSkipIf(!session.productionStats.finished, "the stream did not finish in time on a loaded Mac")
        XCTAssertNil(session.productionStats.failure)
        let base = try XCTUnwrap(session.pageURL)
        let (list, _) = try await URLSession.shared.data(from: base.appendingPathComponent("index.m3u8"))
        var data = try await URLSession.shared.data(from: base.appendingPathComponent("init.mp4")).0
        for line in String(decoding: list, as: UTF8.self).split(separator: "\n") where line.hasPrefix("seg") {
            data.append(try await URLSession.shared.data(from: base.appendingPathComponent(String(line))).0)
        }
        let out = scratch.appendingPathComponent("stream-\(UUID().uuidString.prefix(8)).mp4")
        try data.write(to: out)
        return (out, plan)
    }

    private let turned = OutputPictureStage.Look(picture: ConvertPicture(rotationDegrees: 180))

    private func assertSameCodes(_ a: Picture, _ b: Picture, tolerance: Double = 3, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let x = a.yuv(0.5, 0.5), y = b.yuv(0.5, 0.5)
        XCTAssertEqual(x.0, y.0, accuracy: tolerance, "\(what): Y", file: file, line: line)
        XCTAssertEqual(x.1, y.1, accuracy: tolerance, "\(what): Cb", file: file, line: line)
        XCTAssertEqual(x.2, y.2, accuracy: tolerance, "\(what): Cr", file: file, line: line)
    }

    // MARK: 4. SD and BT.2020 SDR keep their colors (values and matrix label)

    /// A flat saturated red, written with the named matrix; `tagged` false strips the labels (an ordinary old SD file).
    private func red(_ name: String, matrix: String, primaries: String, transfer: String = "bt709", tagged: Bool = true) throws -> URL {
        var args = ["-vf", "scale=out_color_matrix=\(matrix):out_range=tv,format=yuv420p", "-c:v", "libx264", "-crf", "6", "-preset", "veryfast"]
        let space = matrix == "bt2020" ? "bt2020nc" : "smpte170m"
        if tagged { args += ["-colorspace", space, "-color_primaries", primaries, "-color_trc", transfer] }
        else { args += ["-bsf:v", "h264_metadata=matrix_coefficients=2:colour_primaries=2:transfer_characteristics=2"] }
        return try make(name, source: "color=c=0xC81414:size=640x480:rate=30", args)
    }

    private func sdSources() throws -> [(URL, Set<String>)] {
        [(try red("sd-601.mp4", matrix: "bt601", primaries: "smpte170m"), ["smpte170m", "bt470bg"]),
         (try red("sd-untagged.mp4", matrix: "bt601", primaries: "smpte170m", tagged: false), ["smpte170m", "bt470bg"]),
         (try red("sd-2020.mp4", matrix: "bt2020", primaries: "bt2020", transfer: "bt2020-10"), ["bt2020nc"])]
    }

    func testATurnedSDStreamKeepsItsColors() async throws {
        for (source, matrices) in try sdSources() {
            let original = try picture(source)
            let (out, _) = try await stream(source, look: turned)
            let made = try picture(out)
            assertSameCodes(original, made, source.lastPathComponent)
            XCTAssertTrue(matrices.contains(made.tags.matrix), "\(source.lastPathComponent): matrix label \(made.tags.matrix)")
        }
    }

    func testATurnedSDConversionKeepsItsColors() throws {
        for (source, matrices) in try sdSources() {
            let original = try picture(source)
            let made = try picture(try convert(source, .appleHEVC) { $0.picture = ConvertPicture(rotationDegrees: 180) })
            assertSameCodes(original, made, source.lastPathComponent)
            XCTAssertTrue(matrices.contains(made.tags.matrix), "\(source.lastPathComponent): matrix label \(made.tags.matrix)")
        }
    }

    func testATurnedSDGIFKeepsItsColors() throws {
        func center(_ url: URL) throws -> [Double] {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let w = image.width, h = image.height
            var data = [UInt8](repeating: 0, count: w * h * 4)
            let context = try XCTUnwrap(CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            var sum = [0.0, 0.0, 0.0]
            for y in (h / 2 - 16)..<(h / 2 + 16) { for x in (w / 2 - 16)..<(w / 2 + 16) { for c in 0..<3 { sum[c] += Double(data[(y * w + x) * 4 + c]) } } }
            return sum.map { $0 / 1024 }
        }
        for (source, _) in try sdSources() {
            func gif(_ picture: ConvertPicture) throws -> URL {
                let out = scratch.appendingPathComponent("\(UUID().uuidString).gif")
                var options = GifExporter.Options()
                options.width = 320; options.frameRate = 10; options.start = 0.2; options.end = 0.8; options.picture = picture
                _ = try GifExporter(source: source, destination: out, options: options).run()
                return out
            }
            let plain = try center(try gif(.neutral)), made = try center(try gif(ConvertPicture(rotationDegrees: 180)))
            for c in 0..<3 { XCTAssertEqual(made[c], plain[c], accuracy: 6, "\(source.lastPathComponent) channel \(c): \(made) against \(plain)") }
        }
    }

    // MARK: 5. A full-range source streamed converted: the label matches the values

    /// Black left half, white right half, full range.
    private func halves(_ name: String, _ codec: [String]) throws -> URL {
        try make(name, source: "nullsrc=s=640x480:r=30,format=yuvj420p,geq=lum='if(lt(X,320),0,255)':cb=128:cr=128",
                 codec + ["-pix_fmt", "yuvj420p", "-color_range", "pc"])
    }

    private func assertBlackAndWhite(_ p: Picture, leftIsWhite: Bool, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(p.shown(0.25, 0.5), leftIsWhite ? 255 : 0, accuracy: 3, "\(what): left half, range \(p.tags.range) code \(p.y(0.25, 0.5))", file: file, line: line)
        XCTAssertEqual(p.shown(0.75, 0.5), leftIsWhite ? 0 : 255, accuracy: 3, "\(what): right half, range \(p.tags.range) code \(p.y(0.75, 0.5))", file: file, line: line)
    }

    func testATurnedFullRangeStreamSaysTheRangeItsValuesHave() async throws {
        let h264 = try halves("full.mp4", ["-c:v", "libx264", "-crf", "8", "-preset", "veryfast"])
        let (out, _) = try await stream(h264, look: turned)
        assertBlackAndWhite(try picture(out), leftIsWhite: true, "turned H.264")
    }

    func testAMotionJPEGStreamSaysTheRangeItsValuesHave() async throws {
        let mjpeg = try halves("full.avi", ["-c:v", "mjpeg", "-q:v", "2"])
        let (out, _) = try await stream(mjpeg)
        assertBlackAndWhite(try picture(out), leftIsWhite: false, "Motion JPEG")
    }

    func testAnUnchangedFullRangeStreamConvertedSaysTheRangeItsValuesHave() async throws {
        let h264 = try halves("full-forced.mp4", ["-c:v", "libx264", "-crf", "8", "-preset", "veryfast"])
        let (out, _) = try await stream(h264, forceEncode: true)
        assertBlackAndWhite(try picture(out), leftIsWhite: false, "forced H.264")
    }

    private let bandColumns = [1.0 / 6, 0.5, 5.0 / 6]

    // MARK: 2. A receiver without HDR gets standard range, and the sheet says so

    func testTheH264OnlyPlanForAnHDRFilmSaysStandardRange() throws {
        let info = try MediaProbe.probe(bundled("bands-hdr10.mp4"))
        let plan = StreamPlan.make(info: info, h264Only: true)
        XCTAssertFalse(plan.notes.contains("HDR stays HDR."), "\(plan.notes)")
        XCTAssertTrue(plan.notes.contains { $0.contains("standard range") }, "\(plan.notes)")
        XCTAssertTrue(StreamPlan.make(info: info).notes.contains("HDR stays HDR."))
        let chromecast = try XCTUnwrap(CastReceiverProfile.profile(model: "Chromecast")).assess(info)
        XCTAssertTrue(chromecast.warning?.contains("standard range") == true, "\(chromecast.warning ?? "no warning")")
    }

    func testAnHDRFilmForAnH264ReceiverIsToneMapped() async throws {
        let source = bundled("bands-hdr10.mp4")
        let reference = try picture(try convert(source, .appleH264)), original = try picture(source)
        for look in [OutputPictureStage.Look(), turned] {
            let (out, _) = try await stream(source, look: look, h264Only: true)
            let made = try picture(out)
            XCTAssertEqual(made.tags.codec, "h264")
            XCTAssertEqual(made.tags.transfer, "bt709", "\(made.tags)")
            XCTAssertEqual(made.tags.matrix, "bt709")
            XCTAssertEqual(made.tags.primaries, "bt709")
            // Against the converter's standard-range file, band by band (203, 1000 and 4000 nits).
            var fromSource = 0.0
            for column in bandColumns {
                let at = look.isNeutral ? column : 1 - column
                XCTAssertEqual(made.y(at, 0.5), reference.y(column, 0.5), accuracy: 6, "turned \(!look.isNeutral), at \(column)")
                fromSource = max(fromSource, abs(made.y(at, 0.5) - original.y(column, 0.5)))
            }
            XCTAssertGreaterThan(fromSource, 15, "these are the PQ codes themselves, not a converted picture")
        }
    }

    // MARK: 9. Full range from a software decoder keeps both ends through the picture stage

    func testATurnedFullRangeConversionKeepsItsDarkestAndBrightestParts() throws {
        let ramp = try make("ramp.avi", source: "nullsrc=s=640x480:r=30,format=yuvj420p,geq=lum='X*255/639':cb=128:cr=128",
                            ["-c:v", "mjpeg", "-q:v", "2", "-pix_fmt", "yuvj420p", "-color_range", "pc"])
        let original = try picture(ramp)
        let made = try picture(try convert(ramp, .appleHEVC) { $0.picture = ConvertPicture(rotationDegrees: 180) })
        for x in [0.01, 0.04, 0.08, 0.5, 0.92, 0.96, 0.99] {
            XCTAssertEqual(made.shown(1 - x - 0.0015, 0.5), original.shown(x, 0.5), accuracy: 4, "at \(x): \(made.tags.range)")
        }
    }

    // MARK: 8. HDR named only by the container

    /// HEVC whose pictures name no colors, with the Matroska file still naming them.
    private func containerOnlyHDR() throws -> URL {
        let url = scratch.appendingPathComponent("container-only.mkv")
        try ffmpeg(["-i", bundled("hdr10-tagged.mkv").path, "-map", "0:v", "-c", "copy",
                    "-bsf:v", "hevc_metadata=colour_primaries=2:transfer_characteristics=2:matrix_coefficients=2", url.path])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }

    func testContainerOnlyHDRIsReportedAsHDR() throws {
        XCTAssertEqual(try MediaProbe.probe(try containerOnlyHDR()).primaryVideo?.hdr.format, .hdr10)
    }

    func testContainerOnlyHDRIsToneMappedLikeAnyOtherHDR() throws {
        // At one second nothing moves under the points; at half a second an edge passes the first one, where the compression alone makes several levels.
        let reference = try picture(try convert(bundled("hdr10-tagged.mkv"), .appleH264), at: 1)
        let made = try picture(try convert(try containerOnlyHDR(), .appleH264), at: 1)
        XCTAssertEqual(made.tags.transfer, "bt709")
        for x in [0.1, 0.3, 0.5, 0.7, 0.9] { XCTAssertEqual(made.y(x, 0.3), reference.y(x, 0.3), accuracy: 6, "at \(x)") }
    }

    func testContainerOnlyHDRKeepsItsTagsInAConvertedStream() async throws {
        let (out, _) = try await stream(try containerOnlyHDR(), look: turned)
        let t = try tags(out)
        XCTAssertEqual(t.transfer, "smpte2084", "\(t)")
        XCTAssertEqual(t.primaries, "bt2020")
        XCTAssertEqual(t.matrix, "bt2020nc")
    }

    /// The fixture names PQ in its pictures and only the matrix in its container: the stream's labels must still say PQ.
    func testHDRNamedOnlyByThePicturesKeepsItsTagsInAConvertedStream() async throws {
        let (out, _) = try await stream(bundled("hdr10-pq.mkv"), look: turned)
        let t = try tags(out)
        XCTAssertEqual(t.transfer, "smpte2084", "\(t)")
        XCTAssertEqual(t.primaries, "bt2020")
    }

    // MARK: Found by the check: neighbors of 4, 5, 8 and the sheet

    /// The colors at the center as the file's own labels give them, on the 0...255 scale (luma from black to white, chroma around 0).
    private func shownColor(_ p: Picture) -> [Double] {
        let c = p.yuv(0.5, 0.5), k = p.full ? 1 : 255.0 / 224
        return [p.shown(0.5, 0.5), (c.1 - 128) * k, (c.2 - 128) * k]
    }

    /// Motion JPEG names its matrix with code 5, which Core Image does not know under the name CoreVideo gives it.
    func testATurnedMotionJPEGKeepsItsColors() async throws {
        let source = try make("red.avi", source: "color=c=0xC81414:size=640x480:rate=30",
                              ["-vf", "scale=out_color_matrix=bt601:out_range=pc,format=yuvj420p", "-c:v", "mjpeg", "-q:v", "2", "-color_range", "pc"])
        let original = shownColor(try picture(source))
        let streamed = try await stream(source, look: turned).0
        for (what, file) in [("Convert", try convert(source, .appleHEVC) { $0.picture = ConvertPicture(rotationDegrees: 180) }), ("stream", streamed)] {
            for (a, b) in zip(original, shownColor(try picture(file))) { XCTAssertEqual(a, b, accuracy: 4, what) }
        }
        func gif(_ look: ConvertPicture) throws -> [UInt8] {
            let out = scratch.appendingPathComponent("\(UUID().uuidString).gif")
            var options = GifExporter.Options()
            options.width = 320; options.frameRate = 10; options.start = 0.2; options.end = 0.8; options.picture = look
            _ = try GifExporter(source: source, destination: out, options: options).run()
            return [UInt8](try tool(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-i", out.path, "-frames:v", "1", "-vf", "scale=1:1", "-pix_fmt", "rgb24", "-f", "rawvideo", "-"]))
        }
        for (a, b) in zip(try gif(.neutral), try gif(ConvertPicture(rotationDegrees: 180))) { XCTAssertEqual(Double(a), Double(b), accuracy: 6, "GIF") }
    }

    /// The encoder writes no range for a picture without color names: full-range values were then read as video range.
    func testAFullRangeFileWithoutColorNamesKeepsBlackAndWhiteWhenConverted() throws {
        let source = try halves("full-unnamed.mp4", ["-c:v", "libx264", "-crf", "8", "-preset", "veryfast"])
        XCTAssertEqual(try tags(source).matrix, "unknown")
        for preset in [ConvertPreset.appleHEVC, .appleH264] { assertBlackAndWhite(try picture(try convert(source, preset)), leftIsWhite: false, "\(preset)") }
    }

    /// Pictures that say BT.709 in a file whose container says PQ: the player believes the pictures, and so does what Reel writes.
    func testStandardRangePicturesInAContainerThatSaysHDRStayStandardRange() async throws {
        let source = scratch.appendingPathComponent("says-hdr.mkv")
        let named = try make("named-pq.mkv", source: "color=c=0xC8C8C8:size=1280x720:rate=30",
                             ["-vf", "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p,setparams=colorspace=bt2020nc:color_primaries=bt2020:color_trc=smpte2084", "-c:v", "libx264", "-crf", "8", "-preset", "veryfast"])
        try ffmpeg(["-i", named.path, "-c", "copy", "-bsf:v", "h264_metadata=colour_primaries=1:transfer_characteristics=1:matrix_coefficients=1", source.path])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: source.path)
        XCTAssertEqual(try MediaProbe.probe(source).primaryVideo?.isHDR, true, "the container says HDR")
        let original = try picture(source)
        for (what, file) in [("stream", try await stream(source, forceEncode: true).0), ("cast", try await stream(source, h264Only: true).0), ("Convert", try convert(source, .appleH264))] {
            let made = try picture(file)
            XCTAssertEqual(made.tags.transfer, "bt709", what)
            assertSameCodes(original, made, what)
        }
    }

    /// Tone mapping starts from the film's peak: a software-decoded film lost it on the way to a stream.
    func testACastUsesTheFilmsOwnPeakLikeConvert() async throws {
        let source = try make("peak400.mkv", source: "color=c=0x949494:size=1280x720:rate=30",
                              ["-vf", "scale=out_color_matrix=bt2020:out_range=tv,format=yuv420p10le,setparams=colorspace=bt2020nc:color_primaries=bt2020:color_trc=smpte2084",
                               "-c:v", "libsvtav1", "-crf", "10", "-preset", "10", "-svtav1-params", "content-light=400,200"])
        XCTAssertEqual(try MediaProbe.probe(source).primaryVideo?.isHDR, true)
        let converted = try picture(try convert(source, .appleH264)), cast = try picture(try await stream(source, h264Only: true).0)
        XCTAssertEqual(cast.y(0.5, 0.5), converted.y(0.5, 0.5), accuracy: 3)
    }

    @MainActor
    func testTheSheetSaysWhatGoesToTheChosenChromecast() async throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(bundled("bands-hdr10.mp4"))
        let end = Date().addingTimeInterval(10)
        while model.info == nil, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        let state = model.streamState
        func text(_ receiver: String, _ mode: StreamWindowState.SheetMode = .chromecast) -> String {
            state.sheetMode = mode
            state.cast.apply([CastDevice(id: "d1", name: "Living Room", model: receiver, endpoint: .hostPort(host: "127.0.0.1", port: 9))])
            return StreamToNetworkSheet(model: model).planText
        }
        XCTAssertTrue(text("Chromecast").contains("HDR is converted to standard range"), text("Chromecast"))
        XCTAssertFalse(text("Chromecast").contains("HDR stays HDR."))
        XCTAssertTrue(text("Chromecast Ultra").contains("HDR stays HDR."))
        XCTAssertTrue(text("Chromecast", .network).contains("HDR stays HDR."))
        model.close()
    }

    /// An HDR picture that names its curve but no matrix or primaries is BT.2020's, not what its size suggests.
    func testAnHDRPictureWithoutAMatrixNameIsLabeledBT2020() async throws {
        let source = try make("pq-bare.mp4", source: "color=c=0xC81414:size=640x480:rate=30",
                              ["-vf", "scale=out_color_matrix=bt2020:out_range=tv,format=yuv420p10le,setparams=color_trc=smpte2084", "-c:v", "libx265", "-crf", "10",
                               "-preset", "veryfast", "-x265-params", "log-level=error:transfer=smpte2084", "-tag:v", "hvc1",
                               "-bsf:v", "hevc_metadata=matrix_coefficients=2:colour_primaries=2"])
        let t = try tags(source)
        XCTAssertEqual(t.transfer, "smpte2084", "\(t)")
        XCTAssertEqual(t.matrix, "unknown", "\(t)")
        let original = try picture(source)
        for (what, file) in [("Convert", try convert(source, .appleHEVC)), ("turned stream", try await stream(source, look: turned).0)] {
            let made = try picture(file)
            XCTAssertEqual(made.tags.matrix, "bt2020nc", what)
            XCTAssertEqual(made.tags.primaries, "bt2020", what)
            assertSameCodes(original, made, what)
        }
    }

    /// The picture stage reads such a picture as BT.2020 too: turned it keeps the label, and tone mapped it has the colors of one that names everything.
    func testAnHDRPictureWithoutAMatrixNameIsTurnedAndToneMappedAsBT2020() async throws {
        func film(_ name: String, matrix: Int) throws -> URL {
            try make(name, source: "color=c=0xC81414:size=640x480:rate=30",
                     ["-vf", "scale=out_color_matrix=bt2020:out_range=tv,format=yuv420p10le,setparams=color_trc=smpte2084", "-c:v", "libx265", "-crf", "10",
                      "-preset", "veryfast", "-x265-params", "log-level=error:transfer=smpte2084", "-tag:v", "hvc1",
                      "-bsf:v", "hevc_metadata=matrix_coefficients=\(matrix):colour_primaries=\(matrix)"])
        }
        let bare = try film("bare.mp4", matrix: 2), named = try film("named.mp4", matrix: 9)
        XCTAssertEqual(try tags(bare).matrix, "unknown")
        let made = try picture(try convert(bare, .appleHEVC) { $0.picture = ConvertPicture(rotationDegrees: 180) })
        XCTAssertEqual(made.tags.matrix, "bt2020nc")
        XCTAssertEqual(made.tags.primaries, "bt2020")
        assertSameCodes(try picture(bare), made, "turned")
        assertSameCodes(try picture(try convert(named, .appleH264)), try picture(try convert(bare, .appleH264)), "Convert to standard range")
        assertSameCodes(try picture(try await stream(named, h264Only: true).0), try picture(try await stream(bare, h264Only: true).0), "cast")
    }
}

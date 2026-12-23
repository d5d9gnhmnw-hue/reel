import XCTest
@testable import Reel

/// Convert applies the player's rotation, mirror and crop (View ▸ Video) to the new file, in the picture's stored orientation, whatever rotation flag
/// the file carries; the color sliders go through the same Metal stage as the window (see ConvertAdjustmentsTests).
@MainActor
final class ConvertPictureTests: XCTestCase {
    // MARK: The mapping, checked against a brute-force picture

    private typealias Grid = [[Int]]   // rows (y down), each pixel an id

    private func turnedClockwise(_ g: Grid) -> Grid {
        let h = g.count, w = g[0].count
        return (0..<w).map { x in (0..<h).map { y in g[h - 1 - y][x] } }
    }

    private func mirroredHorizontally(_ g: Grid) -> Grid { g.map { $0.reversed() } }
    private func mirroredVertically(_ g: Grid) -> Grid { g.reversed() }

    private func cropped(_ g: Grid, _ r: CGRect) -> Grid {
        let w = g[0].count, h = g.count
        let x0 = Int((r.minX * Double(w)).rounded()), y0 = Int((r.minY * Double(h)).rounded())
        let x1 = Int((r.maxX * Double(w)).rounded()), y1 = Int((r.maxY * Double(h)).rounded())
        return (y0..<y1).map { y in Array(g[y][x0..<x1]) }
    }

    /// What the player draws: the picture as shown (the file's flag applied), then crop, mirror, turns.
    private func onScreen(stored: Grid, fileTurns: Int, geometry: VideoGeometry) -> Grid {
        var shown = stored
        for _ in 0..<fileTurns { shown = turnedClockwise(shown) }
        let r = geometry.crop.rect(natural: CGSize(width: shown[0].count, height: shown.count))
        var g = r.isWhole ? shown : cropped(shown, r.cgRect)
        if geometry.flipHorizontal { g = mirroredHorizontally(g) }
        if geometry.flipVertical { g = mirroredVertically(g) }
        for _ in 0..<geometry.turns { g = turnedClockwise(g) }
        return g
    }

    /// What Convert makes: the stage on the stored picture (crop, mirror, turns), then the file's flag.
    private func converted(stored: Grid, fileTurns: Int, picture: ConvertPicture) -> Grid {
        var g = stored
        if let c = picture.crop, c != CGRect(x: 0, y: 0, width: 1, height: 1) { g = cropped(g, c) }
        if picture.flipHorizontal { g = mirroredHorizontally(g) }
        if picture.flipVertical { g = mirroredVertically(g) }
        for _ in 0..<(picture.rotationDegrees / 90) { g = turnedClockwise(g) }
        for _ in 0..<fileTurns { g = turnedClockwise(g) }
        return g
    }

    func testConvertGetsTheSamePictureTheScreenShowsForEveryFlagAndGeometry() {
        let stored: Grid = (0..<4).map { y in (0..<8).map { x in y * 8 + x } }
        var checked = 0
        for fileTurns in 0..<4 {
            let shownSize = fileTurns % 2 == 1 ? CGSize(width: 4, height: 8) : CGSize(width: 8, height: 4)
            for turns in 0..<4 {
                for flipH in [false, true] {
                    for flipV in [false, true] {
                        var crops: [CropChoice] = [CropChoice(), CropChoice(preset: .square)]
                        crops.append(CropChoice(preset: .blackBars, detected: NormalizedRect(x: 0.25, y: 0, width: 0.5, height: 1)))
                        crops.append(CropChoice(preset: .blackBars, detected: NormalizedRect(x: 0, y: 0.25, width: 1, height: 0.5)))
                        for crop in crops {
                            var geometry = VideoGeometry()
                            geometry.turns = turns; geometry.flipHorizontal = flipH; geometry.flipVertical = flipV; geometry.crop = crop
                            let picture = ConvertPicture.make(from: geometry, shownSize: shownSize, fileTurnsClockwise: fileTurns)
                            XCTAssertEqual(converted(stored: stored, fileTurns: fileTurns, picture: picture), onScreen(stored: stored, fileTurns: fileTurns, geometry: geometry),
                                           "file turned \(fileTurns), turns \(turns), flips \(flipH)/\(flipV), crop \(crop.preset)")
                            checked += 1
                        }
                    }
                }
            }
        }
        XCTAssertEqual(checked, 4 * 4 * 2 * 2 * 4)
    }

    func testNothingSetIsNeutralAndNeverTouchesThePicture() {
        for f in 0..<4 { XCTAssertTrue(ConvertPicture.make(from: VideoGeometry(), shownSize: CGSize(width: 1920, height: 1080), fileTurnsClockwise: f).isNeutral) }
    }

    // MARK: The player model hands it over

    func testThePlayerModelHandsOverItsRotationMirrorAndCrop() {
        let m = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { m.shutdown() }
        XCTAssertTrue(m.convertPicture.isNeutral)
        XCTAssertNil(m.convertAdjustments)
        m.look.geometry.turns = 1
        m.look.geometry.flipHorizontal = true
        XCTAssertEqual(m.convertPicture.rotationDegrees, 90)
        XCTAssertTrue(m.convertPicture.flipHorizontal)
        XCTAssertEqual(m.convertContext(mode: .convert).picture, m.convertPicture)
    }

    func testTheSheetHandsOverTheColorSlidersAndTheSwitchTurnsThemOff() {
        let m = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { m.shutdown() }
        m.look.picture.brightness = 0.1
        m.look.picture.sharpen = 0.4
        XCTAssertEqual(m.convertAdjustments, m.look.picture)
        XCTAssertEqual(m.convertContext(mode: .convert).adjustments, m.look.picture)
        let model = ConvertSheetModel(mode: .convert, source: URL(fileURLWithPath: "/tmp/none.mp4"), context: m.convertContext(mode: .convert), defaults: ExportPreferences(defaults: MemoryDefaults()))
        XCTAssertEqual(model.request(destination: URL(fileURLWithPath: "/tmp/x.mp4")).adjustments, m.look.picture)
        m.look.pictureOn = false
        XCTAssertNil(m.convertAdjustments, "the switch is off: the player shows the file as it is, and so does Convert")
        XCTAssertNil(m.convertContext(mode: .convert).adjustments)
    }

    // MARK: A real conversion

    private func run(_ args: [String]) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw reelSkip("ffmpeg could not run: \(args.first ?? "")") }
        return data
    }

    /// The mean color of the first picture of a file, as shown (ffmpeg applies the rotation flag).
    private func meanColor(_ url: URL) throws -> (r: Double, g: Double, b: Double, w: Int, h: Int) {
        let probe = try MediaProbe.probe(url)
        let video = try XCTUnwrap(probe.primaryVideo)
        let turned = video.isRotatedSideways
        let w = turned ? video.height : video.width, h = turned ? video.width : video.height
        let raw = try run(["-i", url.path, "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"])
        XCTAssertEqual(raw.count, w * h * 3)
        var sums = [0.0, 0.0, 0.0]
        for i in stride(from: 0, to: raw.count - 2, by: 3) { for c in 0..<3 { sums[c] += Double(raw[i + c]) } }
        let n = Double(raw.count / 3)
        return (sums[0] / n, sums[1] / n, sums[2] / n, w, h)
    }

    private func twoHalves(rotatedBy rotation: Int?) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let name = "halves-\(rotation ?? 0).mp4"
        let url = Fixtures.dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let flat = Fixtures.dir.appendingPathComponent("halves-flat.mp4")
        if !FileManager.default.fileExists(atPath: flat.path) {
            _ = try run(["-f", "lavfi", "-i", "color=c=red:s=64x64:r=30:d=1", "-f", "lavfi", "-i", "color=c=blue:s=64x64:r=30:d=1",
                         "-filter_complex", "[0][1]hstack,format=yuv420p", "-c:v", "libx264", "-t", "1", flat.path])
        }
        if let rotation {
            _ = try run(["-display_rotation", "\(rotation)", "-i", flat.path, "-c", "copy", url.path])
            return url
        }
        return flat
    }

    private func convertPicture(_ source: URL, _ picture: ConvertPicture) throws -> URL {
        let out = Fixtures.dir.appendingPathComponent("picture-out-\(UUID().uuidString.prefix(6)).mp4")
        var request = ConvertRequest(source: source, destination: out, preset: .appleHEVC)
        request.container = .mp4
        request.picture = picture
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        let result = try MediaConverter(request: request, info: info, plan: plan).run()
        return result.url
    }

    /// An ordinary file: the right half only (blue), mirrored, turned a quarter. The new file is the 64-tall half, blue.
    func testARealConversionAppliesTheCropAndTurnOfAnOrdinaryFile() throws {
        let source = try twoHalves(rotatedBy: nil)
        var g = VideoGeometry()
        g.crop = CropChoice(preset: .blackBars, detected: NormalizedRect(x: 0.5, y: 0, width: 0.5, height: 1))
        g.flipHorizontal = true
        g.turns = 1
        let picture = ConvertPicture.make(from: g, shownSize: CGSize(width: 128, height: 64), fileTurnsClockwise: 0)
        let color = try meanColor(try convertPicture(source, picture))
        XCTAssertEqual(color.w, 64); XCTAssertEqual(color.h, 64)
        XCTAssertGreaterThan(color.b, 150, "the blue half"); XCTAssertLessThan(color.r, 60, "none of the red half")
    }

    /// A file that carries a rotation flag: the crop the owner sees (the top half of the shown picture) is found in the stored picture.
    func testARealConversionFindsTheOwnersCropInAFileWithARotationFlag() throws {
        for rotation in [90, 180, 270] {
            let source = try twoHalves(rotatedBy: rotation)
            let info = try MediaProbe.probe(source)
            let shown = info.primaryVideo.map { $0.isRotatedSideways ? CGSize(width: $0.height, height: $0.width) : CGSize(width: $0.width, height: $0.height) } ?? .zero
            // What the player draws: take the half of the SHOWN picture that is blue and crop to it.
            let shownBlue: NormalizedRect
            switch rotation {
            case 90: shownBlue = NormalizedRect(x: 0, y: 0, width: 1, height: 0.5)         // stored right half turned counterclockwise goes to the top
            case 270: shownBlue = NormalizedRect(x: 0, y: 0.5, width: 1, height: 0.5)      // turned clockwise it goes to the bottom
            default: shownBlue = NormalizedRect(x: 0, y: 0, width: 0.5, height: 1)         // turned half a turn it goes to the left
            }
            let g = { var v = VideoGeometry(); v.crop = CropChoice(preset: .blackBars, detected: shownBlue); return v }()
            let picture = ConvertPicture.make(from: g, shownSize: shown, fileTurnsClockwise: PlayerModel.fileTurnsClockwise(of: info))
            let color = try meanColor(try convertPicture(source, picture))
            XCTAssertGreaterThan(color.b, 150, "flag \(rotation): the blue half (turns \(PlayerModel.fileTurnsClockwise(of: info)), crop \(String(describing: picture.crop))): r \(color.r) b \(color.b)")
            XCTAssertLessThan(color.r, 60, "flag \(rotation): none of the red half")
        }
    }
}

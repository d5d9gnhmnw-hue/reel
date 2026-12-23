import CoreGraphics
import Foundation

// MARK: - Picture adjustments and filters

/// The Video Adjustments panel: five color sliders and three filters, all in the picture's own encoded space (the Y'CbCr code values of the
/// file, which are gamma-encoded for SDR and PQ or HLG encoded for HDR). Pure values; the GPU stage (VideoProcessing/PictureProcessor) and the
/// reference math (PictureMath) read the same numbers.
struct PictureAdjustments: Codable, Equatable {
    /// -1...1. At the ends the signal moves by 30 % of its range.
    var brightness = 0.0
    /// 0...2. 1 is the file as it is; the pivot is the middle of the encoded range (the reference white code for PQ).
    var contrast = 1.0
    /// 0...2. 0 is gray, 1 is the file as it is.
    var saturation = 1.0
    /// -180...180 degrees, turning the color around the gray axis; the brightness of every color stays.
    var hue = 0.0
    /// 0.5...2.5. Above 1 lifts the middle tones, below 1 darkens them; black and white stay.
    var gamma = 1.0
    /// 0...1 each. Filters; zero is off.
    var sharpen = 0.0
    var denoise = 0.0
    var deband = 0.0

    static let brightnessRange = -1.0...1.0
    static let contrastRange = 0.0...2.0
    static let saturationRange = 0.0...2.0
    static let hueRange = -180.0...180.0
    static let gammaRange = 0.5...2.5
    static let filterRange = 0.0...1.0

    init() {}

    // A stored value from an older or hand-edited file never fails the whole entry: anything unreadable or out of range means the default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value(_ key: CodingKeys, _ range: ClosedRange<Double>, _ neutral: Double) -> Double {
            guard let raw = try? c.decodeIfPresent(Double.self, forKey: key), raw.isFinite else { return neutral }
            return min(max(raw, range.lowerBound), range.upperBound)
        }
        brightness = value(.brightness, Self.brightnessRange, 0)
        contrast = value(.contrast, Self.contrastRange, 1)
        saturation = value(.saturation, Self.saturationRange, 1)
        hue = value(.hue, Self.hueRange, 0)
        gamma = value(.gamma, Self.gammaRange, 1)
        sharpen = value(.sharpen, Self.filterRange, 0)
        denoise = value(.denoise, Self.filterRange, 0)
        deband = value(.deband, Self.filterRange, 0)
    }

    /// Every slider at its neutral place: the picture is exactly what the decoder made.
    var isNeutral: Bool { self == PictureAdjustments() }
    var hasColor: Bool { brightness != 0 || contrast != 1 || saturation != 1 || hue != 0 || gamma != 1 }
    var hasFilters: Bool { sharpen != 0 || denoise != 0 || deband != 0 }

    /// "brightness, saturation, sharpen": which sliders are off their neutral place (short, for the statistics panel).
    var activeNames: String {
        var names: [String] = []
        if brightness != 0 { names.append("brightness") }
        if contrast != 1 { names.append("contrast") }
        if saturation != 1 { names.append("saturation") }
        if hue != 0 { names.append("hue") }
        if gamma != 1 { names.append("gamma") }
        if sharpen != 0 { names.append("sharpen") }
        if denoise != 0 { names.append("denoise") }
        if deband != 0 { names.append("deband") }
        return names.joined(separator: ", ")
    }

    /// "brightness +10 %, saturation 120 %, sharpen 40 %": the sliders that are off their neutral place.
    var summary: String {
        var parts: [String] = []
        if brightness != 0 { parts.append(String(format: "brightness %+.0f %%", brightness * 100)) }
        if contrast != 1 { parts.append(String(format: "contrast %.0f %%", contrast * 100)) }
        if saturation != 1 { parts.append(String(format: "saturation %.0f %%", saturation * 100)) }
        if hue != 0 { parts.append(String(format: "hue %+.0f°", hue)) }
        if gamma != 1 { parts.append(String(format: "gamma %.2f", gamma)) }
        if sharpen != 0 { parts.append(String(format: "sharpen %.0f %%", sharpen * 100)) }
        if denoise != 0 { parts.append(String(format: "denoise %.0f %%", denoise * 100)) }
        if deband != 0 { parts.append(String(format: "deband %.0f %%", deband * 100)) }
        return parts.joined(separator: ", ")
    }

    /// Named presets. Each is a small, honest correction and nothing else; they show their numbers in the sliders.
    enum Preset: String, CaseIterable, Identifiable {
        case none, brighterRoom, soften, crisper, vivid
        var id: String { rawValue }
        var title: String {
            switch self {
            case .none: "None"
            case .brighterRoom: "Bright Room"
            case .soften: "Less Noise"
            case .crisper: "Sharper"
            case .vivid: "Richer Color"
            }
        }
        var values: PictureAdjustments {
            var a = PictureAdjustments()
            switch self {
            case .none: break
            case .brighterRoom: a.brightness = 0.10; a.gamma = 1.15; a.contrast = 1.05
            case .soften: a.denoise = 0.4; a.deband = 0.3
            case .crisper: a.sharpen = 0.4
            case .vivid: a.saturation = 1.15; a.contrast = 1.05
            }
            return a
        }
    }
}

// MARK: - Geometry and crop

/// A rectangle inside the picture as shares of its width and height (origin at the top left).
struct NormalizedRect: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    static let whole = NormalizedRect(x: 0, y: 0, width: 1, height: 1)
    var isWhole: Bool { x == 0 && y == 0 && width == 1 && height == 1 }
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    /// Within the picture and not tiny.
    var isUsable: Bool {
        [x, y, width, height].allSatisfy(\.isFinite) && x >= 0 && y >= 0 && width >= 0.1 && height >= 0.1 && x + width <= 1.0001 && y + height <= 1.0001
    }
}

/// View ▸ Crop: what part of the picture is shown. Separate from Aspect Ratio (which stretches the whole picture to another shape) and from
/// zoom (which enlarges it): a crop removes the edges, and the rest fills the window as if the file had never had them.
struct CropChoice: Codable, Equatable {
    enum Preset: String, Codable, CaseIterable {
        case none, r16x9, r4x3, r185, r239, square, blackBars

        var ratio: Double? {
            switch self {
            case .none, .blackBars: nil
            case .r16x9: 16.0 / 9
            case .r4x3: 4.0 / 3
            case .r185: 1.85
            case .r239: 2.39
            case .square: 1
            }
        }

        var title: String {
            switch self {
            case .none: "None"
            case .r16x9: "16:9"
            case .r4x3: "4:3"
            case .r185: "1.85:1"
            case .r239: "2.39:1"
            case .square: "1:1"
            case .blackBars: "Remove Black Bars"
            }
        }
    }

    var preset: Preset = .none
    /// The detected rectangle for `.blackBars` (the part of the picture that is not black bars); nil for the others.
    var detected: NormalizedRect?

    init(preset: Preset = .none, detected: NormalizedRect? = nil) {
        self.preset = preset
        self.detected = detected
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        preset = (try? c.decodeIfPresent(Preset.self, forKey: .preset)) ?? .none
        detected = (try? c.decodeIfPresent(NormalizedRect.self, forKey: .detected)).flatMap { $0.isUsable ? $0 : nil }
        if preset == .blackBars, detected == nil { preset = .none }
    }

    var isNone: Bool { preset == .none }

    /// The visible rectangle for a picture of this size: the centered rectangle of the preset's shape (the whole width or height is kept), the
    /// detected one, or the whole picture. A shape equal to the picture's own changes nothing.
    func rect(natural: CGSize) -> NormalizedRect {
        switch preset {
        case .none:
            return .whole
        case .blackBars:
            return detected ?? .whole
        default:
            guard let target = preset.ratio, natural.width > 0, natural.height > 0 else { return .whole }
            let have = Double(natural.width / natural.height)
            if abs(have - target) < 0.005 { return .whole }
            if have > target {
                // Wider than the target: the sides go.
                let w = target / have
                return NormalizedRect(x: (1 - w) / 2, y: 0, width: w, height: 1)
            }
            let h = have / target
            return NormalizedRect(x: 0, y: (1 - h) / 2, width: 1, height: h)
        }
    }
}

/// Rotate, flip, crop. Crop is applied to the picture as the file has it (after the file's own rotation flag); the turn and the flips come after it.
struct VideoGeometry: Codable, Equatable {
    /// Clockwise quarter turns added on top of the file's own rotation, 0...3.
    var turns = 0
    var flipHorizontal = false
    var flipVertical = false
    var crop = CropChoice()

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        turns = (((try? c.decodeIfPresent(Int.self, forKey: .turns)) ?? 0) % 4 + 4) % 4
        flipHorizontal = (try? c.decodeIfPresent(Bool.self, forKey: .flipHorizontal)) ?? false
        flipVertical = (try? c.decodeIfPresent(Bool.self, forKey: .flipVertical)) ?? false
        crop = (try? c.decodeIfPresent(CropChoice.self, forKey: .crop)) ?? CropChoice()
    }

    var isDefault: Bool { self == VideoGeometry() }
    var swapsAxes: Bool { turns % 2 == 1 }

    mutating func turnRight() { turns = (turns + 1) % 4 }
    mutating func turnLeft() { turns = (turns + 3) % 4 }

    /// The size of the picture on screen: the crop's size, turned.
    func displaySize(natural: CGSize) -> CGSize {
        let r = crop.rect(natural: natural)
        let cropped = CGSize(width: natural.width * r.width, height: natural.height * r.height)
        return swapsAxes ? CGSize(width: cropped.height, height: cropped.width) : cropped
    }

    /// The 2x2 matrix that takes a point of the (cropped) picture, in a y-down plane centered on the picture's middle, to the screen's, in the same
    /// plane: flips first (horizontal, vertical), then the clockwise turns. Rows are (a, b) and (c, d): x' = a x + b y, y' = c x + d y.
    var matrix: (a: Double, b: Double, c: Double, d: Double) {
        var a = flipHorizontal ? -1.0 : 1.0, d = flipVertical ? -1.0 : 1.0
        var b = 0.0, c = 0.0
        for _ in 0..<turns {
            // A clockwise quarter turn in a y-down plane: (x, y) -> (-y, x).
            (a, b, c, d) = (-c, -d, a, b)
        }
        return (a, b, c, d)
    }

    /// Where the full (uncropped) picture goes, so that its cropped part exactly fills `target` (the rectangle the picture occupies on screen,
    /// size = `displaySize` scaled to fit). Gives the layer's size before the turn, the layer's center in `target`'s own coordinates (y down), and
    /// the matrix to turn it by. A layer with this size, center and transform shows the crop and nothing else once `target` clips it.
    func layerPlacement(natural: CGSize, target: CGSize) -> (size: CGSize, center: CGPoint, matrix: (a: Double, b: Double, c: Double, d: Double)) {
        let r = crop.rect(natural: natural)
        let m = matrix
        // The cropped part's size in the picture's own (pre-turn) orientation.
        let pre = swapsAxes ? CGSize(width: target.height, height: target.width) : target
        let size = CGSize(width: pre.width / r.width, height: pre.height / r.height)
        // The crop's center relative to the picture's center, in pre-turn points (y down).
        let ox = (r.x + r.width / 2 - 0.5) * size.width
        let oy = (r.y + r.height / 2 - 0.5) * size.height
        // The layer's center must sit where the matrix takes the crop's center to the target's middle.
        let dx = m.a * ox + m.b * oy, dy = m.c * ox + m.d * oy
        return (size, CGPoint(x: target.width / 2 - dx, y: target.height / 2 - dy), m)
    }
}

extension VideoGeometry {
    /// Where a rectangle of the whole picture (shares of its width and height, from the top left) lies in the picture as shown: cut by the crop,
    /// then mirrored and turned. Shares of the shown picture; nil when the crop leaves none of it.
    func shownRect(of rect: CGRect, natural: CGSize) -> CGRect? {
        let crop = self.crop.rect(natural: natural)
        let inside = rect.intersection(crop.cgRect)
        guard !inside.isNull, inside.width > 0, inside.height > 0, crop.width > 0, crop.height > 0 else { return nil }
        // Into the cropped picture, then into the plane centered on its middle (y down), through the matrix, and back to shares of the shown picture.
        let corners = [CGPoint(x: inside.minX, y: inside.minY), CGPoint(x: inside.maxX, y: inside.maxY)].map { p -> CGPoint in
            let x = (p.x - crop.x) / crop.width - 0.5, y = (p.y - crop.y) / crop.height - 0.5
            let m = matrix
            return CGPoint(x: m.a * x + m.b * y + 0.5, y: m.c * x + m.d * y + 0.5)
        }
        return CGRect(x: min(corners[0].x, corners[1].x), y: min(corners[0].y, corners[1].y), width: abs(corners[1].x - corners[0].x), height: abs(corners[1].y - corners[0].y))
    }
}

/// Deinterlacing choice for the extended engine (Video ▸ Deinterlace).
struct DeinterlaceChoice: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable {
        case automatic, on, off
        var title: String {
            switch self {
            case .automatic: "Automatic"
            case .on: "On"
            case .off: "Off"
            }
        }
    }

    enum Method: String, Codable, CaseIterable {
        case bwdif, yadif
        var title: String {
            switch self {
            case .bwdif: "Bwdif (best)"
            case .yadif: "Yadif (faster)"
            }
        }
    }

    var mode: Mode = .automatic
    var method: Method = .bwdif

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? .automatic
        method = (try? c.decodeIfPresent(Method.self, forKey: .method)) ?? .bwdif
    }
    var isDefault: Bool { self == DeinterlaceChoice() }
}

/// Everything the Video menu and panel set for one video. Kept per video (RememberedTracks.video).
struct VideoLook: Codable, Equatable {
    var picture = PictureAdjustments()
    /// The bypass switch: off keeps the values and shows the file as it is.
    var pictureOn = true
    var geometry = VideoGeometry()
    var deinterlace = DeinterlaceChoice()

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        picture = (try? c.decodeIfPresent(PictureAdjustments.self, forKey: .picture)) ?? PictureAdjustments()
        pictureOn = (try? c.decodeIfPresent(Bool.self, forKey: .pictureOn)) ?? true
        geometry = (try? c.decodeIfPresent(VideoGeometry.self, forKey: .geometry)) ?? VideoGeometry()
        deinterlace = (try? c.decodeIfPresent(DeinterlaceChoice.self, forKey: .deinterlace)) ?? DeinterlaceChoice()
    }

    var isDefault: Bool { self == VideoLook() }
    /// What the picture stage has to do: nothing when the switch is off or every slider is neutral.
    var activePicture: PictureAdjustments? { pictureOn && !picture.isNeutral ? picture : nil }
}

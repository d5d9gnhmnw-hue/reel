import CoreGraphics
import Foundation

/// How the picture sits in the window: Fit (all of it, bars where the shapes differ), Fill (the window is covered, the
/// overflow cropped), a zoom on top of either, and an aspect ratio that replaces the file's own for files whose flags are wrong.
/// Pure arithmetic; the layer host applies the result (see VideoSurface) and the subtitle overlay reads the visible part.
struct Framing: Codable, Equatable {
    enum Mode: String, Codable { case fit, fill }

    /// The aspect-ratio override menu. `original` follows the file.
    enum Aspect: String, Codable, CaseIterable {
        case original, r16x9, r4x3, r239, r185

        var ratio: Double? {
            switch self {
            case .original: nil
            case .r16x9: 16.0 / 9
            case .r4x3: 4.0 / 3
            case .r239: 2.39
            case .r185: 1.85
            }
        }

        var title: String {
            switch self {
            case .original: "Default"
            case .r16x9: "16:9"
            case .r4x3: "4:3"
            case .r239: "2.39:1"
            case .r185: "1.85:1"
            }
        }
    }

    var mode: Mode = .fit
    /// Zoom in 5 % steps of the fitted or filled size; 0 is none. Zooming out below 0 leaves bars around the picture.
    var zoomSteps = 0
    var aspect: Aspect = .original

    static let zoomStepSize = 0.05
    static let zoomRange = -10...40

    init(mode: Mode = .fit, zoomSteps: Int = 0, aspect: Aspect = .original) {
        self.mode = mode
        self.zoomSteps = Self.clamped(zoomSteps)
        self.aspect = aspect
    }

    // A stored value from an older or hand-edited file never fails the whole entry: anything unreadable means the default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? .fit
        zoomSteps = Self.clamped((try? c.decodeIfPresent(Int.self, forKey: .zoomSteps)) ?? 0)
        aspect = (try? c.decodeIfPresent(Aspect.self, forKey: .aspect)) ?? .original
    }

    static func clamped(_ steps: Int) -> Int { min(max(steps, zoomRange.lowerBound), zoomRange.upperBound) }

    /// Fit, no zoom, the file's own aspect ratio: the player's normal look, which needs no special layout.
    var isDefault: Bool { mode == .fit && zoomSteps == 0 && aspect == .original }
    var zoomFactor: Double { 1 + Double(zoomSteps) * Self.zoomStepSize }
    var zoomPercent: Int { Int((zoomFactor * 100).rounded()) }

    // MARK: Geometry

    /// The picture's aspect ratio (width over height): the override, else the file's. Nil when neither is known.
    func displayRatio(natural: CGSize) -> Double? {
        if let ratio = aspect.ratio { return ratio }
        guard natural.width > 0, natural.height > 0 else { return nil }
        return Double(natural.width / natural.height)
    }

    /// Where the whole picture is, centered on `container`'s middle (it may extend past the container).
    /// Nil when the picture's shape is unknown; the layer then simply fits.
    func pictureRect(natural: CGSize, in container: CGSize) -> CGRect? {
        guard container.width > 0, container.height > 0, let ratio = displayRatio(natural: natural), ratio.isFinite, ratio > 0 else { return nil }
        let w = Double(container.width), h = Double(container.height)
        var width: Double
        switch mode {
        case .fit: width = min(w, h * ratio)
        case .fill: width = max(w, h * ratio)
        }
        width *= zoomFactor
        let height = width / ratio
        return CGRect(x: (w - width) / 2, y: (h - height) / 2, width: width, height: height)
    }

    /// The part of the picture inside the container: what subtitles are laid out against, so text never lands out of sight.
    func visiblePictureRect(natural: CGSize, in container: CGSize) -> CGRect {
        guard let picture = pictureRect(natural: natural, in: container) else { return CGRect(origin: .zero, size: container) }
        let visible = picture.intersection(CGRect(origin: .zero, size: container))
        return visible.isNull ? CGRect(origin: .zero, size: container) : visible
    }

    /// Share of the picture outside the container, 0 to 1.
    func croppedFraction(natural: CGSize, in container: CGSize) -> Double {
        guard let picture = pictureRect(natural: natural, in: container), picture.width > 0, picture.height > 0 else { return 0 }
        let visible = picture.intersection(CGRect(origin: .zero, size: container))
        let shown = visible.isNull ? 0 : Double(visible.width * visible.height)
        return max(0, min(1, 1 - shown / Double(picture.width * picture.height)))
    }

    // MARK: Text

    var modeTitle: String { mode == .fit ? "Fit" : "Fill" }

    /// For the statistics overlay: "Fit", "Fill · zoom 120% · 2.39:1 (file: 16:9) · 12% cropped".
    func statisticsText(natural: CGSize, container: CGSize?) -> String {
        var parts = [modeTitle]
        if zoomSteps != 0 { parts.append("zoom \(zoomPercent)%") }
        if aspect != .original {
            var text = aspect.title
            if natural.width > 0, natural.height > 0 { text += " (file: \(Self.ratioText(Double(natural.width / natural.height))))" }
            parts.append(text)
        }
        if let container {
            let cropped = croppedFraction(natural: natural, in: container)
            if cropped >= 0.005 { parts.append("\(Int((cropped * 100).rounded()))% cropped") }
        }
        return parts.joined(separator: " · ")
    }

    static func ratioText(_ ratio: Double) -> String {
        for named in Aspect.allCases { if let r = named.ratio, abs(r - ratio) < 0.015 { return named.title } }
        return String(format: "%.2f:1", ratio)
    }
}

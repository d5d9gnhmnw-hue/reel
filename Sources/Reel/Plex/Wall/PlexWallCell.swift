import AppKit
import SwiftUI

/// The colors of a wall's layers: the very ones SwiftUI text and outlines beside it get from the brightness setting.
struct PlexWallStyle: Equatable {
    var primary: CGColor
    var secondary: CGColor
    var tertiary: CGColor
    /// The two lines under a poster that is neither under the pointer nor selected.
    var title: CGColor
    var under: CGColor
    var idle: CGColor
    var hover: CGColor
    var selected: CGColor
    var selectedBehind: CGColor
    var box: CGColor
    var bar: CGColor
    var barGround: CGColor
    /// Words and outlines are drawn above normal white, so their layers hold 16-bit float.
    var raised: Bool

    @MainActor static func make(_ environment: EnvironmentValues) -> PlexWallStyle {
        var environment = environment
        environment.colorScheme = .dark
        let hdr = environment.hdrInterface
        func color(_ style: HDRForeground) -> CGColor {
            if let raised = style.boostedColor(in: environment) { return raised.resolve(in: environment).cgColor }
            let plain: Color = switch style.base {
            case .color(let color): color
            case .primary: Color(nsColor: .labelColor)
            case .secondary: Color(nsColor: .secondaryLabelColor)
            case .tertiary: Color(nsColor: .tertiaryLabelColor)
            case .quaternary: Color(nsColor: .quaternaryLabelColor)
            }
            return plain.resolve(in: environment).cgColor
        }
        let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue   // HDR-exempt: raised two lines down
        let outline = color(.hdr(Color(red: accent.redComponent, green: accent.greenComponent, blue: accent.blueComponent)))
        return PlexWallStyle(primary: color(.hdrPrimary), secondary: color(.hdrSecondary), tertiary: color(.hdrTertiary),
                             title: color(PlexPosterWords.style(.title, in: hdr)), under: color(PlexPosterWords.style(.under, in: hdr)),
                             idle: color(.hdrWhite(0.12)), hover: color(.hdrWhite(0.4)), selected: outline, selectedBehind: color(.hdrWhite(0.5)),
                             box: color(.hdrWhite(0.08)), bar: color(.hdr(Color(red: 0.35, green: 0.7, blue: 1))), barGround: CGColor(gray: 0, alpha: 0.5),
                             raised: hdr.isActive)
    }
}

/// The two lines under a poster as one picture. Two text layers a cell were more than half of what a fast scroll costs the main thread (setting them, drawing them, handing them over);
/// a picture can be drawn on any thread, a screen before it is seen.
struct PlexWallLines: Equatable, @unchecked Sendable {   // (CGColor does not change once it is made.)
    static let height: CGFloat = 32

    var title = "", second = ""
    var titleColor: CGColor, secondColor: CGColor
    var width: CGFloat, scale: CGFloat
    /// Brighter than normal white: 16-bit float.
    var raised: Bool

    func draw() -> CGImage? {
        let wide = Int((width * scale).rounded(.up)), high = Int((Self.height * scale).rounded(.up))
        guard wide > 0, let context = raised
            ? CGContext(data: nil, width: wide, height: high, bitsPerComponent: 16, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.extendedSRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            : CGContext(data: nil, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        // As the text beside the wall is drawn: without it the strokes give a third less light.
        context.setShouldSmoothFonts(true)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (words, size, color, bottom, tall) in [(title, 12.0, titleColor, 16.0, 16.0), (second, 11.0, secondColor, 0, 14)] where !words.isEmpty {
            // A text layer that is never shown: it shortens, and sets right-to-left words, as the system does.
            let text = CATextLayer()
            text.frame = CGRect(x: 0, y: 0, width: width, height: tall)
            text.contentsScale = scale
            text.font = NSFont.systemFont(ofSize: size)
            text.fontSize = size
            text.truncationMode = .end
            text.foregroundColor = color
            text.string = words
            context.saveGState()
            context.translateBy(x: 0, y: bottom)
            context.clip(to: CGRect(x: 0, y: 0, width: width, height: tall))
            text.draw(in: context)
            context.restoreGState()
        }
        CATransaction.commit()
        return context.makeImage()
    }
}

/// One title on the wall: the picture, the words, the outline. Layers only, no view: the wall keeps them in a pool and uses them again.
@MainActor
final class PlexWallCell {
    /// `quality`: the wall is sorted by it, so each poster says its own.
    struct Mark: Equatable { var selected = false, hovered = false, front = false, quality = false }

    /// All of it, at its place on the wall.
    let box = CALayer()
    let picture = CALayer()
    let words = CALayer()
    let outline = CALayer()
    private let ground = CALayer()
    private let bar = CALayer()
    private(set) var title: PlexTitle?
    /// The picture that belongs here. What is shown may still be the same poster in another size.
    private(set) var key: PlexPictureKey?
    private var shown: PlexPictureKey?
    private var style: PlexWallStyle?
    private var mark: Mark?
    private var scale: CGFloat
    /// The words that belong here, and those that are drawn.
    private(set) var lines: PlexWallLines?
    private var drawn: PlexWallLines?
    /// Somebody draws words for it (maybe not these any more: then it is asked again).
    var isWriting = false

    var hasPicture: Bool { picture.contents != nil }
    /// A poster is on its way, or it is there in another size only.
    var waits: Bool { key != nil && shown != key }
    /// Its words are still to be drawn.
    var needsWords: Bool { lines != drawn }

    init(scale: CGFloat) {
        self.scale = scale
        picture.cornerRadius = 6
        picture.cornerCurve = .continuous
        picture.masksToBounds = true
        picture.contentsGravity = .resizeAspectFill
        ground.addSublayer(bar)
        ground.isHidden = true
        picture.addSublayer(ground)
        outline.cornerRadius = 6
        outline.cornerCurve = .continuous
        words.contentsScale = scale
        for part in [picture, words, outline] { box.addSublayer(part) }
    }

    func scale(_ new: CGFloat) {
        guard new != scale else { return }
        scale = new
        words.contentsScale = new
        write()
    }

    func place(_ frame: CGRect) {
        if box.bounds.size != frame.size {
            let width = frame.width, height = (width * 1.5).rounded()
            picture.frame = CGRect(x: 0, y: 0, width: width, height: height)
            outline.frame = picture.frame
            words.frame = CGRect(x: 0, y: height + 8, width: width, height: PlexWallLines.height)
            ground.frame = CGRect(x: 0, y: height - 3, width: width, height: 3)
        }
        box.frame = frame
        placeBar()
        write()
    }

    private var progress: Double? { title.flatMap(PlexWallWords.progress) }
    private func placeBar() { if !ground.isHidden { bar.frame = CGRect(x: 0, y: 0, width: ground.bounds.width * (progress ?? 0), height: 3) } }

    /// Only what is different is written.
    func show(_ title: PlexTitle?, style: PlexWallStyle) {
        guard title != self.title || style != self.style else { return }
        self.title = title
        if style != self.style { self.style = style; mark = nil }
        ground.isHidden = progress == nil
        placeBar()
        let color = title?.ground ?? 0
        picture.backgroundColor = color == 0 ? style.box
            : CGColor(srgbRed: CGFloat(color >> 16 & 0xFF) / 255, green: CGFloat(color >> 8 & 0xFF) / 255, blue: CGFloat(color & 0xFF) / 255, alpha: 1)
        write()
    }

    /// `front`: the window is in front. Only the title under the pointer or a selected one is in full white (design 3.1).
    func set(_ new: Mark) {
        guard let style, new != mark else { return }
        mark = new
        outline.borderWidth = new.selected ? 3 : 1
        outline.borderColor = new.selected ? (new.front ? style.selected : style.selectedBehind) : new.hovered ? style.hover : style.idle
        bar.backgroundColor = style.bar
        ground.backgroundColor = style.barGround
        let range: CALayer.DynamicRange = style.raised ? .high : .standard
        for part in [words, outline, bar] where part.preferredDynamicRange != range { part.preferredDynamicRange = range }
        write()
    }

    /// The words this cell should have now. Those of another title go at once; the same ones in another color or width stay until the new ones are drawn.
    private func write() {
        guard let style, let mark, box.bounds.width > 0 else { return }
        let new = PlexWallLines(title: title?.title ?? "", second: title.map { PlexWallWords.second($0, quality: mark.quality) } ?? "",
                                titleColor: mark.selected || mark.hovered ? style.primary : style.title,
                                secondColor: style.under, width: box.bounds.width, scale: scale, raised: style.raised)
        guard new != lines else { return }
        lines = new
        if let drawn, drawn.title != new.title || drawn.second != new.second { self.drawn = nil; words.contents = nil }
    }

    /// Words that were drawn. They count only when they are still the ones wanted here.
    func take(_ image: CGImage?, for lines: PlexWallLines) {
        guard lines == self.lines, lines != drawn else { return }
        words.contents = image
        drawn = lines
    }

    /// The picture this cell should have, and what is in memory of it. The same poster in another size stays until the new one is there; anything else goes at once.
    func want(_ key: PlexPictureKey?, ready: CGImage?) {
        guard key != self.key || ready != nil && waits else { return }
        let same = key != nil && shown != nil && key?.path == shown?.path && key?.server == shown?.server
        self.key = key
        if ready == nil, same { return }
        picture.contents = ready
        shown = ready == nil ? nil : key
        if picture.animation(forKey: "arrive") != nil { picture.removeAnimation(forKey: "arrive") }
    }

    /// A picture came. It counts only when it is still the one wanted here.
    func arrived(_ image: CGImage, for key: PlexPictureKey, late: Bool) {
        guard key == self.key, waits else { return }
        let first = shown == nil
        picture.contents = image
        shown = key
        // It fades in only where there was nothing, and only when it came late enough to be noticed.
        guard first, late else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.duration = 0.12
        picture.add(fade, forKey: "arrive")
    }

    /// Back into the pool: out of sight, without picture and words, which are handed back.
    func rest() -> [CGImage] {
        let old = [picture.contents, words.contents].compactMap { $0.map { $0 as! CGImage } }
        box.isHidden = true
        want(nil, ready: nil)
        words.contents = nil
        lines = nil
        drawn = nil
        return old
    }

    func work() { box.isHidden = false }
}

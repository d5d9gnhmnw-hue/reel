import AppKit
import CoreImage
import Foundation

/// Draws one subtitle track into the picture (re-encoding presets only). Text follows the owner's Subtitle Style; picture subtitles are
/// scaled from their own canvas to the output size.
final class SubtitleBurner: BurnInSource {
    private let track: SubtitleTrack
    private let style: ConvertSubtitleStyle
    private let startOffset: Double
    private var cache: (ids: [UUID], size: CGSize, image: CIImage?)?

    init(track: SubtitleTrack, style: ConvertSubtitleStyle, startOffset: Double) {
        self.track = track
        self.style = style
        self.startOffset = startOffset
    }

    convenience init(cues: [SubtitleCue], style: ConvertSubtitleStyle, startOffset: Double) {
        let track = SubtitleTrack()
        track.add(cues.filter { !$0.isClear }.sorted { $0.start < $1.start })
        self.init(track: track, style: style, startOffset: startOffset)
    }

    /// Every cue of one subtitle stream, pictures included, read on a demuxer of its own.
    /// `joined`: the pictures these go into run on the joined timeline (TimelineMap.swift), so the cues must too.
    static func load(url: URL, streamIndex: Int, style: ConvertSubtitleStyle, interrupt: IOInterruptToken, joined: Bool = true) throws -> SubtitleBurner {
        let demuxer = try Demuxer(url: url, interrupt: interrupt, sharesNetworkSession: false)
        if joined { demuxer.joinTimeline(readingThrough: true) }
        guard demuxer.info.subtitleStreams.contains(where: { $0.index == streamIndex }) else {
            throw ConvertError.failed("The chosen subtitle track is not in this file.")
        }
        if let lines = try SubtitleFile.linesOfACutFilm(url, streamIndex: streamIndex, interrupt: interrupt) { return SubtitleBurner(cues: lines, style: style, startOffset: demuxer.startOffsetSeconds) }
        let decoder = try SubtitleDecoder(parameters: demuxer.codecParameters(streamIndex), timeBase: demuxer.timeBase(streamIndex), startOffsetSeconds: demuxer.startOffsetSeconds)
        demuxer.setActiveStreams([streamIndex])
        let track = SubtitleTrack()
        var packets = 0
        loop: while packets < 2_000_000 {
            if interrupt.isCancelled { throw ConvertError.cancelled }
            switch demuxer.readPacket() {
            case .packet(let packet):
                packets += 1
                if packet.streamIndex == streamIndex { track.add(decoder.decode(packet)) }
            case .endOfStream, .failure:
                break loop
            }
        }
        return SubtitleBurner(track: track, style: style, startOffset: demuxer.startOffsetSeconds)
    }

    func overlay(at seconds: Double, size: CGSize) -> CIImage? {
        // Every cue on screen now, as the player shows them: a sign and a line of dialogue, or two speakers.
        let showing = track.cues(at: seconds - startOffset).filter { !$0.isClear }
        guard !showing.isEmpty else { return nil }
        let ids = showing.map(\.id)
        if let cache, cache.ids == ids, cache.size == size { return cache.image }
        let image = render(showing, size: size)
        cache = (ids, size, image)
        return image
    }

    private func render(_ cues: [SubtitleCue], size: CGSize) -> CIImage? {
        let width = Int(size.width), height = Int(size.height)
        guard width > 8, height > 8, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                                              space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        for cue in cues where cue.isBitmap {
            // As the player shows them (a page keeps its shape over a film whose black bars were cut off).
            let frames = PictureSubtitleLayout.frames(cue.bitmaps.map(\.rect), canvas: cue.canvasSize ?? size, picture: CGRect(origin: .zero, size: size), view: size, staysInView: false)
            for (bitmap, frame) in zip(cue.bitmaps, frames) {
                // Picture subtitle positions are from the top left; the context draws from the bottom left.
                context.draw(bitmap.image, in: CGRect(x: frame.minX, y: size.height - frame.maxY, width: frame.width, height: frame.height))
            }
        }
        var floor: CGFloat = 0
        for place in [SubtitlePlace.bottom, .middle, .top] {
            let text = cues.filter { !$0.isBitmap && (style.ignoresPlaces ? .bottom : $0.place) == place }.compactMap(\.text).joined(separator: "\n")
            if !text.isEmpty { floor = drawText(text, at: place, above: floor, in: context, size: size) }
        }
        guard let image = context.makeImage() else { return nil }
        return CIImage(cgImage: image)
    }

    static func plain(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
        s = SubtitleText.stripMarkup(s, htmlTags: false)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Gives the upper edge of what it drew. `floor`: that of the lines below, which are not covered.
    private func drawText(_ raw: String, at place: SubtitlePlace, above floor: CGFloat, in context: CGContext, size: CGSize) -> CGFloat {
        let text = Self.plain(raw)
        guard !text.isEmpty else { return floor }
        // (An upright film: the smaller side, as in the player.)
        let fontSize = max(10, min(size.width, size.height) * 0.048 * style.scale)
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 2
        let color = NSColor(style.textColor.color)
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        if style.background == .outline {
            attributes[.strokeColor] = NSColor.black
            attributes[.strokeWidth] = -3.0
        }
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let maxWidth = size.width * 0.9
        let bounds = attributed.boundingRect(with: CGSize(width: maxWidth, height: size.height), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let boxWidth = ceil(bounds.width) + 20, boxHeight = ceil(bounds.height) + 8
        // The place set by the person moves the ordinary lines only.
        let originY = switch place {
        case .bottom: size.height * style.bottomMargin
        case .middle: min(max((size.height - boxHeight) / 2, floor + 4), size.height - boxHeight)
        case .top: min(max(size.height * (1 - style.topMargin) - boxHeight, floor + 4), size.height - boxHeight)
        }
        let box = CGRect(x: (size.width - boxWidth) / 2, y: originY, width: boxWidth, height: boxHeight)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        if style.background == .box {
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        } else if style.background == .none {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.9)
            shadow.shadowBlurRadius = 3
            shadow.set()
        }
        attributed.draw(with: box.insetBy(dx: 10, dy: 4), options: [.usesLineFragmentOrigin, .usesFontLeading])
        NSGraphicsContext.restoreGraphicsState()
        return box.maxY
    }
}

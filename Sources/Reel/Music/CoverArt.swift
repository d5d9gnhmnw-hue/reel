import CFFmpeg
import CoreGraphics
import Foundation
import ImageIO

/// The picture that belongs to a music file: the one stored inside it (ID3 APIC, FLAC picture, MP4 covr) or a folder.jpg /
/// cover.jpg beside it. Decoding is bounded: the file size is capped, and ImageIO makes a thumbnail of at most `maxPixels`
/// on its longest side without ever decoding the full image.
enum CoverArt {
    static let maxPixels = 1200
    static let maxBytes = 24 * 1024 * 1024
    /// Names looked for beside the file, in this order, with each of these extensions.
    static let sidecarNames = ["cover", "folder", "front", "album", "albumart", "artwork", "albumartsmall"]
    static let sidecarExtensions = ["jpg", "jpeg", "png", "heic", "webp", "tiff"]

    struct Art {
        var image: CGImage
        /// Where it came from, for the statistics panel and the tests: "embedded" or the file name.
        var source: String
        /// The image's original size, before the thumbnail.
        var originalSize: CGSize
    }

    /// Embedded picture first, then the folder's. Blocking: call it off the main thread.
    static func load(for url: URL, hasEmbedded: Bool = true) -> Art? {
        guard url.isFileURL else { return nil }
        if hasEmbedded, let data = embeddedData(of: url), let art = decode(data, source: "embedded") { return art }
        if let side = sidecar(for: url), let data = try? Data(contentsOf: side, options: .mappedIfSafe), data.count <= maxBytes,
           let art = decode(data, source: side.lastPathComponent) { return art }
        return nil
    }

    /// The bytes of the first attached picture of the file (nil when there is none or it is larger than `maxBytes`).
    static func embeddedData(of url: URL) -> Data? {
        guard let demuxer = try? Demuxer(url: url) else { return nil }
        for index in 0..<demuxer.streamCount {
            let stream = demuxer.stream(index)
            guard stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0 else { continue }
            let packet = stream.pointee.attached_pic
            guard packet.size > 0, Int(packet.size) <= maxBytes, let bytes = packet.data else { continue }
            return Data(bytes: bytes, count: Int(packet.size))
        }
        return nil
    }

    /// The first image file beside `url` that looks like a cover: the track's own name, then the usual album names.
    static func sidecar(for url: URL) -> URL? {
        let folder = url.deletingLastPathComponent()
        guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey]) else { return nil }
        var byName: [String: URL] = [:]
        for entry in entries where sidecarExtensions.contains(entry.pathExtension.lowercased()) {
            byName[entry.lastPathComponent.lowercased()] = entry
        }
        let own = url.deletingPathExtension().lastPathComponent.lowercased()
        for name in [own] + sidecarNames {
            for ext in sidecarExtensions { if let hit = byName["\(name).\(ext)"] { return hit } }
        }
        return nil
    }

    static func decode(_ data: Data, source: String) -> Art? {
        guard data.count <= maxBytes, let image = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(image) > 0 else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        // A picture claiming hundreds of megapixels is refused before anything is decoded.
        guard width > 0, height > 0, width * height <= 120_000_000 else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixels, kCGImageSourceShouldCacheImmediately: true]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary) else { return nil }
        return Art(image: thumb, source: source, originalSize: CGSize(width: width, height: height))
    }
}

/// What the Now Playing view takes from a picture: a tiny blurred copy for the calm background, and its average color.
struct ArtBackdrop {
    var small: CGImage
    var red: Double
    var green: Double
    var blue: Double

    /// One downsample to 24 × 24 (a bilinear squash draws the blur's input); no filters run afterwards except the one
    /// SwiftUI blur of that tiny image, which is drawn once and never animated.
    static func make(from image: CGImage) -> ArtBackdrop? {
        let side = 24
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let small = context.makeImage(), let data = context.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        var r = 0.0, g = 0.0, b = 0.0
        for i in 0..<(side * side) { r += Double(bytes[i * 4]); g += Double(bytes[i * 4 + 1]); b += Double(bytes[i * 4 + 2]) }
        let n = Double(side * side) * 255
        return ArtBackdrop(small: small, red: r / n, green: g / n, blue: b / n)
    }
}

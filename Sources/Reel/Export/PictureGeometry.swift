import CoreGraphics
import Foundation

/// The one place that turns the player's rotation, mirror and crop (`ConvertPicture`, in stored-picture space) into pixels: which rectangle is
/// kept, and how big the picture is afterwards at square pixels. Convert, Export Clip, Export Animated GIF, Stream to Network (and with it Cast)
/// all ask here, so a crop or a turn can never come out a different shape in one output than in another.
enum PictureGeometry {
    /// The smallest side a crop may keep, in pixels (a 1 pixel picture has no chroma; the encoders refuse less than a few macroblocks, see
    /// `minimumEncodedSide`).
    static let minimumCropSide = 2
    /// The hardware encoders refuse a picture smaller than this on a side; a tiny crop is made at least this big for them.
    static let minimumEncodedSide = 64

    static func isWhole(_ crop: CGRect?) -> Bool {
        guard let crop else { return true }
        return crop == CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    /// The kept rectangle of a `width` by `height` picture in pixels, from the top left: whole pixels, at least `minimumCropSide` on a side, never
    /// outside the picture (a crop that was drawn past an edge, or of no size, is pulled back in).
    static func cropPixels(width: Int, height: Int, crop: CGRect?) -> CGRect {
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        guard let crop, !isWhole(crop), width > 0, height > 0 else { return full }
        let c = crop.standardized
        guard c.minX.isFinite, c.minY.isFinite, c.width.isFinite, c.height.isFinite else { return full }
        let minW = min(width, minimumCropSide), minH = min(height, minimumCropSide)
        var x0 = (c.minX * Double(width)).rounded(), y0 = (c.minY * Double(height)).rounded()
        var x1 = (c.maxX * Double(width)).rounded(), y1 = (c.maxY * Double(height)).rounded()
        x0 = min(max(0, x0), Double(width - minW)); y0 = min(max(0, y0), Double(height - minH))
        x1 = min(max(x0 + Double(minW), x1), Double(width)); y1 = min(max(y0 + Double(minH), y1), Double(height))
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// The shown size, at square pixels, of a `width` by `height` stored picture with pixel shape `sampleAspect` after the crop and the quarter
    /// turns of `picture` (the file's own rotation flag is not in here: it turns the result afterwards).
    static func shownSize(width: Int, height: Int, sampleAspect: Double = 1, picture: ConvertPicture) -> (width: Double, height: Double) {
        let r = cropPixels(width: width, height: height, crop: picture.crop)
        var w = Double(r.width) * (sampleAspect > 0 ? min(max(sampleAspect, 0.1), 10) : 1), h = Double(r.height)
        if ((picture.rotationDegrees / 90) % 2 + 2) % 2 != 0 { swap(&w, &h) }
        return (w, h)
    }

    /// The same, as even whole numbers an encoder takes, never under `floor` on a side.
    static func evenSize(width: Int, height: Int, sampleAspect: Double = 1, picture: ConvertPicture, floor: Int = 2) -> (width: Int, height: Int) {
        let s = shownSize(width: width, height: height, sampleAspect: sampleAspect, picture: picture)
        return (max(floor, Int(s.width.rounded()) & ~1), max(floor, Int(s.height.rounded()) & ~1))
    }
}

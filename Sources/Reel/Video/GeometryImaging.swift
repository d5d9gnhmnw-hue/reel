import CoreGraphics
import Foundation

extension VideoGeometry {
    /// A still picture (hover preview, saved or copied frame) with the same crop, turn and flips the screen shows. Colors are not touched.
    func applied(to image: CGImage) -> CGImage {
        guard !isDefault else { return image }
        let w = image.width, h = image.height
        let r = crop.rect(natural: CGSize(width: w, height: h))
        let box = CGRect(x: (r.x * Double(w)).rounded(), y: (r.y * Double(h)).rounded(), width: (r.width * Double(w)).rounded(), height: (r.height * Double(h)).rounded())
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard box.width >= 1, box.height >= 1, let cropped = r.isWhole ? image : image.cropping(to: box) else { return image }
        let cw = cropped.width, ch = cropped.height
        let ow = swapsAxes ? ch : cw, oh = swapsAxes ? cw : ch
        let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: ow, height: oh, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        context.interpolationQuality = .none
        let m = matrix
        // The matrix is in a plane with y down; the context's y goes up.
        context.concatenate(CGAffineTransform(a: m.a, b: -m.c, c: -m.b, d: m.d, tx: Double(ow) / 2, ty: Double(oh) / 2))
        context.draw(cropped, in: CGRect(x: -Double(cw) / 2, y: -Double(ch) / 2, width: Double(cw), height: Double(ch)))
        return context.makeImage() ?? image
    }
}

import CoreGraphics
import Foundation

/// A picture reduced to brightness: 0 is the black of the file, 255 is its white (the range already taken out), row by row from the top.
struct LumaImage: Sendable {
    let width: Int
    let height: Int
    let pixels: [UInt8]

    init(width: Int, height: Int, pixels: [UInt8]) {
        precondition(pixels.count == width * height)
        self.width = width; self.height = height; self.pixels = pixels
    }

    /// From a decoded image, scaled down to at most `limit` pixels wide (bars are wide; the work stays small).
    init?(_ image: CGImage, limit: Int = 192) {
        let scale = min(1, Double(limit) / Double(max(1, image.width)))
        let w = max(8, Int((Double(image.width) * scale).rounded())), h = max(8, Int((Double(image.height) * scale).rounded()))
        var data = [UInt8](repeating: 0, count: w * h)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        self.init(width: w, height: h, pixels: data)
    }
}

/// How bright each row and column of a picture is on average, at the picture's own size: where a bar ends, to the row.
struct LumaLines: Sendable {
    let rows: [Double], columns: [Double]

    init?(_ image: CGImage) {
        guard let all = LumaImage(image, limit: image.width) else { return nil }
        var rowSum = [Int](repeating: 0, count: all.height), columnSum = [Int](repeating: 0, count: all.width)
        all.pixels.withUnsafeBufferPointer { p in
            for y in 0..<all.height { for x in 0..<all.width { let v = Int(p[y * all.width + x]); rowSum[y] += v; columnSum[x] += v } }
        }
        rows = rowSum.map { Double($0) / Double(all.width) }; columns = columnSum.map { Double($0) / Double(all.height) }
    }
}

/// Finds the black bars of a letterboxed, pillarboxed or windowboxed picture from a few frames, and refuses to answer when it cannot be sure.
///
/// A frame votes only when it has enough picture in it (a fade, a dark scene or a black frame does not). Each side's bar is the value that most
/// of the voting frames reach or exceed (a low percentile, so a frame whose bar is broken by subtitles or a bright logo costs nothing and a dark
/// frame never makes the bar bigger than the others show), and the answer is accepted only when most of the voting frames agree on it.
enum BarDetector {
    enum Outcome: Equatable {
        case found(NormalizedRect)
        /// The picture has no bars worth removing.
        case noBars
        /// Not sure: the reason, in words for the viewer.
        case unsure(String)
    }

    static let blackLimit: UInt8 = 18
    static let tolerance = 0.012
    static let minimumVotes = 3

    private struct Extents { var top: Double, bottom: Double, left: Double, right: Double }

    private static func extents(of image: LumaImage) -> Extents? {
        let w = image.width, h = image.height
        let limit = Int(blackLimit)
        var rowSum = [Int](repeating: 0, count: h), columnSum = [Int](repeating: 0, count: w)
        var bright = 0
        for y in 0..<h {
            for x in 0..<w {
                let v = Int(image.pixels[y * w + x])
                rowSum[y] += v; columnSum[x] += v
                if v > limit { bright += 1 }
            }
        }
        // Not enough picture to judge from: black, a fade or a very dark scene.
        guard Double(bright) >= Double(w * h) * 0.06 else { return nil }
        let rows = rowSum.map { Double($0) / Double(w) }, columns = columnSum.map { Double($0) / Double(h) }
        // A line belongs to the picture when its average brightness is a fair share of what the picture's lines have. Scaling ripples next to a
        // sharp edge and a line of subtitle text in a bar stay well under that; the lines of a real picture do not.
        func reference(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.75))]
        }
        func edges(_ means: [Double]) -> (first: Int, last: Int)? {
            let threshold = max(2.0, reference(means) * 0.2)
            // Three lines in a row, so a single bright line (noise at the edge of a bar) is not the picture.
            func isPicture(_ i: Int) -> Bool { means[i] > threshold }
            guard let first = (0..<(means.count - 2)).first(where: { isPicture($0) && isPicture($0 + 1) && isPicture($0 + 2) }),
                  let last = (2..<means.count).last(where: { isPicture($0) && isPicture($0 - 1) && isPicture($0 - 2) }) else { return nil }
            return (first, last)
        }
        guard let vertical = edges(rows), let horizontal = edges(columns) else { return nil }
        return Extents(top: Double(vertical.first) / Double(h), bottom: Double(h - 1 - vertical.last) / Double(h),
                       left: Double(horizontal.first) / Double(w), right: Double(w - 1 - horizontal.last) / Double(w))
    }

    /// The found rectangle moved to where the picture begins, to the row. `rect` was measured on small pictures, one row of which is about ten of a
    /// 1080 one, so only the lines beside each of its edges are asked; an edge most frames do not agree on stays where it was.
    static func refined(_ rect: NormalizedRect, _ frames: [LumaLines], rowsMeasured: Int, columnsMeasured: Int) -> NormalizedRect {
        func edge(_ bar: Double, _ measured: Int, _ lines: [[Double]]) -> Double {
            guard bar > 0 else { return 0 }
            let found = lines.compactMap { means -> Double? in
                let n = means.count, threshold = max(2, means.sorted()[min(n - 1, n * 3 / 4)] * 0.2), step = Double(n) / Double(max(1, measured))
                let from = max(0, Int((bar * Double(n) - step * 2).rounded())), to = min(n - 3, Int((bar * Double(n) + step * 2).rounded()))
                guard from < to, means[from] <= threshold else { return nil }
                return (from...to).first { means[$0] > threshold && means[$0 + 1] > threshold && means[$0 + 2] > threshold }.map { Double($0) / Double(n) }
            }.sorted()
            guard found.count * 2 > lines.count else { return bar }
            return found[min(found.count - 1, Int(Double(found.count) * 0.35))]
        }
        var top = edge(rect.y, rowsMeasured, frames.map(\.rows)), bottom = edge(1 - rect.y - rect.height, rowsMeasured, frames.map { $0.rows.reversed() })
        var left = edge(rect.x, columnsMeasured, frames.map(\.columns)), right = edge(1 - rect.x - rect.width, columnsMeasured, frames.map { $0.columns.reversed() })
        if abs(top - bottom) <= 0.005 { top = min(top, bottom); bottom = top }
        if abs(left - right) <= 0.005 { left = min(left, right); right = left }
        return NormalizedRect(x: left, y: top, width: 1 - left - right, height: 1 - top - bottom)
    }

    static func detect(_ frames: [LumaImage]) -> Outcome {
        let votes = frames.compactMap(extents(of:))
        guard votes.count >= minimumVotes else {
            return .unsure("Not enough picture to tell: the sampled frames were too dark. Try again in a brighter scene.")
        }
        func side(_ values: [Double]) -> Double? {
            let sorted = values.sorted()
            // The 35th percentile: reached by at least two thirds of the frames.
            let chosen = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.35))]
            let agreeing = sorted.filter { abs($0 - chosen) <= tolerance }.count
            return Double(agreeing) >= Double(sorted.count) * 0.6 ? chosen : nil
        }
        guard var top = side(votes.map(\.top)), var bottom = side(votes.map(\.bottom)), let left = side(votes.map(\.left)), let right = side(votes.map(\.right)) else {
            return .unsure("The edges are not the same from frame to frame, so Reel left the picture alone.")
        }
        // Real bars are the same on both sides: a small difference is the edge of the picture itself, so the smaller bar is used on both.
        if abs(top - bottom) <= 0.03 { let m = min(top, bottom); top = m; bottom = m }
        var l = left, r = right
        if abs(l - r) <= 0.03 { let m = min(l, r); l = m; r = m }
        let rect = NormalizedRect(x: l, y: top, width: 1 - l - r, height: 1 - top - bottom)
        if top + bottom < 0.02, l + r < 0.02 { return .noBars }
        guard rect.width >= 0.3, rect.height >= 0.3 else { return .unsure("Most of the picture looked black, so Reel left it alone.") }
        return .found(rect)
    }
}

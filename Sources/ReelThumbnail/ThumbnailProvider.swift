import CoreGraphics
import Foundation
import QuickLookPoster
import QuickLookThumbnailing

/// Finder icon previews for videos the system cannot show itself (MKV, WebM, AVI, TS, OGV and the rest of Reel's containers). A poster frame from the
/// file, scaled to the size asked for, within the extractor's time and memory limits. Runs inside the Quick Look thumbnail extension's sandbox.
@objc(ReelThumbnailProvider)
final class ReelThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(for request: QLFileThumbnailRequest, _ handler: @escaping (QLThumbnailReply?, Error?) -> Void) {
        let longest = max(request.maximumSize.width, request.maximumSize.height) * request.scale
        let url = request.fileURL
        DispatchQueue.global(qos: .utility).async {
            do {
                let poster = try PosterExtractor.poster(for: url, maxDimension: Int(min(longest, 1024)), timeLimit: 4)
                let aspect = CGFloat(poster.image.width) / CGFloat(poster.image.height)
                var size = request.maximumSize
                if aspect > size.width / size.height { size.height = size.width / aspect } else { size.width = size.height * aspect }
                let image = poster.image
                handler(QLThumbnailReply(contextSize: size, drawing: { context in
                    context.interpolationQuality = .high
                    context.draw(image, in: CGRect(origin: .zero, size: size))
                    return true
                }), nil)
            } catch {
                handler(nil, error)
            }
        }
    }
}

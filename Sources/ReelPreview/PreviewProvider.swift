import Foundation
import ImageIO
import QuickLookUI
import QuickLookPoster
import UniformTypeIdentifiers

/// The space-bar preview in the Finder for the same containers: a still poster frame. (The preview cannot play the video: Quick Look plays only what
/// the system can decode.) Same limits as the thumbnail.
@objc(ReelPreviewProvider)
final class ReelPreviewProvider: QLPreviewProvider, QLPreviewingController {
    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let url = request.fileURL
        let poster = try await Task.detached(priority: .utility) { try PosterExtractor.poster(for: url, maxDimension: 1600, timeLimit: 6) }.value
        let size = CGSize(width: poster.image.width, height: poster.image.height)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw PosterExtractor.Failure.noPicture }
        CGImageDestinationAddImage(destination, poster.image, nil)
        guard CGImageDestinationFinalize(destination) else { throw PosterExtractor.Failure.noPicture }
        let png = data as Data
        let reply = QLPreviewReply(dataOfContentType: .png, contentSize: size) { _ in png }
        reply.title = url.lastPathComponent
        return reply
    }
}

import SwiftUI

/// The two lines under a poster, on the wall and on the pages that show posters. Quiet at normal white, so that the pictures come first. With a brightness chosen they are ordinary
/// text like the names in Reel's Library: the title has all of it, the line under it a little less.
struct PlexPosterWords: ShapeStyle {
    enum Line { case title, under }
    let line: Line

    static func style(_ line: Line, in hdr: HDRInterface) -> HDRForeground {
        switch line {
        case .title: hdr.isActive ? .hdrPrimary : .hdrSecondary
        case .under: hdr.isActive ? .hdrSecondary : .hdrTertiary
        }
    }

    func resolve(in environment: EnvironmentValues) -> some ShapeStyle { Self.style(line, in: environment.hdrInterface).resolve(in: environment) }
}

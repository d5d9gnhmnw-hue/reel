import VideoToolbox

/// Which file of a film: what this Mac's media engine decodes first, then the largest picture, then HDR, then the higher data rate.
/// The server is never asked to make another one.
enum PlexVersionChoice {
    static func thisMac() -> MediaEngineFacts { MediaEngineFacts(decodesAV1: VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) }

    /// (10-bit H.264 has no decoder block on any Mac, so it counts as software although the plan's row reads "up to 10 bit".)
    static func decodedInHardware(_ version: PlexVersion, mac: MediaEngineFacts) -> Bool {
        let plain = version.chroma.isEmpty || version.chroma == "4:2:0"
        switch version.videoCodec.lowercased() {
        case "hevc", "h265": return plain && version.bitDepth <= 10
        case "h264", "avc": return plain && version.bitDepth <= 8
        case "av1": return mac.decodesAV1 && plain && version.bitDepth <= 10
        default: return false
        }
    }

    static func best(of versions: [PlexVersion], mac: MediaEngineFacts, link: PlexConnection.Reach) -> PlexVersion? {
        func rank(_ v: PlexVersion) -> (Int, Int, Int, Int) {
            (decodedInHardware(v, mac: mac) ? 1 : 0, max(0, min(v.width, 100_000)) * max(0, min(v.height, 100_000)), v.range == .sdr ? 0 : 1, v.bitrate)
        }
        // Equal ones keep the server's order.
        return versions.filter { !$0.parts.isEmpty }.reduce(nil) { best, one in best.map { rank(one) > rank($0) ? one : $0 } ?? one }
    }
}

import Foundation

/// Makes a copy of a video in a form `AVPlayer` can send over AirPlay (H.264 or HEVC with AAC in an MP4 or QuickTime file), for the files only the
/// extended engine can open. Reel itself has no converter: the Convert feature (File menu) or a stream-out feature sets `AirPlayPreparation.provider`
/// the item is off, with a reason, only while another conversion runs or no provider is set.
protocol AirPlayPreparing: AnyObject {
    /// nil when a copy can be made now, otherwise a short reason.
    var unavailableReason: String? { get }
    /// Writes an AirPlay-compatible copy of `source` and returns its location. `progress` reports 0 to 1. Throws `CancellationError` when cancelled.
    func prepareAirPlayCopy(of source: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL
}

@MainActor
enum AirPlayPreparation {
    /// The conversion queue (File ▸ Convert) does the work; tests replace it.
    static var provider: (any AirPlayPreparing)? = ConversionQueueAirPlayConverter.shared

    static let notAvailableYet = "Converting for AirPlay is not available in this version yet"

    /// Why "Convert for AirPlay…" is off, nil when it can run.
    static var unavailableReason: String? { provider.map(\.unavailableReason) ?? notAvailableYet }
}

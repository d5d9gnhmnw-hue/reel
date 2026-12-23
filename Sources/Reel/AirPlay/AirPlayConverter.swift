import Foundation

/// The provider behind Playback ▸ AirPlay ▸ Convert for AirPlay…: the same conversion queue as File ▸ Convert (one job at a time, the
/// Conversions window, the Conversion statistics row, notifications), asked for H.264 with AAC in an MP4 file, which every AirPlay receiver takes.
/// The copy is written next to the original (or in the recordings folder when that folder is read-only) and named "Name (AirPlay).mp4".
@MainActor
final class ConversionQueueAirPlayConverter: AirPlayPreparing {
    static let shared = ConversionQueueAirPlayConverter()

    nonisolated var unavailableReason: String? {
        MainActor.assumeIsolated { ConversionQueue.shared.hasActive ? "Finish the other conversion first. The Conversions window shows it" : nil }
    }

    /// Where the copy goes and what it is called.
    static func destination(for source: URL) -> URL {
        let folder = source.deletingLastPathComponent()
        let target = FileManager.default.isWritableFile(atPath: folder.path) ? folder : ExportPreferences.shared.recordingFolder
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        return ConvertNaming.uniqueURL(in: target, base: source.deletingPathExtension().lastPathComponent + " (AirPlay)", ext: "mp4")
    }

    nonisolated func prepareAirPlayCopy(of source: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let job = await MainActor.run { () -> ConversionJob in
            var request = ConvertRequest(source: source, destination: Self.destination(for: source), preset: .appleH264)
            request.title = source.deletingPathExtension().lastPathComponent + " for AirPlay"
            request.replaceable = .nothing
            return ConversionQueue.shared.enqueue(request)
        }
        while true {
            if Task.isCancelled {
                await MainActor.run { ConversionQueue.shared.cancel(job) }
                throw CancellationError()
            }
            let (state, fraction) = await MainActor.run { (job.state, job.progress.fraction) }
            progress(fraction)
            switch state {
            case .finished: return await MainActor.run { job.outputURL }
            case .failed(let why): throw ConvertError.failed(why)
            case .cancelled: throw CancellationError()
            case .waiting, .running: try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }
}

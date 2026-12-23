import Foundation

/// Reel --record URL --out FOLDER [--name BASE] [--stop-after S] [--stop-after-mb N] [--part-seconds S] [--for S] [--container auto|ts|mkv] [--pre-roll S --record-after T]
///   Records a stream (or a file standing in for one) the way Playback ▸ Recording ▸ Start Recording does, without opening a window, and prints every file written,
///   the bytes, the seconds, the reconnects and why it stopped. `--for S` stops it from outside after S seconds (a live source never ends by itself).
enum RecordCLI {
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--record"), i + 1 < args.count else { return false }
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let text = args[i + 1]
        let source = URL(string: text).flatMap { $0.scheme == nil ? nil : $0 } ?? URL(fileURLWithPath: text)
        let folder = URL(fileURLWithPath: value("--out") ?? ".", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recorder = LiveRecorder(source: source, folder: folder, baseName: value("--name") ?? "Recording", container: value("--container") ?? "auto")
        recorder.stopAfterSeconds = value("--stop-after").flatMap(Double.init)
        recorder.stopAfterBytes = value("--stop-after-mb").flatMap(Double.init).map { Int64($0 * 1_000_000) }
        recorder.segmentSeconds = value("--part-seconds").flatMap(Double.init)
        // --pre-roll S --record-after T: listen first, keep the last S seconds, and start writing after T seconds (what "Record from 30 Seconds Ago" does).
        let preRoll = value("--pre-roll").flatMap(Double.init) ?? 0
        recorder.preRollSeconds = preRoll
        let recordAfter = value("--record-after").flatMap(Double.init)
        let outside = value("--for").flatMap(Double.init)
        DispatchQueue.global(qos: .userInitiated).async {
            recorder.start()
            if preRoll > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + (recordAfter ?? 0)) { print(String(format: "pre-roll: %.1f s kept, %lld bytes (peak %lld)", recorder.bufferedSeconds, recorder.bufferedBytes, recorder.peakBufferedBytes)); recorder.beginRecording() } }
            if let outside { DispatchQueue.global().asyncAfter(deadline: .now() + outside) { recorder.requestStop() } }
            switch recorder.waitUntilFinished(timeout: (outside ?? 3600) + 30) {
            case .success(let s)?:
                for part in s.parts { print("file: \(part.path)") }
                print(String(format: "recorded %d file(s) · %lld bytes · %.1f s of waiting · %d reconnects · %d discontinuities", s.parts.count, s.bytes, s.seconds, s.reconnects, s.discontinuities))
                print("stopped: \(s.stoppedBecause ?? (outside != nil ? "from outside" : "the source ended"))")
                exit(0)
            case .failure(let error)?:
                print("failed: \(NetworkSource.redactLogLine(error.localizedDescription))")
                exit(1)
            case nil:
                print("failed: the recording did not finish")
                exit(1)
            }
        }
        return true
    }
}

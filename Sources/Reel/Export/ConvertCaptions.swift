import Foundation

/// Closed captions in a conversion (File ▸ Convert, Export Clip): which of the source's caption channels stay in the new file, and what is done
/// for the ones that cannot. The rules are `CaptionCarrying`'s (stream copy keeps them, FFmpeg's libx264 keeps them, the VideoToolbox encoders
/// drop them); this file maps a `ConvertPlan` onto them, writes the sidecar and checks the result.
enum ConvertCaptions {
    /// How the plan treats the picture: nil when no picture is kept (sound only, or no video) so there is nothing to carry captions in.
    static func videoPath(of plan: ConvertPlan) -> CaptionCarrying.VideoPath? {
        for track in plan.keptTracks where track.kind == .video {
            switch track.action {
            case .copy, .copyRetagged: return .streamCopy
            case .encodeVideo(let e): return e.encoder.hasSuffix("videotoolbox") ? .hardwareEncode : .softwareEncode(encoder: e.encoder)
            default: continue
            }
        }
        return nil
    }

    /// What will happen to `channels` in the file `plan` describes. `nothingToKeep` without channels or without a picture to hold them.
    static func plan(channels: [CaptionChannel], info: MediaInfo, convertPlan: ConvertPlan) -> CaptionCarrying.Plan {
        guard !channels.isEmpty, let path = videoPath(of: convertPlan), let codec = info.primaryVideo?.codecName else {
            return CaptionCarrying.Plan(outcome: .nothingToKeep, note: nil)
        }
        return CaptionCarrying.plan(sourceCarriesCaptions: true, videoCodec: codec, outputContainer: convertPlan.container.fileExtension, path: path)
    }

    struct Result: Equatable, Sendable {
        var plan: CaptionCarrying.Plan
        /// The check written for the job (nil when there was nothing to keep).
        var check: ConvertVerify.Check?
        var sidecar: URL?
    }

    /// After a finished job: verify that the captions stayed, or write the sidecar when they could not. Blocking (reads both files); runs on the converting thread.
    static func finish(info: MediaInfo, convertPlan: ConvertPlan, request: ConvertRequest, output: URL, interrupt: IOInterruptToken? = nil) -> Result {
        let source = request.source
        // The captions of the picture that was kept: of the program converted, not of the file's first.
        let pictures = Set(info.videoStreams.map(\.index))
        let stream = convertPlan.keptTracks.first { $0.kind == .video && pictures.contains($0.sourceIndex) }?.sourceIndex
        let channels = source.isFileURL ? CaptionCarrying.channels(of: source, from: request.from, to: request.to, stream: stream, interrupt: interrupt) : []
        let plan = plan(channels: channels, info: info, convertPlan: convertPlan)
        switch plan.outcome {
        case .nothingToKeep:
            return Result(plan: plan, check: nil, sidecar: nil)
        case .kept:
            let ok = CaptionCarrying.verify(output: output, expected: channels, interrupt: interrupt)
            return Result(plan: plan, check: ConvertVerify.Check(name: "Closed captions", passed: ok,
                                                                 detail: ok ? "all \(channels.count) caption channel\(channels.count == 1 ? "" : "s") found in the new file" : "the new file lost caption channels"), sidecar: nil)
        case .lostUseSidecar:
            do {
                if let url = try CaptionCarrying.writeSidecar(source: source, beside: output, from: request.from, to: request.to, stream: stream, interrupt: interrupt) {
                    return Result(plan: plan, check: ConvertVerify.Check(name: "Closed captions", passed: true, detail: "saved beside the file as \(url.lastPathComponent)"), sidecar: url)
                }
                return Result(plan: plan, check: ConvertVerify.Check(name: "Closed captions", passed: false, detail: "no caption text could be read"), sidecar: nil)
            } catch {
                return Result(plan: plan, check: ConvertVerify.Check(name: "Closed captions", passed: false, detail: "the .srt could not be written (\(error.localizedDescription))"), sidecar: nil)
            }
        }
    }
}

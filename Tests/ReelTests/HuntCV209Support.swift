import AVFoundation
import CFFmpeg
import os
import XCTest
@testable import Reel

/// Lane CV209: runs conversions with software encoders and reads the results back with the system's own player code.
enum CV209 {
    /// One conversion with the chip's encoder taken out of the plan (`encoder` stands in for it).
    static func convert(_ source: URL, to out: URL, preset: ConvertPreset, container: OutputContainer = .mp4, from: Double? = nil, until: Double? = nil, encoder: String = "libx264",
                        set: (inout ConvertRequest) -> Void = { _ in }, hook: (MediaConverter) -> Void = { _ in }) throws -> (plan: ConvertPlan, info: MediaInfo, request: ConvertRequest, result: ConvertResult, failed: [String]) {
        var r = ConvertRequest(source: source, destination: out, preset: preset)
        r.container = container
        r.from = from; r.to = until; r.isClip = from != nil || until != nil
        r.deinterlaceAutomatic = preset.reencodesVideo
        set(&r)
        let info = try MediaProbe.forConverting(source)
        let size = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        var plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: size)
        for i in plan.tracks.indices {
            if case .encodeVideo(var v) = plan.tracks[i].action { v.encoder = encoder; if encoder == "libx264" { v.tenBit = false }; plan.tracks[i].action = .encodeVideo(v) }
        }
        let converter = MediaConverter(request: r, info: info, plan: plan)
        hook(converter)
        let result = try converter.run()
        let failed = ConvertVerify.verify(plan: plan, source: info, request: r, output: result.url, measuredSeconds: result.mediaSeconds)
            .filter { !$0.passed && !(preset.reencodesVideo && ["Picture codec", "HEVC tag", "Bit depth"].contains($0.name)) }.map { "\($0.name): \($0.detail)" }
        return (plan, info, r, result, failed)
    }

    /// What the system's player code makes of a file.
    static func system(_ url: URL, wav: URL? = nil) async -> [String: Any] {
        var out: [String: Any] = [:]
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let images = AVAssetImageGenerator(asset: asset)
        if let (image, at) = try? await images.image(at: .zero) { out["thumbnail"] = [at.seconds, Double(brightness(image))] } else { out["thumbnail"] = "none" }
        do {
            out["playable"] = try await asset.load(.isPlayable)
            out["duration"] = try await asset.load(.duration).seconds
            for track in try await asset.load(.tracks) {
                let kind = track.mediaType.rawValue
                let range = try await track.load(.timeRange), playable = try await track.load(.isPlayable), decodable = try await track.load(.isDecodable), on = try await track.load(.isEnabled)
                let turn = try await track.load(.preferredTransform), size = try await track.load(.naturalSize)
                var line: [String: Any] = ["start": range.start.seconds, "length": range.duration.seconds, "playable": playable, "decodable": decodable, "enabled": on]
                if kind == "vide" { line["turn"] = [turn.a, turn.b, turn.c, turn.d].map { Double($0) }; line["size"] = [Double(size.width), Double(size.height)] }
                line["segments"] = try await track.load(.segments).map { s in "\(s.isEmpty ? "empty " : "")\(String(format: "%.3f+%.3f->%.3f", s.timeMapping.source.start.seconds, s.timeMapping.source.duration.seconds, s.timeMapping.target.start.seconds))" }
                if kind == "vide", decodable {
                    let reader = try AVAssetReader(asset: asset)
                    let o = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
                    reader.add(o); reader.startReading()
                    var times: [Double] = [], numbers: [Int] = []
                    while let b = o.copyNextSampleBuffer() {
                        guard let p = CMSampleBufferGetImageBuffer(b) else { continue }
                        times.append(CMSampleBufferGetPresentationTimeStamp(b).seconds)
                        numbers.append(number(p))
                    }
                    line["pictures"] = times.count
                    line["times"] = times
                    line["numbers"] = numbers
                    if reader.status == .failed { line["error"] = "\(reader.error?.localizedDescription ?? "?")" }
                }
                if kind == "soun", decodable {
                    let reader = try AVAssetReader(asset: asset)
                    let o = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
                    reader.add(o); reader.startReading()
                    var samples: [Int16] = [], first: Double?
                    while let b = o.copyNextSampleBuffer() {
                        let time = CMSampleBufferGetPresentationTimeStamp(b).seconds
                        if first == nil { first = time }
                        guard let block = CMSampleBufferGetDataBuffer(b) else { continue }
                        let n = CMBlockBufferGetDataLength(block) / 2
                        // Laid out by its time stamps.
                        let place = Int(((time - (first ?? 0)) * 48000).rounded())
                        if place > samples.count + 48 { samples.append(contentsOf: repeatElement(0, count: place - samples.count)) }
                        let at = samples.count
                        samples.append(contentsOf: repeatElement(0, count: n))
                        samples.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n * 2, destination: $0.baseAddress!.advanced(by: at * 2)) }
                    }
                    line["first"] = first ?? -1
                    line["samples"] = samples.count
                    line["beeps"] = beeps(samples).map { [((first ?? 0) + $0.0), Double($0.1)] }
                    if reader.status == .failed { line["error"] = "\(reader.error?.localizedDescription ?? "?")" }
                }
                out["\(kind) \(track.trackID)"] = line
            }
        } catch { out["error"] = error.localizedDescription }
        return out
    }

    /// The average brightness of the upper half (0 for black; work/gen.py's pictures have 40 and more).
    static func brightness(_ image: CGImage) -> Int {
        var data = [UInt8](repeating: 0, count: 32 * 18)
        guard let c = CGContext(data: &data, width: 32, height: 18, bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return -1 }
        c.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 18))
        return data.prefix(32 * 9).reduce(0) { $0 + Int($1) } / (32 * 9)
    }

    /// What the system's player shows and sounds between two places of a file, silent for the room: (place, picture number) and (place, beep number).
    @MainActor
    static func play(_ url: URL, from: Double, to: Double) async -> [String: Any] {
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        item.add(output)
        let ear = Ear()
        if let track = try? await item.asset.loadTracks(withMediaType: .audio).first, let tap = ear.tap() {
            let p = AVMutableAudioMixInputParameters(track: track)
            p.audioTapProcessor = tap
            let mix = AVMutableAudioMix(); mix.inputParameters = [p]
            item.audioMix = mix
        }
        let player = AVPlayer(playerItem: item)
        player.volume = 0
        player.automaticallyWaitsToMinimizeStalling = false
        let limit = Date().addingTimeInterval(10)
        while item.status == .unknown, Date() < limit { try? await Task.sleep(for: .milliseconds(10)) }
        var out: [String: Any] = ["status": item.status == .readyToPlay ? "ready" : "failed \(item.error?.localizedDescription ?? "?")"]
        guard item.status == .readyToPlay else { return out }
        await player.seek(to: CMTime(seconds: from, preferredTimescale: 90000), toleranceBefore: .zero, toleranceAfter: .zero)
        var seen: [[Double]] = []
        func look() {
            let now = item.currentTime()
            var shown = CMTime.invalid
            guard output.hasNewPixelBuffer(forItemTime: now), let p = output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: &shown) else { return }
            seen.append([shown.seconds, Double(number(p)), now.seconds])
        }
        for _ in 0..<30 { look(); if !seen.isEmpty { break }; try? await Task.sleep(for: .milliseconds(10)) }
        player.play()
        let end = Date().addingTimeInterval(to - from + 3)
        while Date() < end, player.currentTime().seconds < to, item.status == .readyToPlay { look(); try? await Task.sleep(for: .milliseconds(5)) }
        player.pause()
        out["reached"] = player.currentTime().seconds
        out["error"] = item.error?.localizedDescription ?? ""
        out["seen"] = seen
        out["heard"] = ear.beeps().map { [$0.0, Double($0.1)] }
        return out
    }

    /// Listens to what the system's player is about to play, with the place of each bit in the film.
    final class Ear: @unchecked Sendable {
        private let lock = NSLock()
        private var pieces: [(Double, [Float])] = []
        private var rate = 48000.0
        func tap() -> MTAudioProcessingTap? {
            var made: MTAudioProcessingTap?
            var calls = MTAudioProcessingTapCallbacks(version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: Unmanaged.passRetained(self).toOpaque(), init: { _, info, storage in storage.pointee = info },
                finalize: nil, prepare: { tap, _, format in Unmanaged<Ear>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().rate = format.pointee.mSampleRate }, unprepare: nil,
                process: { tap, frames, _, buffers, framesOut, flagsOut in
                    var range = CMTimeRange.invalid
                    guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, &range, framesOut) == noErr, range.isValid else { return }
                    let me = Unmanaged<Ear>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    guard let first = UnsafeMutableAudioBufferListPointer(buffers).first, let data = first.mData else { return }
                    let n = Int(framesOut.pointee), channels = max(1, Int(first.mNumberChannels))
                    let p = data.assumingMemoryBound(to: Float.self)
                    me.lock.withLock { me.pieces.append((range.start.seconds, (0..<n).map { p[$0 * channels] })) }
                })
            MTAudioProcessingTapCreate(kCFAllocatorDefault, &calls, kMTAudioProcessingTapCreationFlag_PreEffects, &made)
            return made
        }
        func beeps() -> [(Double, Int)] {
            let (all, rate) = lock.withLock { (pieces, rate) }
            guard let start = all.first?.0 else { return [] }
            var line: [Int16] = []
            for (time, samples) in all {
                let place = Int(((time - start) * rate).rounded())
                if place > line.count + 48 { line.append(contentsOf: repeatElement(0, count: min(place - line.count, 60 * 48000))) }
                line.append(contentsOf: samples.map { Int16(max(-1, min(1, $0)) * 32767) })
            }
            return CV209.beeps(line, rate: Int(rate)).map { (start + $0.0, $0.1) }
        }
    }

    /// The number work/gen.py put into a picture: 16 blocks in its lower third.
    static func number(_ p: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(p, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(p, 0) else { return -1 }
        let w = CVPixelBufferGetWidth(p), h = CVPixelBufferGetHeight(p), stride = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
        let row = base.assumingMemoryBound(to: UInt8.self) + stride * (h * 5 / 6)
        var v = 0
        for k in 0..<16 { v = v << 1 | (row[w * (2 * k + 1) / 32] > 128 ? 1 : 0) }
        return v
    }

    static func beeps(_ a: [Int16], rate: Int = 48000) -> [(Double, Int)] {
        var out: [(Double, Int)] = [], i = 0
        while i < a.count {
            guard abs(Int(a[i])) > 5000 else { i += 1; continue }
            let e = min(a.count, i + rate * 45 / 1000)
            var z = 0
            for k in (i + 1)..<max(i + 1, e) where (a[k - 1] < 0) != (a[k] < 0) { z += 1 }
            let f = Double(z) / 2 / (Double(e - i) / Double(rate))
            out.append((Double(i) / Double(rate), Int(((f - 600) / 100).rounded())))
            i += rate / 5
        }
        return out
    }
}

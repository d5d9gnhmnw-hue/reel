import AVFoundation
import AudioToolbox
import MediaToolbox
import os

/// Night Mode and Dialogue Boost for AVPlayer: an `MTAudioProcessingTap` on each audio track of the item, hosted in an
/// `AVAudioMix`. The tap gets the decoded PCM before volume and rate are applied, runs the same `AudioDynamics` the extended
/// engine uses, and writes the result back in place. The mix is only installed while a switch is on (a tap changes how AVPlayer
/// treats the track, so it is not attached when there is nothing to do).
final class AudioDynamicsTap {
    /// How many times a tap started its detector over because a buffer did not continue the one before (tests and diagnostics).
    /// Taps alive right now (tests check that closing a file ends them all).
    static let liveContexts = OSAllocatedUnfairLock(initialState: 0)
    static let restarts = OSAllocatedUnfairLock(initialState: 0)
    /// Those of them that the system asked for: it says so when a stream begins, and again when it had to begin once more (a short stall under load).
    static let systemStarts = OSAllocatedUnfairLock(initialState: 0)

    /// One tap's state: created for a track, prepared by AVFoundation with the real processing format, used on its audio thread.
    final class Context {
        let box: AudioEnhancementBox
        let labels: [Int]?
        fileprivate var stage: AudioStage?
        fileprivate var channelCount = 0
        fileprivate var interleaved = false
        fileprivate var supported = false
        fileprivate var table: UnsafeMutablePointer<UnsafeMutablePointer<Float>>?
        /// Where the next buffer should start in the track's own time when playback is continuous; nil before the first buffer.
        fileprivate var expectedNext: CMTime?

        init(box: AudioEnhancementBox, labels: [Int]?) {
            self.box = box
            self.labels = labels
            AudioDynamicsTap.liveContexts.withLock { $0 += 1 }
        }

        deinit { AudioDynamicsTap.liveContexts.withLock { $0 -= 1 } }

        fileprivate func prepare(_ format: AudioStreamBasicDescription) {
            let isFloat = format.mFormatID == kAudioFormatLinearPCM && format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mBitsPerChannel == 32
            channelCount = Int(format.mChannelsPerFrame)
            interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
            supported = isFloat && channelCount > 0 && channelCount <= 32
            guard supported else { return }
            let roles: AudioChannelRoles
            if let labels, labels.count == channelCount {
                roles = .full(labels: labels)
            } else if channelCount >= 5 {
                // No layout on the track: surround files in MPEG order are L R C LFE …; 5.0 is L R C Ls Rs.
                roles = .mpegOrder(count: channelCount)
            } else {
                roles = .stereo(channelCount)
            }
            stage = AudioStage(sampleRate: format.mSampleRate, roles: roles, controls: box.stage)
            box.publish(center: roles.center != nil, folded: false)
            table = .allocate(capacity: channelCount)
        }

        fileprivate func unprepare() {
            table?.deallocate()
            table = nil
            stage = nil
            expectedNext = nil
        }

        /// A buffer that does not continue the one before it (a seek, a loop jump, a track switch) starts the detector over, like the
        /// extended engine's fresh decoder does after a seek; the level of what played before says nothing about what plays now.
        fileprivate func noteTime(_ range: CMTimeRange, flags: MTAudioProcessingTapFlags) {
            guard let stage else { return }
            func restart() { stage.dynamics.resetState(); stage.resetFilters(); AudioDynamicsTap.restarts.withLock { $0 += 1 } }
            defer {
                let end = range.end
                expectedNext = range.start.isNumeric && range.duration.isNumeric && end.isNumeric ? end : nil
            }
            guard range.start.isNumeric else { return }
            if flags & kMTAudioProcessingTapFlag_StartOfStream != 0 { AudioDynamicsTap.systemStarts.withLock { $0 += 1 }; restart(); return }
            guard let expected = expectedNext else { return }
            if abs(range.start.seconds - expected.seconds) > Self.continuityTolerance { restart() }
        }

        static let continuityTolerance = 0.03

        fileprivate func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
            guard supported, let stage, let table, frames > 0 else { return }
            let dynamics = stage.dynamics
            box.sync(stage)
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            if interleaved {
                guard buffers.count == 1, let data = buffers[0].mData, Int(buffers[0].mNumberChannels) == channelCount else { return }
                stage.process(interleaved: data.assumingMemoryBound(to: Float.self), frames: frames)
            } else {
                guard buffers.count == channelCount else { return }
                for c in 0..<channelCount {
                    guard let data = buffers[c].mData else { return }
                    table[c] = data.assumingMemoryBound(to: Float.self)
                }
                stage.process(channels: UnsafePointer(table), frames: frames)
            }
            box.publish(gainDB: dynamics.nightMode ? dynamics.appliedGainDB : nil)
            if dynamics.volumeBoost != 1 || dynamics.appliedBoostDB != 0 { box.publish(boostDB: dynamics.appliedBoostDB) }
        }
    }

    /// A tap for one track; nil when the system refuses to create it.
    static func makeTap(box: AudioEnhancementBox, labels: [Int]?) -> MTAudioProcessingTap? {
        let context = Context(box: box, labels: labels)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(context).toOpaque(),
            init: { _, clientInfo, storageOut in storageOut.pointee = clientInfo },
            finalize: { tap in Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in
                Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().prepare(format.pointee)
            },
            unprepare: { tap in
                Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().unprepare()
            },
            process: { tap, frames, _, bufferList, framesOut, flagsOut in
                var range = CMTimeRange()
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, bufferList, flagsOut, &range, framesOut) == noErr else { return }
                let context = Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                context.noteTime(range, flags: flagsOut.pointee)
                context.process(bufferList, frames: Int(framesOut.pointee))
            })
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap)
        if status != noErr {
            // The context was retained for the tap that never came to be.
            Unmanaged<Context>.passUnretained(context).release()
            return nil
        }
        return tap
    }

    /// The CoreAudio channel labels of a track in channel order, when the file declares a layout.
    static func labels(of track: AVAssetTrack) async -> [Int]? {
        guard let descriptions = try? await track.load(.formatDescriptions) else { return nil }
        for description in descriptions {
            var size = 0
            guard let layout = CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: &size) else { continue }
            if let labels = channelLabels(layout: layout, size: size) { return labels }
        }
        return nil
    }

    static func channelLabels(layout: UnsafePointer<AudioChannelLayout>, size: Int) -> [Int]? {
        let tag = layout.pointee.mChannelLayoutTag
        if tag == kAudioChannelLayoutTag_UseChannelDescriptions {
            let count = Int(layout.pointee.mNumberChannelDescriptions)
            // Read from the layout itself: a copy of the first description has nothing behind it.
            let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!, stride = MemoryLayout<AudioChannelDescription>.stride
            guard count > 0, size >= offset, count <= (size - offset) / stride else { return nil }
            let base = UnsafeRawPointer(layout).advanced(by: offset)
            return (0..<count).map { Int(base.load(fromByteOffset: $0 * stride, as: AudioChannelDescription.self).mChannelLabel) }
        }
        if tag == kAudioChannelLayoutTag_UseChannelBitmap {
            var bitmap = layout.pointee.mChannelBitmap
            var infoSize: UInt32 = 0
            guard AudioFormatGetPropertyInfo(kAudioFormatProperty_ChannelLayoutForBitmap, UInt32(MemoryLayout<AudioChannelBitmap>.size), &bitmap, &infoSize) == noErr, infoSize > 0 else { return nil }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(infoSize), alignment: MemoryLayout<AudioChannelLayout>.alignment)
            defer { raw.deallocate() }
            guard AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutForBitmap, UInt32(MemoryLayout<AudioChannelBitmap>.size), &bitmap, &infoSize, raw) == noErr else { return nil }
            let result = raw.assumingMemoryBound(to: AudioChannelLayout.self)
            let count = Int(result.pointee.mNumberChannelDescriptions)
            return withUnsafePointer(to: &result.pointee.mChannelDescriptions) { first in
                UnsafeBufferPointer(start: first, count: count).map { Int($0.mChannelLabel) }
            }
        }
        return channelLabels(layoutTag: tag)
    }

    static func channelLabels(layoutTag tag: AudioChannelLayoutTag) -> [Int]? { SurroundLayout.labels(forTag: tag) }

    /// An audio mix with a tap on every audio track of `asset`; nil when there is no audio or no tap could be made.
    static func makeMix(for asset: AVAsset, box: AudioEnhancementBox) async -> AVAudioMix? {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else { return nil }
        var parameters: [AVAudioMixInputParameters] = []
        for track in tracks {
            let labels = await labels(of: track)
            guard let tap = makeTap(box: box, labels: labels) else { continue }
            let input = AVMutableAudioMixInputParameters(track: track)
            input.audioTapProcessor = tap
            parameters.append(input)
        }
        guard !parameters.isEmpty else { return nil }
        let mix = AVMutableAudioMix()
        mix.inputParameters = parameters
        return mix
    }
}

import AVFoundation
import CoreMedia
import CoreVideo
import VideoToolbox

// Makes a small MV-HEVC (spatial) movie: the left eye is a red-ish moving bar pattern, the right eye a blue-ish one.
let out = URL(fileURLWithPath: CommandLine.arguments[1])
// Usage: swiftc -O make-spatial-fixture.swift -o make-spatial && ./make-spatial OUT.mov [FRAMES [WIDTH HEIGHT]]
let args = CommandLine.arguments
let frames = args.count > 2 ? Int(args[2]) ?? 60 : 60
let width = args.count > 4 ? Int(args[3]) ?? 640 : 640, height = args.count > 4 ? Int(args[4]) ?? 360 : 360
try? FileManager.default.removeItem(at: out)
let writer = try AVAssetWriter(outputURL: out, fileType: .mov)
let settings: [String: Any] = [
    AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
    AVVideoCompressionPropertiesKey: [
        kVTCompressionPropertyKey_MVHEVCVideoLayerIDs as String: [0, 1],
        kVTCompressionPropertyKey_MVHEVCViewIDs as String: [0, 1],
        kVTCompressionPropertyKey_MVHEVCLeftAndRightViewIDs as String: [0, 1],
        kVTCompressionPropertyKey_HasLeftStereoEyeView as String: true,
        kVTCompressionPropertyKey_HasRightStereoEyeView as String: true,
        kVTCompressionPropertyKey_AverageBitRate as String: 4_000_000,
    ] as [String: Any],
]
let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
let adaptor = AVAssetWriterInputTaggedPixelBufferGroupAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
])
writer.add(input)
guard writer.startWriting() else { print("startWriting failed: \(String(describing: writer.error))"); exit(1) }
writer.startSession(atSourceTime: .zero)

func picture(eye: Int, frame: Int) -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    let b = buffer!
    CVPixelBufferLockBaseAddress(b, [])
    let base = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRow(b)
    for y in 0..<height { for x in 0..<width {
        let bar = ((x + frame * 4) / 40) % 2 == 0
        let o = y * stride + x * 4
        // BGRA: left eye red-ish, right eye blue-ish; the bar position shifts by 12 px between the eyes (a parallax).
        let shifted = (((x + (eye == 0 ? 0 : 12)) + frame * 4) / 40) % 2 == 0
        let on = eye == 0 ? bar : shifted
        base[o] = eye == 1 ? (on ? 220 : 60) : 30
        base[o + 1] = 40
        base[o + 2] = eye == 0 ? (on ? 220 : 60) : 30
        base[o + 3] = 255
    } }
    CVPixelBufferUnlockBaseAddress(b, [])
    return b
}

for n in 0..<frames {
    while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
    let left = CMTaggedBuffer(tags: [.stereoView(.leftEye), .videoLayerID(0)], pixelBuffer: picture(eye: 0, frame: n))
    let right = CMTaggedBuffer(tags: [.stereoView(.rightEye), .videoLayerID(1)], pixelBuffer: picture(eye: 1, frame: n))
    if !adaptor.appendTaggedBuffers([left, right], withPresentationTime: CMTime(value: Int64(n), timescale: 30)) { print("append failed at \(n): \(String(describing: writer.error))"); exit(1) }
}
input.markAsFinished()
let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
print(writer.status == .completed ? "wrote \(out.path)" : "failed: \(String(describing: writer.error))")

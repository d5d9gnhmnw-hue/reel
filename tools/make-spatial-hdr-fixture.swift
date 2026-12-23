// HDR variant of make-spatial-fixture.swift: 10-bit BT.2020 MV-HEVC. HDR=pq|hlg swiftc -O this -o mk && HDR=pq ./mk OUT.mov 60
import AVFoundation
import CoreMedia
import CoreVideo
import VideoToolbox

// Makes a small MV-HEVC (spatial) movie: the left eye is a red-ish moving bar pattern, the right eye a blue-ish one.
let out = URL(fileURLWithPath: CommandLine.arguments[1])
// Usage: swiftc -O make-spatial-fixture.swift -o make-spatial && ./make-spatial OUT.mov [FRAMES [WIDTH HEIGHT]]
let args = CommandLine.arguments
let hdr = ProcessInfo.processInfo.environment["HDR"] ?? "pq"
let transfer = hdr == "pq" ? AVVideoTransferFunction_SMPTE_ST_2084_PQ : AVVideoTransferFunction_ITU_R_2100_HLG
let fmt = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
let frames = args.count > 2 ? Int(args[2]) ?? 60 : 60
let width = args.count > 4 ? Int(args[3]) ?? 640 : 640, height = args.count > 4 ? Int(args[4]) ?? 360 : 360
try? FileManager.default.removeItem(at: out)
let writer = try AVAssetWriter(outputURL: out, fileType: .mov)
let settings: [String: Any] = [
    AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
    AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020, AVVideoTransferFunctionKey: transfer, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020],
    AVVideoCompressionPropertiesKey: [
        AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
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
    kCVPixelBufferPixelFormatTypeKey as String: fmt, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
])
writer.add(input)
guard writer.startWriting() else { print("startWriting failed: \(String(describing: writer.error))"); exit(1) }
writer.startSession(atSourceTime: .zero)

func picture(eye: Int, frame: Int) -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, fmt, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    let b = buffer!
    CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
    CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
    CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, (hdr == "pq" ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_2100_HLG), .shouldPropagate)
    CVPixelBufferLockBaseAddress(b, [])
    let yb = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt16.self), ys = CVPixelBufferGetBytesPerRowOfPlane(b, 0) / 2
    let cb = CVPixelBufferGetBaseAddressOfPlane(b, 1)!.assumingMemoryBound(to: UInt16.self), cs = CVPixelBufferGetBytesPerRowOfPlane(b, 1) / 2
    // Left eye red-ish, right eye blue-ish (10-bit video range codes).
    let y0: UInt16 = eye == 0 ? 250 : 180, u: UInt16 = eye == 0 ? 440 : 760, v: UInt16 = eye == 0 ? 720 : 450
    for y in 0..<height { for x in 0..<width {
        let on = (((x + (eye == 0 ? 0 : 12)) + frame * 4) / 40) % 2 == 0
        yb[y * ys + x] = (on ? y0 + 60 : y0) << 6
        if y % 2 == 0 && x % 2 == 0 { cb[(y / 2) * cs + x] = u << 6; cb[(y / 2) * cs + x + 1] = v << 6 }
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

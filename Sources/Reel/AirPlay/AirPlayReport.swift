import AppKit
import AVFoundation
import CoreAudio
import Foundation

/// `Reel --airplay [FILE]`: what AirPlay can do on this Mac, read from the system (nothing is selected or changed):
/// whether the system sees an AirPlay destination, every sound output with its transport, where the sound goes now, what each engine can send,
/// and for FILE which engine opens it and so what AirPlay can do for it.
enum AirPlayReport {
    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let flag = args.firstIndex(of: "--airplay") else { return false }
        let file = args.indices.contains(flag + 1) && !args[flag + 1].hasPrefix("--") ? URL(fileURLWithPath: args[flag + 1]) : nil
        if args.contains("--open-picker"), let file {
            Task { @MainActor in
                print(await pickerProof(file: file).joined(separator: "\n"))
                fflush(stdout)
                exit(0)
            }
            return true
        }
        Task { @MainActor in
            print(await lines(file: file).joined(separator: "\n"))
            fflush(stdout)
            exit(0)
        }
        return true
    }

    @MainActor
    static func lines(file: URL?, detectSeconds: Double = 6) async -> [String] {
        var out: [String] = []
        let found = await AirPlayRoutes.probe(seconds: detectSeconds)
        out.append("route detection (AVRouteDetector, up to \(Int(detectSeconds)) s): \(found ? "an AirPlay destination is available" : "no AirPlay destination found")")
        let route = AudioOutputRoute.current()
        out.append("sound output now: \(route?.summary ?? "none")\(route?.transport == "AirPlay" ? " (AirPlay)" : "")")
        for device in outputDevices() { out.append("sound output: \(device.name) · transport \(device.transport)\(device.isAirPlay ? " (AirPlay)" : "")") }
        out.append("native engine (AVPlayer): picture and sound can go to AirPlay through the route picker (AVRoutePickerView with the player)")
        out.append("extended engine (FFmpeg + sample buffers): sound follows the Mac's sound output, so it can go to an AirPlay speaker; the picture cannot (the macOS 27 SDK has no AirPlay or external playback for AVSampleBufferDisplayLayer or AVSampleBufferVideoRenderer)")
        out.append("convert for AirPlay: \(AirPlayPreparation.unavailableReason ?? "available")")
        if let file {
            do {
                let info = try MediaProbe.probe(file)
                let kind = EngineSelector.choose(for: info)
                let capability = AirPlayCapability.of(engine: kind, hasPicture: info.primaryVideo != nil)
                out.append("file: \(file.lastPathComponent) · engine \(kind.rawValue) · \(describe(capability))")
                if let line = AirPlayText.statistics(capability: capability, externalPlaybackActive: false, routesAvailable: found, output: route) {
                    out.append("statistics row would read: \(line)")
                }
            } catch {
                out.append("file: \(file.lastPathComponent) · could not be read (\(error.localizedDescription))")
            }
        }
        return out
    }

    /// `--airplay FILE --open-picker`: opens FILE in a window, presses the control bar's AirPlay button from the code (the Playback menu's path) and lists
    /// the windows that appear on screen (owner, size; never their content, which names the owner's devices). Nothing in the list is chosen.
    @MainActor
    static func pickerProof(file: URL) async -> [String] {
        var out: [String] = []
        AirPlayRoutes.shared.startWatching()
        let controller = WindowManager.shared.newWindow()
        controller.window?.setContentSize(NSSize(width: 960, height: 600))
        controller.window?.center()
        controller.window?.makeKeyAndOrderFront(nil)
        controller.model.open(file, autoplay: false)
        for _ in 0..<40 { if controller.model.hasMedia { break }; try? await Task.sleep(for: .milliseconds(250)) }
        try? await Task.sleep(for: .seconds(1.5))
        out.append("engine \(controller.model.engineKind?.rawValue ?? "none") · routes available: \(AirPlayRoutes.shared.routesAvailable) · button shown: \(AirPlayActions.showsButton(for: controller.model))")
        func windows() -> [String] {
            let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
            return list.compactMap { w in
                guard let owner = w[kCGWindowOwnerName as String] as? String, let b = w[kCGWindowBounds as String] as? [String: Double] else { return nil }
                let layer = w[kCGWindowLayer as String] as? Int ?? 0
                guard owner == "Reel" || owner.lowercased().contains("airplay") || owner.lowercased().contains("avkit") || owner.lowercased().contains("controlcenter") else { return nil }
                return "\(owner) layer \(layer) \(Int(b["Width"] ?? 0))x\(Int(b["Height"] ?? 0))"
            }.sorted()
        }
        let before = windows()
        AirPlayActions.chooseDestination(for: controller.model)
        try? await Task.sleep(for: .seconds(2))
        let after = windows()
        out.append("windows before: \(before.count) · after pressing the AirPlay button: \(after.count)")
        for line in after where !before.contains(line) { out.append("new window: \(line)") }
        return out
    }

    static func describe(_ capability: AirPlayCapability) -> String {
        switch capability {
        case .nothingOpen: "nothing open"
        case .pictureAndSound: "AirPlay sends picture and sound"
        case .soundOnly(let hasPicture): hasPicture ? "AirPlay can send the sound only; \(AirPlayText.needsConverting) to send the picture" : "AirPlay can send the sound"
        }
    }

    struct Device { let name: String, transport: String, isAirPlay: Bool }

    /// Every device that has output channels.
    static func outputDevices() -> [Device] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id -> Device? in
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamSize) == noErr, streamSize > 0 else { return nil }
            var transport: UInt32 = 0
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            var transportAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectGetPropertyData(id, &transportAddress, 0, nil, &transportSize, &transport)
            var nameRef: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var nameAddress = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectGetPropertyData(id, &nameAddress, 0, nil, &nameSize, &nameRef)
            let code = String(decoding: [UInt8((transport >> 24) & 255), UInt8((transport >> 16) & 255), UInt8((transport >> 8) & 255), UInt8(transport & 255)], as: UTF8.self)
            return Device(name: nameRef?.takeRetainedValue() as String? ?? "device", transport: code, isAirPlay: transport == kAudioDeviceTransportTypeAirPlay)
        }
    }
}

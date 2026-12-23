import AVFoundation
import AVKit
import CoreAudio
import Foundation
import Observation

/// What AirPlay can do for the video that is open. Established from the macOS 27 SDK headers, not assumed:
/// `AVRoutePickerView` routes an `AVPlayer` (picture and sound); for `AVSampleBufferDisplayLayer` / `AVSampleBufferVideoRenderer` the SDK has
/// no external-playback API at all, so the extended engine's picture can never be sent by Reel. Its sound can: `AVSampleBufferAudioRenderer`
/// follows the Mac's sound output, and an AirPlay speaker chosen as that output receives it.
enum AirPlayCapability: Equatable {
    case nothingOpen
    /// The native engine: AVPlayer sends picture and sound.
    case pictureAndSound
    /// The extended engine: only the sound can go; `hasPicture` says the file has a picture that stays on this Mac.
    case soundOnly(hasPicture: Bool)

    static func of(engine: EngineKind?, hasPicture: Bool) -> AirPlayCapability {
        switch engine {
        case nil: .nothingOpen
        case .native?: .pictureAndSound
        case .extended?: .soundOnly(hasPicture: hasPicture)
        }
    }

    /// Whether the picture of this file needs another form of the file before AirPlay can show it.
    var needsConversionForPicture: Bool {
        if case .soundOnly(hasPicture: true) = self { return true }
        return false
    }
}

/// The Mac's AirPlay situation: whether a destination was found, and where the sound goes now. Route detection costs power ("significantly
/// increases power consumption" in the SDK), so it runs only while a player window that shows its controls is watching.
@MainActor
@Observable
final class AirPlayRoutes {
    static let shared = AirPlayRoutes()

    private(set) var routesAvailable = false
    private(set) var output: AudioOutputRoute?
    private(set) var watcherCount = 0

    @ObservationIgnored private var detector: AVRouteDetector?
    @ObservationIgnored private var pendingStop: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var deviceListener: AudioObjectPropertyListenerBlock?

    /// Whether the sound goes to an AirPlay speaker right now.
    var outputIsAirPlay: Bool { output?.transport == "AirPlay" }

    func startWatching() {
        watcherCount += 1
        pendingStop?.cancel()
        pendingStop = nil
        guard watcherCount == 1, detector == nil else { return }
        let detector = AVRouteDetector()
        detector.isRouteDetectionEnabled = true
        self.detector = detector
        routesAvailable = detector.multipleRoutesDetected
        observers.append(NotificationCenter.default.addObserver(forName: .AVRouteDetectorMultipleRoutesDetectedDidChange, object: detector, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.routesAvailable = self?.detector?.multipleRoutesDetected ?? false }
        })
        refreshOutput()
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refreshOutput() } }
        }
        deviceListener = listener
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener)
    }

    /// The control bar hides itself while a video plays and comes back; detection is switched off only after it stayed away for a while, so the button
    /// does not disappear and reappear with the bar.
    func stopWatching(after grace: Duration = .seconds(20)) {
        guard watcherCount > 0 else { return }
        watcherCount -= 1
        guard watcherCount == 0 else { return }
        pendingStop?.cancel()
        pendingStop = Task { @MainActor in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, watcherCount == 0 else { return }
            switchOff()
        }
    }

    private func switchOff() {
        detector?.isRouteDetectionEnabled = false
        detector = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        if let deviceListener {
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, deviceListener)
        }
        deviceListener = nil
        routesAvailable = false
    }

    func refreshOutput() { output = AudioOutputRoute.current() }

    /// A route reading taken now with its own detector: the `--airplay` flag uses it (the detector needs a few seconds).
    static func probe(seconds: Double) async -> Bool {
        let detector = AVRouteDetector()
        detector.isRouteDetectionEnabled = true
        defer { detector.isRouteDetectionEnabled = false }
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !detector.multipleRoutesDetected { try? await Task.sleep(for: .milliseconds(200)) }
        return detector.multipleRoutesDetected
    }
}

/// The words AirPlay shows: the statistics row, the menu status line and the control bar's help.
enum AirPlayText {
    static let needsConverting = "This file needs converting to AirPlay"
    static let statusPrefix = "Status: "

    /// One line for the statistics panel: where the picture and the sound go.
    static func statistics(capability: AirPlayCapability, externalPlaybackActive: Bool, routesAvailable: Bool, output: AudioOutputRoute?) -> String? {
        let airPlayOutput = output?.transport == "AirPlay" ? output?.name : nil
        switch capability {
        case .nothingOpen: return nil
        case .pictureAndSound:
            if externalPlaybackActive { return "Picture and sound on an AirPlay device" }
            if let airPlayOutput { return "Sound on \(airPlayOutput) · picture on this Mac" }
            return routesAvailable ? "Available · playing on this Mac" : "No AirPlay destination found"
        case .soundOnly(let hasPicture):
            if let airPlayOutput { return "Sound on \(airPlayOutput)" + (hasPicture ? " · picture on this Mac (this file needs converting for AirPlay video)" : "") }
            if !hasPicture { return routesAvailable ? "Sound can go to an AirPlay speaker" : "No AirPlay destination found" }
            return routesAvailable ? "Sound can go to an AirPlay speaker · the picture needs converting" : "No AirPlay destination found"
        }
    }

    /// The status line of Playback ▸ AirPlay (prefixed so the shortcut editor knows it is no command).
    static func menuStatus(capability: AirPlayCapability, externalPlaybackActive: Bool, routesAvailable: Bool, output: AudioOutputRoute?) -> String {
        let airPlayOutput = output?.transport == "AirPlay" ? output?.name : nil
        let text: String
        switch capability {
        case .nothingOpen: text = "Open a video first"
        case .pictureAndSound: text = externalPlaybackActive ? "Playing on an AirPlay device" : (airPlayOutput.map { "Sound on \($0)" } ?? (routesAvailable ? "Playing on this Mac" : "No AirPlay destination found"))
        case .soundOnly(let hasPicture):
            if let airPlayOutput { text = hasPicture ? "Sound on \(airPlayOutput), picture on this Mac" : "Sound on \(airPlayOutput)" }
            else if hasPicture { text = needsConverting }
            else { text = routesAvailable ? "Playing on this Mac" : "No AirPlay destination found" }
        }
        return statusPrefix + text
    }
}

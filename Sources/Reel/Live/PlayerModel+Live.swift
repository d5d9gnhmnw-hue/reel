import AppKit
import Foundation
import UniformTypeIdentifiers

/// What a window knows about the live source it shows (nil `PlayerModel.live` means a file).
struct LiveSession: Equatable {
    var title: String
    var kind: LiveSourceKind
    var isAudioOnly: Bool
    var request: LiveRequest?
}

extension MenuReasons {
    static let liveSource = "Not available for a live source"
    static let noLiveSource = "Open a camera, microphone or screen first"
}

extension PlayerModel {
    var isLive: Bool { live != nil }
    /// A timeline exists: seeking, skipping, loops, speed and bookmarks make sense (a live source has none of them).
    var hasTimeline: Bool { hasMedia && !isFailed && live == nil }
    var liveEngine: LiveEngine? { engine as? LiveEngine }
    var liveFrameAvailable: Bool { liveEngine?.hasPicture == true && status == .ready }

    /// The part of an Open that can be refused, asked before there is a window for the source: checks (and, the first time, asks for)
    /// permission and gives the reason in plain words when it cannot start. Never shows a prompt of its own: the question is the system's.
    static func liveBackend(for request: LiveRequest, catalog: LiveDeviceCatalog, screen: ScreenCaptureBackend.Selection?) async -> Result<LiveCaptureBackend, LiveError> {
        var needed: [LiveSourceKind] = request.kind == .screen ? [] : [request.kind]
        if request.kind == .camera, request.audioDeviceID != nil { needed.append(.microphone) }
        for kind in needed {
            var access = catalog.access(for: kind)
            if access == .notAsked { access = await catalog.requestAccess(for: kind) }
            switch access {
            case .denied: return .failure(.denied(kind))
            case .restricted: return .failure(.restricted(kind))
            case .allowed, .notAsked: break
            }
        }
        let backend: LiveCaptureBackend
        if request.kind == .screen {
            guard let screen else { return .failure(.unavailable("Choose a screen or window first.")) }
            backend = ScreenCaptureBackend(selection: screen, frameRate: request.frameRate, includeSystemAudio: request.includeSystemAudio)
        } else {
            guard let made = catalog.makeBackend(for: request) else { return .failure(.noDevice) }
            backend = made
        }
        return .success(backend)
    }

    /// Puts a backend in this window (also what the tests and `--snapshot` use with a fake).
    func startLive(backend: LiveCaptureBackend, request: LiveRequest) {
        let audioOnly = request.kind == .microphone
        let engine = LiveEngine(backend: backend, showsPicture: !audioOnly)
        startLiveSource(engine, session: LiveSession(title: request.title.isEmpty ? request.kind.label : request.title, kind: request.kind, isAudioOnly: audioOnly, request: request))
    }

    // MARK: Save Frame

    func copyLiveFrame() {
        guard let image = liveEngine?.currentImage() else { flash(symbol: "exclamationmark.triangle", text: "No picture to copy yet"); return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let png = FrameExporter.pngData(image) { pasteboard.setData(png, forType: .png) }
        pasteboard.writeObjects([NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))])
        flash(symbol: "doc.on.doc", text: "Frame copied")
    }

    func saveLiveFrame() {
        guard let window = windowController?.window, let image = liveEngine?.currentImage() else { flash(symbol: "exclamationmark.triangle", text: "No picture to save yet"); return }
        let panel = NSSavePanel()
        panel.title = "Save Current Frame"
        panel.directoryURL = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = Self.liveFrameName(title: title, date: Date())
        panel.canCreateDirectories = true
        isPresentingSheet = true
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isPresentingSheet = false
                guard response == .OK, let destination = panel.url else { return }
                do {
                    guard let data = FrameExporter.pngData(image) else { throw FrameError("Could not encode the frame") }
                    try data.write(to: destination, options: .atomic)
                    self.flash(symbol: "photo", text: "Saved \(destination.lastPathComponent)")
                } catch {
                    self.flash(symbol: "exclamationmark.triangle", text: "Could not save: \(error.localizedDescription)", duration: 4)
                }
            }
        }
    }

    /// "FaceTime HD Camera 2026-12-17 20-31-05.png"
    nonisolated static func liveFrameName(title: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let suffix = " \(formatter.string(from: date)).png"
        var cleaned = String(title.unicodeScalars.map { $0 == "/" || $0 == ":" || $0.properties.generalCategory == .control ? "-" : Character($0) }).trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = ConvertNaming.withoutLeadingDots(cleaned)
        let room = max(1, 255 - suffix.utf8.count)
        while cleaned.utf8.count > room { cleaned.removeLast() }
        return (cleaned.isEmpty ? "Frame" : cleaned) + suffix
    }
}

extension WindowManager {
    /// File ▸ Open Other ▸ Capture Device…: the sheet hangs on the front window; what it opens goes to an empty window or a new one, never over a video.
    func showCaptureSheet() {
        let host = current ?? newWindow().model
        host.showsCaptureSheet = true
    }

    /// The window a live source opens in, given the one the sheet was shown on.
    func windowForLiveSource(from host: PlayerModel) -> PlayerModel {
        if Self.isReusable(hasMedia: host.hasMedia, status: host.status) { return host }
        return newWindow().model
    }
}

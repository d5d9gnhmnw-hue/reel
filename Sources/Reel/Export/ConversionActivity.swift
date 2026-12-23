import Foundation
import Observation

/// What the conversion that is running right now is doing, for the "Conversion" row in Playback Statistics: how fast (times real time) and
/// whether the video work is on the hardware. Convert, Export Clip, Extract Audio and Export Animated GIF all report here.
@MainActor
@Observable
final class ConversionActivity {
    static let shared = ConversionActivity()

    struct Entry: Equatable, Identifiable {
        let id: UUID
        var title: String
        /// Seconds of video handled per second of waiting; 0 until it is known.
        var speed = 0.0
        /// Whether the video work (decode or encode) runs on the hardware; nil when there is no video work (audio only, or a copy).
        var hardware: Bool?
        var fraction = 0.0
        /// Which chip encodes, in a line ("H.264 on the media engine ...", see EncoderReport).
        var encoder: String?
    }

    private(set) var entries: [Entry] = []

    func begin(id: UUID, title: String, encoder: String? = nil) {
        guard !entries.contains(where: { $0.id == id }) else { return }
        var entry = Entry(id: id, title: title)
        entry.encoder = encoder
        entries.append(entry)
    }

    /// The encoder line is known once the plan is (a conversion plans after it was queued).
    func setEncoder(id: UUID, _ text: String) {
        guard let i = entries.firstIndex(where: { $0.id == id }), entries[i].encoder != text else { return }
        entries[i].encoder = text
    }

    func update(id: UUID, speed: Double, hardware: Bool?, fraction: Double) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        var new = Entry(id: id, title: entries[i].title, speed: speed, hardware: hardware, fraction: fraction)
        new.encoder = entries[i].encoder
        if new != entries[i] { entries[i] = new }
    }

    func end(id: UUID) { entries.removeAll { $0.id == id } }

    var isActive: Bool { !entries.isEmpty }

    /// "H.264 on the media engine (hardware only, no CPU fallback) · sound: AAC on the CPU" for the first running conversion.
    var encoderText: String? { entries.first?.encoder }

    /// "Clip.mp4 · 3.2× real time · hardware: yes", or nil when nothing runs.
    var statisticsText: String? {
        guard let e = entries.first else { return nil }
        var parts = [e.title]
        parts.append(e.speed > 0 ? String(format: "%.1f× real time", e.speed) : "starting")
        if let hardware = e.hardware { parts.append("hardware: \(hardware ? "yes" : "no")") }
        if entries.count > 1 { parts.append("+\(entries.count - 1) more") }
        return parts.joined(separator: " · ")
    }
}

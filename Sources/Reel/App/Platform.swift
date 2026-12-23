import AppKit
import Foundation

enum Platform {
    static var osVersionText: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
    }

    static var summary: String {
        "Built with the macOS 27 SDK · running \(osVersionText) · Liquid Glass on"
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }
}

/// mm:ss / h:mm:ss for the scrubber and the info sheet.
enum TimeFormatting {
    /// Beyond ~11,000 hours a duration is a corrupt header, not a film.
    static let maximumSeconds = 39_999_999.0

    static func clock(_ seconds: Double, forceHours: Bool = false) -> String {
        guard seconds.isFinite else { return "--:--" }
        let total = Int(min(max(0, seconds), maximumSeconds).rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 || forceHours { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "—" }
        let total = Int(min(seconds, maximumSeconds).rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return "\(h) h \(m) min" }
        if m > 0 { return "\(m) min \(s) s" }
        return "\(s) s"
    }

    static func bitRate(_ bitsPerSecond: Int64) -> String {
        guard bitsPerSecond > 0 else { return "—" }
        if bitsPerSecond >= 1_000_000 { return String(format: "%.1f Mbit/s", Double(bitsPerSecond) / 1_000_000) }
        return "\(bitsPerSecond / 1000) kbit/s"
    }
}

import AppKit
import CFFmpeg
import Foundation

/// Help ▸ Copy Diagnostic Report: what someone helping with a problem needs to know, and nothing that names a file or a folder.
/// Versions, this Mac, the screens, how the front video is being decoded, the settings that are not at their defaults, and how many
/// messages the log holds. `--diagnostic-report` prints the same text.
@MainActor
enum DiagnosticReport {
    struct Setting {
        let name: String
        let value: (Preferences) -> String
    }

    /// The settings worth listing. Per-video memory, recent files and window positions are not settings and never appear here.
    static let settings: [Setting] = [
        Setting(name: "Engine") { $0.engineMode.label },
        Setting(name: "Hardware decoding") { $0.hardwareDecoding ? "on" : "off" },
        Setting(name: "Mix down to stereo") { $0.downmixToStereo ? "on" : "off" },
        Setting(name: "System Dolby Vision") { $0.systemDolbyVision ? "on" : "off" },
        Setting(name: "Night Mode") { $0.nightMode ? "on" : "off" },
        Setting(name: "Dialogue Boost") { $0.dialogueBoost ? "on" : "off" },
        Setting(name: "Skip interval") { String(format: "%g s", $0.skipInterval) },
        Setting(name: "Controls hide delay") { String(format: "%g s", $0.controlsHideDelay) },
        Setting(name: "Subtitle size") { String(format: "%g", $0.subtitleScale) },
        Setting(name: "Subtitle text color") { $0.subtitleTextColor.rawValue },
        Setting(name: "Subtitle background") { $0.subtitleBackground.rawValue },
        Setting(name: "Load subtitles next to the video") { $0.autoLoadSubtitles ? "on" : "off" },
        Setting(name: "Open several files as one playlist") { $0.openMultipleAsPlaylist ? "on" : "off" },
        Setting(name: "Play the next video automatically") { $0.autoAdvance ? "on" : "off" },
        Setting(name: "Queue the next episodes") { $0.queueNextEpisodes ? "on" : "off" },
        Setting(name: "Resume where playback stopped") { $0.resumePlayback ? "on" : "off" },
        Setting(name: "Skip intros automatically") { $0.skipIntrosAutomatically ? "on" : "off" },
        Setting(name: "Skip credits automatically") { $0.skipCreditsAutomatically ? "on" : "off" },
        Setting(name: "Continue Watching") { $0.showContinueWatching ? "on" : "off" },
        Setting(name: "Remember tracks") { $0.rememberTracks ? "on" : "off" },
        Setting(name: "Remember window") { $0.rememberWindow ? "on" : "off" },
        Setting(name: "Carry choices to the next episode") { $0.carrySeriesChoices ? "on" : "off" },
        Setting(name: "Carry speed to the next episode") { $0.carrySeriesSpeed ? "on" : "off" },
        Setting(name: "Gesture: seek") { $0.gestureSeek ? "on" : "off" },
        Setting(name: "Gesture: volume") { $0.gestureVolume ? "on" : "off" },
        Setting(name: "Gesture: pinch zoom") { $0.gesturePinchZoom ? "on" : "off" },
        Setting(name: "Gesture: smart zoom") { $0.gestureSmartMagnify ? "on" : "off" },
        Setting(name: "Gesture: swipe playlist") { $0.gestureSwipePlaylist ? "on" : "off" },
        Setting(name: "Preferred audio language") { $0.preferredAudioLanguage.isEmpty ? "system" : $0.preferredAudioLanguage },
        Setting(name: "Preferred subtitle language") { $0.preferredSubtitleLanguage.isEmpty ? "system" : $0.preferredSubtitleLanguage },
        Setting(name: "Pause when minimized") { $0.pauseWhenMinimized ? "on" : "off" },
        Setting(name: "Pause when the screen locks") { $0.pauseWhenScreenLocks ? "on" : "off" },
        Setting(name: "Float on top") { $0.floatOnTop ? "on" : "off" },
        Setting(name: "Show statistics") { $0.showStatistics ? "on" : "off" },
        Setting(name: "Interface HDR") { $0.interfaceHDR.rawValue },
        Setting(name: "Video Adjustments for every video") { $0.pictureForEveryVideo ? "on" : "off" },
        Setting(name: "Sliders for every video") { $0.everyVideoPicture.isNeutral ? "neutral" : $0.everyVideoPicture.activeNames },
        Setting(name: "Subtitle position") { String(format: "%g", $0.subtitleBottomMargin) },
        Setting(name: "Forced subtitles") { $0.forcedSubtitleRule ? "on" : "off" },
        Setting(name: "Captions in their own style") { $0.captionOwnStyle ? "on" : "off" },
        Setting(name: "Look for captions in streams") { $0.captionsInStreams ? "on" : "off" },
        Setting(name: "Translate the next episode's subtitles") { $0.carrySeriesTranslation ? "on" : "off" },
        Setting(name: "Open a DVD at its menu") { $0.discStartsAtMenu ? "on" : "off" },
        Setting(name: "Stereo mode") { $0.audio.stereoMode.rawValue },
        Setting(name: "Equalizer") { $0.audio.equalizer.enabled ? "on" : "off" },
        Setting(name: "Audio effects") { $0.audio.effects == AudioEffectsSettings() ? "off" : "set" },
        Setting(name: "Normalize volume") { $0.audio.normalizeVolume ? "on" : "off" },
        Setting(name: "Target loudness") { String(format: "%g", $0.audio.normalizeTarget) },
        Setting(name: "Output device") { $0.audio.outputDeviceUID == nil ? "system default" : "chosen" },
        Setting(name: "Pass-through") { $0.audio.passThrough ? "on" : "off" },
        // (These live in objects of their own, in the same defaults.)
        Setting(name: "Gapless") { MusicPreferences(defaults: $0.defaults).gapless ? "on" : "off" },
        Setting(name: "Crossfade") { String(format: "%g s", MusicPreferences(defaults: $0.defaults).crossfade) },
        Setting(name: "Shuffle whole albums") { MusicPreferences(defaults: $0.defaults).shuffleByAlbum ? "on" : "off" },
        Setting(name: "Network cache") { NetworkSettings(defaults: $0.defaults).cacheMode.rawValue },
        Setting(name: "Reconnect") { NetworkSettings(defaults: $0.defaults).reconnectAutomatically ? "on" : "off" },
        Setting(name: "System proxy") { NetworkSettings(defaults: $0.defaults).useSystemProxy ? "on" : "off" },
        Setting(name: "Live streams saved as") { ExportPreferences(defaults: $0.defaults).liveContainer },
        Setting(name: "Recording limits") { let e = ExportPreferences(defaults: $0.defaults); return "\(e.recordStopMinutes) min, \(e.recordStopMegabytes) MB, parts of \(e.recordPartMinutes) min" },
    ]

    /// The settings of `preferences` whose value differs from a fresh install's: "name: value (default: other)".
    static func changedSettings(_ preferences: Preferences) -> [String] {
        let fresh = Preferences(defaults: MemoryDefaults())
        return settings.compactMap { setting in
            let now = setting.value(preferences), original = setting.value(fresh)
            return now == original ? nil : "\(setting.name): \(now) (default \(original))"
        }
    }

    static func text(model: PlayerModel? = nil, preferences givenPreferences: Preferences? = nil, store: LogStore = .shared) -> String {
        let preferences = givenPreferences ?? Preferences.shared
        var lines: [String] = []
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "development build"
        let build = info?["CFBundleVersion"] as? String ?? "-"
        lines.append("Reel diagnostic report")
        lines.append("Reel \(version) (build \(build))")
        lines.append("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("FFmpeg \(String(cString: av_version_info())) · libavformat \(versionString(avformat_version())) · libavcodec \(versionString(avcodec_version()))")
        lines.append("")
        lines.append("This Mac")
        lines.append("  Model: \(sysctlString("hw.model") ?? "unknown")")
        lines.append("  Chip: \(sysctlString("machdep.cpu.brand_string") ?? "unknown")")
        lines.append("  Memory: \(ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory)) · \(ProcessInfo.processInfo.activeProcessorCount) cores")
        lines.append("  Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")")
        let screens = NSScreen.screens
        lines.append("  Displays: \(screens.count)")
        for (i, screen) in screens.enumerated() {
            let d = EDR.display(of: screen)
            let hdr = d.isHDRCapable ? "HDR up to \(HDRStatus.times(d.potentialHeadroom)) SDR white" : "SDR"
            lines.append("    \(i + 1). \(Int(screen.frame.width))×\(Int(screen.frame.height)) @\(Int(screen.backingScaleFactor))x, \(screen.maximumFramesPerSecond) Hz, \(hdr)")
        }
        lines += interfaceHDR()
        lines.append("")
        lines.append("Playback")
        if let model, model.hasMedia {
            lines.append("  Engine: \(model.engineKind?.label ?? "-")")
            lines.append("  Decoding: \(model.decoderDescription.isEmpty ? "-" : model.decoderDescription)")
            if let hardware = model.usesHardwareDecoding { lines.append("  Hardware: \(hardware ? "VideoToolbox" : "software") ") }
            if let media = model.info {
                lines.append("  Container: \(media.container)")
                if let v = media.primaryVideo {
                    lines.append("  Video: \(v.codecDisplayName)\(v.profile.map { " (\($0))" } ?? "") \(v.width)×\(v.height), \(v.bitDepth)-bit, \(v.isHDR ? v.hdr.formatLabel : "SDR")")
                }
                if let a = media.audioStreams.first {
                    lines.append("  Audio: \(a.codecDisplayName) \(a.channelLayout ?? "\(a.channels) ch") \(a.sampleRate) Hz")
                }
            }
        } else {
            lines.append("  Nothing is playing in the front window.")
        }
        lines.append("")
        let changed = changedSettings(preferences)
        lines.append(changed.isEmpty ? "Settings: all at their defaults" : "Settings that are not at their defaults")
        changed.forEach { lines.append("  " + $0) }
        lines.append("")
        let all = store.snapshot()
        let counts = LogLevel.allCases.map { level in "\(all.filter { $0.level == level }.count) \(level.label.lowercased())" }
        lines.append("Log: \(counts.joined(separator: ", ")) in the last \(all.count) messages")
        lines.append("No file names, folders or web addresses are included in this report.")
        return lines.joined(separator: "\n") + "\n"
    }

    /// What Interface HDR asks for and gets, window by window (kinds of windows only, no titles of videos).
    static func interfaceHDR() -> [String] {
        let windows = HDRWindowStatus.all
        return ["  Interface HDR: \(Preferences.shared.interfaceHDR.label)" + (windows.isEmpty ? " · no window is open" : "")] + windows.map { "    " + $0.line }
    }

    static func copyToPasteboard(model: PlayerModel?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text(model: model), forType: .string)
    }

    private static func versionString(_ packed: UInt32) -> String {
        "\(packed >> 16).\((packed >> 8) & 0xff).\(packed & 0xff)"
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

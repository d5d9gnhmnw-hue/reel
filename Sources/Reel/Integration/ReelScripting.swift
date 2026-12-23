import AppKit
import Foundation

// AppleScript support (Resources/Reel.sdef). Everything goes through `ExternalControl`, so a script can do what the menus do and nothing more:
// it never runs a shell command, never reads a file, and a snapshot goes only where `SnapshotDestination` allows.
//
//   tell application "Reel"
//       open address "https://example.com/video.mp4"
//       play
//       seek to 90
//       set audio volume to 60
//       set name_ to name of front player
//       snapshot to POSIX file "/Users/me/Pictures/frame.png"
//   end tell

/// AppleScript error numbers Reel uses.
enum ScriptError {
    static let eventFailed = -10000        // errAEEventFailed: Reel refused or could not do it
    static let noSuchObject = -1728        // errAENoSuchObject: nothing is open
    static let wrongArguments = -1700      // errAECoercionFail: a value of the wrong kind
    static let missingParameter = -1701
}

/// One player window as a script sees it. Holds the model weakly: a script that keeps a reference to a closed window gets "nothing open".
@MainActor
@objc(ReelScriptPlayer)
final class ReelScriptPlayer: NSObject {
    private weak var model: PlayerModel?
    @objc let scriptingID: String

    init(model: PlayerModel) {
        self.model = model
        scriptingID = model.id.uuidString
        super.init()
    }

    override var objectSpecifier: NSScriptObjectSpecifier? {
        guard let appDescription = NSScriptClassDescription(for: NSApplication.self) else { return nil }
        return NSUniqueIDSpecifier(containerClassDescription: appDescription, containerSpecifier: nil, key: "scriptingPlayers", uniqueID: scriptingID)
    }

    var player: PlayerModel? { model }

    /// The control layer acts on `ExternalControl.frontModel`; a script that names a player aims it there for the call.
    func run<T>(_ body: (PlayerModel) -> T) -> T? {
        guard let model, model.hasMedia else { return nil }
        return body(model)
    }

    @objc var scriptingName: String { model.map { ExternalControl.snapshot(of: $0).title } ?? "" }
    @objc var scriptingFile: URL? { model.flatMap { $0.url?.isFileURL == true ? $0.url : nil } }
    @objc var scriptingDuration: NSNumber { NSNumber(value: model?.duration ?? 0) }

    @objc var scriptingPosition: NSNumber { NSNumber(value: model?.displayTime ?? 0) }
    @objc(setScriptingPosition:) func setScriptingPosition(_ value: Any?) {
        guard let seconds = ScriptValues.number(value) else { return ScriptValues.fail("Position must be a number of seconds.", ScriptError.wrongArguments) }
        report(ExternalControl.shared.seek(to: seconds, via: .script, on: model))
    }

    @objc var scriptingRate: NSNumber { NSNumber(value: Double(model?.rate ?? 1)) }
    @objc(setScriptingRate:) func setScriptingRate(_ value: Any?) {
        guard let rate = ScriptValues.number(value) else { return ScriptValues.fail("Rate must be a number.", ScriptError.wrongArguments) }
        report(ExternalControl.shared.setRate(rate, via: .script, on: model))
    }

    @objc var scriptingPlaying: Bool { model?.isPlaying ?? false }
    @objc(setScriptingPlaying:) func setScriptingPlaying(_ value: Any?) {
        guard let on = ScriptValues.bool(value) else { return ScriptValues.fail("Playing must be true or false.", ScriptError.wrongArguments) }
        report(on ? ExternalControl.shared.play(via: .script, on: model) : ExternalControl.shared.pause(via: .script, on: model))
    }

    @objc var scriptingFullScreen: Bool { model?.isFullScreen ?? false }
    @objc(setScriptingFullScreen:) func setScriptingFullScreen(_ value: Any?) {
        guard let on = ScriptValues.bool(value) else { return ScriptValues.fail("Full screen must be true or false.", ScriptError.wrongArguments) }
        report(ExternalControl.shared.setFullScreen(on, via: .script, on: model))
    }

    @objc var scriptingMiniPlayer: Bool { model?.isMiniPlayer ?? false }
    @objc(setScriptingMiniPlayer:) func setScriptingMiniPlayer(_ value: Any?) {
        guard let on = ScriptValues.bool(value) else { return ScriptValues.fail("Mini player must be true or false.", ScriptError.wrongArguments) }
        report(ExternalControl.shared.setMiniPlayer(on, via: .script, on: model))
    }

    @objc var scriptingAudioTrack: String {
        guard let model, let id = model.selectedAudioTrackID else { return "" }
        return model.audioTracks.first { $0.id == id }?.title ?? ""
    }
    @objc(setScriptingAudioTrack:) func setScriptingAudioTrack(_ value: Any?) {
        guard let name = value as? String else { return ScriptValues.fail("The audio track must be given by its title.", ScriptError.wrongArguments) }
        report(ExternalControl.shared.chooseAudioTrack(named: name, via: .script, on: model))
    }

    @objc var scriptingSubtitleTrack: String {
        guard let model else { return "Off" }
        guard let id = model.selectedSubtitleTrackID else { return "Off" }
        return model.subtitleTracks.first { $0.id == id }?.title ?? "Off"
    }
    @objc(setScriptingSubtitleTrack:) func setScriptingSubtitleTrack(_ value: Any?) {
        guard let name = value as? String else { return ScriptValues.fail("The subtitle track must be given by its title, or Off.", ScriptError.wrongArguments) }
        report(ExternalControl.shared.chooseSubtitleTrack(named: name, via: .script, on: model))
    }

    private func report(_ outcome: ControlOutcome) {
        guard !outcome.succeeded else { return }
        ScriptValues.fail(outcome.message, outcome == .nothingOpen ? ScriptError.noSuchObject : ScriptError.eventFailed)
    }
}

/// Value handling for what a script hands in. Wrong kinds are refused with a message, never crash a key-value setter.
enum ScriptValues {
    static func number(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber:
            // A boolean is an NSNumber too; "set position to true" is a mistake, not 1 second.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.doubleValue
        case let s as String:
            guard s.count <= TimeExpression.maximumLength, let t = TimeExpression.parse(s), case .absolute(let seconds) = t else { return Double(s.trimmingCharacters(in: .whitespaces)) }
            return seconds
        default: return nil
        }
    }

    static func bool(_ value: Any?) -> Bool? {
        switch value {
        case let n as NSNumber: return n.boolValue
        case let s as String:
            switch s.lowercased() { case "true", "yes": return true; case "false", "no": return false; default: return nil }
        default: return nil
        }
    }

    /// Sets the error of the Apple event being handled, if there is one (a property setter runs inside a `set` command).
    static func fail(_ message: String, _ number: Int) {
        guard let command = NSScriptCommand.current() else { return }
        command.scriptErrorNumber = number
        command.scriptErrorString = message
    }
}

// MARK: - The application's own scripting keys

extension NSApplication {
    @objc var scriptingPlayers: [ReelScriptPlayer] {
        MainActor.assumeIsolated { WindowManager.shared.controllers.map { ReelScriptPlayer(model: $0.model) } }
    }

    @objc(valueInScriptingPlayersWithUniqueID:) func valueInScriptingPlayers(uniqueID: Any?) -> ReelScriptPlayer? {
        MainActor.assumeIsolated {
            guard let id = uniqueID as? String else { return nil }
            return WindowManager.shared.controllers.first { $0.model.id.uuidString == id }.map { ReelScriptPlayer(model: $0.model) }
        }
    }

    @objc var scriptingFrontPlayer: ReelScriptPlayer? {
        MainActor.assumeIsolated { ExternalControl.shared.playing().map { ReelScriptPlayer(model: $0) } }
    }

    @objc var scriptingPlaying: Bool { MainActor.assumeIsolated { ExternalControl.shared.playing()?.isPlaying ?? false } }

    @objc var scriptingVolume: NSNumber {
        MainActor.assumeIsolated { NSNumber(value: Int(((ExternalControl.shared.playing()?.effectiveVolume ?? Preferences.shared.volume) * 100).rounded())) }
    }
    @objc(setScriptingVolume:) func setScriptingVolume(_ value: Any?) {
        guard let percent = ScriptValues.number(value) else { return ScriptValues.fail("Volume must be a number from 0 to 200.", ScriptError.wrongArguments) }
        let outcome = MainActor.assumeIsolated { ExternalControl.shared.setVolume(percent: percent, via: .script) }
        if !outcome.succeeded { ScriptValues.fail(outcome.message, outcome == .nothingOpen ? ScriptError.noSuchObject : ScriptError.eventFailed) }
    }

    @objc var scriptingMuted: Bool { MainActor.assumeIsolated { ExternalControl.shared.playing()?.isMuted ?? false } }
    @objc(setScriptingMuted:) func setScriptingMuted(_ value: Any?) {
        guard let muted = ScriptValues.bool(value) else { return ScriptValues.fail("Muted must be true or false.", ScriptError.wrongArguments) }
        let outcome = MainActor.assumeIsolated { ExternalControl.shared.setMuted(muted, via: .script) }
        if !outcome.succeeded { ScriptValues.fail(outcome.message, outcome == .nothingOpen ? ScriptError.noSuchObject : ScriptError.eventFailed) }
    }
}

// MARK: - Commands

/// Every command of the Reel suite: the sdef names this one class and `commandName` says which.
@objc(ReelScriptCommand)
final class ReelScriptCommand: NSScriptCommand {
    /// The commands of the dictionary this class handles (the sdef's own `open` and `quit` are the system's).
    static let handledCommands: Set<String> = ["play", "pause", "playpause", "stop", "seek", "step", "next", "previous", "snapshot", "open address"]

    override func performDefaultImplementation() -> Any? {
        let name = commandDescription.commandName
        // A script runs on the main thread; the isolation check is the same as the compiler's.
        return MainActor.assumeIsolated { handle(name) }
    }

    @MainActor
    private func handle(_ name: String) -> Any? {
        let control = ExternalControl.shared
        let target = (directParameter as? ReelScriptPlayer)?.player
        func done(_ outcome: ControlOutcome) -> Any? {
            guard outcome.succeeded else {
                scriptErrorNumber = outcome == .nothingOpen ? ScriptError.noSuchObject : ScriptError.eventFailed
                scriptErrorString = outcome.message
                return nil
            }
            return nil
        }
        // A named player that has been closed since the script got hold of it.
        if directParameter is ReelScriptPlayer, target == nil { return done(control.record(name, via: .script, .nothingOpen)) }

        switch name {
        case "play": return done(control.play(via: .script, on: target))
        case "pause": return done(control.pause(via: .script, on: target))
        case "playpause": return done(control.playPause(via: .script, on: target))
        case "stop": return done(control.stop(via: .script, on: target))
        case "next": return done(control.playlistStep(forward: true, via: .script, on: target))
        case "previous": return done(control.playlistStep(forward: false, via: .script, on: target))
        case "step":
            let backward = ScriptCommandArguments.isBackward(directParameter)
            return done(control.step(forward: !backward, via: .script, on: target))
        case "seek":
            let args = evaluatedArguments ?? [:]
            switch ScriptCommandArguments.seekRequest(to: args["to"], by: args["by"]) {
            case .failure(let why):
                scriptErrorNumber = why.number
                scriptErrorString = why.message
                return nil
            case .success(.to(let seconds)): return done(control.seek(to: seconds, via: .script, on: target))
            case .success(.by(let seconds)): return done(control.skip(by: seconds, via: .script, on: target))
            }
        case "open address":
            guard let text = directParameter as? String else {
                scriptErrorNumber = ScriptError.wrongArguments
                scriptErrorString = "Give the address or the full path as text."
                return nil
            }
            return done(control.open(text, policy: .automation, via: .script))
        case "snapshot":
            return snapshot(target: target)
        default:
            scriptErrorNumber = ScriptError.eventFailed
            scriptErrorString = "Reel does not know that command."
            return nil
        }
    }

    /// The picture takes a moment to decode: the script waits for it (up to 30 seconds) without holding the app up.
    @MainActor
    private func snapshot(target: PlayerModel?) -> Any? {
        let control = ExternalControl.shared
        let given = evaluatedArguments?["to"]
        let destination = given.flatMap(ScriptCommandArguments.fileURL)
        if given != nil, destination == nil {
            scriptErrorNumber = ScriptError.wrongArguments
            scriptErrorString = "Give the file to save to as a file or a POSIX path."
            return nil
        }
        suspendExecution()
        Task { @MainActor [weak self] in
            let result: (ControlOutcome, URL?)
            do {
                result = try await TimeLimit.run("snapshot", seconds: 30) { await control.takeSnapshot(to: destination, via: .script, on: target) }
            } catch {
                result = (control.record("snapshot", via: .script, .refused("The snapshot took too long.")), nil)
            }
            guard let self else { return }
            if result.0.succeeded, let url = result.1 {
                self.resumeExecution(withResult: url)
            } else {
                self.scriptErrorNumber = result.0 == .nothingOpen ? ScriptError.noSuchObject : ScriptError.eventFailed
                self.scriptErrorString = result.0.message
                self.resumeExecution(withResult: nil)
            }
        }
        return nil
    }
}

/// What the commands read out of their arguments; pure, so the wrong kinds of value are tested without the Apple event machinery.
enum ScriptCommandArguments {
    enum Seek: Equatable { case to(Double), by(Double) }
    struct Problem: Error, Equatable { let number: Int; let message: String }

    static func seekRequest(to: Any?, by: Any?) -> Result<Seek, Problem> {
        let hasTo = to != nil && !(to is NSNull), hasBy = by != nil && !(by is NSNull)
        if hasTo == hasBy { return .failure(Problem(number: ScriptError.missingParameter, message: "Say either seek to (a time in seconds) or seek by (seconds from here).")) }
        if hasTo {
            guard let seconds = ScriptValues.number(to), seconds.isFinite else { return .failure(Problem(number: ScriptError.wrongArguments, message: "The time must be a number of seconds.")) }
            return .success(.to(seconds))
        }
        guard let seconds = ScriptValues.number(by), seconds.isFinite else { return .failure(Problem(number: ScriptError.wrongArguments, message: "The amount must be a number of seconds.")) }
        return .success(.by(seconds))
    }

    /// `step backward`: the enumerator arrives as its four-character code (or its name).
    static func isBackward(_ value: Any?) -> Bool {
        if let n = value as? NSNumber { return n.uint32Value == 0x524C7362 }   // 'RLsb'
        if let d = value as? NSAppleEventDescriptor { return d.enumCodeValue == 0x524C7362 }
        if let s = value as? String { return s.lowercased() == "backward" }
        return false
    }

    /// A file for a snapshot: a file URL, or a text path (POSIX). Text that is not an absolute path is refused.
    static func fileURL(_ value: Any) -> URL? {
        if let url = value as? URL, url.isFileURL { return url }
        if let s = value as? String, s.hasPrefix("/"), s.utf8.count <= 1024 { return URL(fileURLWithPath: s) }
        return nil
    }
}

import AppKit

extension UpdateController {
    /// Nil in tests, debug runs and builds without a feed and key: no object, no request, no setting read or written.
    static let shared: UpdateController? = {
        guard let controller = make(info: Bundle.main.infoDictionary ?? [:], isolated: StateIsolation.isActive) else { return nil }
        wire(controller) { WindowManager.shared.controllers.map(\.model) }
        return controller
    }()

    /// Connects the questions to the player: what would be lost by a restart, and whether a window may come up.
    static func wire(_ controller: UpdateController, models: @escaping @MainActor () -> [PlayerModel]) {
        var busy = UpdateBusy()
        busy.isRecording = {
            MainActor.assumeIsolated { !RecordingRegistry.shared.sessions.isEmpty || BackgroundRecordings.shared.isActive || QuitSaving.shared.isWaiting }
        }
        busy.isConverting = { MainActor.assumeIsolated { ConversionQueue.shared.hasActive } }
        busy.isSending = {
            MainActor.assumeIsolated { models().contains { $0.streamState.isActive || $0.streamState.cast.isActive || $0.streamState.dlna.isActive } }
        }
        busy.isEditing = { BatchWork.hasActive || EditWork.hasActive }
        busy.hasUnsavedSheet = { MainActor.assumeIsolated { models().contains { $0.isPresentingSheet } || NSApp.windows.contains { $0.attachedSheet != nil } } }
        controller.busy = busy
        // Never over another message, before a film is there, behind a sheet, or in a window nobody can see.
        controller.announce = { text in
            MainActor.assumeIsolated {
                let all = models()
                guard let model = all.first(where: { $0 === WindowManager.shared.current }) ?? all.last, model.hud == nil, model.status != .loading, !model.isPresentingSheet,
                      model.windowController?.window?.occlusionState.contains(.visible) != false else { return false }
                model.flash(symbol: "arrow.down.circle", text: text)
                return true
            }
        }
        // As for the end of a playlist: a film still opening, one that goes on after sleep and a TV that is playing all count.
        controller.isPlaying = {
            MainActor.assumeIsolated {
                models().contains { $0.isPlaying || $0.sleepIsPlaying || $0.status == .loading || $0.streamState.receiverIsInTheStream }
            }
        }
    }
}

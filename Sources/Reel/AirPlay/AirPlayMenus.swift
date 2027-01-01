import SwiftUI

/// Playback ▸ AirPlay: where the picture and sound go, the destination list, and the conversion a file may need first.
struct AirPlayMenuItems: View {
    let model: PlayerModel?

    private var routes: AirPlayRoutes { AirPlayRoutes.shared }
    private var capability: AirPlayCapability { AirPlayActions.capability(for: model) }

    var body: some View {
        let hasMedia = model?.hasMedia == true
        Menu("AirPlay") {
            // A line of information, not a command (its title changes; the shortcut editor leaves it out by its prefix).
            Text(AirPlayActions.status(for: model))
            Divider()
            Button("Choose AirPlay Destination…") { if let model { AirPlayActions.chooseDestination(for: model) } }
                .keyboardShortcut("a", modifiers: [.command, .option])   // ⌥⌘E is the Equalizer's (it was there first)
                .disabled(!hasMedia)
            Button("Convert for AirPlay…") { if let model { AirPlayActions.convertForAirPlay(model) } }
                .disabled(!convertEnabled)
        }
        .disabled(!hasMedia)
        .help(MenuReasons.when(!hasMedia, MenuReasons.noVideo))
    }

    private var convertEnabled: Bool {
        guard let model, model.hasMedia, !model.isFailed, capability.needsConversionForPicture, model.url?.isFileURL == true else { return false }
        return AirPlayPreparation.unavailableReason == nil && !AirPlayConversion.shared.isRunning
    }
}

/// The reasons the AirPlay items give while they are off (shown as the tooltip of a disabled item in a submenu).
@MainActor
enum AirPlayMenuReasons {
    static let noConversionNeeded = "This video can be sent to AirPlay as it is"
    static let remoteFile = "Only a file on this Mac can be converted"

    static func reason(for title: String, model: PlayerModel?) -> String? {
        guard title == "Convert for AirPlay…" else { return nil }
        guard let model, model.hasMedia else { return MenuReasons.noVideo }
        let capability = AirPlayActions.capability(for: model)
        if !capability.needsConversionForPicture { return capability == .pictureAndSound ? noConversionNeeded : "This file has no picture to send" }
        if model.url?.isFileURL != true { return remoteFile }
        if AirPlayConversion.shared.isRunning { return "A conversion is already running" }
        return AirPlayPreparation.unavailableReason
    }

    static let known: Set<String> = [noConversionNeeded, remoteFile, "This file has no picture to send", "A conversion is already running", AirPlayPreparation.notAvailableYet]
}

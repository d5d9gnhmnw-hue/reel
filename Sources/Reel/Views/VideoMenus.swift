import SwiftUI

/// The Video menu: Video Adjustments, the on/off switch, Rotate Left / Right, Flip Horizontal / Vertical, Crop and Deinterlace.
///
/// WHY A MENU OF ITS OWN. Audio and Subtitles have menus; the picture belongs beside them, and View keeps the window's own size and framing
/// (Fit, Fill, Zoom, Aspect Ratio), which is a different thing from changing what the picture looks like. Every label is the same whatever the state
/// (a check mark shows what is on), so nothing in the menu changes size.
struct VideoMenuItems: View {
    let model: PlayerModel?
    let keysFree: Bool

    private var canChange: Bool { model?.canChangeVideo ?? false }
    private var look: VideoLook { model?.look ?? VideoLook() }
    private var offReason: String { canChange ? "" : (model?.hasMedia == true ? "This video has no picture to change" : MenuReasons.noVideo) }
    private var pictureReason: String? { model?.pictureUnavailableReason }
    private var pictureOff: Bool { !canChange || pictureReason != nil }
    private var geometryReason: String? { model?.geometryUnavailableReason }
    private var geometryOff: Bool { !canChange || geometryReason != nil }

    var body: some View {
        Button("Video Adjustments…") { VideoAdjustmentsWindow.show() }
            .keyboardShortcut("v", modifiers: [.command, .option])
            .disabled(!canChange)
            .help(offReason)
        Toggle("Apply Adjustments", isOn: Binding(get: { look.pictureOn }, set: { _ in model?.togglePictureOn() }))
            .keyboardShortcut("b", modifiers: [.command, .control])
            .disabled(pictureOff || look.picture.isNeutral)
            .help(pictureReason ?? MenuReasons.when(canChange && look.picture.isNeutral, "No adjustment is set") + offReason)
        Button("Reset Adjustments") { model?.resetPicture() }
            .disabled(model?.canResetPicture != true)
            .help(pictureReason ?? MenuReasons.when(canChange && look.picture.isNeutral, "No adjustment is set") + offReason)
        Divider()
        Button("Rotate Right") { model?.rotate(right: true) }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .control])
            .disabled(geometryOff || !keysFree)
            .help(geometryReason ?? offReason)
        Button("Rotate Left") { model?.rotate(right: false) }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .control])
            .disabled(geometryOff || !keysFree)
            .help(geometryReason ?? offReason)
        Toggle("Flip Horizontal", isOn: Binding(get: { look.geometry.flipHorizontal }, set: { _ in model?.flip(horizontal: true) }))
            .keyboardShortcut("h", modifiers: [.command, .control])
            .disabled(geometryOff || !keysFree)
            .help(geometryReason ?? offReason)
        Toggle("Flip Vertical", isOn: Binding(get: { look.geometry.flipVertical }, set: { _ in model?.flip(horizontal: false) }))
            .keyboardShortcut("v", modifiers: [.command, .control])
            .disabled(geometryOff || !keysFree)
            .help(geometryReason ?? offReason)
        Menu("Crop") {
            ForEach(CropChoice.Preset.allCases.filter { $0 != .blackBars }, id: \.self) { preset in
                checked(preset.title, on: look.geometry.crop.preset == preset) { model?.setCrop(preset) }
            }
            Divider()
            checked(CropChoice.Preset.blackBars.title, on: look.geometry.crop.preset == .blackBars) { model?.setCrop(.blackBars) }
                .disabled(!(model?.canDetectBars ?? false) || model?.barDetection == .working)
        }
        .disabled(geometryOff)
        .help(geometryReason ?? "")
        Button("Reset Rotation, Flips and Crop") { model?.resetGeometry() }
            .disabled(!canChange || look.geometry.isDefault)
            .help(canChange ? MenuReasons.when(look.geometry.isDefault, "Nothing is turned, flipped or cropped") : offReason)
        Divider()
        Menu("Deinterlace") {
            ForEach(DeinterlaceChoice.Mode.allCases, id: \.self) { mode in
                checked(mode.title, on: look.deinterlace.mode == mode) { var c = look.deinterlace; c.mode = mode; model?.setDeinterlace(c) }
            }
            Divider()
            ForEach(DeinterlaceChoice.Method.allCases, id: \.self) { method in
                checked(method.title, on: look.deinterlace.method == method) { var c = look.deinterlace; c.method = method; model?.setDeinterlace(c) }
            }
        }
        .disabled(model?.deinterlaceUnavailableReason != nil)
        .help(model?.deinterlaceUnavailableReason ?? "")
        // A network stream described by an HLS master playlist: the picture quality (the sound renditions are in the Audio menu's track list).
        let variants = model?.videoVariants ?? []
        if !variants.isEmpty {
            Menu("Quality") {
                checked("Automatic (best offered)", on: model?.videoVariantChoice == nil) { model?.selectVideoVariant(nil) }
                Divider()
                ForEach(variants.reversed(), id: \.index) { variant in
                    checked(PlayerModel.variantTitle(variant), on: model?.videoVariantChoice == variant.index) { model?.selectVideoVariant(variant.index) }
                }
            }
            .disabled(model?.variantUnavailableReason != nil)
            .help(model?.variantUnavailableReason ?? "Which picture of the stream plays; Reel does not switch between them by itself")
        }
        ProgramMenuItems(model: model)
        VideoTrackMenuItems(model: model)
        Divider()
        ProjectionMenuItems(model: model, keysFree: keysFree)
    }

    @ViewBuilder
    private func checked(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if on { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }
}

import Foundation

/// Edit Details replaces the file on disk, so a file another window is playing (or has queued) must not be edited from here.
@MainActor
enum EditDetailsHold {
    /// Why `url` cannot be edited right now, nil when no other window holds it. `others` are the models of the other player windows.
    static func reason(for url: URL?, others: [PlayerModel], isDisc: Bool? = nil) -> String? {
        guard let url else { return nil }
        for model in others {
            if model.url == url { return "This file is open in another player window. Close it there first." }
            // A window showing a camera or screen says nothing about this file (its own live source is refused only for its own Edit Details).
            if !model.isLive, let held = model.detailsEditHeldReason(for: url, isDisc: isDisc) { return held }
        }
        return nil
    }

    static func reason(for url: URL?, excluding model: PlayerModel?, isDisc: Bool? = nil) -> String? {
        reason(for: url, others: WindowManager.shared.controllers.map(\.model).filter { $0 !== model }, isDisc: isDisc)
    }
}

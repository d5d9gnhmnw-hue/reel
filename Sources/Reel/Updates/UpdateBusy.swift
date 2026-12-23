import Foundation

/// What would be lost if Reel quit now to install an update. The questions are closures, so tests and the update test host need no player.
struct UpdateBusy {
    var isRecording: () -> Bool = { false }
    var isConverting: () -> Bool = { false }
    var isSending: () -> Bool = { false }
    var isEditing: () -> Bool = { false }
    var hasUnsavedSheet: () -> Bool = { false }

    /// The first that applies, as the end of "Reel …", or nil.
    var reason: String? {
        if isRecording() { return "is still recording" }
        if isConverting() { return "is still converting" }
        if isSending() { return "is still casting or streaming" }
        if isEditing() { return "is still saving changes to a file" }
        if hasUnsavedSheet() { return "has a dialog open that is not finished" }
        return nil
    }
}

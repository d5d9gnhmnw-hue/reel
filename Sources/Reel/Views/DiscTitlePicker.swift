import AppKit

/// Playback ▸ Disc ▸ Choose Title…: every title of the disc with its length, chapters and angles in one pop-up. The main title (the longest real one,
/// not a playlist that repeats itself) is selected first, or the title playing now when there is one.
@MainActor
enum DiscTitlePicker {
    static let size = NSSize(width: 420, height: 26)

    /// The row the pop-up opens on: the title playing now, else the main one, else the longest.
    static func preselected(_ titles: [DiscTitle], current: Int?) -> Int? {
        if let current, titles.contains(where: { $0.id == current }) { return current }
        if let main = titles.first(where: \.isMain) { return main.id }
        return titles.max(by: { $0.duration < $1.duration })?.id
    }

    /// The pop-up's rows, as shown (a title with a caution says why it is probably not the feature).
    static func rows(_ titles: [DiscTitle]) -> [String] {
        titles.map { $0.detailLine + ($0.caution.map { " · \($0)" } ?? "") }
    }

    static func makeAlert(titles: [DiscTitle], current: Int?) -> (alert: NSAlert, popup: NSPopUpButton) {
        let alert = NSAlert()
        alert.messageText = "Choose a Title"
        alert.informativeText = "The main title is the longest one that is not a playlist repeating itself."
        alert.addButton(withTitle: "Play")
        alert.addButton(withTitle: "Cancel")
        let popup = NSPopUpButton(frame: NSRect(origin: .zero, size: size), pullsDown: false)
        popup.addItems(withTitles: rows(titles))
        if let id = preselected(titles, current: current), let index = titles.firstIndex(where: { $0.id == id }) { popup.selectItem(at: index) }
        popup.setAccessibilityLabel("Title")
        alert.accessoryView = popup
        return (alert, popup)
    }

    static func run(model: PlayerModel) {
        let titles = model.discTitles
        guard titles.count > 1 else { return }
        let (alert, popup) = makeAlert(titles: titles, current: model.discTitleNumber)
        model.isPresentingSheet = true
        let response = alert.runModal()
        model.isPresentingSheet = false
        guard response == .alertFirstButtonReturn, titles.indices.contains(popup.indexOfSelectedItem) else { return }
        let chosen = titles[popup.indexOfSelectedItem]
        model.playDiscTitle(chosen.isMain ? nil : chosen.id)
    }
}

import AppKit
import SwiftUI

/// Playback ▸ Disc ▸ Choose Title…: every title of the disc with its length, chapters and angles in one pop-up. The main title (the longest real one,
/// not a playlist that repeats itself) is selected first, or the title playing now when there is one.
@MainActor
enum DiscTitlePicker {
    static let size = CGSize(width: 420, height: 26)

    /// The titles as shown, and the one that is chosen.
    @MainActor
    @Observable
    final class Choice {
        @ObservationIgnored let rows: [String]
        var index: Int
        fileprivate init(rows: [String], index: Int) { self.rows = rows; self.index = index }
    }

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

    static func makeAlert(titles: [DiscTitle], current: Int?) -> (alert: ReelAlert, choice: Choice) {
        let alert = ReelAlert()
        alert.messageText = "Choose a Title"
        alert.informativeText = "The main title is the longest one that is not a playlist repeating itself."
        alert.addButton(withTitle: "Play")
        alert.addButton(withTitle: "Cancel")
        let id = preselected(titles, current: current)
        let choice = Choice(rows: rows(titles), index: titles.firstIndex { $0.id == id } ?? 0)
        alert.width = size.width
        alert.accessory = AnyView(DiscTitleMenu(choice: choice))
        return (alert, choice)
    }

    static func run(model: PlayerModel) {
        let titles = model.discTitles
        guard titles.count > 1 else { return }
        let (alert, choice) = makeAlert(titles: titles, current: model.discTitleNumber)
        model.isPresentingSheet = true
        let response = alert.runModal()
        model.isPresentingSheet = false
        guard response == .alertFirstButtonReturn, titles.indices.contains(choice.index) else { return }
        let chosen = titles[choice.index]
        model.playDiscTitle(chosen.isMain ? nil : chosen.id)
    }
}

private struct DiscTitleMenu: View {
    @Bindable var choice: DiscTitlePicker.Choice

    var body: some View {
        Picker("Title", selection: $choice.index) {
            ForEach(choice.rows.indices, id: \.self) { Text(choice.rows[$0]).tag($0) }
        }
        .hdrControl()
        .labelsHidden()
        .buttonSizing(.flexible)
        .frame(width: DiscTitlePicker.size.width, height: DiscTitlePicker.size.height, alignment: .leading)
    }
}

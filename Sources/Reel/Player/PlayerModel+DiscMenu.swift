import AppKit
import Foundation

/// DVD menus in the player: the overlay's state, the keys and the Playback ▸ Disc items. The disc decides where a button leads;
/// when it leaves the menu (or comes back to one) the window opens that place afresh, because a menu and a title have different
/// audio and subpicture tracks. Keys and clicks belong to the menu only while it has buttons.
extension PlayerModel {
    private var dvdStream: DVDStream? { discStream as? DVDStream }

    /// Which menus this disc has (all false for a Blu-ray, a file, or a disc without menus).
    var discMenus: DVDMenuAvailability { dvdStream?.menus ?? DVDMenuAvailability() }

    /// Why a menu item is off, nil when it works.
    func discMenuReason(_ item: DiscMenuItem) -> String? {
        if !hasMedia { return MenuReasons.noVideo }
        guard let stream = discStream else { return "This is not a disc" }
        guard stream is DVDStream else { return "Disc menus are not available on a Blu-ray; choose a title" }
        switch item {
        case .disc: return discMenus.root ? nil : "This disc has no disc menu"
        case .title: return discMenus.title ? nil : "This disc has no title menu"
        case .goUp: return discMenu.inMenu && discMenus.goUp ? nil : (discMenu.inMenu ? "This menu has no menu above it" : "Only a menu can go up")
        }
    }

    enum DiscMenuItem { case disc, title, goUp }

    func showDiscMenu(_ item: DiscMenuItem) {
        guard discMenuReason(item) == nil, let url else { return }
        switch item {
        case .disc: openDiscPlace(DiscSelection.menuURL(url, .root))
        case .title: openDiscPlace(DiscSelection.menuURL(url, .title))
        case .goUp: _ = dvdStream?.goUp()
        }
    }

    /// Wires the open DVD's menu events to this window (called once the disc is open).
    func attachDiscMenu(_ stream: DiscStream?) {
        playingDiscStream = stream
        guard let dvd = stream as? DVDStream else { discMenu = DVDMenuState(); return }
        dvd.onMenuChanged = { [weak self, weak dvd] state in
            guard let self, let dvd, self.dvdStream === dvd else { return }
            self.discMenu = state
        }
        dvd.onNavigatedAway = { [weak self, weak dvd] destination in
            guard let self, let dvd, self.dvdStream === dvd else { return }
            // A title plays out what was read of it first; `engineDidReachEnd` goes on from there.
            if dvd.titleNumber == 0 { self.follow(destination) }
        }
        discMenu = dvd.menuState
        if dvd.titleNumber == 0, let departure = dvd.departure { openingByItself { follow(departure) } }
    }

    /// Where the playing title hands over to now that it has ended (its end command), nil when it simply ended.
    var discDepartureAtEnd: DVDDestination? {
        guard let dvd = dvdStream, dvd.titleNumber != 0 else { return nil }
        return dvd.departure
    }

    /// The disc went somewhere by itself (a button, an end command): open that place.
    func follow(_ destination: DVDDestination) {
        guard let url else { return }
        switch destination {
        case .menu: openDiscPlace(DiscSelection.menuURL(url, discMenus.title ? .title : .root))
        case .title(let number, let part): openDiscPlace(DiscSelection.url(url, choosing: number, part: part))
        }
    }

    /// A place chosen on the disc starts at its beginning: no saved position of an earlier visit applies.
    private func openDiscPlace(_ place: URL) {
        open(place, playlist: playlistForDiscMove(to: place), autoplay: true)
        startAtTheBeginning()
    }

    // MARK: Keys and mouse

    /// A text field in this window (the playlist search, Go to Time, a sheet's field) has the keyboard: its keys are its own.
    var isEditingText: Bool { (windowController?.window?.firstResponder as? NSTextView)?.isEditable == true }

    /// Arrow keys move the selection and Return presses the button, only while a menu with buttons shows; otherwise the key is not ours.
    func handleDiscMenuKey(_ event: NSEvent) -> Bool {
        guard discMenu.interactive, !isPresentingSheet, !transcript.searchHasFocus, !listPanel.listHasFocus, !transcript.listHasFocus, !isEditingText,
              event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty, let stream = dvdStream else { return false }
        switch event.keyCode {
        case 123: stream.moveSelection(.left)
        case 124: stream.moveSelection(.right)
        case 125: stream.moveSelection(.down)
        case 126: stream.moveSelection(.up)
        case 36, 76: if !isPlaying { play() }; stream.activateSelection()
        default: return false
        }
        SleepTimer.shared.noteInteraction() // the timer's own key monitor may not see a key that is taken here
        return true
    }

    func hoverDiscButton(_ number: Int) { dvdStream?.select(button: number) }
    /// A press reaches the disc only while the stream is being read, so a paused menu starts playing first.
    func pressDiscButton(_ number: Int) {
        if !isPlaying { play() }
        dvdStream?.activate(button: number)
    }
}

import AppKit
import SwiftUI

/// The posters: a pool of cells that are used again, places by arithmetic, and the Mac's ways of selecting. Not `NSCollectionView`: that makes a whole row of cells in one
/// frame, and a wide wall has 14 in a row. Here a frame makes what is in view and a few more ahead of it (`tile`).
final class PlexWallGrid: NSView {
    private(set) var catalog: PlexCatalog
    private(set) var server: PlexServerKey
    private(set) var pictures: any PlexPictureSource
    var open: (PlexTitle) -> Void = { _ in }
    var play: (PlexTitle) -> Void = { _ in }
    /// Space: what the title is, without leaving the wall.
    var look: (PlexTitle) -> Void = { _ in }
    /// The menu for these titles (what is selected, or the one that was clicked).
    var menuFor: (Set<PlexItemID>) -> NSMenu? = { _ in nil }

    private(set) var size = PlexWallSize(rawValue: StateIsolation.defaults.object(forKey: "plexPosterSize") as? Int ?? 1) ?? .standard
    private(set) var geometry = PlexWallGeometry(count: 0, width: 800, size: .standard)
    private(set) var selection = PlexWallSelection()
    private(set) var hovered: Int?
    private(set) var style: PlexWallStyle?
    /// What Command-1 measures; nil while the panel is closed.
    private(set) var meter: PlexFrameMeter?
    private var panel: NSHostingView<PlexPanelHost>?
    private(set) var playButton: NSHostingView<PlexWallPlayButton>?
    private var environment = EnvironmentValues()
    private var shown: (version: Int, sort: PlexSort, show: PlexShow, quality: PlexQuality?, search: String)?
    /// The words of the search changed: its results start at the top, also when they come a moment later.
    private var searched = false
    private var typing = PlexTypeAhead()
    private var tracking: NSTrackingArea?
    private var observers: [NSObjectProtocol] = []
    private var windowObservers: [NSObjectProtocol] = []
    private var rubber: (start: CGPoint, keeping: Set<PlexItemID>, layer: CALayer)?
    private var pinched = 0.0

    /// The cells at work, by the title's place, and those that wait for the next one. All of them lie in `floor`.
    private(set) var cells: [Int: PlexWallCell] = [:]
    private(set) var spare: [PlexWallCell] = []
    let floor = CALayer()
    /// The titles that have, or are getting, a cell; `isTiled`: all of them have one.
    private var tiled = 0..<0
    private var isTiled = true

    /// How the scroll goes, for what is made and loaded ahead.
    private var last: (offset: CGFloat, time: Double) = (0, 0)
    private var speed = 0.0
    private var goingDown = true
    /// Faster than three screens a second: nothing new is asked for, only what is on disk is shown.
    private(set) var isFlying = false
    /// The window is getting another width: the pictures that are there are stretched, and nothing is asked for until it stands (design 16.2).
    private(set) var isResizing = false
    /// The places are being changed: what the scroll view says meanwhile counts for nothing.
    private var isChanging = false
    private var settle: DispatchWorkItem?
    /// The wall moves, or did until a moment ago: `settled` is on its way.
    private var isSettling = false
    private(set) var loads: [PlexPictureKey: (index: Int, task: Task<Void, Never>)] = [:]
    /// The titles whose pictures are wanted, those of them that have been asked for, and the rest in its order.
    private var wanted = 0..<0
    private var asked: Set<Int> = []
    /// While it flies: the titles whose pictures were looked for on disk.
    private var askedDisk: Set<Int> = []
    private var waiting: ArraySlice<Int> = []
    /// Pictures and words of cells that were put away.
    private var old: [CGImage] = []
    /// What the catalog was told last: the titles in view, and how fast they move.
    private(set) var told: (visible: Range<Int>, velocity: Double)?

    init(catalog: PlexCatalog, server: PlexServerKey, pictures: any PlexPictureSource) {
        self.catalog = catalog
        self.server = server
        self.pictures = pictures
        super.init(frame: .zero)
        wantsLayer = true
        // Below the play button and the frame that is drawn with the mouse.
        floor.zPosition = -1
        layer?.addSublayer(floor)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    /// It draws nothing itself, so it needs no memory for a picture of its millions of points.
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}

    /// The scroll view it lives in.
    func scroller() -> NSScrollView {
        let scroll = PlexWallScroll()
        scroll.documentView = self
        scroll.hasVerticalScroller = true
        scroll.verticalScroller = PlexWallScroller()
        scroll.drawsBackground = false
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrolled() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fit() }
        })
        return scroll
    }

    isolated deinit {
        (observers + windowObservers).forEach(NotificationCenter.default.removeObserver)
        loads.values.forEach { $0.task.cancel() }
        settle?.cancel()
        meter?.stop()
    }

    // MARK: What is shown

    /// The catalog or the brightness changed. Called by the SwiftUI side; does nothing when neither did. `search`: what the catalog is narrowed to.
    func show(_ catalog: PlexCatalog, search: String = "", server: PlexServerKey, pictures: any PlexPictureSource, environment: EnvironmentValues) {
        self.environment = environment
        let made = PlexWallStyle.make(environment)
        let restyle = made != style
        style = made
        let other = catalog !== self.catalog
        self.catalog = catalog
        self.server = server
        self.pictures = pictures
        if other { selection.clear(); shown = nil }
        if let shown, shown.search != search { searched = true }
        let now = (catalog.version, catalog.sort, catalog.show, catalog.quality)
        if shown.map({ ($0.version, $0.sort, $0.show, $0.quality) != now }) ?? true {
            let fromTheTop = searched || shown.map { $0.sort != now.1 || $0.show != now.2 || $0.quality != now.3 } ?? true
            searched = false
            reload(fromTheTop: fromTheTop)
        } else if restyle {
            refill()
        }
        shown = (now.0, now.1, now.2, now.3, search)
        if restyle { placeButton() }
    }

    /// The person goes to another page of the sidebar: the list keeps where it stood, and what was selected.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow == nil, let window, geometry.count > 0, geometry.count == catalog.count else { return }
        let held = visible.compactMap { at in catalog.title(at: at).map { PlexWallPlace.Held(id: $0.id, fromTop: geometry.frame(at).minY - offset) } }
        catalog.left = PlexWallPlace(window: ObjectIdentifier(window), sort: catalog.sort, show: catalog.show, quality: catalog.quality, held: held, atTop: isAtTop, selection: selection)
    }

    /// Here again: where it stood. Another order or filter begins at the top, as ever; a title that is gone meanwhile gives its place to the next one that was in view.
    private func comeBack() {
        guard let left = catalog.left, let window, geometry.count > 0, geometry.count == catalog.count else { return }
        catalog.left = nil
        guard left.window == ObjectIdentifier(window), left.sort == catalog.sort, left.show == catalog.show, left.quality == catalog.quality else { return }
        let wanted = left.selection.ids.union(left.held.map(\.id))
        var found: [PlexItemID: Int] = [:]
        for index in 0..<catalog.count { if let id = catalog.title(at: index)?.id, wanted.contains(id) { found[id] = index } }
        if !left.atTop, let held = left.held.first(where: { found[$0.id] != nil }), let index = found[held.id] {
            change { scroll(to: geometry.frame(index).minY - held.fromTop) }
        }
        selection = left.selection
        selection.keep { found[$0] != nil }
        marks()
    }

    /// The server answers again: the posters that did not come are asked for once more.
    func askForMissing() { if missingPictures > 0, !isFlying { ask(again: true) } }

    /// Another list. From the top, or, when the same list was read again, with the first title in view where it was.
    private func reload(fromTheTop: Bool) {
        var held: [(id: PlexItemID, fromTop: CGFloat)] = []
        if !fromTheTop, !isAtTop { held = visible.compactMap { at in (cells[at]?.title?.id).map { ($0, geometry.frame(at).minY - offset) } } }
        // One way through the new list finds both: what is still there of the selection, and where the titles in view are now.
        var found: [PlexItemID: Int] = [:]
        if !held.isEmpty || !selection.ids.isEmpty {
            // (And, when some are selected, those of the cells: beside them the arrows go on if the marked one leaves.)
            let wanted = selection.ids.union(held.map(\.id)).union(selection.cursor == nil ? [] : cells.values.compactMap { $0.title?.id })
            for index in 0..<catalog.count { if let id = catalog.title(at: index)?.id, wanted.contains(id) { found[id] = index } }
            // (Marked and gone from a filtered wall: the cells still show the old list.)
            if let cursor = selection.cursor, found[cursor] == nil, let at = cells.first(where: { $0.value.title?.id == cursor })?.key {
                // (Where the next one that stayed stands now; several may have left at once. At the end of the list: behind the last one before.)
                func now(_ cell: Int) -> Int? { cells[cell]?.title.flatMap { found[$0.id] } }
                follower = cells.keys.filter { $0 > at }.sorted().lazy.compactMap(now).first ?? cells.keys.filter { $0 < at }.sorted(by: >).lazy.compactMap(now).first.map { $0 + 1 } ?? at
            }
            selection.keep { found[$0] != nil }
        }
        if fromTheTop { follower = nil }
        hovered = nil
        change {
            geometry = places(size)
            setFrameSize(NSSize(width: width, height: max(geometry.contentHeight, viewport)))
            // (A list with few of the titles in view is another one: a search whose words were not handed in.)
            let kept = held.filter { found[$0.id] != nil }
            if kept.count * 2 > held.count, let index = found[kept[0].id] {
                scroll(to: geometry.frame(index).minY - kept[0].fromTop)
            } else if fromTheTop || !held.isEmpty {
                scroll(to: 0)
            }
            keepLoads()
        }
        comeBack()
        placeButton()
        tellCatalog()
        // (Not put off again by every version: while a library is read they can come faster than the wall is said to stand, and right after the opening it asks for nothing before that.)
        if !isSettling { scheduleSettle() }
    }

    private var width: CGFloat { enclosingScrollView?.contentSize.width ?? bounds.width }
    /// Before the window has given the wall its width there are no places: a wall one point wide would be 20,000 rows tall, and all of it would be in view.
    private func places(_ size: PlexWallSize) -> PlexWallGeometry {
        PlexWallGeometry(count: width < 300 ? 0 : catalog.count, width: max(300, width), size: size)
    }
    private var viewport: CGFloat { enclosingScrollView?.contentView.bounds.height ?? bounds.height }
    var offset: CGFloat { enclosingScrollView?.contentView.bounds.origin.y ?? 0 }
    /// Where the selected title stood when it left the list: the next arrow goes on from there.
    private var follower: Int?
    /// What lies over the wall's upper and lower edge: a toolbar.
    private var covered: (top: CGFloat, bottom: CGFloat) { enclosingScrollView.map { ($0.contentInsets.top, $0.contentInsets.bottom) } ?? (0, 0) }
    private var isAtTop: Bool { offset + covered.top <= 0 }
    /// What a person sees: not what lies under a toolbar.
    var visible: Range<Int> { geometry.range(top: offset + covered.top, bottom: offset + viewport - covered.bottom) }

    /// `y` 0 is the top, also under a toolbar.
    func scroll(to y: CGFloat) {
        guard let scroll = enclosingScrollView else { return }
        let inset = scroll.contentInsets
        let limit = max(-inset.top, geometry.contentHeight - scroll.contentView.bounds.height + inset.bottom)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y <= 0 ? -inset.top : min(y, limit)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// The window has another width: the same title stays at the top.
    private func fit() {
        if let panel { place(panel) }
        guard width >= 300 else { return }
        if geometry.count != catalog.count {
            // The first real width.
            change {
                geometry = places(size)
                setFrameSize(NSSize(width: width, height: max(geometry.contentHeight, viewport)))
                scroll(to: 0)
            }
            comeBack()
            scheduleSettle()
        } else if width != geometry.width {
            isResizing = true
            relayout(size: size, holding: nil)
        } else {
            // Only taller or lower.
            tile()
            scheduleSettle()
        }
    }

    /// New places for the cells. The title at `point` (the top left when nil) stays where it is on the screen.
    func relayout(size new: PlexWallSize, holding point: CGPoint?) {
        let old = geometry
        let place = point ?? CGPoint(x: PlexWallGeometry.margin, y: max(offset + covered.top, 0) + PlexWallGeometry.margin)
        let held = old.nearest(to: place)
        let fromTop = place.y - offset
        let inCell = held.map { (place.y - old.frame($0).minY) / old.cellHeight } ?? 0
        let stays = isAtTop && point == nil
        if new != size { StateIsolation.defaults.set(new.rawValue, forKey: "plexPosterSize") }
        size = new
        dropLoads()
        change {
            geometry = places(new)
            setFrameSize(NSSize(width: width, height: max(geometry.contentHeight, viewport)))
            if let held, !stays { scroll(to: geometry.offset(holding: held, inCell: inCell, fromTop: fromTop, viewport: viewport)) }
        }
        placeButton()
        scheduleSettle()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        settled()
    }

    /// Which titles it should have.
    private func tellCatalog() {
        told = (visible, speed)
        catalog.wants(visible, velocity: speed)
    }

    // MARK: Cells

    /// The places or the titles change in `work`; then every cell in view gets its new place and title, and keeps its picture if it is still the right poster. The others go back to the pool.
    private func change(_ work: () -> Void) {
        isChanging = true
        work()
        isChanging = false
        quietly {
            let seen = drawn
            for (index, cell) in cells where !seen.contains(index) { putAway(index, cell) }
            for (index, cell) in cells { cell.place(geometry.frame(index)); fill(cell, index) }
        }
        last = (offset, CACurrentMediaTime())
        speed = 0
        isFlying = false
        tiled = 0..<0
        tile()
        ask(again: true)
    }

    /// Without fading or gliding. Not a transaction of its own: that would hand the layers over each time, and pictures and words come many in one frame.
    private func quietly(_ work: () -> Void) {
        let before = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        work()
        CATransaction.setDisableActions(before)
    }

    /// All that is drawn, also under a toolbar.
    private var drawn: Range<Int> { geometry.range(top: offset, bottom: offset + viewport) }

    /// Cells for everything that is drawn, at once; and `more` of those a screen above and below it, the nearest in the direction of the scroll first.
    private func tile(more: Int = 0) {
        let near = geometry.range(top: offset - viewport, bottom: offset + 2 * viewport)
        guard style != nil, near != tiled || !isTiled else { return }
        quietly {
            if near != tiled { for (index, cell) in cells where !near.contains(index) { putAway(index, cell) } }
            let seen = drawn
            for index in seen where cells[index] == nil { make(index) }
            var left = more
            func ahead(_ indexes: some Sequence<Int>) -> Bool {
                for index in indexes where cells[index] == nil {
                    if left == 0 { return false }
                    make(index)
                    left -= 1
                }
                return true
            }
            let below = seen.upperBound..<max(seen.upperBound, near.upperBound), above = (near.lowerBound..<max(near.lowerBound, seen.lowerBound)).reversed()
            isTiled = goingDown ? ahead(below) && ahead(above) : ahead(above) && ahead(below)
        }
        tiled = near
        writeWords()
        forgetOld()
    }

    /// The words under the posters: those that are seen now, at once; the others away from the main thread, all of a frame together.
    private func writeWords() {
        let seen = drawn
        var later: [(cell: PlexWallCell, lines: PlexWallLines)] = []
        quietly {
            for (index, cell) in cells where cell.needsWords {
                guard let lines = cell.lines else { continue }
                if seen.contains(index) { cell.take(lines.draw(), for: lines) } else if !cell.isWriting { cell.isWriting = true; later.append((cell, lines)) }
            }
        }
        guard !later.isEmpty else { return }
        let lines = later.map(\.lines), cells = later.map(\.cell)
        Self.writing.async {
            let made = lines.map { $0.draw() }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.quietly { for (at, cell) in cells.enumerated() { cell.isWriting = false; cell.take(made[at], for: lines[at]) } }
                    // (Some have been given to another title meanwhile.)
                    if cells.contains(where: \.needsWords) { self.writeWords() }
                }
            }
        }
    }
    private static let writing = DispatchQueue(label: "reel.wall.words", qos: .userInitiated)

    private func make(_ index: Int) {
        let cell: PlexWallCell
        if let known = spare.popLast() { cell = known; cell.work() } else {
            cell = PlexWallCell(scale: window?.backingScaleFactor ?? 2)
            floor.addSublayer(cell.box)
        }
        cells[index] = cell
        cell.place(geometry.frame(index))
        fill(cell, index)
        // (`ask` may have seen its picture in memory a screen ago, and the memory has let go of it since.)
        if cell.waits, window != nil, !isResizing, !isFlying { load(index, drawn.contains(index) ? .inView : .ahead) }
    }

    private func putAway(_ index: Int, _ cell: PlexWallCell) {
        cells[index] = nil
        old += cell.rest()
        spare.append(cell)
    }

    /// A picture that is in no memory any more is given back by the last one who holds it, and that takes time: not the main thread, so a moment after the layers have let go.
    private func forgetOld() {
        guard !old.isEmpty else { return }
        let gone = old
        old = []
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) { withExtendedLifetime(gone) {} }
    }

    /// How many cells a step of the scroll may make ahead: as many as it uses up and one more, but never a whole row in one frame.
    static func share(step: CGFloat, geometry: PlexWallGeometry) -> Int {
        max(2, min(Int((CGFloat(geometry.columns) * abs(step) / geometry.pitch).rounded(.up)) + 1, Int((CGFloat(geometry.columns) * 0.7).rounded(.up))))
    }

    /// AppKit may scroll ahead of the main thread, but only into what has its cells.
    override func prepareContent(in rect: NSRect) {
        super.prepareContent(in: isTiled ? rect.intersection(visibleRect.insetBy(dx: 0, dy: -viewport)) : visibleRect)
    }

    private func key(_ title: PlexTitle) -> PlexPictureKey? {
        title.picture.map { PlexPictureKey(server: server, path: $0, size: size.picture(scale: window?.backingScaleFactor ?? 2)) }
    }

    private func fill(_ cell: PlexWallCell, _ index: Int) {
        guard let style else { return }
        let title = catalog.title(at: index), key = title.flatMap(key)
        cell.show(title, style: style)
        mark(cell, index)
        cell.want(key, ready: key.flatMap(pictures.ready))
    }

    private func refill() { quietly { for (index, cell) in cells { fill(cell, index) } }; writeWords() }

    private func mark(_ cell: PlexWallCell, _ index: Int) {
        cell.set(.init(selected: cell.title.map { selection.ids.contains($0.id) } ?? false, hovered: hovered == index, front: window?.isKeyWindow ?? false, quality: catalog.sort == .quality))
    }

    private func marks() { quietly { for (index, cell) in cells { mark(cell, index) } }; writeWords() }

    // MARK: Scrolling

    private func scrolled() {
        guard !isChanging else { return }
        let now = CACurrentMediaTime(), here = offset, elapsed = now - last.time, step = here - last.offset
        // (Two reports in one frame are one step; one without a step says nothing about the speed.)
        let counts = elapsed > 0.004 && (step != 0 || elapsed > 0.05)
        if counts {
            speed = elapsed < 0.5 && viewport > 0 ? Double(abs(step) / viewport) / elapsed : 0
            if step != 0 { goingDown = step > 0 }
            last = (here, now)
        }
        isFlying = speed > 3
        tile(more: counts ? Self.share(step: step, geometry: geometry) : 0)
        // The pictures of what comes, row by row; after a fling, as soon as it is slow enough, all that are missing.
        ask(again: false)
        tellCatalog()
        if let scroller = enclosingScrollView?.verticalScroller as? PlexWallScroller { place(label: scroller) }
        // Nothing follows the pointer while the wall moves: the play button is glass, and moving it costs frames.
        hover(at: nil)
        scheduleSettle()
    }

    /// Once the wall stands: the pictures of what is in view and around it, and the rest of the cells. No timer runs while nothing moves.
    private func scheduleSettle() {
        isSettling = true
        later(0.1) { $0.settled() }
    }

    private func later(_ delay: Double, _ then: @escaping @MainActor (PlexWallGrid) -> Void) {
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { if let self { then(self) } } }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func settled() {
        isSettling = false
        // The mouse still holds the window's edge: the right pictures come when it lets go.
        guard !inLiveResize else { return }
        isFlying = false
        isResizing = false
        speed = 0
        hover(at: pointer())
        ask(again: true)
        // (After a pinch or in a larger window no scroll has told it.)
        tellCatalog()
        tileRest()
    }

    /// The cells and pictures around what is in view, a few at a time, each on a turn of its own; then the pool gives back what it does not need.
    private func tileRest() {
        tile(more: max(2, geometry.columns / 2))
        askWaiting(geometry.columns)
        // (Quietly: without that Core Animation fades the whole wall over when a layer is taken out.)
        if isTiled { quietly { while spare.count > geometry.columns { spare.removeLast().box.removeFromSuperlayer() } } }
        if !isTiled || !waiting.isEmpty { later(1 / 60) { $0.tileRest() } }
    }

    // MARK: Pictures

    /// The titles whose pictures are wanted now.
    private var reach: Range<Int> {
        let top = max(0, offset)
        return geometry.range(top: top - (goingDown ? 1 : 2) * viewport, bottom: top + (goingDown ? 3 : 2) * viewport)
    }

    /// Asks for the pictures of what is in view, and then, a few a frame, of two screens ahead and of one behind (design 15.2); ends what is no longer near. `again`: also those asked for before.
    private func ask(again: Bool) {
        guard window != nil, !isResizing else { return }
        let top = max(0, offset)
        if isFlying {
            wanted = 0..<0
            asked = []
            waiting = []
            for (key, load) in loads where !tiled.contains(load.index) { leave(key, load.task) }
            askedDisk = askedDisk.filter(tiled.contains)
            if let disk = pictures as? any PlexKeptPictures { for index in drawn where askedDisk.insert(index).inserted { take(index, from: disk) } }
            return
        }
        askedDisk = []
        let whole = reach
        if again || whole != wanted {
            wanted = whole
            for (key, load) in loads where !whole.contains(load.index) { leave(key, load.task) }
            asked = again ? [] : asked.filter(whole.contains)
            let around = geometry.around(top: top, viewport: viewport, down: goingDown)
            for index in drawn where asked.insert(index).inserted { load(index, .inView) }
            waiting = (goingDown ? Array(around.ahead) + around.behind.reversed() : around.ahead.reversed() + Array(around.behind)).filter { !asked.contains($0) }[...]
        }
        askWaiting(max(4, geometry.columns / 2))
    }

    private func askWaiting(_ count: Int) {
        for index in waiting.prefix(count) where asked.insert(index).inserted { load(index, .ahead) }
        waiting = waiting.dropFirst(count)
    }

    private func load(_ index: Int, _ urgency: PlexUrgency) {
        guard let key = catalog.title(at: index).flatMap(key), loads[key] == nil else { return }
        if let cell = cells[index], cell.key == key, !cell.waits { return }
        if let image = pictures.ready(key) { quietly { cells[index]?.arrived(image, for: key, late: false) }; return }
        let source = pictures, began = CACurrentMediaTime()
        loads[key] = (index, Task { [weak self] in
            let image = await source.load(key, urgency: urgency)
            guard let self, !Task.isCancelled else { return }
            self.loads[key] = nil
            guard let image else { return }
            let late = CACurrentMediaTime() - began > 0.05
            self.quietly { for cell in self.cells.values where cell.key == key { cell.arrived(image, for: key, late: late) } }
        })
    }

    /// In flight: from disk, or not at all (design 15.2). One that is not there is asked for when the wall stands.
    private func take(_ index: Int, from disk: any PlexKeptPictures) {
        guard let cell = cells[index], cell.waits, let key = cell.key, loads[key] == nil else { return }
        if let image = pictures.ready(key) { quietly { cell.arrived(image, for: key, late: false) }; return }
        loads[key] = (index, Task { [weak self] in
            let image = await disk.kept(key)
            guard let self, !Task.isCancelled else { return }
            let now = self.loads.removeValue(forKey: key)?.index ?? index
            if let image {
                self.quietly { for cell in self.cells.values where cell.key == key { cell.arrived(image, for: key, late: false) } }
            } else if !self.isFlying {
                self.load(now, .inView)
            }
        })
    }

    private func leave(_ key: PlexPictureKey, _ task: Task<Void, Never>) {
        task.cancel()
        loads[key] = nil
        pictures.leave(key)
    }

    private func dropLoads() {
        for (key, load) in loads { leave(key, load.task) }
        askAnew()
    }

    private func askAnew() {
        wanted = 0..<0
        asked = []
        waiting = []
    }

    /// Another version of the list, at its new places: what is on its way and still wanted goes on. A library that is being read brings a version with every page, and pictures that began anew
    /// each time would come only when the reading ends.
    private func keepLoads() {
        askAnew()
        guard !loads.isEmpty else { return }
        var places: [PlexPictureKey: Int] = [:]
        for index in reach { if let key = catalog.title(at: index).flatMap(key) { places[key] = index } }
        for (key, load) in loads { if let index = places[key] { loads[key] = (index, load.task) } else { leave(key, load.task) } }
    }

    /// Titles in view that have a poster and show none yet.
    var missingPictures: Int { visible.filter { index in cells[index].map { $0.key != nil && !$0.hasPicture } ?? (catalog.title(at: index)?.picture != nil) }.count }

    // MARK: The pointer

    /// Seen for the moment before a film's page arrives, but not there any more for the pointer.
    private var isDeaf: Bool { (window as? PlexWindow)?.isOnWall == false }

    override func hitTest(_ point: NSPoint) -> NSView? { isDeaf ? nil : super.hitTest(point) }

    private func pointer() -> CGPoint? {
        guard let window, window.isKeyWindow, !isDeaf else { return nil }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return visibleRect.contains(point) ? point : nil
    }

    func hover(at point: CGPoint?) {
        let index = point.flatMap { geometry.index(at: $0) }
        guard index != hovered || playButton?.isHidden == (index != nil) else { return }
        let before = hovered
        hovered = index
        quietly { for at in [before, index].compactMap({ $0 }) { if let cell = cells[at] { mark(cell, at) } } }
        writeWords()
        placeButton()
    }

    /// The one play button of the wall moves to the poster under the pointer: a film at its lower left.
    private func placeButton() {
        guard let hovered, let title = catalog.title(at: hovered), title.kind == .movie || title.kind == .episode else {
            playButton?.isHidden = true
            return
        }
        let button = playButton ?? NSHostingView(rootView: PlexWallPlayButton(hdr: .off) {})   // HDR-exempt: gets the wall's brightness handed in
        button.rootView = PlexWallPlayButton(hdr: environment.hdrInterface) { [weak self] in self?.play(title) }
        if playButton == nil { playButton = button; button.isHidden = true }
        if button.superview !== self || subviews.last !== button { addSubview(button) }
        let cell = geometry.frame(hovered)
        button.frame = CGRect(x: cell.minX + 8, y: cell.minY + geometry.posterHeight - 40, width: 32, height: 32)
        if button.isHidden {
            button.isHidden = false
            button.alphaValue = 0
            NSAnimationContext.runAnimationGroup { $0.duration = 0.1; button.animator().alphaValue = 1 }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        // A hand on the wheel moves the mouse as well. While the wall moves the button stays away; `settled` puts it where the pointer is then.
        guard !isSettling, !isDeaf else { return }
        hover(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseExited(with event: NSEvent) {
        // (Also reported when the pointer comes onto the play button.)
        if !visibleRect.contains(convert(event.locationInWindow, from: nil)) { hover(at: nil) }
    }

    // MARK: Selecting

    private var ids: (Int) -> PlexItemID? { { [catalog] in catalog.title(at: $0)?.id } }
    private func place(of id: PlexItemID) -> Int? { (0..<catalog.count).first { catalog.title(at: $0)?.id == id } }
    var cursorIndex: Int? { selection.cursor.flatMap(place) }

    func select(_ index: Int, command: Bool = false, shift: Bool = false) {
        follower = nil
        selection.select(index, command: command, shift: shift, count: catalog.count, id: ids, place: place)
        marks()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        let command = event.modifierFlags.contains(.command), shift = event.modifierFlags.contains(.shift)
        if let index = geometry.index(at: point) {
            if event.clickCount == 2, !command, !shift, let title = catalog.title(at: index) { open(title) } else if event.clickCount == 1 { select(index, command: command, shift: shift) }
            return
        }
        // From between the posters: a frame.
        let keeping = command || shift ? selection.ids : []
        if keeping.isEmpty { selection.clear(); follower = nil; marks() }
        let layer = CALayer()
        layer.borderWidth = 1
        layer.borderColor = style?.hover
        layer.backgroundColor = style?.box
        layer.zPosition = 10
        self.layer?.addSublayer(layer)
        rubber = (point, keeping, layer)
    }

    /// Of what is selected, when the click was on it; otherwise of the poster under the pointer, which is selected then.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let index = geometry.index(at: convert(event.locationInWindow, from: nil)), let id = catalog.title(at: index)?.id else { return nil }
        window?.makeFirstResponder(self)
        if !selection.ids.contains(id) { select(index) }
        return menuFor(selection.ids)
    }

    override func mouseDragged(with event: NSEvent) {
        guard rubber != nil else { return }
        autoscroll(with: event)
        drag(to: convert(event.locationInWindow, from: nil))
    }

    func drag(to point: CGPoint) {
        guard let rubber else { return }
        let rect = CGRect(x: min(rubber.start.x, point.x), y: min(rubber.start.y, point.y), width: abs(point.x - rubber.start.x), height: abs(point.y - rubber.start.y))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rubber.layer.frame = rect
        CATransaction.commit()
        selection.frame(geometry.indexes(in: rect), keeping: rubber.keeping, id: ids)
        marks()
    }

    override func mouseUp(with event: NSEvent) {
        rubber?.layer.removeFromSuperlayer()
        rubber = nil
    }

    override func selectAll(_ sender: Any?) {
        selection.all(count: catalog.count, id: ids)
        marks()
    }

    // MARK: Keys

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option]), shift = event.modifierFlags.contains(.shift)
        let letters = event.charactersIgnoringModifiers ?? ""
        if flags == .command {
            switch letters {
            case "1": toggleStatistics()
            case "+", "=": step(size.bigger)
            case "-": step(size.smaller)
            case "a": selectAll(nil)
            case "\r" where cursorIndex != nil: cursorIndex.flatMap(catalog.title).map(play)
            default: super.keyDown(with: event)
            }
            return
        }
        guard flags.isEmpty, let key = letters.unicodeScalars.first else { super.keyDown(with: event); return }
        let moves: [Int: PlexWallSelection.Move] = [NSLeftArrowFunctionKey: .left, NSRightArrowFunctionKey: .right, NSUpArrowFunctionKey: .up, NSDownArrowFunctionKey: .down,
                                                    NSHomeFunctionKey: .home, NSEndFunctionKey: .end, NSPageUpFunctionKey: .pageUp, NSPageDownFunctionKey: .pageDown]
        if let move = moves[Int(key.value)] { go(move, shift: shift); return }
        if letters == "\r" || letters == "\u{3}" { cursorIndex.flatMap(catalog.title).map(open); return }
        // Space is the look, Escape goes back; a space inside a word being typed belongs to the word.
        let inWord = key == " " && typing.running(at: event.timestamp)
        if key == " ", !inWord { if !event.isARepeat { cursorIndex.flatMap(catalog.title).map(look) }; return }
        guard inWord || CharacterSet.alphanumerics.union(.punctuationCharacters).contains(key) else { super.keyDown(with: event); return }
        type(event.characters ?? letters, at: event.timestamp)
    }

    func go(_ move: PlexWallSelection.Move, shift: Bool) {
        let page = max(1, Int((viewport - covered.top - covered.bottom) / geometry.pitch))
        var from = cursorIndex
        // (The one that was marked has left the list, and the one after it moved into its place: the arrows go on beside it.)
        if from == nil, let gone = follower, visible.contains(min(gone, catalog.count - 1)) {
            from = min(max(0, move == .right || move == .down ? gone - 1 : gone), catalog.count - 1)
            if gone == 0, move == .right || move == .down { follower = nil; select(0); reveal(0); return }
        }
        guard let to = selection.target(move, from: from, count: catalog.count, columns: geometry.columns, page: page, firstVisible: visible.lowerBound) else { return }
        select(to, shift: shift)
        reveal(to)
    }

    private func type(_ letters: String, at time: Double) {
        guard catalog.sort == .title else { return }
        let word = typing.add(letters, at: time)
        guard let to = PlexTypeAhead.index(of: word, count: catalog.count, sortTitle: { [catalog] in catalog.title(at: $0)?.sortTitle }) else { return }
        select(to)
        reveal(to)
    }

    private func reveal(_ index: Int) {
        let top = covered.top
        if let y = geometry.offset(revealing: index, from: offset + top, viewport: viewport - top - covered.bottom) { scroll(to: y - top) }
    }

    // MARK: Sizes

    /// Command-plus and Command-minus: the middle of what is seen stays.
    private func step(_ new: PlexWallSize) {
        guard new != size else { return }
        relayout(size: new, holding: CGPoint(x: bounds.midX, y: offset + (covered.top + viewport) / 2))
    }

    /// A pinch goes through the sizes; the poster under the fingers stays there.
    override func magnify(with event: NSEvent) {
        if event.phase == .began { pinched = 0 }
        pinch(by: event.magnification, at: convert(event.locationInWindow, from: nil))
    }

    func pinch(by amount: Double, at point: CGPoint) {
        pinched += amount
        guard abs(pinched) >= 0.25 else { return }
        let new = pinched > 0 ? size.bigger : size.smaller
        pinched = 0
        if new != size { relayout(size: new, holding: point) }
    }

    // MARK: The scroll bar's label

    private var label: PlexWallLabel?

    private func place(label scroller: PlexWallScroller) {
        guard scroller.isDragged, let scroll = enclosingScrollView, let title = catalog.title(at: visible.lowerBound), let style else {
            label?.removeFromSuperview()
            label = nil
            return
        }
        let view = label ?? PlexWallLabel(frame: .zero)
        label = view
        if view.superview !== scroll { scroll.addSubview(view) }
        view.show(PlexWallWords.label(title, sort: catalog.sort), color: style.primary)
        let knob = scroller.rect(for: .knob)
        let middle = scroll.convert(NSPoint(x: knob.midX, y: knob.midY), from: scroller)
        view.frame = CGRect(x: scroll.bounds.maxX - 180, y: middle.y - 14, width: 150, height: 28)
    }

    // MARK: Command-1

    /// The key and the menu's Show Statistics do the same: they switch the window's own state, and the wall follows that. (A window without one: the wall alone.)
    private func toggleStatistics() {
        guard let own = window as? any ShowsOwnStatistics else { if meter == nil { openStatistics() } else { closeStatistics() }; return }
        own.showsStatistics.toggle()
        followStatistics()
    }

    /// Asked after every event the window's app has handled (`NSWindow.didUpdateNotification`), so whoever switched it: the menu, a key in another part of the window, another wall before this one.
    private func followStatistics() {
        guard let own = window as? any ShowsOwnStatistics, own.showsStatistics != (meter != nil) else { return }
        if own.showsStatistics { openStatistics() } else { closeStatistics() }
    }

    private func openStatistics() {
        guard let over = enclosingScrollView?.superview else { return }
        let meter = PlexFrameMeter()
        self.meter = meter
        let host = NSHostingView(rootView: PlexPanelHost(rows: statistics(), hdr: environment.hdrInterface))   // HDR-exempt: gets the wall's brightness handed in
        panel = host
        place(host)
        over.addSubview(host)
        var frames = 0
        meter.onFrame = { [weak self] in
            frames += 1
            if frames % 30 == 0, let self { self.panel?.rootView = PlexPanelHost(rows: self.statistics(), hdr: self.environment.hdrInterface) }
        }
        meter.start(on: self)
    }

    private func place(_ panel: NSHostingView<PlexPanelHost>) {
        guard let scroll = enclosingScrollView, let over = scroll.superview else { return }
        let height = panel.fittingSize.height, top = covered.top + 16
        panel.frame = CGRect(x: scroll.frame.minX + 16, y: over.isFlipped ? scroll.frame.minY + top : scroll.frame.maxY - height - top, width: 420, height: height)
    }

    private func closeStatistics() {
        meter?.stop()
        meter = nil
        panel?.removeFromSuperview()
        panel = nil
    }

    func statistics() -> [(String, String)] {
        let reading = meter?.reading
        let drawing = reading.map { $0.frames.isEmpty ? "measuring" : String(format: "%.0f Hz · %d repeated · longest %.1f ms", $0.hertz, $0.repeated, $0.longest * 1000) } ?? "measuring"
        let seen = visible.count
        return [("TITLES", "\(catalog.count)"), ("PICTURES", "\(seen) in view · \(missingPictures) on the way"),
                ("MEMORY", String(format: "%.0f MB the whole app", LibraryDebug.footprintMegabytes())), ("DRAWING", drawing)]
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard let window else { closeStatistics(); dropLoads(); return }
        for (name, work) in [(NSWindow.didBecomeKeyNotification, { $0.front() }), (NSWindow.didResignKeyNotification, { $0.front() }),
                             (NSWindow.didUpdateNotification, { $0.followStatistics() })] as [(Notification.Name, @MainActor (PlexWallGrid) -> Void)] {
            windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in MainActor.assumeIsolated { if let self { work(self) } } })
        }
        followStatistics()
        // (A wall made anew has its titles and its width before it is in the window.)
        comeBack()
        scheduleSettle()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let scale = window?.backingScaleFactor else { return }
        quietly { for cell in Array(cells.values) + spare { cell.scale(scale) } }
        // (Another display can want another size of picture.)
        refill()
        scheduleSettle()
    }

    private func front() {
        marks()
        if window?.isKeyWindow != true { hover(at: nil) }
    }
}

/// The scroll bar says when it is being dragged.
final class PlexWallScroller: NSScroller {
    private(set) var isDragged = false

    override class var isCompatibleWithOverlayScrollers: Bool { self == PlexWallScroller.self }

    override func mouseDown(with event: NSEvent) {
        isDragged = true
        // (Returns when the mouse is let go.)
        super.mouseDown(with: event)
        isDragged = false
        if let clip = (superview as? NSScrollView)?.contentView { NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clip) }
    }
}

/// Beside the scroll bar while it is dragged: "H", "1974", "March 2024".
final class PlexWallLabel: NSView {
    let text = CATextLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = CGColor(gray: 0, alpha: 0.75)
        layer?.cornerRadius = 8
        text.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        text.fontSize = 13
        text.alignmentMode = .center
        layer?.addSublayer(text)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ string: String, color: CGColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        text.contentsScale = window?.backingScaleFactor ?? 2
        text.contentsFormat = .RGBA16Float
        text.preferredDynamicRange = .high
        text.foregroundColor = color
        text.string = string
        text.frame = CGRect(x: 0, y: 5, width: 150, height: 18)
        CATransaction.commit()
    }
}

/// The scroll view of the wall. A page that opens over it takes the space beneath the toolbar from it (AppKit gives that to the one in front), and the wall would jump up by as much:
/// seen for a moment while a film opens, and kept as its place when another page follows. Beneath a page it stays as it is.
final class PlexWallScroll: NSScrollView {
    override var contentInsets: NSEdgeInsets {
        get { super.contentInsets }
        set { if super.contentInsets.top == 0 || (window as? PlexWindow)?.isOnWall != false { super.contentInsets = newValue } }
    }
}

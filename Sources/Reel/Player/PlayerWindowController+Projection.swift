import AppKit

/// Looking around a 360 or 180 degree video with the pointer, the trackpad and the arrow keys. Events that were used are consumed; the rest go on.
@MainActor
extension PlayerWindowController {
    /// True when the event was used. Nothing happens unless the video is projected and the pointer or keys are not busy with something else.
    func handleProjectionEvent(_ event: NSEvent) -> Bool {
        let projection = model.projection
        guard projection.looksAround, model.hasMedia, let window, window.isKeyWindow || !projection.eventsNeedKeyWindow, !model.isPresentingSheet else {
            if event.type == .leftMouseUp { projection.pointerLast = nil }
            return false
        }
        switch event.type {
        case .leftMouseDown:
            projection.pointerLast = nil
            guard pointerIsOnPicture(event), !model.gestureBlocked, !model.isScrubbing else { return false }
            projection.pointerLast = event.locationInWindow
            return false
        case .leftMouseDragged:
            guard let last = projection.pointerLast, let view = window.contentView else { return false }
            let here = event.locationInWindow
            projection.drag(dx: Double(here.x - last.x), dy: Double(here.y - last.y), viewHeight: Double(view.bounds.height))
            projection.pointerLast = here
            return false
        case .leftMouseUp:
            guard projection.pointerLast != nil else { return false }
            projection.pointerLast = nil
            projection.endDrag()
            return false
        case .scrollWheel:
            // Up and down zoom; sideways scrolling stays what it was (seek).
            guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), !model.gestureBlocked else { return false }
            projection.scroll(deltaY: Double(event.scrollingDeltaY), precise: event.hasPreciseScrollingDeltas)
            model.noteActivity()
            return true
        case .magnify:
            guard !model.gestureBlocked else { return false }
            projection.magnify(Double(event.magnification))
            model.noteActivity()
            return true
        case .keyDown:
            guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty, !model.controlOwnsArrows,
                  !model.transcript.searchHasFocus, !model.transcript.listHasFocus, !model.listPanel.listHasFocus, (window.firstResponder as? NSTextView)?.isEditable != true else { return false }
            let arrow: ProjectionController.Arrow
            switch event.keyCode {
            case 123: arrow = .left
            case 124: arrow = .right
            case 125: arrow = .down
            case 126: arrow = .up
            default: return false
            }
            projection.key(arrow)
            model.noteActivity()
            return true
        default:
            return false
        }
    }

    /// Below the title bar, and not over the control bar (the model knows when the pointer is on the bar or a panel).
    private func pointerIsOnPicture(_ event: NSEvent) -> Bool {
        guard let window else { return false }
        return window.contentLayoutRect.contains(event.locationInWindow)
    }
}

import SwiftUI

/// A DVD menu over the picture: the button the disc has selected is outlined and tinted in the colors the disc's own tables give
/// (selected, and a moment of "pressed" color when one is activated). Every button is an accessibility element. Only the buttons take
/// the mouse, so the rest of the picture keeps its usual clicks. The rectangles are in the disc's 720-wide picture and scale with it.
struct DiscMenuOverlay: View {
    let state: DVDMenuState
    /// The whole picture on screen (a zoomed picture extends past the window, and the rectangles follow it).
    let pictureRect: CGRect
    /// The turn, mirror and crop the owner set (Video menu): the rectangles follow the picture as it is shown. `naturalSize` is the picture the crop
    /// was worked out against. A button outside the crop is not drawn.
    var geometry = VideoGeometry()
    var naturalSize = CGSize.zero
    let select: (Int) -> Void
    let activate: (Int) -> Void

    static let pictureWidth = 720.0

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(state.buttons.filter { Self.frame(of: $0, pictureHeight: Double(state.pictureHeight), in: pictureRect, geometry: geometry, natural: naturalSize) != nil }, id: \.number) { button in
                let frame = Self.frame(of: button, pictureHeight: Double(state.pictureHeight), in: pictureRect, geometry: geometry, natural: naturalSize) ?? .zero
                let isSelected = state.selected == button.number
                let color = state.activated && isSelected ? state.actionColor : state.selectColor
                ButtonShape(isSelected: isSelected, color: color)
                    .frame(width: frame.width, height: frame.height)
                    .contentShape(Rectangle())
                    .onHover { inside in if inside { select(button.number) } }
                    .onTapGesture { activate(button.number) }
                    .offset(x: frame.minX, y: frame.minY)
                    .accessibilityElement()
                    .accessibilityLabel(Self.label(for: button.number, of: state.buttons.count))
                    .accessibilityValue(isSelected ? "Selected" : "")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { activate(button.number) }
            }
        }
        .frame(width: pictureRect.maxX, height: pictureRect.maxY, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Disc menu")
    }

    /// "Button 2" (the disc's buttons are pictures; the number is all the player knows of them).
    static func label(for number: Int, of count: Int) -> String { "Button \(number)" }

    /// A button's rectangle on screen. The picture is scaled as a whole: 720 pixels wide, `pictureHeight` tall.
    static func frame(of button: DVDButtonRect, pictureHeight: Double, in picture: CGRect) -> CGRect {
        let sx = picture.width / pictureWidth, sy = picture.height / max(1, pictureHeight)
        return CGRect(x: picture.minX + Double(button.x0) * sx, y: picture.minY + Double(button.y0) * sy,
                      width: Double(button.x1 - button.x0) * sx, height: Double(button.y1 - button.y0) * sy)
    }

    /// A button's rectangle when the picture is turned, mirrored or cropped: the rectangle is moved through the same crop, mirror and turns as the
    /// picture, and `picture` is the picture as shown (what the crop leaves, turned). Nil when the crop leaves none of the button.
    static func frame(of button: DVDButtonRect, pictureHeight: Double, in picture: CGRect, geometry: VideoGeometry, natural: CGSize) -> CGRect? {
        guard !geometry.isDefault else { return frame(of: button, pictureHeight: pictureHeight, in: picture) }
        let whole = CGRect(x: Double(button.x0) / pictureWidth, y: Double(button.y0) / max(1, pictureHeight),
                           width: Double(button.x1 - button.x0) / pictureWidth, height: Double(button.y1 - button.y0) / max(1, pictureHeight))
        guard let shown = geometry.shownRect(of: whole, natural: natural) else { return nil }
        return CGRect(x: picture.minX + shown.minX * picture.width, y: picture.minY + shown.minY * picture.height,
                      width: shown.width * picture.width, height: shown.height * picture.height)
    }

    /// Where a point of the window falls in the disc's picture pixels (nil outside the picture).
    static func pixel(at point: CGPoint, pictureHeight: Double, in picture: CGRect) -> (x: Int, y: Int)? {
        guard picture.contains(point), picture.width > 0, picture.height > 0 else { return nil }
        return (Int((point.x - picture.minX) / picture.width * pictureWidth), Int((point.y - picture.minY) / picture.height * pictureHeight))
    }

    /// The selection mark: the disc's color at its own transparency, with a frame so a transparent palette entry is still seen.
    private struct ButtonShape: View {
        let isSelected: Bool
        let color: DVDButtonColor

        var body: some View {
            let tint = Color(.sRGB, red: color.red, green: color.green, blue: color.blue)
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(isSelected ? .hdr(tint.opacity(max(0.15, min(0.6, color.alpha * 0.5)))) : .hdr(Color.clear))
                .overlay {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(isSelected ? .hdr(tint) : .hdr(Color.clear), lineWidth: 3)
                }
        }
    }
}

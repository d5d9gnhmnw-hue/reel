import Foundation

/// How a video's frames are laid out on the sphere (or not). `flat` is an ordinary picture: with a mono layout it never reaches the projection
/// renderer at all.
enum ProjectionKind: String, Codable, CaseIterable, Sendable {
    case flat, equirect360, equirect180, cubemap, fisheye180
    /// A 360 picture shown as a tiny planet: the sphere seen from far above its pole (a stereographic view; the picture itself is equirectangular).
    case littlePlanet

    /// Menu words (Video ▸ Projection).
    var title: String {
        switch self {
        case .flat: "Flat"
        case .equirect360: "360°"
        case .equirect180: "180°"
        case .cubemap: "Cubemap"
        case .fisheye180: "Fisheye 180°"
        case .littlePlanet: "Little Planet"
        }
    }

    /// Looking around inside the picture makes sense (everything but a flat picture).
    var looksAround: Bool { self != .flat }

    /// Shader code (ProjectionShaders).
    var shaderCode: UInt32 {
        switch self {
        case .flat: 0
        case .equirect360: 1
        case .equirect180: 2
        case .cubemap: 3
        case .fisheye180: 4
        case .littlePlanet: 5
        }
    }

    /// The width of the sky a frame covers, in degrees (statistics and the compass).
    var coverageDegrees: Double? {
        switch self {
        case .flat: nil
        case .equirect360, .cubemap, .littlePlanet: 360
        case .equirect180, .fisheye180: 180
        }
    }
}

/// How the two eyes of a stereoscopic video share the frame.
enum StereoLayout: String, Codable, CaseIterable, Sendable {
    case mono, sideBySide, topBottom
    /// Two separate views of one frame (MV-HEVC, Apple spatial video): each eye is its own decoded picture, not half of one.
    case multiView

    var title: String {
        switch self {
        case .mono: "Not 3D"
        case .sideBySide: "Side-by-Side"
        case .topBottom: "Top and Bottom"
        case .multiView: "Two Views (Spatial Video)"
        }
    }

    var shaderCode: UInt32 {
        switch self {
        case .mono: 0
        case .sideBySide: 1
        case .topBottom: 2
        case .multiView: 3
        }
    }
}

/// What the screen shows of a stereoscopic video.
enum StereoView: String, Codable, CaseIterable, Sendable {
    case leftEye, rightEye, anaglyphRedCyan, anaglyphGreenMagenta, sideBySide, topBottom

    var title: String {
        switch self {
        case .leftEye: "Left Eye"
        case .rightEye: "Right Eye"
        case .anaglyphRedCyan: "Red/Cyan Glasses"
        case .anaglyphGreenMagenta: "Green/Magenta Glasses"
        case .sideBySide: "Side-by-Side"
        case .topBottom: "Top and Bottom"
        }
    }

    var shaderCode: UInt32 {
        switch self {
        case .leftEye: 0
        case .rightEye: 1
        case .anaglyphRedCyan: 2
        case .anaglyphGreenMagenta: 3
        case .sideBySide: 4
        case .topBottom: 5
        }
    }
}

/// Everything that decides how a video is drawn through the projection renderer.
struct ProjectionSetup: Codable, Equatable, Sendable {
    var kind: ProjectionKind = .flat
    var layout: StereoLayout = .mono
    var view: StereoView = .leftEye
    /// The right eye comes first in the frame (Matroska "right eye first" modes, QuickTime reversed views).
    var swapEyes = false

    static let flat = ProjectionSetup()

    /// The picture goes through the projection renderer: anything but a plain 2D flat picture.
    var rendersThroughProjection: Bool {
        if kind != .flat { return true }
        switch layout {
        case .mono: return false
        // The left view of a spatial video is the file's ordinary picture: the system player shows it with no help.
        case .multiView: return view != .leftEye || swapEyes
        case .sideBySide, .topBottom: return true
        }
    }
    /// The picture needs both decoded views (anything but the plain left view of a spatial video).
    var needsSecondView: Bool { layout == .multiView && rendersThroughProjection }
    /// Dragging, pinching and the arrow keys look around.
    var looksAround: Bool { kind.looksAround }

    /// The frame is wider than tall by this much for half-resolution layouts: a half-width side-by-side eye was squeezed to half its width.
    /// 3D eyes of a flat picture are shown at the proportions the frame was made for (`eyeAspect`).
    func eyeAspect(frameWidth: Double, frameHeight: Double) -> Double {
        guard frameWidth > 0, frameHeight > 0 else { return 1 }
        switch layout {
        case .mono, .multiView: return frameWidth / frameHeight
        case .sideBySide:
            // 1920×1080 holding two squeezed 960×1080 eyes is a half-width picture of 16:9; 3840×1080 holds two full 16:9 eyes.
            let full = (frameWidth / 2) / frameHeight
            return full >= 1.2 ? full : frameWidth / frameHeight
        case .topBottom:
            // 1920×1080 holding two squashed 1920×540 eyes is a half-height picture of 16:9; 1920×2160 holds two full 16:9 eyes.
            let full = frameWidth / (frameHeight / 2)
            return full <= 2.4 ? full : frameWidth / frameHeight
        }
    }

    /// Whether the layout is a half-resolution one (each eye squeezed) for the statistics line.
    func isHalfResolution(frameWidth: Double, frameHeight: Double) -> Bool {
        switch layout {
        case .mono, .multiView: return false
        case .sideBySide: return (frameWidth / 2) / max(frameHeight, 1) < 1.2
        case .topBottom: return frameWidth / max(frameHeight / 2, 1) > 2.4
        }
    }

    /// The window shape a flat 3D video wants (the eye's own proportions); nil when nothing changes the shape.
    func displaySize(frameWidth: Double, frameHeight: Double) -> CGSize? {
        guard kind == .flat, layout != .mono, frameWidth > 0, frameHeight > 0 else { return nil }
        if view == .sideBySide {
            // Both eyes shown next to each other: twice the eye's width.
            let aspect = eyeAspect(frameWidth: frameWidth, frameHeight: frameHeight)
            return CGSize(width: (frameHeight * aspect * 2).rounded(), height: frameHeight.rounded())
        }
        let aspect = eyeAspect(frameWidth: frameWidth, frameHeight: frameHeight)
        if view == .topBottom {
            // Both eyes stacked: twice the eye's height.
            return CGSize(width: (frameHeight * aspect).rounded(), height: (frameHeight * 2).rounded())
        }
        return CGSize(width: (frameHeight * aspect).rounded(), height: frameHeight.rounded())
    }
}

/// Where the viewer looks and how wide. Angles in radians; yaw 0 is the middle of the frame, positive to the right; pitch positive looks up.
struct ProjectionLook: Equatable, Sendable {
    static let defaultFOV = 75.0 * .pi / 180
    static let minFOV = 20.0 * .pi / 180
    static let maxFOV = 110.0 * .pi / 180
    static let maxPitch = 89.0 * .pi / 180

    var yaw = 0.0
    var pitch = 0.0
    /// Vertical field of view.
    var fov = ProjectionLook.defaultFOV

    static let home = ProjectionLook()

    var isHome: Bool { self == .home }

    /// Turns the view; yaw wraps around, pitch stops at the poles.
    mutating func turn(yaw dy: Double, pitch dp: Double) {
        yaw += dy
        while yaw > .pi { yaw -= 2 * .pi }
        while yaw < -.pi { yaw += 2 * .pi }
        pitch = min(max(pitch + dp, -Self.maxPitch), Self.maxPitch)
    }

    /// Multiplies the field of view (a factor below 1 zooms in).
    mutating func zoom(by factor: Double) {
        guard factor.isFinite, factor > 0 else { return }
        fov = min(max(fov * factor, Self.minFOV), Self.maxFOV)
    }

    var yawDegrees: Double { yaw * 180 / .pi }
    var pitchDegrees: Double { pitch * 180 / .pi }
    var fovDegrees: Double { fov * 180 / .pi }

    /// Radians the view turns per pixel of a drag: the picture follows the pointer.
    func radiansPerPixel(viewHeight: Double) -> Double { viewHeight > 0 ? fov / viewHeight : 0 }

    /// "yaw 30° · pitch −10° · 75° field of view" for the statistics panel.
    var summary: String {
        String(format: "yaw %.0f° · pitch %.0f° · %.0f° view", yawDegrees, pitchDegrees, fovDegrees).replacingOccurrences(of: "-", with: "−")
    }

    /// Row-major rotation that takes a camera ray to a direction on the sphere (yaw about the vertical, after pitch about the sideways axis).
    var rotation: [Float] {
        let cy = cos(yaw), sy = sin(yaw), cp = cos(pitch), sp = sin(pitch)
        // d = Ry * Rp * c;  Rp: (x, y cp + z sp, -y sp + z cp);  Ry: (x cy + z sy, y, -x sy + z cy)
        return [
            Float(cy), Float(-sy * sp), Float(sy * cp),
            0, Float(cp), Float(sp),
            Float(-sy), Float(-cy * sp), Float(cy * cp),
        ]
    }

    /// The same mapping on the CPU: the direction a camera ray `(x, y)` (each -1…1, y up, scaled by the aspect ratio) looks at. Used by tests to
    /// know which marker a pixel should show.
    func direction(x: Double, y: Double, aspect: Double) -> (x: Double, y: Double, z: Double) {
        let t = tan(fov / 2)
        let cx = x * aspect * t, cy = y * t, cz = 1.0
        let m = rotation.map(Double.init)
        let dx = m[0] * cx + m[1] * cy + m[2] * cz
        let dy = m[3] * cx + m[4] * cy + m[5] * cz
        let dz = m[6] * cx + m[7] * cy + m[8] * cz
        let n = (dx * dx + dy * dy + dz * dz).squareRoot()
        return (dx / n, dy / n, dz / n)
    }
}

/// What the file itself said about its projection, and where the answer came from.
struct ProjectionDetection: Equatable, Sendable {
    var setup = ProjectionSetup.flat
    /// "Spherical Video V2 (sv3d)", "Matroska projection", "file name" … nil when nothing said anything.
    var source: String?
    /// The container's own initial heading (degrees), applied once when the file opens.
    var initialYawDegrees = 0.0
    var initialPitchDegrees = 0.0

    static let none = ProjectionDetection()
    var found: Bool { source != nil }
}

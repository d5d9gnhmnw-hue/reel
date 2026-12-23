import AVFoundation
import AppKit
import SwiftUI

/// Hosts the engine's CALayer (AVPlayerLayer or AVSampleBufferDisplayLayer).
struct VideoSurface: NSViewRepresentable {
    let layer: CALayer?
    /// Fit, Fill, zoom and aspect override (View menu); the default leaves the layer exactly as the engine made it.
    var framing = Framing()
    /// The size Fit, Fill and zoom work with: the picture after crop and turn.
    var naturalSize = CGSize.zero
    /// Rotate, flips and crop (Video menu): the default leaves the layer a direct sublayer exactly as before.
    var geometry = VideoGeometry()
    /// The picture's own size, before crop and turn.
    var sourceSize = CGSize.zero
    /// 360 / 3D: while it is active a Metal layer is drawn over the engine's layer (Engine/Projection).
    var projection: ProjectionController? = nil
    /// Changes whenever the projection setup does, so the surface rebuilds.
    var projectionRevision = 0

    func makeNSView(context: Context) -> LayerHostView { LayerHostView() }

    func updateNSView(_ view: LayerHostView, context: Context) {
        view.hostedLayer = layer
        view.setGeometry(geometry, sourceSize: sourceSize)
        view.setFraming(framing, naturalSize: naturalSize)
        view.setProjection(projection)
    }
}

final class LayerHostView: NSView {
    var hostedLayer: CALayer? {
        didSet {
            // The pool may have taken the layer off this view to give it to the next file, which is then this same
            // layer again: put it back whenever it is not on this view's layer, even if the value did not change.
            if hostedLayer === oldValue, hostedLayer == nil || hostedLayer.map(owns) == true { return }
            // The layer is reused across files and windows: only take it off this view's own layer.
            if hostedLayer !== oldValue, let oldValue, owns(oldValue) { oldValue.removeFromSuperlayer() }
            if let hostedLayer {
                place(hostedLayer)
                (geometry.isDefault ? layer : clip)?.addSublayer(hostedLayer)
                // A projected picture is drawn by the overlay; the engine's own layer stays behind it, hidden, and keeps running.
                hostedLayer.isHidden = projectionView != nil
            }
        }
    }

    private(set) var framing = Framing()
    private var naturalSize = CGSize.zero
    private(set) var geometry = VideoGeometry()
    private var sourceSize = CGSize.zero
    /// Holds the video layer while rotate, flip or crop is on: it is the picture's rectangle on screen and cuts what a crop removes. Not part of
    /// the view's layer tree otherwise, so the default look is exactly the engines' own.
    private let clip: CALayer = {
        let l = CALayer()
        l.masksToBounds = true
        l.isOpaque = false
        return l
    }()
    private var projectionView: ProjectionLayerView?
    private weak var projectionController: ProjectionController?

    private func owns(_ hosted: CALayer) -> Bool { hosted.superlayer === layer || hosted.superlayer === clip }

    func setGeometry(_ geometry: VideoGeometry, sourceSize: CGSize) {
        guard geometry != self.geometry || sourceSize != self.sourceSize else { return }
        self.geometry = geometry
        self.sourceSize = sourceSize
        needsLayout = true
    }

    /// Puts the projection layer over the picture while the controller says a projected or 3D video is playing, and takes it away again.
    func setProjection(_ controller: ProjectionController?) {
        if let controller, controller.isActive {
            if projectionView == nil || projectionController !== controller {
                projectionView?.detach(); projectionView?.removeFromSuperview()
                let v = ProjectionLayerView(frame: bounds)
                addSubview(v)
                projectionView = v
                projectionController = controller
                v.attach(to: controller)
            }
            hostedLayer?.isHidden = true
            needsLayout = true
        } else if let v = projectionView {
            v.detach()
            v.removeFromSuperview()
            projectionView = nil
            projectionController = nil
            hostedLayer?.isHidden = false
        }
    }

    func setFraming(_ framing: Framing, naturalSize: CGSize) {
        guard framing != self.framing || naturalSize != self.naturalSize else { return }
        self.framing = framing
        self.naturalSize = naturalSize
        needsLayout = true
    }

    /// Where the hosted layer goes inside the view, and the gravity that goes with it. The default is the whole view with
    /// aspect-fit, exactly what the engines are built for. Anything else gives the layer the picture's own rectangle (which
    /// may extend past the view; the window clips it) and stretches the video over it, so one rule covers Fill, zoom and an
    /// aspect override on both engines. Only the frame and the gravity change: the layer, its dynamic-range request and its
    /// content are never touched, so HDR stays HDR.
    static func placement(framing: Framing, naturalSize: CGSize, in bounds: CGRect) -> (frame: CGRect, gravity: AVLayerVideoGravity) {
        guard !framing.isDefault, let picture = framing.pictureRect(natural: naturalSize, in: bounds.size) else { return (bounds, .resizeAspect) }
        return (picture.offsetBy(dx: bounds.minX, dy: bounds.minY), .resize)
    }

    /// Where the layer goes with rotate, flip or crop on: `clip` takes the picture's rectangle, and the video layer inside it is made as large as
    /// the whole uncropped picture would be, turned, and centered so exactly the kept part shows (VideoGeometry.layerPlacement).
    private func placeWithGeometry(_ hosted: CALayer, picture: CGRect) {
        if clip.superlayer !== layer { layer?.addSublayer(clip) }
        if hosted.superlayer !== clip { hosted.removeFromSuperlayer(); clip.addSublayer(hosted) }
        if clip.frame != picture { clip.frame = picture }
        let place = geometry.layerPlacement(natural: sourceSize, target: picture.size)
        hosted.transform = CATransform3DIdentity
        hosted.bounds = CGRect(origin: .zero, size: place.size)
        // The math is in a plane with y down; the layer's y goes up.
        hosted.position = CGPoint(x: place.center.x, y: picture.height - place.center.y)
        let m = place.matrix
        hosted.setAffineTransform(CGAffineTransform(a: m.a, b: -m.c, c: -m.b, d: m.d, tx: 0, ty: 0))
    }

    private func place(_ hosted: CALayer) {
        let placement = Self.placement(framing: framing, naturalSize: naturalSize, in: bounds)
        if !geometry.isDefault, sourceSize.width > 0, sourceSize.height > 0 {
            // The picture's rectangle: the fitted (or filled, or zoomed) shape of the cropped, turned picture, even with the default framing.
            let picture = (framing.pictureRect(natural: naturalSize, in: bounds.size)?.offsetBy(dx: bounds.minX, dy: bounds.minY)) ?? bounds
            placeWithGeometry(hosted, picture: picture)
            let overflows = !bounds.insetBy(dx: -0.5, dy: -0.5).contains(picture)
            if layer?.masksToBounds != overflows { layer?.masksToBounds = overflows }
            if let l = hosted as? AVPlayerLayer, l.videoGravity != .resize { l.videoGravity = .resize }
            else if let l = hosted as? AVSampleBufferDisplayLayer, l.videoGravity != .resize { l.videoGravity = .resize }
            return
        }
        // Back to the plain arrangement: the layer is a direct sublayer again with no turn.
        if hosted.superlayer === clip {
            hosted.removeFromSuperlayer()
            hosted.setAffineTransform(.identity)
            layer?.addSublayer(hosted)
        }
        if clip.superlayer != nil { clip.removeFromSuperlayer() }
        if !hosted.affineTransform().isIdentity { hosted.setAffineTransform(.identity) }
        if hosted.frame != placement.frame { hosted.frame = placement.frame }
        // A picture larger than the view (Fill, zoom) is cut at the view's edge, so it never spills over the title bar. Only then:
        // the default look has nothing to clip and stays exactly as the engines draw it.
        let overflows = !bounds.insetBy(dx: -0.5, dy: -0.5).contains(placement.frame)
        if layer?.masksToBounds != overflows { layer?.masksToBounds = overflows }
        if let l = hosted as? AVPlayerLayer, l.videoGravity != placement.gravity { l.videoGravity = placement.gravity }
        else if let l = hosted as? AVSampleBufferDisplayLayer, l.videoGravity != placement.gravity { l.videoGravity = placement.gravity }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = CGColor(gray: 0, alpha: 1)
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Another window may have taken the layer since this view hosted it.
        if let hostedLayer, owns(hostedLayer) { place(hostedLayer) }
        if let projectionView {
            // Looking around fills the window; a flat 3D picture sits where the flat picture would (eye-shaped, see PlayerModel.projectionSetupChanged).
            let fills = projectionController?.looksAround == true
            projectionView.frame = fills ? bounds : Self.placement(framing: framing, naturalSize: naturalSize, in: bounds).frame
        }
        CATransaction.commit()
    }

    override var acceptsFirstResponder: Bool { true }
}

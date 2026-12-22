import AppKit
import DotCore
import QuartzCore

/// The island's shape, size, shadow and surface as app-owned layers.
///
/// The view fills the panel and is flipped, so every layer inside it is placed
/// in the coordinates the emergence is computed in: x from the panel's left and
/// y down from its top. It draws the Black material only; Glass, previews and
/// renders keep the SwiftUI surface.
///
/// The model values of every layer are where the motion ends. Motion is played
/// by keyframe animations baked in ``HUDMotionScore``, so the render server
/// moves the card while the main thread is busy.
@MainActor
final class HUDShellView: NSView {
    // MARK: - The Black material

    private static func grey(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }

    /// The two stops of ``HUDSurface``'s black fill, top and bottom.
    private static let fill: [(CGFloat, CGFloat, CGFloat)] = [(0.06, 0.06, 0.07), (0.02, 0.02, 0.025)]
    /// The white ``HUDSurface`` strokes its rim with over that fill.
    private static let rim: [CGFloat] = [0.09, 0.02]
    /// The width of the rim.
    private static let rimWidth: CGFloat = 1
    /// ``HUDView/shadow(for:showsShadow:mix:)`` for the Black card. The
    /// two frameworks measure the radius of a shadow the same way.
    private static let shadowAlpha: Double = 0.55
    private static let shadowRadius: CGFloat = 22
    private static let shadowOffset = CGSize(width: 0, height: 10)

    // MARK: - Layers

    /// Holds every layer of the card, so the reduced-motion fade is one opacity.
    private let card = CALayer()
    private let shadowLayer = CALayer()
    /// The black the shape pours out of the notch as: its box and its bridge.
    private let pourBox = CALayer()
    private let neck = CAShapeLayer()
    /// The card's own surface. The rim is the edge of an opaque box the fill is
    /// laid over, so no mask is needed to draw it.
    private let skin = CALayer()
    private let edge = CAGradientLayer()
    private let inner = CAGradientLayer()
    /// The clip of the content while the card moves: the card's box, and the
    /// strip above it that the action tooltips draw in.
    private let contentMask = CALayer()
    private let maskBox = CALayer()
    private let maskStrip = CALayer()

    private var layers: [CALayer] {
        [card, shadowLayer, pourBox, neck, skin, edge, inner, contentMask, maskBox, maskStrip]
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        buildLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("HUDShellView is built in code")
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        Self.quietly {
            for layer in layers { layer.contentsScale = scale }
        }
    }

    private func buildLayers() {
        Self.quietly {
            shadowLayer.shadowColor = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            shadowLayer.shadowOpacity = 0
            shadowLayer.shadowRadius = Self.shadowRadius
            shadowLayer.shadowOffset = Self.shadowOffset

            pourBox.backgroundColor = Self.grey(0, 0, 0)
            pourBox.cornerCurve = .continuous
            neck.fillColor = Self.grey(0, 0, 0)

            for gradient in [edge, inner] {
                gradient.startPoint = CGPoint(x: 0.5, y: 0)
                gradient.endPoint = CGPoint(x: 0.5, y: 1)
                gradient.cornerCurve = .continuous
            }
            inner.colors = Self.fill.map { Self.grey($0.0, $0.1, $0.2) }
            edge.colors = zip(Self.fill, Self.rim).map { fill, white in
                Self.grey(
                    fill.0 + (1 - fill.0) * white,
                    fill.1 + (1 - fill.1) * white,
                    fill.2 + (1 - fill.2) * white
                )
            }
            skin.addSublayer(edge)
            skin.addSublayer(inner)

            for layer in [maskBox, maskStrip] {
                layer.backgroundColor = Self.grey(1, 1, 1)
                contentMask.addSublayer(layer)
            }
            maskBox.cornerCurve = .continuous

            for layer in [shadowLayer, pourBox, neck, skin] { card.addSublayer(layer) }
            layer?.addSublayer(card)
        }
    }

    /// Writes layers without the implicit animations of a standalone layer.
    private static func quietly(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    // MARK: - The shape

    /// Puts the card on one frame of its motion and stops what was playing.
    ///
    /// - Parameter sample: the frame to stand on.
    func place(_ sample: HUDMotionScore.Sample) {
        Self.quietly {
            for layer in layers { layer.removeAllAnimations() }
            let box = sample.shape.card
            let radius = sample.shape.cornerRadius
            let mix = sample.shape.mix

            card.frame = bounds
            card.opacity = Float(sample.shellOpacity)

            shadowLayer.frame = box
            shadowLayer.shadowPath = Self.boxPath(size: box.size, cornerRadius: radius)
            shadowLayer.shadowOpacity = Float(Self.shade(mix))

            pourBox.frame = box
            pourBox.cornerRadius = radius
            pourBox.opacity = Float(1 - mix)
            neck.frame = bounds
            neck.path = Self.bridgePath(sample.shape)
            neck.opacity = Float(1 - mix)

            skin.frame = box
            skin.opacity = Float(mix)
            edge.frame = CGRect(origin: .zero, size: box.size)
            edge.cornerRadius = radius
            inner.frame = CGRect(
                origin: CGPoint(x: Self.rimWidth, y: Self.rimWidth),
                size: Self.innerSize(box.size)
            )
            inner.cornerRadius = max(0, radius - Self.rimWidth)

            contentMask.frame = bounds
            maskBox.frame = box
            maskBox.cornerRadius = radius
            maskStrip.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, box.minY))
        }
    }

    /// Plays the shape, size, surface and shadow of a score.
    ///
    /// - Parameters:
    ///   - score: the baked motion.
    ///   - start: when it starts, on the media clock.
    func play(_ score: HUDMotionScore, from start: CFTimeInterval) {
        place(score.end)
        guard score.duration > 0 else { return }
        let samples = score.samples
        let shapes = samples.map(\.shape)
        Self.quietly {
            @MainActor func animate(_ keyPath: String, _ layers: [CALayer], _ values: [Any]) {
                for layer in layers { Self.add(keyPath, values, to: layer, score: score, start: start) }
            }
            if samples.contains(where: { $0.shellOpacity != score.end.shellOpacity }) {
                animate("opacity", [card], samples.map(\.shellOpacity))
            }
            guard shapes.contains(where: { $0 != score.end.shape }) else { return }

            animate(
                "bounds.size",
                [shadowLayer, pourBox, skin, edge, maskBox],
                shapes.map { NSValue(size: $0.card.size) }
            )
            animate("bounds.size", [inner], shapes.map { NSValue(size: Self.innerSize($0.card.size)) })
            animate(
                "position",
                [shadowLayer, pourBox, skin, maskBox],
                shapes.map { NSValue(point: CGPoint(x: $0.card.midX, y: $0.card.midY)) }
            )
            animate(
                "position",
                [edge, inner],
                shapes.map { NSValue(point: CGPoint(x: $0.card.width / 2, y: $0.card.height / 2)) }
            )
            animate("cornerRadius", [pourBox, edge, maskBox], shapes.map { Double($0.cornerRadius) })
            animate("cornerRadius", [inner], shapes.map { max(0, Double($0.cornerRadius - Self.rimWidth)) })
            animate("shadowPath", [shadowLayer], shapes.map {
                Self.boxPath(size: $0.card.size, cornerRadius: $0.cornerRadius)
            })
            animate("bounds.size", [maskStrip], shapes.map {
                NSValue(size: CGSize(width: bounds.width, height: max(0, $0.card.minY)))
            })
            animate("position", [maskStrip], shapes.map {
                NSValue(point: CGPoint(x: bounds.width / 2, y: max(0, $0.card.minY) / 2))
            })
            guard shapes.contains(where: { $0.mix != 1 }) else { return }
            animate("opacity", [pourBox, neck], shapes.map { 1 - $0.mix })
            animate("opacity", [skin], shapes.map(\.mix))
            animate("shadowOpacity", [shadowLayer], shapes.map { Self.shade($0.mix) })
            animate("path", [neck], shapes.map(Self.bridgePath))
        }
    }

    // MARK: - The content

    /// Clips the content to the moving card, or takes the clip away.
    ///
    /// - Parameters:
    ///   - clipped: whether the content is held inside the card's box.
    ///   - content: the layer of the view that holds the content.
    func clip(_ clipped: Bool, _ content: CALayer) {
        let mask = clipped ? contentMask : nil
        guard content.mask !== mask else { return }
        Self.quietly { content.mask = mask }
    }

    /// Puts the content on one frame of its fade.
    ///
    /// AppKit owns the geometry of a view's layer, so only the opacity, the
    /// mask and the `sublayerTransform` of the holder are ever written.
    ///
    /// - Parameters:
    ///   - sample: the frame to stand on.
    ///   - content: the layer of the view that holds the content.
    func place(_ sample: HUDMotionScore.Sample, content: CALayer) {
        Self.quietly {
            content.removeAnimation(forKey: "opacity")
            content.removeAnimation(forKey: "sublayerTransform")
            content.opacity = Float(sample.contentOpacity)
            content.sublayerTransform = Self.contentTransform(sample, in: content)
        }
    }

    /// Plays the fade and the travel of the content.
    ///
    /// - Parameters:
    ///   - score: the baked motion.
    ///   - start: when it starts, on the media clock.
    ///   - content: the layer of the view that holds the content.
    func play(_ score: HUDMotionScore, from start: CFTimeInterval, content: CALayer) {
        place(score.end, content: content)
        guard score.duration > 0 else { return }
        Self.quietly {
            Self.add("opacity", score.samples.map(\.contentOpacity), to: content, score: score, start: start)
            Self.add(
                "sublayerTransform",
                score.samples.map { NSValue(caTransform3D: Self.contentTransform($0, in: content)) },
                to: content,
                score: score,
                start: start
            )
        }
    }

    // MARK: - Building blocks

    /// The model value is where the motion ends, and the animation fills
    /// backwards: a frame drawn before `start` shows the first keyframe rather
    /// than the last.
    private static func add(
        _ keyPath: String,
        _ values: [Any],
        to layer: CALayer,
        score: HUDMotionScore,
        start: CFTimeInterval
    ) {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.keyTimes = score.keyTimes
        animation.calculationMode = .linear
        animation.duration = max(score.duration, 1e-6)
        animation.beginTime = layer.convertTime(start, from: nil)
        animation.fillMode = .backwards
        layer.add(animation, forKey: keyPath)
    }

    /// The scale about the card's centre and the downward travel of the content,
    /// taken about the layer's anchor point as `sublayerTransform` is.
    private static func contentTransform(_ sample: HUDMotionScore.Sample, in layer: CALayer) -> CATransform3D {
        guard sample.contentScale != 1 || sample.contentOffsetY != 0 else { return CATransform3DIdentity }
        let scale = CGFloat(sample.contentScale)
        let pivot = CGPoint(
            x: layer.bounds.minX + layer.anchorPoint.x * layer.bounds.width,
            y: layer.bounds.minY + layer.anchorPoint.y * layer.bounds.height
        )
        return CATransform3DConcat(
            CATransform3DMakeScale(scale, scale, 1),
            CATransform3DMakeTranslation(
                (sample.cardCentre.x - pivot.x) * (1 - scale),
                (sample.cardCentre.y - pivot.y) * (1 - scale) + CGFloat(sample.contentOffsetY),
                0
            )
        )
    }

    /// The opacity of the shadow. While the black gives way to the surface the
    /// two are laid over each other and let some light through, and the shadow
    /// they cast is as much lighter.
    private static func shade(_ mix: Double) -> Double {
        shadowAlpha * mix * (1 - mix * (1 - mix))
    }

    private static func innerSize(_ size: CGSize) -> CGSize {
        CGSize(width: max(0, size.width - 2 * rimWidth), height: max(0, size.height - 2 * rimWidth))
    }

    private static func boxPath(size: CGSize, cornerRadius: CGFloat) -> CGPath {
        let radius = max(0, min(cornerRadius, size.width / 2, size.height / 2))
        return CGPath(
            roundedRect: CGRect(origin: .zero, size: size),
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
    }

    /// The bridge from the notch to the card. It has the same elements whether
    /// there is a bridge or not, because Core Animation only interpolates paths
    /// that match element for element.
    static func bridgePath(_ shape: HUDEmergence.Shape) -> CGPath {
        let path = CGMutablePath()
        let point = CGPoint(x: shape.card.midX, y: shape.card.minY)
        path.move(to: shape.neck?.topRight ?? point)
        path.addQuadCurve(
            to: shape.neck?.bottomRight ?? point,
            control: shape.neck?.rightControl ?? point
        )
        path.addLine(to: shape.neck?.bottomLeft ?? point)
        path.addQuadCurve(
            to: shape.neck?.topLeft ?? point,
            control: shape.neck?.leftControl ?? point
        )
        path.closeSubpath()
        return path
    }
}

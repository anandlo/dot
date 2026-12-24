import AppKit
import SwiftUI

/// The two moving marks of the transcribing card.
enum HUDWorkingElement {
    case pulse
    case spinner

    /// The side of the square each mark takes in the card's row.
    var side: CGFloat {
        switch self {
        case .pulse: return 7
        case .spinner: return 15
        }
    }
}

/// The transcribing card's motion, as repeating layer animations.
///
/// The card goes up at the moment recording stops, when the main thread is
/// busy for long stretches. The render server plays these animations, so they
/// keep moving through those stalls and need no frame loop. Their phase is
/// `(t mod period) / period` on the media clock.
struct HUDWorkingMotionView: NSViewRepresentable {
    let element: HUDWorkingElement
    let reduceMotion: Bool

    func makeNSView(context: Context) -> HUDWorkingMotionNSView {
        let view = HUDWorkingMotionNSView(element: element)
        view.reduceMotion = reduceMotion
        return view
    }

    func updateNSView(_ view: HUDWorkingMotionNSView, context: Context) {
        view.reduceMotion = reduceMotion
    }

    static func dismantleNSView(_ view: HUDWorkingMotionNSView, coordinator: ()) {
        view.dismantle()
    }
}

/// Draws one mark in layers and animates it once it is in a window.
final class HUDWorkingMotionNSView: NSView {
    static let period: CFTimeInterval = 1.4
    static let animationKey = "working"

    /// The pulse's size at `phase`, as a fraction of its frame.
    static func pulseScale(at phase: Double) -> Double {
        0.85 + 0.3 * abs(sin(phase * .pi))
    }

    /// The spinner arc's clockwise turn at `phase`, in radians.
    static func arcAngle(at phase: Double) -> Double {
        phase * 2 * .pi - .pi / 2
    }

    /// Linear segments in the pulse's keyframes, an even number so the peak
    /// is one of them.
    private static let pulseSegments = 32

    let element: HUDWorkingElement
    /// The dot of the pulse, or the arc of the spinner.
    let moving = CAShapeLayer()
    private var parts: [CALayer] = []
    private var visibility: NSKeyValueObservation?
    private var isDismantled = false
    /// Whether the observed window has reported itself out.
    ///
    /// It starts false, so a view in a window that was never ordered in moves.
    private var windowIsOut = false

#if DEBUG
    /// How often this view has changed its layers since it was made.
    private(set) var debugLayerWrites = 0
#endif

    var reduceMotion = false {
        didSet {
            if reduceMotion != oldValue { reconcile() }
        }
    }

    init(element: HUDWorkingElement) {
        self.element = element
        super.init(frame: CGRect(x: 0, y: 0, width: element.side, height: element.side))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        setAccessibilityElement(false)
        buildLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowIsOut = false
        // A card that is hidden keeps its views and only orders its panel
        // out, so leaving the hierarchy is not enough to notice. AppKit does
        // not document `isVisible` as observable: the animation starts with
        // the view in a window, ordered in or not, and this observation only
        // takes it away while the window is out and puts it back when the
        // window returns.
        visibility = window?.observe(\.isVisible) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.windowVisibilityChanged() }
        }
        updateContentsScale()
        reconcile()
    }

    private func windowVisibilityChanged() {
        windowIsOut = window?.isVisible == false
        reconcile()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentsScale()
    }

    func dismantle() {
        isDismantled = true
        visibility = nil
        reconcile()
    }

    private func buildLayers() {
        let bounds = CGRect(x: 0, y: 0, width: element.side, height: element.side)
        let amber = NSColor(HUDTheme.amber)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        moving.frame = bounds
        switch element {
        case .pulse:
            moving.path = CGPath(ellipseIn: bounds, transform: nil)
            moving.fillColor = amber.cgColor
            let rest = Self.pulseScale(at: 0)
            moving.transform = CATransform3DMakeScale(rest, rest, rest)
            // The glow sits on an unscaled parent: a layer's own transform
            // also scales its shadow radius, which has to stay fixed.
            let glow = CALayer()
            glow.frame = bounds
            castGlow(on: glow, colour: amber.withAlphaComponent(0.5), radius: 4)
            glow.addSublayer(moving)
            layer?.addSublayer(glow)
            parts = [glow, moving]
        case .spinner:
            let ring = CAShapeLayer()
            ring.frame = bounds
            ring.path = Circle().path(in: bounds).cgPath
            ring.fillColor = nil
            ring.strokeColor = amber.withAlphaComponent(0.10).cgColor
            ring.lineWidth = 1.8

            moving.path = Circle().trim(from: 0, to: 0.26).path(in: bounds).cgPath
            moving.fillColor = nil
            moving.strokeColor = amber.cgColor
            moving.lineWidth = 1.8
            moving.lineCap = .round
            moving.transform = CATransform3DMakeRotation(Self.arcAngle(at: 0), 0, 0, 1)
            castGlow(on: moving, colour: amber.withAlphaComponent(0.45), radius: 3)
            layer?.addSublayer(ring)
            layer?.addSublayer(moving)
            parts = [ring, moving]
        }
    }

    private func castGlow(on layer: CALayer, colour: NSColor, radius: CGFloat) {
        layer.shadowColor = colour.cgColor
        layer.shadowRadius = radius
        layer.shadowOpacity = 1
        layer.shadowOffset = .zero
    }

    private func updateContentsScale() {
        guard let scale = window?.backingScaleFactor else { return }
#if DEBUG
        debugLayerWrites += 1
#endif
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer?.contentsScale = scale
        for part in parts {
            part.contentsScale = scale
        }
    }

    /// Adds or removes the animation to match the window and the motion
    /// setting. An animation that is already playing is left alone.
    private func reconcile() {
        let moves = !isDismantled && !reduceMotion && window != nil && !windowIsOut
        let playing = moving.animation(forKey: Self.animationKey) != nil
        guard moves != playing else { return }
#if DEBUG
        debugLayerWrites += 1
#endif
        if moves {
            moving.add(makeAnimation(), forKey: Self.animationKey)
        } else {
            moving.removeAnimation(forKey: Self.animationKey)
        }
    }

    private func makeAnimation() -> CAAnimation {
        let animation: CAPropertyAnimation
        switch element {
        case .pulse:
            let scale = CAKeyframeAnimation(keyPath: "transform.scale")
            let times = (0...Self.pulseSegments).map { Double($0) / Double(Self.pulseSegments) }
            scale.values = times.map { Self.pulseScale(at: $0) }
            scale.keyTimes = times.map { NSNumber(value: $0) }
            scale.calculationMode = .linear
            animation = scale
        case .spinner:
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = Self.arcAngle(at: 0)
            turn.toValue = Self.arcAngle(at: 1)
            animation = turn
        }
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.duration = Self.period
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        // Starting on a whole period of the media clock gives every mark the
        // same phase whenever it was added.
        let now = CACurrentMediaTime()
        let start = now - now.truncatingRemainder(dividingBy: Self.period)
        animation.beginTime = moving.convertTime(start, from: nil)
        return animation
    }
}

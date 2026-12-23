import AppKit
import DotCore
import os
import QuartzCore
import SwiftUI

/// Thread-safe handle connecting a main-actor frame producer (`HUD` or
/// `VisualizerSwatchDriver`) directly to a synchronous `CALayer` without
/// invalidating any SwiftUI state or view body.
@MainActor
final class VisualizerFrameSink {
    private weak var layer: LiveVisualizerLayer?
    private(set) var latestFrame: VisualizerFrame?
    var onLayerDraw: (@Sendable (CFTimeInterval, Double) -> Void)? {
        didSet {
            layer?.setOnDraw(onLayerDraw)
        }
    }

    /// Told when the view hosting this sink's layer is attached to a window,
    /// leaves one, or changes size or scale. The flag is whether it is attached.
    var onPresentationViewChange: ((LiveVisualizerNSView, Bool) -> Void)?

    var debugHasAttachedLayer: Bool { layer != nil }

    #if DEBUG
    /// How many frames were pushed, for the tests that compare frame sequences.
    private(set) var debugPushCount = 0
    /// Whether the layer this sink draws in is hidden, which it is while the
    /// visualizer's own thread shows its frames in its place.
    var debugLayerIsHidden: Bool { layer?.isHidden ?? false }
    #endif

    func isAttached(to layer: LiveVisualizerLayer) -> Bool {
        self.layer === layer
    }

    func attach(_ layer: LiveVisualizerLayer) {
        self.layer = layer
        layer.setOnDraw(onLayerDraw)
        if let latestFrame {
            layer.enqueue(latestFrame)
        }
    }

    func detach(_ layer: LiveVisualizerLayer) {
        guard self.layer === layer else { return }
        self.layer = nil
    }

    /// Takes the next frame of the visualizer.
    ///
    /// - Parameters:
    ///   - frame: the frame.
    ///   - redraws: whether the layer draws it. A frame nobody can see is only
    ///     kept, because a redraw can hold the main thread until the render
    ///     server is done with the layer's last bitmap.
    func push(_ frame: VisualizerFrame, redraws: Bool = true) {
        latestFrame = frame
        #if DEBUG
        debugPushCount += 1
        #endif
        layer?.enqueue(frame, redraws: redraws)
    }

    func presentationView(_ view: LiveVisualizerNSView, attached: Bool) {
        onPresentationViewChange?(view, attached)
    }
}

/// Synchronous CoreGraphics `CALayer` that rasterizes `VisualizerFrame` snapshots
/// directly during CoreAnimation commit with zero per-frame allocations.
final class LiveVisualizerLayer: CALayer {
    private let frameLock = OSAllocatedUnfairLock<VisualizerFrame?>(initialState: nil)
    // The callback lives in a class box. A closure kept directly in the lock's
    // generic state is re-wrapped in reabstraction thunks each time optimized
    // code reads it out and stores it again, and Core Animation makes copies of
    // copies of this layer, so the chain grew every frame until releasing it
    // overflowed the stack.
    private final class DrawCallback: Sendable {
        let call: @Sendable (CFTimeInterval, Double) -> Void

        init(_ call: @escaping @Sendable (CFTimeInterval, Double) -> Void) {
            self.call = call
        }
    }

    private let onDrawLock = OSAllocatedUnfairLock<DrawCallback?>(initialState: nil)
    private let scratch = VisualizerRenderScratch()

    override init() {
        super.init()
        configure()
    }

    override init(layer: Any) {
        super.init(layer: layer)
        if let source = layer as? LiveVisualizerLayer {
            let copiedFrame = source.copyFrame()
            let copiedOnDraw = source.copyOnDraw()
            frameLock.withLock { $0 = copiedFrame }
            onDrawLock.withLock { $0 = copiedOnDraw }
        }
        configure()
    }

    private func copyFrame() -> VisualizerFrame? {
        frameLock.withLock { $0 }
    }

    private func copyOnDraw() -> DrawCallback? {
        onDrawLock.withLock { $0 }
    }

    #if DEBUG
    var debugDrawCallbackIdentity: ObjectIdentifier? {
        copyOnDraw().map(ObjectIdentifier.init)
    }
    #endif

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        isGeometryFlipped = true
        drawsAsynchronously = false
        isOpaque = false
        needsDisplayOnBoundsChange = true
        actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
        ]
    }

    func setOnDraw(_ callback: (@Sendable (CFTimeInterval, Double) -> Void)?) {
        let box: DrawCallback?
        if let callback {
            box = DrawCallback(callback)
        } else {
            box = nil
        }
        onDrawLock.withLock { $0 = box }
    }

    func enqueue(_ frame: VisualizerFrame, redraws: Bool = true) {
        frameLock.withLock { $0 = frame }
        if redraws { setNeedsDisplay() }
    }

    override func draw(in ctx: CGContext) {
        guard let frame = frameLock.withLock({ $0 }) else { return }
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let callback = onDrawLock.withLock { $0 }
        let drawStarted = callback != nil ? CACurrentMediaTime() : 0
        VisualizerCGRenderer.draw(frame, in: ctx, size: size, scratch: scratch)
        if let callback {
            let drawEnded = CACurrentMediaTime()
            callback.call(drawEnded, (drawEnded - drawStarted) * 1000)
        }
    }
}

/// Non-hit-testing AppKit host view for the live visualizer.
///
/// Its backing layer is a container that draws nothing. The frames are drawn
/// in ``drawingLayer``, a sublayer the view owns, and the visualizer's own
/// thread adds its Metal layer beside it. AppKit manages the visibility of
/// neither drawing layer, so the thread that presents can switch between them
/// in one transaction of its own.
final class LiveVisualizerNSView: NSView {
    private weak var sink: VisualizerFrameSink?
    private var makeInitialFrame: (@MainActor () -> VisualizerFrame)?
    /// The layer the main thread's frames are drawn in.
    let drawingLayer = LiveVisualizerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayers()
    }

    private func configureLayers() {
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        // The backing layer of a view in a flipped hierarchy is not flipped
        // itself: its root carries the flip. The drawing layer sits where a
        // backing layer would, so it is not flipped either, and its contents
        // come out the way the backing layer's did.
        drawingLayer.isGeometryFlipped = false
        drawingLayer.frame = bounds
        layer?.addSublayer(drawingLayer)
    }

    override var isFlipped: Bool { true }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {}

    override func layout() {
        super.layout()
        fitDrawingLayer()
    }

    private func fitDrawingLayer() {
        guard drawingLayer.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // A layer the visualizer's thread has hidden is not redrawn for each
        // step of a growing card. The first frame pushed after it is back
        // draws it at its new size.
        drawingLayer.needsDisplayOnBoundsChange = !drawingLayer.isHidden
        drawingLayer.frame = bounds
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentsScale()
        reportPresentation()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitDrawingLayer()
        reportPresentation()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        defer { reportPresentation() }
        guard let visualizerLayer else { return }
        guard window != nil else {
            sink?.detach(visualizerLayer)
            return
        }
        updateContentsScale()
        if let sink, !sink.isAttached(to: visualizerLayer) {
            sink.attach(visualizerLayer)
            if sink.latestFrame == nil, let frame = makeInitialFrame?() {
                sink.push(frame)
            }
        }
    }

    func bind(
        sink: VisualizerFrameSink,
        makeInitialFrame: @escaping @MainActor () -> VisualizerFrame
    ) {
        let sinkChanged = self.sink !== sink
        if sinkChanged {
            if let visualizerLayer {
                self.sink?.detach(visualizerLayer)
            }
            self.sink?.presentationView(self, attached: false)
        }
        self.sink = sink
        self.makeInitialFrame = makeInitialFrame
        guard window != nil, let visualizerLayer else { return }
        updateContentsScale()
        if sinkChanged || !sink.isAttached(to: visualizerLayer) {
            sink.attach(visualizerLayer)
            if sink.latestFrame == nil {
                sink.push(makeInitialFrame())
            }
        }
        if sinkChanged {
            reportPresentation()
        }
    }

    func unbind() {
        if let visualizerLayer {
            sink?.detach(visualizerLayer)
        }
        sink?.presentationView(self, attached: false)
        sink = nil
        makeInitialFrame = nil
    }

    /// Tells the sink where this view is, so a presenter drawing over it can
    /// follow its window, its size and its scale.
    private func reportPresentation() {
        sink?.presentationView(self, attached: window != nil)
    }

    private var visualizerLayer: LiveVisualizerLayer? {
        drawingLayer
    }

    private func updateContentsScale() {
        guard let visualizerLayer else { return }
        let scale = window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0
        if visualizerLayer.contentsScale != scale {
            visualizerLayer.contentsScale = scale
            visualizerLayer.setNeedsDisplay()
        }
    }
}

/// SwiftUI bridge that mounts a single `LiveVisualizerNSView` backed by a
/// synchronous `CALayer` and never participates in per-frame SwiftUI invalidations.
struct LiveVisualizerView: NSViewRepresentable {
    let sink: VisualizerFrameSink
    let makeInitialFrame: @MainActor () -> VisualizerFrame

    func makeNSView(context: Context) -> LiveVisualizerNSView {
        let view = LiveVisualizerNSView(frame: .zero)
        view.bind(sink: sink, makeInitialFrame: makeInitialFrame)
        return view
    }

    func updateNSView(_ nsView: LiveVisualizerNSView, context: Context) {
        nsView.bind(sink: sink, makeInitialFrame: makeInitialFrame)
    }

    static func dismantleNSView(_ nsView: LiveVisualizerNSView, coordinator: ()) {
        nsView.unbind()
    }
}

/// Immutable snapshot driving `LiveDotLayer` directly without SwiftUI layout or
/// gradient churn at 60/120 Hz.
struct LiveDotFrame: Sendable, Equatable {
    var level: Double = 0
    var pulse: Double = 0
    var material: HUDMaterial = .black
    var reduceMotion: Bool = false
}

/// Main-actor handle connecting `HUD` / `HUDFrameModel` directly to `LiveDotLayer`.
@MainActor
final class LiveDotSink {
    private weak var layer: LiveDotLayer?
    private(set) var latestFrame: LiveDotFrame?

    func isAttached(to layer: LiveDotLayer) -> Bool {
        self.layer === layer
    }

    func attach(_ layer: LiveDotLayer) {
        self.layer = layer
        if let latestFrame {
            layer.enqueue(latestFrame)
        }
    }

    func detach(_ layer: LiveDotLayer) {
        guard self.layer === layer else { return }
        self.layer = nil
    }

    func push(_ frame: LiveDotFrame) {
        latestFrame = frame
        layer?.enqueue(frame)
    }
}

/// The recording indicator dot with its radial glow and pulsing ring, centred
/// in the layer.
///
/// Three sublayers the render server draws itself, so a frame of the dot only
/// sets properties. A bitmap would be redrawn at every frame of a take, and a
/// redraw can hold the main thread until the render server is done with the
/// last one.
final class LiveDotLayer: CALayer {
    private let glow = CAGradientLayer()
    private let ring = CALayer()
    private let core = CALayer()
    private var frameShown: LiveDotFrame?
    private static let colorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let ringWidth: CGFloat = 1.5

    override init() {
        super.init()
        configure()
    }

    /// Core Animation's copies of the layer bring the sublayers' values along.
    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        isOpaque = false
        glow.type = .radial
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 1)
        glow.locations = [0.25, 0.62, 1.0]
        ring.borderWidth = Self.ringWidth
        for part in [glow, ring, core] { addSublayer(part) }
    }

    override func layoutSublayers() {
        super.layoutSublayers()
        let centre = CGPoint(x: bounds.midX, y: bounds.midY)
        withoutActions {
            for part in [glow, ring, core] { part.position = centre }
        }
    }

    func enqueue(_ frame: LiveDotFrame) {
        guard frame != frameShown else { return }
        frameShown = frame
        withoutActions { show(frame) }
    }

    private func show(_ frame: LiveDotFrame) {
        let presence = min(1, max(0, frame.level))
        let baseDiameter = HUDTheme.dotDiameter

        // Glow halo matching SwiftUI LiveDot stops (0.25, 0.62, 1.0)
        let glowAlpha = 0.30 + 0.55 * presence
        let glowTint = frame.material == .glass
            ? (red: 1.0, green: 216.0 / 255.0, blue: 56.0 / 255.0)
            : (red: 1.0, green: 196.0 / 255.0, blue: 20.0 / 255.0)
        glow.colors = [glowAlpha, glowAlpha * 0.35, 0].map {
            Self.cgColor(red: glowTint.red, green: glowTint.green, blue: glowTint.blue, alpha: $0)
        }
        Self.setDiameter(baseDiameter * (1 + presence * 0.26) + (5.0 + 9.0 * presence), of: glow)

        // Expanding pulse ring when motion is enabled
        let ringAlpha = frame.reduceMotion
            ? 0
            : min(1, max(0, (0.42 + 0.30 * presence) * (1 - frame.pulse)))
        ring.isHidden = ringAlpha <= 0.002
        ring.borderColor = Self.cgColor(
            red: glowTint.red,
            green: glowTint.green,
            blue: glowTint.blue,
            alpha: ringAlpha
        )
        // A border lies inside its layer; the ring's stroke is centred on it.
        let ringDiameter = baseDiameter * (1.0 + frame.pulse * (1.15 + 0.45 * presence)) + Self.ringWidth
        Self.setDiameter(ringDiameter, of: ring)
        ring.cornerRadius = ringDiameter / 2

        let coreTint = MeterRamp.tint(level: 0.42 + 0.58 * presence, ceiling: 1, material: frame.material)
        let coreDiameter = baseDiameter * (1 + presence * 0.26)
        core.backgroundColor = Self.cgColor(
            red: coreTint.red,
            green: coreTint.green,
            blue: coreTint.blue,
            alpha: coreTint.opacity
        )
        Self.setDiameter(coreDiameter, of: core)
        core.cornerRadius = coreDiameter / 2
    }

    private func withoutActions(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    private static func setDiameter(_ diameter: CGFloat, of layer: CALayer) {
        layer.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
    }

    private static func cgColor(red: Double, green: Double, blue: Double, alpha: Double) -> CGColor {
        CGColor(
            colorSpace: colorSpace,
            components: [
                CGFloat(red),
                CGFloat(green),
                CGFloat(blue),
                CGFloat(min(1, max(0, alpha))),
            ]
        )!
    }
}

/// Non-hit-testing AppKit host view backing `LiveDotLayer`.
final class LiveDotNSView: NSView {
    private weak var sink: LiveDotSink?
    private var makeInitialFrame: (@MainActor () -> LiveDotFrame)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    override var isFlipped: Bool { true }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {}

    override func makeBackingLayer() -> CALayer {
        LiveDotLayer()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentsScale()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let dotLayer else { return }
        guard window != nil else {
            sink?.detach(dotLayer)
            return
        }
        updateContentsScale()
        if let sink, !sink.isAttached(to: dotLayer) {
            sink.attach(dotLayer)
            if sink.latestFrame == nil, let frame = makeInitialFrame?() {
                sink.push(frame)
            }
        }
    }

    func bind(
        sink: LiveDotSink,
        makeInitialFrame: @escaping @MainActor () -> LiveDotFrame
    ) {
        let sinkChanged = self.sink !== sink
        if sinkChanged, let dotLayer {
            self.sink?.detach(dotLayer)
        }
        self.sink = sink
        self.makeInitialFrame = makeInitialFrame
        guard window != nil, let dotLayer else { return }
        updateContentsScale()
        if sinkChanged || !sink.isAttached(to: dotLayer) {
            sink.attach(dotLayer)
            if sink.latestFrame == nil {
                sink.push(makeInitialFrame())
            }
        }
    }

    func unbind() {
        if let dotLayer {
            sink?.detach(dotLayer)
        }
        sink = nil
        makeInitialFrame = nil
    }

    private var dotLayer: LiveDotLayer? {
        layer as? LiveDotLayer
    }

    private func updateContentsScale() {
        guard let dotLayer else { return }
        let scale = window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0
        if dotLayer.contentsScale != scale { dotLayer.contentsScale = scale }
    }
}

/// SwiftUI bridge mounting `LiveDotLayer` without per-frame SwiftUI invalidations.
struct LiveDotView: NSViewRepresentable {
    let sink: LiveDotSink
    let makeInitialFrame: @MainActor () -> LiveDotFrame

    func makeNSView(context: Context) -> LiveDotNSView {
        let view = LiveDotNSView(frame: .zero)
        view.bind(sink: sink, makeInitialFrame: makeInitialFrame)
        return view
    }

    func updateNSView(_ nsView: LiveDotNSView, context: Context) {
        nsView.bind(sink: sink, makeInitialFrame: makeInitialFrame)
    }

    static func dismantleNSView(_ nsView: LiveDotNSView, coordinator: ()) {
        nsView.unbind()
    }
}

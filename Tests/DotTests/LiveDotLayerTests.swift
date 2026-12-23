import AppKit
import DotCore
import os
import QuartzCore
import XCTest
@testable import Dot

/// The recording dot is made of layers the render server draws, so a frame of
/// it never asks the main thread for a bitmap.
@MainActor
final class LiveDotLayerTests: XCTestCase {
    private static let side = 36

    /// Both sides are drawn by CoreGraphics here. The window server's own
    /// antialiasing differs more at single pixels of an edge.
    func testTheDotLooksLikeItsDrawing() throws {
        for material in [HUDMaterial.black, .glass] {
            for level in [0, 0.35, 0.7, 1.0] {
                for pulse in [0, 0.35, 0.8] {
                    let frame = LiveDotFrame(level: level, pulse: pulse, material: material, reduceMotion: false)
                    let layer = LiveDotLayer()
                    layer.bounds = CGRect(x: 0, y: 0, width: Self.side, height: Self.side)
                    layer.enqueue(frame)
                    layer.layoutIfNeeded()
                    let shown = try Self.picture { layer.render(in: $0) }
                    let drawn = try Self.picture { Self.draw(frame, in: $0) }
                    let difference = Self.difference(shown, drawn)
                    let name = "\(material) level \(level) pulse \(pulse)"
                    XCTAssertLessThanOrEqual(difference.mean, 1, name)
                    XCTAssertLessThanOrEqual(difference.largest, 16, name)
                }
            }
        }
    }

    func testAFrameOfTheDotAsksForNoBitmap() throws {
        let window = OffscreenWindow(size: CGSize(width: 60, height: 60), styleMask: [.borderless])
        let view = LiveDotNSView(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        window.contentView?.addSubview(view)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let sink = LiveDotSink()
        view.bind(sink: sink) { LiveDotFrame() }
        let layer = try XCTUnwrap(view.layer as? LiveDotLayer)
        for step in 1 ... 5 {
            sink.push(LiveDotFrame(level: Double(step) / 5, pulse: 0.3))
            for part in [layer] + (layer.sublayers ?? []) {
                XCTAssertFalse(part.needsDisplay())
            }
            CATransaction.flush()
            for part in [layer] + (layer.sublayers ?? []) {
                XCTAssertNil(part.contents)
            }
        }
    }

    func testReduceMotionShowsNoRing() throws {
        let layer = LiveDotLayer()
        layer.bounds = CGRect(x: 0, y: 0, width: Self.side, height: Self.side)
        let still = LiveDotFrame(level: 0.7, pulse: 0.5, material: .black, reduceMotion: true)
        layer.enqueue(still)
        layer.layoutIfNeeded()
        let difference = Self.difference(
            try Self.picture { layer.render(in: $0) },
            try Self.picture { Self.draw(still, in: $0) }
        )
        XCTAssertLessThanOrEqual(difference.mean, 1)
        XCTAssertLessThanOrEqual(difference.largest, 16)
    }

    func testAHiddenVisualizerLayerIsResizedWithoutARedraw() {
        let view = LiveVisualizerNSView(frame: NSRect(x: 0, y: 0, width: 189, height: 26))
        view.drawingLayer.displayIfNeeded()
        XCTAssertFalse(view.drawingLayer.needsDisplay())
        view.drawingLayer.isHidden = true
        view.setFrameSize(NSSize(width: 300, height: 26))
        XCTAssertEqual(view.drawingLayer.bounds.width, 300)
        XCTAssertFalse(view.drawingLayer.needsDisplay())
        view.drawingLayer.isHidden = false
        view.setFrameSize(NSSize(width: 393, height: 26))
        XCTAssertTrue(view.drawingLayer.needsDisplay())
    }

    /// The visualizer's stand-in is not drawn while the arriving card's words
    /// are invisible, and is drawn from the first frame that shows them.
    func testTheVisualizerIsDrawnFromTheFirstFrameAPersonSees() {
        checkTheArrival(on: nil)
    }

    /// The same for the card at the notch, whose words the render server fades
    /// in without this thread: it may only be handed a drawn frame, because
    /// this thread can stop before it draws the next one.
    func testTheCardAtTheNotchFadesInADrawnVisualizer() {
        checkTheArrival(on: HUDEmergenceTests.offscreenNotch)
    }

    private func checkTheArrival(on screen: HUDEmergence.Screen?) {
        let hud = HUD(offscreen: true)
        hud.material = .black
        hud.visualizer = .matrix
        hud.debugSetReduceMotion(false)
        hud.setLevelProvider { 0.1 }
        if let screen { hud.debugPlace(on: screen) }
        defer { hud.hide() }
        hud.showRecording(elapsed: "0:00")
        let start = hud.debugTakeTheClock()
        let count = OSAllocatedUnfairLock(initialState: 0)
        hud.debugFrameModel.visualizerSink.onLayerDraw = { _, _ in count.withLock { $0 += 1 } }
        let draws = { count.withLock { $0 } }
        // Four frames pass before the words' layout is drawn, and the card is
        // still small when the fade starts.
        for frame in 1 ... 4 { hud.debugTick(now: start + Double(frame) / 60) }
        for _ in 0 ..< 5 { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004)) }
        CATransaction.flush()

        var unseen = 0
        var seen = 0
        var starts = 0
        for frame in 5 ... 72 {
            let before = draws()
            let waited = hud.debugShellMotion.contentWaits
            hud.debugTick(now: start + Double(frame) / 60)
            let begins = waited && !hud.debugShellMotion.contentWaits
            CATransaction.flush()
            if begins {
                starts += 1
                XCTAssertLessThan(hud.debugEmergence, 0.5, "the fade started too late to test an early frame")
                XCTAssertGreaterThanOrEqual(draws() - before, 1, "the words began to fade in over an old frame")
            }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004))
            CATransaction.flush()
            let drawn = draws() - before
            if hud.debugWordsOpacity > 0 {
                seen += 1
                XCTAssertGreaterThanOrEqual(drawn, 1, "frame \(frame) can be seen and was not drawn")
            } else {
                unseen += drawn
            }
        }
        XCTAssertEqual(hud.debugFallbackCount, 0)
        XCTAssertEqual(starts, screen == nil ? 0 : 1)
        XCTAssertGreaterThan(seen, 30)
        print("ARRIVAL unseen draws \(unseen), seen frames \(seen)")
        XCTAssertLessThanOrEqual(unseen, 5)
    }

    /// A second card whose words are laid out before its first tick: that tick
    /// starts the fade, and nothing before it could tell that the card is new.
    func testTheNextCardsFadeInADrawnVisualizer() {
        let openings: [(HUD) -> Void] = [
            { $0.showRecording(elapsed: "0:00") },
            { $0.previewVisualizer(.filament) },
        ]
        for (index, open) in openings.enumerated() {
            let hud = HUD(offscreen: true)
            hud.material = .black
            hud.visualizer = .matrix
            hud.debugSetReduceMotion(false)
            hud.setLevelProvider { 0.1 }
            hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
            defer { hud.hide() }
            hud.showRecording(elapsed: "0:00")
            turn { hud.debugEmergence > 0.99 }
            hud.hide()
            turn { !hud.debugPanelVisible }

            open(hud)
            let start = hud.debugTakeTheClock()
            let count = OSAllocatedUnfairLock(initialState: 0)
            hud.debugFrameModel.visualizerSink.onLayerDraw = { _, _ in count.withLock { $0 += 1 } }
            for _ in 0 ..< 5 { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004)) }
            CATransaction.flush()
            let ticks = hud.debugTickCount
            let before = count.withLock { $0 }
            XCTAssertTrue(hud.debugShellMotion.contentWaits, "opening \(index): the fade began before the first tick")
            hud.debugTick(now: start + 1.0 / 60)
            CATransaction.flush()
            XCTAssertEqual(hud.debugTickCount, ticks + 1)
            XCTAssertFalse(hud.debugShellMotion.contentWaits, "opening \(index): the first tick did not start the fade")
            XCTAssertGreaterThan(
                count.withLock { $0 }, before, "opening \(index): the words began to fade in over the last card's frame"
            )
        }
    }

    /// A take that starts on a preview card whose words have begun to appear
    /// goes on with that card, and must not keep the preview's picture.
    func testATakeOnAPreviewCardDrawsItsFirstFrame() {
        let hud = HUD(offscreen: true)
        hud.material = .black
        hud.debugSetReduceMotion(false)
        hud.setLevelProvider { 0.1 }
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        defer { hud.hide() }
        hud.previewVisualizer(.matrix)
        let start = hud.debugTakeTheClock()
        for _ in 0 ..< 5 { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004)) }
        CATransaction.flush()
        hud.debugTick(now: start + 1.0 / 60)
        XCTAssertFalse(hud.debugShellMotion.contentWaits)

        hud.showRecording(elapsed: "0:00")
        let next = hud.debugTakeTheClock() + 1.0 / 60
        XCTAssertFalse(hud.debugShellMotion.contentWaits)
        let count = OSAllocatedUnfairLock(initialState: 0)
        hud.debugFrameModel.visualizerSink.onLayerDraw = { _, _ in count.withLock { $0 += 1 } }
        CATransaction.flush()
        let before = count.withLock { $0 }
        hud.debugTick(now: next)
        CATransaction.flush()
        XCTAssertLessThan(hud.debugEmergence, 0.5)
        XCTAssertGreaterThan(count.withLock { $0 }, before, "the take began over the preview's picture")
    }

    /// A card shown by the watchdog, with no frame of the loop, shows this
    /// take's visualizer and not the last one's.
    func testTheRenderFallbackDrawsThisTake() throws {
        let hud = HUD(offscreen: true)
        hud.material = .black
        hud.visualizer = .matrix
        hud.setLevelProvider { 0.3 }
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        defer { hud.hide() }
        let sink = hud.debugFrameModel.visualizerSink
        hud.showRecording(elapsed: "0:00")
        turn { (hud.debugFrameModel.history.max() ?? 0) > 0.3 && hud.debugFrameModel.level > 0.3 }
        hud.hide()
        turn { !hud.debugPanelVisible }

        let pushes = sink.debugPushCount
        let fallbacks = hud.debugFallbackCount
        let ticks = hud.debugTickCount
        hud.showRecording(elapsed: "0:00")
        hud.debugStopRenderLoop()
        turn { hud.debugFallbackCount > fallbacks }
        XCTAssertEqual(hud.debugTickCount, ticks)
        XCTAssertGreaterThan(sink.debugPushCount, pushes)
        let frame = try XCTUnwrap(sink.latestFrame)
        XCTAssertEqual(frame.history.max() ?? 0, 0, "the last take's voice")
        XCTAssertEqual(frame.level, 0)
        XCTAssertEqual(frame.visualizer, .matrix)
    }

    /// The preview's voice is there before its first tick, so the watchdog has
    /// to show it.
    func testTheRenderFallbackDrawsThePreviewsVoice() throws {
        let hud = HUD(offscreen: true)
        hud.material = .black
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        defer { hud.hide() }
        hud.previewVisualizer(.matrix)
        hud.debugStopRenderLoop()
        turn { hud.debugFallbackCount == 1 }
        XCTAssertEqual(hud.debugTickCount, 0)
        let frame = try XCTUnwrap(hud.debugFrameModel.visualizerSink.latestFrame)
        XCTAssertGreaterThan(frame.history.max() ?? 0, 0.3)
        XCTAssertGreaterThan(frame.level, 0)
    }

    private func turn(file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    // MARK: - The drawing the layers are held against

    /// The dot in CoreGraphics: a radial glow, a stroked ring and a filled core.
    static func draw(_ frame: LiveDotFrame, in context: CGContext) {
        let centre = CGPoint(x: side / 2, y: side / 2)
        let presence = min(1, max(0, frame.level))
        let base = HUDTheme.dotDiameter
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let tint: (Double, Double) = frame.material == .glass ? (216, 56) : (196, 20)
        func amber(_ alpha: Double) -> CGColor {
            CGColor(colorSpace: space, components: [1, tint.0 / 255, tint.1 / 255, alpha])!
        }
        let alpha = 0.30 + 0.55 * presence
        let gradient = CGGradient(
            colorsSpace: space,
            colors: [amber(alpha), amber(alpha * 0.35), amber(0)] as CFArray,
            locations: [0.25, 0.62, 1]
        )!
        context.drawRadialGradient(
            gradient,
            startCenter: centre,
            startRadius: 0,
            endCenter: centre,
            endRadius: (base * (1 + presence * 0.26) + 5 + 9 * presence) / 2,
            options: [.drawsBeforeStartLocation]
        )
        func disc(_ diameter: Double) -> CGRect {
            CGRect(x: centre.x - diameter / 2, y: centre.y - diameter / 2, width: diameter, height: diameter)
        }
        if !frame.reduceMotion {
            context.setStrokeColor(amber((0.42 + 0.30 * presence) * (1 - frame.pulse)))
            context.setLineWidth(1.5)
            context.strokeEllipse(in: disc(base * (1 + frame.pulse * (1.15 + 0.45 * presence))))
        }
        let core = MeterRamp.tint(level: 0.42 + 0.58 * presence, ceiling: 1, material: frame.material)
        context.setFillColor(CGColor(
            colorSpace: space,
            components: [core.red, core.green, core.blue, core.opacity]
        )!)
        context.fillEllipse(in: disc(base * (1 + presence * 0.26)))
    }

    /// Four channels a pixel, two pixels a point, on the card's black.
    static func picture(_ draw: (CGContext) -> Void) throws -> [UInt8] {
        let pixels = side * 2
        var data = [UInt8](repeating: 0, count: pixels * pixels * 4)
        try data.withUnsafeMutableBytes { raw in
            let context = try XCTUnwrap(CGContext(
                data: raw.baseAddress,
                width: pixels,
                height: pixels,
                bitsPerComponent: 8,
                bytesPerRow: pixels * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: pixels, height: pixels))
            context.scaleBy(x: 2, y: 2)
            draw(context)
        }
        return data
    }

    static func difference(_ a: [UInt8], _ b: [UInt8]) -> (mean: Double, largest: Int) {
        let steps = zip(a, b).map { abs(Int($0) - Int($1)) }
        return (Double(steps.reduce(0, +)) / Double(max(steps.count, 1)), steps.max() ?? 0)
    }
}

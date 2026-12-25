import AppKit
import DotCore
import SwiftUI
import XCTest
@testable import Dot

/// The transcribing card's pulse and spinner play as layer animations.
@MainActor
final class HUDWorkingMotionTests: XCTestCase {
    private static let period: CFTimeInterval = 1.4

    private var windows: [NSWindow] = []
    private var huds: [HUD] = []

    override func setUp() async throws {
        FontFixture.register()
    }

    override func tearDown() async throws {
        BodyEvalProbe.reset()
        FrameLeafProbe.reset()
        for hud in huds {
            hud.debugStopRenderLoop()
            hud.debugPanel.orderOut(nil)
        }
        huds = []
        windows.forEach { $0.orderOut(nil) }
        windows = []
    }

    // MARK: - The animations

    func testAnimationsRepeatForeverOnTheRightKeyPathAndPeriod() throws {
        let pulse = try XCTUnwrap(animation(of: onScreen(.pulse)) as? CAKeyframeAnimation)
        let spinner = try XCTUnwrap(animation(of: onScreen(.spinner)) as? CABasicAnimation)
        XCTAssertEqual(pulse.keyPath, "transform.scale")
        XCTAssertEqual(spinner.keyPath, "transform.rotation.z")
        for animation in [pulse, spinner] as [CAAnimation] {
            XCTAssertEqual(animation.duration, 1.4)
            XCTAssertEqual(animation.repeatCount, .infinity)
            XCTAssertFalse(animation.autoreverses)
        }
        XCTAssertEqual(try XCTUnwrap(spinner.toValue as? Double) - XCTUnwrap(spinner.fromValue as? Double), 2 * .pi, accuracy: 1e-9)

        let values = try XCTUnwrap(pulse.values as? [Double])
        let times = try XCTUnwrap(pulse.keyTimes).map(\.doubleValue)
        XCTAssertEqual(times.first, 0)
        XCTAssertEqual(times.last, 1)
        var worst = 0.0
        for step in 0...10_000 {
            let phase = Double(step) / 10_000
            let next = max(1, times.firstIndex { $0 >= phase } ?? times.count - 1)
            let part = (phase - times[next - 1]) / (times[next] - times[next - 1])
            let played = values[next - 1] + (values[next] - values[next - 1]) * part
            worst = max(worst, abs(played - (0.85 + 0.3 * abs(sin(.pi * phase)))))
        }
        XCTAssertLessThan(worst, 0.001)
        print("working-motion keyframe error \(worst)")
    }

    func testPhaseFollowsTheMediaClockWheneverTheAnimationStarts() throws {
        var errors: [String] = []
        var rejected = 0
        for start in 0..<3 {
            let pulse = onScreen(.pulse)
            let spinner = onScreen(.spinner)
            WindowCapture.spin(0.23)
            for reading in 0..<4 {
                var accepted: (before: CFTimeInterval, after: CFTimeInterval, angle: CATransform3D, scale: CGFloat)?
                for _ in 0..<10 {
                    // `presentation()` answers for the time the open transaction
                    // began, so a new one is started for the reading.
                    CATransaction.flush()
                    let before = CACurrentMediaTime()
                    let angle = try XCTUnwrap(spinner.moving.presentation()).transform
                    let scale = try XCTUnwrap(pulse.moving.presentation()).transform.m11
                    let after = CACurrentMediaTime()
                    // A sample whose two clock reads are too far apart names no
                    // single phase; another reading is taken instead.
                    guard after - before <= 0.003 else {
                        rejected += 1
                        continue
                    }
                    accepted = (before, after, angle, scale)
                    break
                }
                let sample = try XCTUnwrap(
                    accepted,
                    "start \(start) reading \(reading): no sample with the clock reads within 3 ms in 10 tries"
                )
                let phase = (sample.before + sample.after) / 2 / Self.period
                let expected = phase - phase.rounded(.down)
                let turn = (atan2(sample.angle.m12, sample.angle.m11) + .pi / 2) / (2 * .pi)
                var turnError = turn - expected
                turnError -= turnError.rounded()
                XCTAssertLessThan(abs(turnError), 0.005, "spinner, start \(start)")
                // The scale moves at most 0.3 pi per period of phase.
                let scaleError = sample.scale - (0.85 + 0.3 * abs(sin(.pi * expected)))
                XCTAssertLessThan(abs(scaleError), 0.005 * 0.3 * .pi + 0.001, "pulse, start \(start)")
                errors.append(String(format: "start %d phase %.3f turn %.5f scale %.5f", start, expected, turnError, scaleError))
                WindowCapture.spin(0.31)
            }
            pulse.window?.orderOut(nil)
            spinner.window?.orderOut(nil)
            WindowCapture.spin(0.37)
        }
        print("working-motion phase errors\n" + errors.joined(separator: "\n"))
        print("working-motion phase rejected samples \(rejected)")
    }

    func testTheViewIsHiddenFromAccessibilityAndHitTestingAndFollowsTheBackingScale() {
        for element in [HUDWorkingElement.pulse, .spinner] {
            let view = onScreen(element)
            XCTAssertFalse(view.isAccessibilityElement())
            XCTAssertNil(view.hitTest(NSPoint(x: element.side / 2, y: element.side / 2)))
            XCTAssertEqual(view.moving.contentsScale, view.window?.backingScaleFactor)
            view.moving.contentsScale = 1
            view.viewDidChangeBackingProperties()
            XCTAssertEqual(view.moving.contentsScale, view.window?.backingScaleFactor)
        }
    }

    func testMovingToAnotherWindowKeepsTheAnimation() throws {
        for element in [HUDWorkingElement.pulse, .spinner] {
            let view = onScreen(element)
            let first = try XCTUnwrap(animation(of: view))
            let other = window()
            other.contentView?.addSubview(view)
            view.viewDidChangeBackingProperties()
            XCTAssertTrue(animation(of: view) === first)
            XCTAssertEqual(view.moving.animationKeys(), [HUDWorkingMotionNSView.animationKey])

            other.orderOut(nil)
            XCTAssertNil(animation(of: view), "ordered out")
            other.orderFrontRegardless()
            XCTAssertNotNil(animation(of: view), "ordered back")
            view.removeFromSuperview()
            XCTAssertNil(animation(of: view), "removed")
        }
    }

    func testAMarkInAWindowNeverOrderedInMoves() throws {
        for element in [HUDWorkingElement.pulse, .spinner] {
            let window = OffscreenWindow(size: CGSize(width: 40, height: 40), styleMask: [.borderless])
            windows.append(window)
            XCTAssertFalse(window.isVisible)
            let view = HUDWorkingMotionNSView(element: element)
            window.contentView?.addSubview(view)
            CATransaction.flush()
            XCTAssertNotNil(animation(of: view), "\(element) stood still before its window was ordered in")
            window.orderFrontRegardless()
            XCTAssertNotNil(animation(of: view), "\(element) stopped when its window was ordered in")
            window.orderOut(nil)
            XCTAssertNil(animation(of: view), "\(element) kept moving after its window was ordered out")
            window.orderFrontRegardless()
            XCTAssertNotNil(animation(of: view), "\(element) did not start again when its window returned")
        }
    }

    // MARK: - In the card

    func testAWorkingCardAtRestRunsNoBodyAndWritesNoLayer() throws {
        FrameLeafProbe.captures = true
        let hud = try workingCard()
        // Both probes count the bodies that build the card, so a zero below
        // means none ran.
        XCTAssertGreaterThan(FrameLeafProbe.pulseBodies, 0)
        XCTAssertGreaterThan(FrameLeafProbe.spinnerBodies, 0)
        let views = try marks(in: hud)
        // The resting card builds the transcript card once. The rest that is
        // measured starts after that.
        if #available(macOS 15.0, *) {
            XCTAssertTrue(spin(within: 5) { hud.debugModel.preparedTranscript != nil }, "nothing was prepared")
        }
        var now = hud.debugTakeTheClock()
        WindowCapture.spin(0.3)
        let writes = views.map(\.debugLayerWrites)
        BodyEvalProbe.reset()
        FrameLeafProbe.reset()
        BodyEvalProbe.captures = true
        FrameLeafProbe.captures = true
        let ticks = hud.debugTickCount

        for _ in 0..<60 {
            now += 1.0 / 60
            hud.debugTick(now: now)
            WindowCapture.spin(1.0 / 60)
        }

        XCTAssertEqual(hud.debugTickCount - ticks, 60)
        XCTAssertEqual(BodyEvalProbe.count, 0)
        XCTAssertEqual(FrameLeafProbe.pulseBodies, 0)
        XCTAssertEqual(FrameLeafProbe.spinnerBodies, 0)
        XCTAssertEqual(views.map(\.debugLayerWrites), writes)
        print("working-motion 60 ticks: card bodies \(BodyEvalProbe.count), pulse \(FrameLeafProbe.pulseBodies), spinner \(FrameLeafProbe.spinnerBodies), layer writes \(writes) -> \(views.map(\.debugLayerWrites))")

        // The card probe and the write counter are live too: a change the card
        // shows runs a body, and stopping the motion writes to the layers.
        hud.debugModel.workingDetail = "1 of 3"
        WindowCapture.spin(0.2)
        XCTAssertGreaterThan(BodyEvalProbe.count, 0)
        hud.debugSetReduceMotion(true)
        XCTAssertTrue(spin { zip(views.map(\.debugLayerWrites), writes).allSatisfy(>) })
    }

    func testReduceMotionDrawsBothMarksStillAtPhaseZero() throws {
        let hud = try workingCard(reduceMotion: true)
        for view in try marks(in: hud) {
            XCTAssertNil(view.moving.animationKeys(), "\(view.element)")
            let transform = view.moving.transform
            switch view.element {
            case .pulse:
                XCTAssertEqual(transform.m11, 0.85, accuracy: 1e-9)
            case .spinner:
                XCTAssertEqual(atan2(transform.m12, transform.m11), -.pi / 2, accuracy: 1e-9)
            }
        }
        hud.debugSetReduceMotion(false)
        XCTAssertTrue(spin { (try? self.marks(in: hud))?.allSatisfy { self.animation(of: $0) != nil } == true })
        hud.debugSetReduceMotion(true)
        XCTAssertTrue(spin { (try? self.marks(in: hud))?.allSatisfy { $0.moving.animationKeys() == nil } == true })
    }

    func testTheSystemReduceMotionNotificationRebuildsTheCard() throws {
        let center = NotificationCenter()
        let previous = DotMotion.reducesMotionOverride
        DotMotion.reducesMotionOverride = false
        defer { DotMotion.reducesMotionOverride = previous }
        let hud = HUD(offscreen: true, workspaceCenter: center)
        huds.append(hud)
        hud.material = .black
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        hud.debugSleepsOffscreen = true
        hud.showTranscribing()
        XCTAssertTrue(spin(within: 5) { self.found(in: hud).count == 2 && hud.debugAppearanceAtRest })
        XCTAssertTrue(try marks(in: hud).allSatisfy { animation(of: $0) != nil }, "the marks did not start moving")

        DotMotion.reducesMotionOverride = true
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertTrue(
            spin(within: 5) { (try? self.marks(in: hud))?.allSatisfy { $0.moving.animationKeys() == nil } == true },
            "the marks kept moving after the system asked for less motion"
        )

        DotMotion.reducesMotionOverride = false
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertTrue(
            spin(within: 5) { (try? self.marks(in: hud))?.allSatisfy { self.animation(of: $0) != nil } == true },
            "the marks did not move again after the system allowed motion"
        )
    }

    func testTheHUDStopsObservingWorkspaceChangesWhenItGoesAway() {
        let center = TrackingCenter()
        var hud: HUD? = HUD(offscreen: true, workspaceCenter: center)
        weak let held = hud
        XCTAssertGreaterThan(center.added, 0, "the HUD registered no workspace observations")
        hud = nil
        XCTAssertNil(held, "the HUD was still held after it went away")
        XCTAssertEqual(center.removed, center.added, "the HUD left workspace observations behind")
    }

    func testTheMarksKeepMovingWhileTheMainThreadIsBlocked() throws {
        let hud = HUD(offscreen: true)
        huds.append(hud)
        hud.debugSetReduceMotion(false)
        hud.material = .black
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        hud.debugSleepsOffscreen = true
        hud.showTranscribing()
        XCTAssertTrue(spin(within: 5) { hud.debugAppearanceAtRest })
        WindowCapture.spin(0.25)
        let panel = hud.debugPanel
        guard let sample = WindowCapture.capture(panel), !sample.isBlank else {
            throw XCTSkip("the window server returned no usable picture of the card")
        }
        // The card is watched: at rest the only thing moving in it is the two
        // marks, and this finds them whichever view draws them.
        let card = hud.debugCardFrame
        let crop = CGRect(
            x: card.minX - panel.frame.minX,
            y: panel.frame.maxY - card.maxY,
            width: card.width,
            height: card.height
        )
        // Some hosted runners return the same picture of a window off every
        // display whatever its layers do. A plain spinning layer, photographed
        // the same way, tells that apart from marks that stand still.
        let control = plainSpinner()
        defer { control.orderOut(nil) }
        let plain = try XCTUnwrap(motionWhileBlocked(
            of: control, crop: CGRect(origin: .zero, size: control.frame.size), "plain layer"
        ))
        try XCTSkipIf(plain.largest <= 60, "the window server plays no layer animation in a window off every display")

        let moved = try XCTUnwrap(motionWhileBlocked(of: panel, crop: crop, "marks"))
        XCTAssertGreaterThan(moved.largest, 60, "the marks stood still while the main thread was blocked")
    }

    /// A window off every display with one layer that Core Animation turns.
    private func plainSpinner() -> NSPanel {
        let panel = OffscreenHUDPanel(size: CGSize(width: 60, height: 60))
        panel.backgroundColor = .black
        let view = NSView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        view.wantsLayer = true
        let bar = CALayer()
        bar.frame = CGRect(x: 10, y: 25, width: 40, height: 10)
        bar.backgroundColor = NSColor.white.cgColor
        view.layer?.addSublayer(bar)
        panel.contentView = view
        panel.orderFrontRegardless()
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.byValue = Double.pi * 2
        // A half turn looks like the start again, so it takes longer than a block.
        turn.duration = 4
        turn.repeatCount = .infinity
        bar.add(turn, forKey: "turn")
        WindowCapture.spin(0.25)
        return panel
    }

    /// Photographs a window while the main thread is blocked and compares the
    /// first picture with the last.
    private func motionWhileBlocked(
        of panel: NSPanel, crop: CGRect, _ label: String
    ) -> (mean: Double, largest: Int)? {
        let camera = PictureCamera(
            window: CGWindowID(panel.windowNumber),
            crop: crop,
            windowSize: panel.frame.size
        )
        camera.start()
        WindowCapture.spin(0.2)
        // The window server still plays frames this thread committed before the
        // block, up to 257 ms after it began in ten runs on a busy Mac. Only
        // pictures from well past that backlog say who draws the motion.
        let blocked = CACurrentMediaTime()
        let settled = blocked + 0.6
        while CACurrentMediaTime() < blocked + 1 {}
        // Keep the thread blocked a little longer only when the window server
        // camera has not produced two samples yet on a busy machine.
        while camera.count(after: settled) < 2, CACurrentMediaTime() < blocked + 1.5 {}
        let released = CACurrentMediaTime()
        WindowCapture.spin(0.1)
        let shots = camera.stop().filter { $0.time >= settled && $0.time <= released }
        XCTAssertGreaterThanOrEqual(
            shots.count, 2, "\(label): the window server returned \(shots.count) pictures inside the block"
        )
        guard shots.count >= 2, let first = shots.first, let last = shots.last else { return nil }
        let moved = markDifference(first, last)
        print(String(
            format: "working-motion blocked main thread, %@: shots %d, span %.3f s, picture mean %.4f largest %d",
            label, shots.count, last.time - first.time, moved.mean, moved.largest
        ))
        return moved
    }

    func testAnUpdateOfTheCardDoesNotRestartTheMotion() throws {
        let hud = try workingCard()
        let views = try marks(in: hud)
        let before = try views.map { try XCTUnwrap(animation(of: $0)) }
        let begins = before.map(\.beginTime)

        func assertUnchanged(_ step: String) throws {
            WindowCapture.spin(0.25)
            let after = try marks(in: hud)
            XCTAssertTrue(after.elementsEqual(views, by: ===), "\(step): new views")
            for (view, (animation, begin)) in zip(after, zip(before, begins)) {
                XCTAssertTrue(self.animation(of: view) === animation, "\(step): \(view.element) restarted")
                XCTAssertEqual(self.animation(of: view)?.beginTime, begin, "\(step): \(view.element)")
            }
        }
        hud.debugModel.workingDetail = "1 of 3"
        try assertUnchanged("detail")
        hud.showTranscribing(done: 2, total: 3)
        try assertUnchanged("next request")
        hud.debugSetReduceMotion(false)
        try assertUnchanged("rebuilt tree")
        // SwiftUI does not call updateNSView for a representable whose two
        // stored values are unchanged: the detail change and the rebuilt root
        // view leave the marks untouched. A card update that does run SwiftUI
        // is forced here, and the assignment updateNSView makes is applied
        // with the same setting.
        BodyEvalProbe.reset()
        BodyEvalProbe.captures = true
        hud.debugModel.hoveredAction = nil
        XCTAssertTrue(spin { BodyEvalProbe.count > 0 }, "the forced update never reached the card")
        let writes = views.map(\.debugLayerWrites)
        for view in views { view.reduceMotion = false }
        try assertUnchanged("same setting")
        XCTAssertEqual(views.map(\.debugLayerWrites), writes)
        print("working-motion beginTime \(begins) unchanged after detail, next request, a rebuilt tree and a same-value update; layer writes \(writes) -> \(views.map(\.debugLayerWrites))")
    }

    func testAWorkingCardLetsTheFrameLoopSleepAndTheNextCardWakesIt() throws {
        let hud = try workingCard()
        XCTAssertTrue(spin(within: 5) { hud.debugLoopSleeps }, "the loop never slept")
        let ticks = hud.debugTickCount
        WindowCapture.spin(1)
        XCTAssertEqual(hud.debugTickCount - ticks, 0)
        print("working-motion ticks in one second at rest: \(hud.debugTickCount - ticks)")
        for view in try marks(in: hud) {
            XCTAssertNotNil(animation(of: view), "\(view.element) stopped with the loop")
        }

        hud.showMessage(text: "Nothing was heard.")
        XCTAssertFalse(hud.debugLoopSleeps)
        XCTAssertTrue(spin { hud.debugTickCount > ticks }, "the next card did not wake the loop")
    }

    func testAHiddenCardLeavesNoAnimationAndStartsAgainWhenShown() throws {
        let hud = try workingCard()
        let views = try marks(in: hud)
        XCTAssertTrue(views.allSatisfy { animation(of: $0) != nil })
        hud.hide()
        XCTAssertTrue(spin(within: 5) { !hud.debugPanelVisible })
        WindowCapture.spin(0.2)
        for view in views {
            XCTAssertNil(view.moving.animationKeys(), "\(view.element) after hide")
        }
        for view in (try? marks(in: hud)) ?? [] {
            XCTAssertNil(view.moving.animationKeys(), "\(view.element) in the hidden tree")
        }

        hud.showTranscribing()
        XCTAssertTrue(spin { (try? self.marks(in: hud))?.allSatisfy { self.animation(of: $0) != nil } == true })
    }

    func testAReplacedCardLeavesNoAnimation() throws {
        let hud = try workingCard()
        let views = try marks(in: hud)
        hud.showMessage(text: "Nothing was heard.")
        XCTAssertTrue(spin(within: 5) { views.allSatisfy { $0.moving.animationKeys() == nil } })
        XCTAssertTrue(spin { self.found(in: hud).isEmpty }, "the marks stayed in the card")
    }

    // MARK: - Pixels

    /// Holds each animation at eight phases and compares what the window
    /// server shows with the SwiftUI drawing of the same phase.
    func testLayersDrawWhatSwiftUIDrew() throws {
        try WindowCapture.requireRetinaBacking()
        var report: [String] = []
        var strip: [(name: String, pictures: [WindowCapture.Pixels])] = []
        for material in [HUDMaterial.black, .glass] {
            let live = card(material: material, live: true, reduceMotion: false)
            let views = found(under: live.contentView)
            XCTAssertEqual(views.count, 2)
            for view in views {
                XCTAssertEqual(
                    view.frame.size,
                    CGSize(width: view.element.side, height: view.element.side),
                    "\(view.element) frame \(view.frame)"
                )
            }
            print("working-motion marks " + views.map { "\($0.element) frame \($0.frame) crop \(crop(around: $0, in: live))" }.joined(separator: ", "))
            var rows: [HUDWorkingElement: [WindowCapture.Pixels]] = [:]
            var previous: [HUDWorkingElement: WindowCapture.Pixels] = [:]
            for step in 0..<8 {
                let phase = Double(step) / 8
                for view in views {
                    let begin = try XCTUnwrap(animation(of: view)).beginTime
                    view.moving.speed = 0
                    view.moving.timeOffset = begin + phase * Self.period
                }
                CATransaction.flush()
                let swiftUI = card(material: material, live: false, reduceMotion: false, shimmer: phase)
                let (layers, reference) = try pair(live, swiftUI, marks: views.map { crop(around: $0, in: live) })
                WindowCapture.hide(swiftUI)
                for view in views {
                    let rect = crop(around: view, in: live)
                    let measured = difference(layers, reference, rect)
                    report.append(line(material, view.element, "\(step)/8", measured))
                    assertClose(measured, "\(material) \(view.element) \(step)/8")
                    // The limits above are wide next to what an eighth of a
                    // period changes, so each picture also has to be nearer
                    // its own phase than the one before.
                    if let previous = previous[view.element] {
                        let other = difference(layers, previous, rect)
                        report.append(line(material, view.element, "\(step)/8 against the phase before", other))
                        XCTAssertLessThan(measured.mean, other.mean, "\(material) \(view.element) \(step)/8")
                    }
                    previous[view.element] = reference
                    rows[view.element, default: []].append(cut(reference, rect))
                    rows[view.element, default: []].append(cut(layers, rect))
                }
            }
            WindowCapture.hide(live)
            strip.append(("\(material) pulse", rows[.pulse] ?? []))
            strip.append(("\(material) spinner", rows[.spinner] ?? []))

            let still = card(material: material, live: true, reduceMotion: true)
            let reference = card(material: material, live: false, reduceMotion: true)
            let marks = found(under: still.contentView).map { crop(around: $0, in: still) }
            let (layers, swiftUI) = try pair(still, reference, marks: marks)
            for view in found(under: still.contentView) {
                XCTAssertNil(view.moving.animationKeys())
                let measured = difference(layers, swiftUI, crop(around: view, in: still))
                report.append(line(material, view.element, "reduced", measured))
                assertClose(measured, "\(material) \(view.element) reduced")
            }
            WindowCapture.hide(still)
            WindowCapture.hide(reference)
        }
        print("working-motion pixels\n" + report.joined(separator: "\n"))
        if let directory = ProcessInfo.processInfo.environment["DOT_WORKING_CARD_EVIDENCE"] {
            XCTAssertTrue(write(strip, to: URL(fileURLWithPath: directory).appendingPathComponent("strip.png")))
        }
    }

    // MARK: - Helpers

    private func window() -> NSWindow {
        let window = OffscreenWindow(size: CGSize(width: 40, height: 40), styleMask: [.borderless])
        window.orderFrontRegardless()
        windows.append(window)
        return window
    }

    private func onScreen(_ element: HUDWorkingElement) -> HUDWorkingMotionNSView {
        let view = HUDWorkingMotionNSView(element: element)
        window().contentView?.addSubview(view)
        CATransaction.flush()
        return view
    }

    private func animation(of view: HUDWorkingMotionNSView) -> CAAnimation? {
        view.moving.animation(forKey: HUDWorkingMotionNSView.animationKey)
    }

    private func workingCard(reduceMotion: Bool = false) throws -> HUD {
        let hud = HUD(offscreen: true)
        huds.append(hud)
        hud.debugSetReduceMotion(reduceMotion)
        hud.material = .black
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        hud.debugSleepsOffscreen = true
        hud.showTranscribing()
        XCTAssertTrue(spin(within: 5) { self.found(in: hud).count == 2 && hud.debugAppearanceAtRest })
        XCTAssertEqual(try marks(in: hud).count, 2)
        return hud
    }

    private func marks(in hud: HUD) throws -> [HUDWorkingMotionNSView] {
        let views = found(in: hud)
        guard views.count == 2 else { throw Missing(count: views.count) }
        return views
    }

    private func found(in hud: HUD) -> [HUDWorkingMotionNSView] {
        found(under: hud.debugPanel.contentView)
    }

    private func found(under view: NSView?) -> [HUDWorkingMotionNSView] {
        guard let view else { return [] }
        if let mark = view as? HUDWorkingMotionNSView { return [mark] }
        return view.subviews.flatMap { found(under: $0) }
    }

    private func spin(within seconds: TimeInterval = 3, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { return false }
            WindowCapture.spin(0.01)
        }
        return true
    }

    private func card(
        material: HUDMaterial,
        live: Bool,
        reduceMotion: Bool,
        shimmer: Double = 0
    ) -> NSWindow {
        let size = CGSize(width: HUDState.recordingWidth, height: HUDState.recordingHeight)
        let model = HUDModel()
        model.mode = .working
        model.material = material
        model.cardSize = size
        model.isVisible = true
        model.presence = 1
        model.content = 1
        model.emergence = 1
        model.shimmer = shimmer
        var frame: HUDFrameModel?
        if live {
            let values = HUDFrameModel()
            values.presence = 1
            values.content = 1
            values.emergence = 1
            frame = values
        }
        let outer = CGSize(width: size.width + 40, height: size.height + 40)
        let view = ZStack {
            LinearGradient(colors: [.blue, .orange, .white, .black], startPoint: .topLeading, endPoint: .bottomTrailing)
            HUDView(
                model: model,
                frame: frame,
                showsShadow: false,
                animated: false,
                actions: HUDPreview.previewActions,
                reduceMotionOverride: reduceMotion
            )
        }
        .frame(width: outer.width, height: outer.height)
        let window = WindowCapture.show(view, size: outer)
        if live {
            // A representable's view is placed by a later layout pass, so a
            // capture taken before its frame is set would crop the wrong part
            // of the card.
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                let marks = found(under: window.contentView)
                if marks.count == 2,
                   marks.allSatisfy({
                       $0.frame.size == CGSize(width: $0.element.side, height: $0.element.side)
                   }) {
                    break
                }
                WindowCapture.spin(0.02)
            }
        }
        return window
    }

    private func picture(of window: NSWindow) throws -> WindowCapture.Pixels {
        let image = try XCTUnwrap(WindowCapture.capture(window))
        try WindowCapture.requireUsableCapture(image, expectedScale: 2, requiresContent: true)
        return image
    }

    /// Pictures of the two cards in which everything but the marks agrees.
    ///
    /// The window server sometimes hands back a picture whose every part is a
    /// level or a few off, gradient and text as much as the marks, and a later
    /// picture of the same window is not. Such a pair says nothing about the
    /// marks, so it is taken again.
    private func pair(
        _ first: NSWindow,
        _ second: NSWindow,
        marks: [WindowCapture.Rect]
    ) throws -> (WindowCapture.Pixels, WindowCapture.Pixels) {
        var pictures = (try picture(of: first), try picture(of: second))
        for _ in 0..<5 where meanOutside(marks, pictures.0, pictures.1) > 0.1 {
            pictures = (try picture(of: first), try picture(of: second))
        }
        XCTAssertLessThanOrEqual(
            meanOutside(marks, pictures.0, pictures.1), 0.1,
            "the two cards differ outside the marks"
        )
        return pictures
    }

    /// The largest per-channel mean of the absolute difference over every pixel
    /// that belongs to no mark.
    private func meanOutside(
        _ marks: [WindowCapture.Rect],
        _ first: WindowCapture.Pixels,
        _ second: WindowCapture.Pixels
    ) -> Double {
        guard first.width == second.width, first.height == second.height else { return .infinity }
        var sums = [0, 0, 0, 0]
        var count = 0
        for y in 0..<first.height {
            for x in 0..<first.width
            where !marks.contains(where: { x >= $0.x && x < $0.x + $0.width && y >= $0.y && y < $0.y + $0.height }) {
                let index = (y * first.width + x) * 4
                for channel in 0..<4 {
                    sums[channel] += abs(Int(first.data[index + channel]) - Int(second.data[index + channel]))
                }
                count += 1
            }
        }
        return count == 0 ? .infinity : Double(sums.max()!) / Double(count)
    }

    /// The mark and its glow, in pixels of a capture.
    private func crop(around view: NSView, in window: NSWindow) -> WindowCapture.Rect {
        let frame = view.convert(view.bounds, to: window.contentView)
        return .points(frame.insetBy(dx: -8, dy: -8).integral, scale: 2)
    }

    private func cut(_ image: WindowCapture.Pixels, _ rect: WindowCapture.Rect) -> WindowCapture.Pixels {
        let source = WindowCapture.image(image)!
        let part = source.cropping(to: CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height))!
        return WindowCapture.pixels(from: part)!
    }

    /// The largest per-channel mean of the absolute difference, and the largest
    /// difference of any channel of any pixel.
    private func difference(
        _ first: WindowCapture.Pixels,
        _ second: WindowCapture.Pixels,
        _ rect: WindowCapture.Rect
    ) -> (mean: Double, largest: Int) {
        let a = cut(first, rect)
        let b = cut(second, rect)
        var sums = [0, 0, 0, 0]
        var largest = 0
        for index in a.data.indices {
            let delta = abs(Int(a.data[index]) - Int(b.data[index]))
            sums[index % 4] += delta
            largest = max(largest, delta)
        }
        return (Double(sums.max()!) / Double(a.width * a.height), largest)
    }

    private func markDifference(_ first: PictureCamera.Shot, _ second: PictureCamera.Shot) -> (mean: Double, largest: Int) {
        guard first.width == second.width, first.height == second.height else { return (Double.nan, 0) }
        var sums = [0, 0, 0, 0]
        var largest = 0
        for index in first.data.indices {
            let delta = abs(Int(first.data[index]) - Int(second.data[index]))
            sums[index % 4] += delta
            largest = max(largest, delta)
        }
        return (Double(sums.max()!) / Double(first.width * first.height), largest)
    }

    private func assertClose(_ measured: (mean: Double, largest: Int), _ label: String) {
        XCTAssertLessThanOrEqual(measured.mean, 0.5, "\(label) mean")
        XCTAssertLessThanOrEqual(measured.largest, 40, "\(label) largest")
    }

    private func line(
        _ material: HUDMaterial,
        _ element: HUDWorkingElement,
        _ phase: String,
        _ measured: (mean: Double, largest: Int)
    ) -> String {
        "\(material) \(element) \(phase): mean \(String(format: "%.3f", measured.mean)) largest \(measured.largest)"
    }

    /// One named row of crops for each element and background: SwiftUI
    /// ("old") then layers ("new") for each phase, enlarged without smoothing.
    /// A wider gap separates the phases.
    private func write(_ rows: [(name: String, pictures: [WindowCapture.Pixels])], to url: URL) -> Bool {
        let zoom = 4
        let margin = 110
        let cell = rows.flatMap(\.pictures).map { max($0.width, $0.height) }.max()! * zoom
        let columns = rows.map(\.pictures.count).max()!
        let width = margin + columns * (cell + 4) + columns / 2 * 20
        let height = rows.count * (cell + 24)
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .none
        let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.black]
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for (row, entry) in rows.enumerated() {
            let y = height - (row + 1) * (cell + 24)
            (entry.name as NSString).draw(at: NSPoint(x: 6, y: y + cell / 2), withAttributes: style)
            for (column, picture) in entry.pictures.enumerated() {
                let x = margin + column * (cell + 4) + column / 2 * 20
                let caption = "\(column / 2)/8 \(column % 2 == 0 ? "old" : "new")"
                (caption as NSString).draw(at: NSPoint(x: x, y: y + cell + 3), withAttributes: style)
                context.draw(
                    WindowCapture.image(picture)!,
                    in: CGRect(x: x, y: y, width: picture.width * zoom, height: picture.height * zoom)
                )
            }
        }
        return WindowCapture.write(WindowCapture.pixels(from: context.makeImage()!)!, to: url)
    }
}

private struct Missing: Error {
    let count: Int
}

/// A notification center that counts the observations registered on it.
private final class TrackingCenter: NotificationCenter, @unchecked Sendable {
    private(set) var added = 0
    private(set) var removed = 0

    override func addObserver(
        forName name: NSNotification.Name?,
        object obj: Any?,
        queue: OperationQueue?,
        using block: @escaping @Sendable (Notification) -> Void
    ) -> any NSObjectProtocol {
        added += 1
        return super.addObserver(forName: name, object: obj, queue: queue, using: block)
    }

    override func removeObserver(_ observer: Any) {
        removed += 1
        super.removeObserver(observer)
    }
}

/// Samples a crop of a window from its own thread, so the sample keeps coming
/// while the main thread is blocked.
private final class PictureCamera: @unchecked Sendable {
    struct Shot {
        let time: CFTimeInterval
        let width: Int
        let height: Int
        let data: [UInt8]
    }

    private let window: CGWindowID
    private let crop: CGRect
    private let windowSize: CGSize
    private let lock = NSLock()
    private var shots: [Shot] = []
    private var stopped = false

    init(window: CGWindowID, crop: CGRect, windowSize: CGSize) {
        self.window = window
        self.crop = crop
        self.windowSize = windowSize
    }

    func start() {
        let thread = Thread { [self] in
            while !lock.withLock({ stopped }) {
                let time = CACurrentMediaTime()
                if let picture = WindowCapture.picture(of: window, crop: crop, windowSize: windowSize),
                   let shot = cut(picture, time: time) {
                    lock.withLock { shots.append(shot) }
                }
                usleep(3000)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func count(after time: CFTimeInterval) -> Int {
        lock.withLock { shots.filter { $0.time >= time }.count }
    }

    func stop() -> [Shot] {
        lock.withLock {
            stopped = true
            return shots
        }
    }

    private func cut(_ picture: WindowCapture.Pixels, time: CFTimeInterval) -> Shot? {
        guard picture.width > 0, picture.height > 0 else { return nil }
        return Shot(time: time, width: picture.width, height: picture.height, data: picture.data)
    }
}

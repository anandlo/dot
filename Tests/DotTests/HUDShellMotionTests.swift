import AppKit
import DotCore
import QuartzCore
import SwiftUI
import XCTest
@testable import Dot

/// The Black card's motion on Core Animation.
@MainActor
final class HUDShellMotionTests: XCTestCase {
    private static let words = "Send the Q3 numbers to Priya before the standup, and copy me on the "
        + "reply so the thread stays in one place for the finance review next week."

    private func makeHUD(shell: Bool = true, reduceMotion: Bool = false) -> HUD {
        let hud = HUD(offscreen: true)
        hud.debugAllowsShell = shell
        hud.debugSetReduceMotion(reduceMotion)
        hud.material = .black
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        return hud
    }

    private func spin(until done: () -> Bool, within seconds: TimeInterval = 20) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }

    private func isAtRest(_ hud: HUD) -> Bool {
        hud.debugAppearanceAtRest && hud.debugShellMotion.isSettled
    }

    private func walk(_ layer: CALayer, _ body: (CALayer) -> Void) {
        body(layer)
        layer.sublayers?.forEach { walk($0, body) }
        if let mask = layer.mask { walk(mask, body) }
    }

    /// The card's own surface, which has the card's box.
    private func surface(_ hud: HUD) throws -> CALayer {
        var found: CALayer?
        walk(hud.debugShellMotion.shell.layer!) { if $0 is CAGradientLayer, found == nil { found = $0.superlayer } }
        return try XCTUnwrap(found)
    }

    /// The card's box as the render server draws it now.
    private func drawnBox(_ hud: HUD) throws -> CGRect {
        let surface = try surface(hud)
        return (surface.presentation() ?? surface).frame
    }

    /// Waits for the card to rest and checks that the shell stands where the
    /// content is, whole and shown.
    private func assertRests(_ hud: HUD, _ message: String, line: UInt = #line) throws {
        spin(until: { isAtRest(hud) })
        XCTAssertTrue(isAtRest(hud), "\(message): never came to rest", line: line)
        let size = hud.debugModel.cardSize
        let surface = try surface(hud)
        XCTAssertEqual(surface.frame.width, size.width, accuracy: 0.01, "\(message): width", line: line)
        XCTAssertEqual(surface.frame.height, size.height, accuracy: 0.01, "\(message): height", line: line)
        XCTAssertEqual(surface.frame.midX, hud.debugShellMotion.shell.bounds.midX, accuracy: 0.01, "\(message): place", line: line)
        XCTAssertEqual(surface.opacity, 1, "\(message): surface", line: line)
        XCTAssertEqual(surface.superlayer?.opacity, 1, "\(message): card", line: line)
        XCTAssertEqual(hud.debugShellMotion.holder.layer?.opacity, 1, "\(message): words", line: line)
        XCTAssertNil(hud.debugShellMotion.holder.layer?.mask, "\(message): clip", line: line)
        XCTAssertEqual(hud.debugEmergence, 1, accuracy: 0.001, "\(message): emergence", line: line)
    }

    private static let otherNotch = HUDEmergence.Screen(
        frame: CGRect(x: -24_000, y: -20_000, width: 1728, height: 1117),
        visibleFrame: CGRect(x: -24_000, y: -20_000, width: 1728, height: 1079),
        safeTop: 38,
        leftArea: CGRect(x: -24_000, y: -20_000, width: 764, height: 38),
        rightArea: CGRect(x: -23_036, y: -20_000, width: 764, height: 38)
    )

    private func chips() -> RewriteCard {
        RewriteCard(original: Self.words, choices: RewriteStyle.builtIns, destination: "Notes")
    }

    // MARK: - Interrupted motion

    func testAChangeOfDisplayGoesOnMoving() throws {
        let hud = makeHUD()
        defer { hud.hide() }
        hud.showTranscribing()
        try assertRests(hud, "first card")
        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
        hud.debugPlace(on: Self.otherNotch)
        XCTAssertNotNil(try surface(hud).animation(forKey: "bounds.size"), "the change of card stopped at the new display")
        try assertRests(hud, "changed under a new display")

        hud.hide()
        spin(until: { !hud.debugPanelVisible })
        hud.showTranscribing()
        spin(until: { hud.debugEmergence > 0.5 })
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        try assertRests(hud, "moved during its entrance")
    }

    func testAChangeOfDisplayDuringADepartureDoesNotBringTheWordsBack() throws {
        let hud = makeHUD()
        hud.showTranscribing()
        try assertRests(hud, "card")
        hud.hide()
        spin(until: { false }, within: 0.05)
        hud.debugPlace(on: Self.otherNotch)
        let holder = hud.debugShellMotion.holder.layer!
        var last: Float = 1
        for _ in 0 ..< 60 {
            spin(until: { false }, within: 0.005)
            XCTAssertEqual(holder.opacity, 0, "the words end hidden")
            let shown = holder.presentation()?.opacity ?? holder.opacity
            XCTAssertLessThanOrEqual(shown, last + 0.05)
            last = shown
        }
        spin(until: { hud.debugEmergence < 0.001 })
        XCTAssertEqual(hud.debugEmergence, 0, accuracy: 0.001)
    }

    func testTheMaterialCanChangeWhileTheCardMoves() throws {
        let hud = makeHUD()
        hud.material = .glass
        hud.showTranscribing()
        spin(until: { hud.debugEmergence > 0.4 })
        hud.material = .black
        try assertRests(hud, "taken over during its entrance")
        hud.hide()
        spin(until: { !hud.debugPanelVisible })
        hud.material = .glass
        hud.material = .black
        hud.showTranscribing()
        try assertRests(hud, "changed while hidden")
        hud.hide()
        spin(until: { !hud.debugPanelVisible })
    }

    func testANewHeightDuringTheEntranceDoesNotFinishIt() throws {
        let hud = makeHUD()
        // The frames are stepped by hand, so the load of the machine cannot
        // decide how far the entrance is when the height changes.
        var now = CACurrentMediaTime()
        hud.debugStopRenderLoop()
        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
        hud.debugStopRenderLoop()
        hud.debugRootView.layoutSubtreeIfNeeded()
        func step() {
            now += 1.0 / 60
            hud.debugTick(now: now)
        }
        for _ in 0 ..< 60 where hud.debugFrameModel.content <= 0.5 { step() }
        XCTAssertGreaterThan(hud.debugFrameModel.content, 0.5)
        XCTAssertLessThan(hud.debugEmergence, 0.65, "the entrance is over before the height changes")
        hud.setRewrite(chips())
        hud.debugStopRenderLoop()
        hud.debugRootView.layoutSubtreeIfNeeded()
        while hud.debugEmergence < 0.68 {
            step()
            XCTAssertLessThan(try surface(hud).frame.width, hud.debugModel.cardSize.width - 5, "the card arrived at once")
        }
        hud.hide()
        spin(until: { !hud.debugPanelVisible })
    }

    func testReducedMotionFadesACardWhoseHeightChanges() throws {
        let hud = makeHUD(reduceMotion: true)
        defer { hud.hide() }
        // The fade lasts 0.15 s, less than a busy machine takes for the first
        // layout. The layers' clock stands still, so that Core Animation takes
        // no finished fade away, and the frames are stepped by hand.
        hud.debugShellMotion.shell.layer?.speed = 0
        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
        var now = hud.debugTakeTheClock()
        let top = try surface(hud).frame.minY
        let height = try surface(hud).frame.height
        let card = try XCTUnwrap(try surface(hud).superlayer)
        var fade = try XCTUnwrap(card.animation(forKey: "opacity") as? CAKeyframeAnimation, "the card did not fade")
        var started = now
        var shown = try opacity(of: fade, after: 0)
        XCTAssertEqual(shown, 0, accuracy: 0.001, "the card was there at once")
        for frame in 1 ... 18 {
            now += 1.0 / 60
            if frame == 4 { hud.setRewrite(chips()) }
            hud.debugTick(now: now)
            let playing = card.animation(forKey: "opacity") as? CAKeyframeAnimation
            if let playing, playing !== fade {
                fade = playing
                started = now
            }
            let next = playing == nil ? Double(card.opacity) : try opacity(of: fade, after: now - started)
            XCTAssertGreaterThanOrEqual(next, shown - 0.001, "frame \(frame): the fade went back")
            XCTAssertLessThan(next - shown, 0.2, "frame \(frame): the fade jumped")
            shown = next
            let surface = try surface(hud)
            XCTAssertEqual(surface.frame.minY, top, accuracy: 0.5, "frame \(frame): the card travelled")
            XCTAssertNil(surface.animation(forKey: "position"), "frame \(frame): the card travelled")
        }
        XCTAssertEqual(shown, 1, accuracy: 0.001, "the fade did not end")
        for _ in 0 ..< 60 where !isAtRest(hud) {
            now += 1.0 / 60
            hud.debugTick(now: now)
        }
        XCTAssertGreaterThan(abs(hud.debugModel.cardSize.height - height), 10, "the chips changed no height")
        try assertRests(hud, "chips under reduced motion")
    }

    /// The value a fade gives its layer some time after it started.
    private func opacity(of fade: CAKeyframeAnimation, after elapsed: CFTimeInterval) throws -> Double {
        let values = try XCTUnwrap(fade.values as? [Double])
        let times = try XCTUnwrap(fade.keyTimes).map(\.doubleValue)
        let at = elapsed / fade.duration
        guard let next = times.firstIndex(where: { $0 > at }), next > 0 else { return at >= 1 ? values[values.count - 1] : values[0] }
        let part = (at - times[next - 1]) / (times[next] - times[next - 1])
        return values[next - 1] + (values[next] - values[next - 1]) * part
    }

    func testASecondNewHeightTurnsTheFirstOneRound() throws {
        let hud = makeHUD()
        defer { hud.hide() }
        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
        try assertRests(hud, "card")
        let before = hud.debugModel.cardSize.height
        hud.setRewrite(chips())
        let change = abs(hud.debugModel.cardSize.height - before)
        XCTAssertGreaterThan(change, 10)
        spin(until: { false }, within: 0.1)
        let turned = try drawnBox(hud).height
        hud.setRewrite(nil)
        hud.debugRootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(try surface(hud).frame.height, turned, accuracy: change * 0.3, "the card jumped to its new size")
        var arrived = false
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            spin(until: { false }, within: 0.004)
            let away = abs(try drawnBox(hud).height - before)
            if away < 1 { arrived = true }
            if arrived { XCTAssertLessThan(away, change * 0.3, "the card jumped to its size and back") }
        }
        XCTAssertTrue(arrived)
        try assertRests(hud, "two heights")
    }

    func testEveryInterruptedCardComesToRest() throws {
        let sequences: [(String, @MainActor (HUD) -> Void)] = [
            ("two cards in one turn", { hud in
                hud.showTranscribing()
                hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
            }),
            ("the same card twice in one turn", { hud in
                hud.showTranscribing()
                hud.showTranscribing()
            }),
            ("hidden and shown in one turn", { hud in
                hud.showTranscribing()
                hud.hide()
                hud.showTranscribing()
            }),
            ("hidden during its entrance and shown again", { hud in
                hud.showTranscribing()
                self.spin(until: { hud.debugEmergence > 0.4 })
                hud.hide()
                self.spin(until: { false }, within: 0.15)
                hud.showTranscribing()
            }),
            ("nothing heard", { hud in
                hud.showTranscribing()
                self.spin(until: { false }, within: 0.2)
                hud.showTranscript(text: " ", delivery: .pasted, elapsed: "0:04")
            }),
            ("chips with the transcript", { hud in
                hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
                hud.setRewrite(self.chips())
            }),
            ("hidden with nothing shown", { hud in
                hud.hide()
                hud.showTranscribing()
            }),
            ("a stall longer than the motion", { hud in
                hud.showTranscribing()
                self.spin(until: { false }, within: 0.05)
                Thread.sleep(forTimeInterval: 1.8)
            }),
            ("reduced motion switched on between cards", { hud in
                hud.showTranscribing()
                self.spin(until: { self.isAtRest(hud) })
                hud.debugSetReduceMotion(true)
                hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
            }),
            ("reduced motion switched off between cards", { hud in
                hud.debugSetReduceMotion(true)
                hud.showTranscribing()
                self.spin(until: { self.isAtRest(hud) })
                hud.debugSetReduceMotion(false)
                hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
            }),
        ]
        for (name, body) in sequences {
            let hud = makeHUD()
            hud.dwell = 600
            body(hud)
            try assertRests(hud, name)
            hud.hide()
            spin(until: { !hud.debugPanelVisible })
            XCTAssertFalse(hud.debugPanelVisible, "\(name): the panel stayed")
        }
    }

    func testLiveTextDuringTheEntranceComesToRest() throws {
        let hud = makeHUD()
        hud.showRecording(elapsed: "0:00")
        spin(until: { hud.debugEmergence > 0.4 })
        hud.showLiveText("Send the numbers")
        spin(until: { hud.debugEmergence == 1 && !hud.debugShellMotion.contentWaits })
        spin(until: { false }, within: 1)
        let size = hud.debugModel.cardSize
        XCTAssertEqual(try drawnBox(hud).width, size.width, accuracy: 0.5)
        XCTAssertEqual(try drawnBox(hud).height, size.height, accuracy: 0.5)
        hud.hide()
        spin(until: { !hud.debugPanelVisible })
        XCTAssertFalse(hud.debugPanelVisible)
    }

    func testReducedMotionSwitchedOnUnderACardStillFadesItOut() throws {
        let hud = makeHUD()
        hud.showTranscribing()
        try assertRests(hud, "card")
        hud.debugSetReduceMotion(true)
        hud.hide()
        let card = try XCTUnwrap(try surface(hud).superlayer)
        XCTAssertNotNil(card.animation(forKey: "opacity"), "the card vanished instead of fading")
        spin(until: { !hud.debugPanelVisible })
        XCTAssertFalse(hud.debugPanelVisible)
    }

    // MARK: - A sleeping loop

    private func sleeper() -> HUD {
        let hud = makeHUD()
        hud.dwell = 600
        hud.debugSleepsOffscreen = true
        return hud
    }

    private func assertSleeps(_ hud: HUD, _ message: String, line: UInt = #line) {
        spin(until: { hud.debugLoopSleeps })
        XCTAssertTrue(hud.debugLoopSleeps, "\(message): the loop never slept", line: line)
    }

    /// The size the motion that is playing starts from.
    private func startSize(_ hud: HUD) throws -> CGSize {
        let surface = try surface(hud)
        let animation = surface.animation(forKey: "bounds.size") as? CAKeyframeAnimation
        return (animation?.values?.first as? NSValue)?.sizeValue ?? surface.bounds.size
    }

    func testACardThatChangedSizeLeavesFromTheSizeItHas() throws {
        let hud = sleeper()
        hud.showMessage(text: "Nothing was heard.", symbol: "waveform.slash", dwell: 600)
        assertSleeps(hud, "first message")
        let before = hud.debugModel.cardSize.width
        hud.showMessage(text: "The microphone was unplugged during the take", symbol: "mic.slash", dwell: 600)
        let after = hud.debugModel.cardSize.width
        XCTAssertGreaterThan(abs(after - before), 20)
        assertSleeps(hud, "second message")
        hud.hide()
        XCTAssertEqual(try startSize(hud).width, after, accuracy: 0.5, "the card left from its old width")
        spin(until: { !hud.debugPanelVisible })
    }

    func testAStallAfterASleepingCardIsHiddenCountsAsTime() throws {
        let hud = sleeper()
        hud.showTranscribing()
        try assertRests(hud, "working card")
        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
        assertSleeps(hud, "transcript")
        let ticks = hud.debugTickCount
        hud.hide()
        Thread.sleep(forTimeInterval: 0.2)
        spin(until: { hud.debugTickCount > ticks })
        XCTAssertLessThan(hud.debugFrameModel.content, 0.1, "the departure is timed from the first frame")
        spin(until: { !hud.debugPanelVisible })
        XCTAssertFalse(hud.debugPanelVisible)
    }

    func testASleepingCardIsLeftUnclippedByANewDisplayOrMaterial() throws {
        let hud = sleeper()
        defer { hud.hide() }
        hud.showMessage(text: "Nothing was heard.", symbol: "waveform.slash", dwell: 600)
        assertSleeps(hud, "message")
        hud.debugPlace(on: Self.otherNotch)
        try assertRests(hud, "moved while asleep")
        assertSleeps(hud, "moved")
        hud.material = .glass
        spin(until: { false }, within: 0.2)
        hud.material = .black
        try assertRests(hud, "taken over while asleep")
        assertSleeps(hud, "taken over")
    }

    func testReducedMotionSwitchedOffUnderACardKeepsItUp() throws {
        let hud = makeHUD(reduceMotion: true)
        defer { hud.hide() }
        hud.showTranscribing()
        try assertRests(hud, "card")
        hud.debugSetReduceMotion(false)
        spin(until: { false }, within: 0.5)
        XCTAssertEqual(hud.debugEmergence, 1, accuracy: 0.001, "the card went away")
    }

    // MARK: - Order

    func testTheShapeIsCommittedBeforeTheNewContentIsEvaluated() throws {
        let hud = makeHUD()
        defer { hud.hide() }
        func moving() -> Bool {
            var found = false
            walk(hud.debugShellMotion.shell.layer!) { if $0.animation(forKey: "bounds.size") != nil { found = true } }
            return found
        }
        hud.showTranscribing()
        XCTAssertTrue(moving(), "the entrance is playing when the show function returns")
        XCTAssertTrue(hud.debugShellMotion.contentWaits)
        spin(until: { isAtRest(hud) })
        XCTAssertTrue(isAtRest(hud))

        let layout = hud.debugShellMotion.layout
        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
        XCTAssertTrue(moving(), "the change of card is playing when the show function returns")
        XCTAssertEqual(hud.debugShellMotion.layout, layout + 1, "one card asks for one layout")
        XCTAssertTrue(hud.debugShellMotion.contentWaits, "the words wait for their layout")
        spin(until: { !hud.debugShellMotion.contentWaits })
        XCTAssertFalse(hud.debugShellMotion.contentWaits)
    }

    // MARK: - Rest

    func testACardAtRestPlaysNothingAndIsNotClipped() throws {
        let hud = makeHUD()
        defer { hud.hide() }
        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
        spin(until: { isAtRest(hud) })
        XCTAssertTrue(isAtRest(hud), "never came to rest")
        let shell = hud.debugShellMotion.shell.layer!
        walk(shell) {
            XCTAssertNil($0.mask)
            XCTAssertEqual($0.animationKeys() ?? [], [])
            XCTAssertFalse($0.shouldRasterize)
        }
        let holder = hud.debugShellMotion.holder.layer!
        XCTAssertNil(holder.mask)
        XCTAssertEqual(holder.animationKeys() ?? [], [])
        XCTAssertEqual(holder.opacity, 1)
        XCTAssertTrue(CATransform3DIsIdentity(holder.sublayerTransform))
    }

    func testAHiddenCardLeavesThePanelAndTheNextOneArrives() throws {
        for reduceMotion in [false, true] {
            let hud = makeHUD(reduceMotion: reduceMotion)
            hud.showTranscribing()
            spin(until: { isAtRest(hud) })
            hud.hide()
            spin(until: { !hud.debugPanelVisible })
            XCTAssertFalse(hud.debugPanelVisible)
            hud.showTranscribing()
            spin(until: { isAtRest(hud) })
            XCTAssertEqual(hud.debugShellMotion.holder.layer?.opacity, 1)
            hud.hide()
            hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
            spin(until: { isAtRest(hud) })
            XCTAssertTrue(isAtRest(hud), "a card called back during its departure comes to rest")
            XCTAssertTrue(hud.debugPanelVisible)
            hud.hide()
        }
    }

    func testTheMaterialHandsTheCardOver() throws {
        let hud = makeHUD()
        defer { hud.hide() }
        hud.showTranscribing()
        spin(until: { isAtRest(hud) })
        hud.material = .glass
        XCTAssertTrue(hud.debugShellMotion.shell.isHidden)
        hud.material = .black
        XCTAssertFalse(hud.debugShellMotion.shell.isHidden)
        spin(until: { isAtRest(hud) })
        XCTAssertTrue(isAtRest(hud))
    }

    // MARK: - The score

    func testARetargetedScoreStartsWhereTheLastOneWas() {
        var random = SeededRandom(seed: 20_261_221)
        let scene = HUDEmergence.placement(
            screen: HUDEmergenceTests.notched,
            panelSize: HUDEmergenceTests.panelSize,
            topInset: HUDEmergenceTests.topInset,
            shadowPadding: HUDEmergenceTests.shadowPadding
        ).scene
        for _ in 0 ..< 200 {
            var input = HUDMotionScore.Input(
                emerge: Spring(value: 0, target: 1, duration: 0.65, bounce: 0.12),
                content: Spring(value: 0, target: 1, duration: 0.34, bounce: 0.10),
                width: Spring(value: 316, target: 520, duration: 0.34, bounce: 0.14),
                height: Spring(value: 54, target: 240, duration: 0.34, bounce: 0.14),
                scene: scene
            )
            let before = HUDMotionScore(input)
            let cut = Int.random(in: 1 ..< before.samples.count, using: &random)
            let time = Double(cut) * HUDMotionScore.interval
            input.emerge.advance(time)
            input.content.advance(time)
            input.width.advance(time)
            input.height.advance(time)
            input.emerge.to(target: Bool.random(using: &random) ? 0 : 1)
            input.width.to(target: Double.random(in: 200 ... 560, using: &random))
            input.height.to(target: Double.random(in: 54 ... 300, using: &random))
            let after = HUDMotionScore(input)
            // The last sample stands on its target, a ten-thousandth of a unit away.
            let from = before.samples[cut].shape.card
            let to = after.samples[0].shape.card
            XCTAssertEqual(from.minX, to.minX, accuracy: 0.05)
            XCTAssertEqual(from.maxX, to.maxX, accuracy: 0.05)
            XCTAssertEqual(from.maxY, to.maxY, accuracy: 0.05)
            let end = input.emerge.target > 0 ? 1.0 : 0
            XCTAssertEqual(after.end.contentOpacity, end, accuracy: 1e-9)
            if end > 0 { XCTAssertEqual(after.end.shape.card.width, input.width.target, accuracy: 1e-6) }
        }
    }

    func testTheBridgeAlwaysHasTheSameElements() {
        func elements(_ path: CGPath) -> Int {
            var count = 0
            path.applyWithBlock { _ in count += 1 }
            return count
        }
        let scene = HUDEmergence.placement(
            screen: HUDEmergenceTests.notched,
            panelSize: HUDEmergenceTests.panelSize,
            topInset: HUDEmergenceTests.topInset,
            shadowPadding: HUDEmergenceTests.shadowPadding
        ).scene
        let input = HUDMotionScore.Input(
            emerge: Spring(value: 0, target: 1, duration: 0.65, bounce: 0.12),
            content: Spring(value: 0, target: 1, duration: 0.34, bounce: 0.10),
            width: Spring(value: 316, target: 316),
            height: Spring(value: 54, target: 54),
            scene: scene
        )
        let counts = Set(HUDMotionScore(input).samples.map { elements(HUDShellView.bridgePath($0.shape)) })
        XCTAssertEqual(counts.count, 1)
    }

    // MARK: - The same picture

    /// Writes the card drawn by Core Animation and by SwiftUI at the same moments
    /// of its emergence. Set `DOT_SHELL_PARITY_DIR` to a folder to run it.
    func testTheShellDrawsTheCardSwiftUIDraws() throws {
        guard let path = ProcessInfo.processInfo.environment["DOT_SHELL_PARITY_DIR"] else {
            throw XCTSkip("set DOT_SHELL_PARITY_DIR to compare the two pictures")
        }
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for card in ["message", "transcript"] {
            for shell in [true, false] {
                let hud = makeHUD(shell: shell)
                hud.dwell = 600
                if card == "message" {
                    hud.showMessage(text: "Nothing was heard.", symbol: "waveform.slash", dwell: 600)
                } else {
                    hud.showTranscript(text: Self.words, delivery: .copied, elapsed: "0:04")
                }
                spin(until: { hud.debugAppearanceAtRest && (!shell || hud.debugShellMotion.isSettled) })
                hud.debugHoldAppearance(true)
                for progress in [0, 0.1, 0.25, 0.4, 0.55, 0.7, 0.85, 1, 1.03] {
                    hud.debugSetEmergence(progress)
                    let picture = try XCTUnwrap(WindowCapture.capture(hud.debugPanel))
                    let name = "\(card)-\(String(format: "%.2f", progress))-\(shell ? "shell" : "swiftui").png"
                    XCTAssertTrue(WindowCapture.write(picture, to: folder.appendingPathComponent(name)))
                }
                hud.debugHoldAppearance(false)
                hud.hide()
                spin(until: { !hud.debugPanelVisible })
            }
        }
    }

    /// Records the outline of the card over time on both paths, with nothing in
    /// the way. Set `DOT_SHELL_TIMELINE_OUT` to a file to run it.
    func testTheShellKeepsTheTimingOfSwiftUI() throws {
        guard let out = ProcessInfo.processInfo.environment["DOT_SHELL_TIMELINE_OUT"] else {
            throw XCTSkip("set DOT_SHELL_TIMELINE_OUT to record the two motions")
        }
        var lines = ["path,arm,trial,ms,x,y,width,height"]
        for trial in 1 ... 5 {
            for arm in [Arm.enter, .change, .leave] {
                for shell in [true, false] {
                    let hud = makeHUD(shell: shell)
                    if arm != .enter {
                        hud.showTranscribing()
                        spin(until: { hud.debugAppearanceAtRest && (!shell || hud.debugShellMotion.isSettled) })
                        spin(until: { false }, within: 0.4)
                    }
                    let camera = CardCamera(window: CGWindowID(hud.debugPanel.windowNumber))
                    camera.start()
                    spin(until: { false }, within: 0.15)
                    let started = CACurrentMediaTime()
                    switch arm {
                    case .enter: hud.showTranscribing()
                    case .change: hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
                    default: hud.hide()
                    }
                    spin(until: { false }, within: 1)
                    for shot in camera.stop() where shot.time >= started - 0.03 {
                        let box = shot.box
                        lines.append(String(
                            format: "%@,%@,%d,%.1f,%.0f,%.0f,%.0f,%.0f",
                            shell ? "shell" : "swiftui", arm.rawValue, trial, (shot.time - started) * 1000,
                            box.minX, box.minY, box.width, box.height
                        ))
                    }
                    hud.hide()
                    spin(until: { !hud.debugPanelVisible }, within: 2)
                }
            }
        }
        try lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
    }

    // MARK: - A blocked main thread

    /// Measures how long the card stands still while the main thread is blocked,
    /// on Core Animation and on SwiftUI. Set `DOT_SHELL_BLOCK_OUT` to a file to
    /// run it; it takes about two minutes.
    func testABlockedMainThreadDoesNotStopTheShape() throws {
        guard let out = ProcessInfo.processInfo.environment["DOT_SHELL_BLOCK_OUT"] else {
            throw XCTSkip("set DOT_SHELL_BLOCK_OUT to measure a blocked main thread")
        }
        var lines = ["path,arm,trial,window_ms,still_ms,first_move_ms,shots,first_width,first_height,capture_max_gap_ms,ideal_ms,verdict"]
        var decided: [String: Int] = [:]
        for trial in 1 ... 10 {
            for arm in Arm.allCases {
                for shell in [true, false] {
                    let name = "\(shell ? "shell" : "swiftui"),\(arm.rawValue)"
                    guard decided[name, default: 0] < 5 else { continue }
                    let result = measure(arm, shell: shell)
                    lines.append("\(name),\(trial),\(result.row),\(result.verdict)")
                    if result.verdict != "undecidable" { decided[name, default: 0] += 1 }
                }
            }
        }
        try lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
    }

    private enum Arm: String, CaseIterable {
        case enter, enterLate, change, changeLate, changeSlowBody, leave
    }

    private func measure(_ arm: Arm, shell: Bool) -> (row: String, verdict: String) {
        let hud = makeHUD(shell: shell)
        let settle = {
            self.spin(until: { hud.debugAppearanceAtRest && (!shell || hud.debugShellMotion.isSettled) })
            self.spin(until: { false }, within: 0.4)
        }
        switch arm {
        case .enter, .enterLate: break
        case .change, .changeLate, .changeSlowBody, .leave:
            hud.showTranscribing()
            settle()
        }
        let camera = CardCamera(window: CGWindowID(hud.debugPanel.windowNumber))
        camera.start()
        spin(until: { false }, within: 0.15)
        // The slow body stands for a card whose content takes 150 ms to lay out.
        var slowBody: ClosedRange<CFTimeInterval>?
        if arm == .changeSlowBody {
            BodyEvalProbe.onRecord = {
                guard slowBody == nil else { return }
                let from = CACurrentMediaTime()
                while CACurrentMediaTime() < from + 0.15 {}
                slowBody = from ... from + 0.15
            }
        }
        let started = CACurrentMediaTime()
        switch arm {
        case .enter, .enterLate: hud.showTranscribing()
        case .change, .changeLate, .changeSlowBody: hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
        case .leave: hud.hide()
        }
        if arm == .enterLate || arm == .changeLate { spin(until: { false }, within: 0.1) }
        var blocked = CACurrentMediaTime()
        var released = blocked + 0.3
        if arm == .changeSlowBody {
            spin(until: { slowBody != nil }, within: 1)
            BodyEvalProbe.onRecord = nil
            blocked = slowBody?.lowerBound ?? blocked
            released = slowBody?.upperBound ?? blocked
        }
        while CACurrentMediaTime() < released {}
        // Only the time the shape is due to move is judged: a card that has
        // arrived, or whose words are still leaving, is meant to stand still.
        let due: ClosedRange<Double> = switch arm {
        case .enter, .enterLate: 0.0 ... 0.42
        case .change, .changeLate, .changeSlowBody: 0.0 ... 0.25
        case .leave: 0.12 ... 0.42
        }
        let from = max(blocked, started + due.lowerBound)
        let to = min(released, started + due.upperBound)
        spin(until: { false }, within: 0.5)
        let shots = camera.stop()
        hud.hide()
        spin(until: { !hud.debugPanelVisible }, within: 2)
        let inside = shots.filter { $0.time >= started }
        let before = shots.last { $0.time < started }
        let first = inside.first { $0.box != (before?.box ?? .zero) }
        var still = 0.0
        var since = from
        var last = shots.last { $0.time < from }?.box ?? .zero
        var gap = 0.0
        var previous = from
        for shot in shots where shot.time >= from && shot.time <= to {
            gap = max(gap, shot.time - previous)
            previous = shot.time
            if shot.box != last {
                still = max(still, shot.time - since)
                since = shot.time
                last = shot.box
            }
        }
        still = max(still, to - since)
        gap = max(gap, to - previous)
        let ideal = idealStillness(arm, card: hud.debugModel.cardSize, from: from - started, to: to - started)
        let limit = shell ? max(0.05, ideal + gap) : min(0.2, 0.8 * (to - from))
        let passes = shell ? still <= limit : still >= limit
        let row = String(
            format: "%.0f,%.0f,%.0f,%d,%.1f,%.1f,%.0f,%.0f",
            (to - from) * 1000,
            still * 1000,
            ((first?.time ?? .infinity) - started) * 1000,
            inside.count,
            first?.box.width ?? -1,
            first?.box.height ?? -1,
            gap * 1000,
            ideal * 1000
        )
        return (row, gap > 0.04 ? "undecidable" : passes ? "pass" : "fail")
    }

    /// The longest time the motion itself leaves the card's box on the same
    /// pixels, when nothing holds it up.
    private func idealStillness(_ arm: Arm, card: CGSize, from: Double, to: Double) -> Double {
        let recording = CGSize(width: HUDState.recordingWidth, height: HUDState.recordingHeight)
        let start = [.change, .changeLate, .changeSlowBody].contains(arm) ? recording : card
        let shown = arm == .enter || arm == .enterLate
        var content = Spring(value: arm == .leave ? 1 : 0, target: arm == .leave ? 0 : 1, duration: 0.34, bounce: 0.10)
        if arm == .leave { content.to(target: 0, duration: 0.12, bounce: 0) }
        let score = HUDMotionScore(HUDMotionScore.Input(
            emerge: Spring(value: shown ? 0 : 1, target: 1, duration: 0.65, bounce: 0.12),
            content: content,
            width: Spring(value: start.width, target: card.width, duration: 0.34, bounce: 0.14),
            height: Spring(value: start.height, target: card.height, duration: 0.34, bounce: 0.14),
            scene: HUDEmergence.placement(
                screen: HUDEmergenceTests.offscreenNotch,
                panelSize: HUDEmergenceTests.panelSize,
                topInset: HUDEmergenceTests.topInset,
                shadowPadding: HUDEmergenceTests.shadowPadding
            ).scene,
            departure: arm == .leave ? .init(delay: HUDMotionScore.departureDelay(content: content)) : nil
        ))
        func pixels(_ box: CGRect) -> [Int] {
            [box.minX, box.minY, box.maxX, box.maxY].map { Int(($0 * 2).rounded()) }
        }
        var longest = 0.0
        var since = from
        var last: [Int]?
        for sample in score.samples where sample.time >= from && sample.time <= to {
            let box = pixels(sample.shape.card)
            if let previous = last, previous != box {
                longest = max(longest, sample.time - since)
                since = sample.time
            }
            last = box
        }
        return max(longest, to - since)
    }
}

/// Reads the card's outline from the composited window on its own thread.
private final class CardCamera: @unchecked Sendable {
    struct Shot {
        let time: CFTimeInterval
        let box: CGRect
    }

    private let window: CGWindowID
    private let lock = NSLock()
    private var shots: [Shot] = []
    private var stopped = false

    init(window: CGWindowID) { self.window = window }

    func start() {
        let thread = Thread { [self] in
            while !lock.withLock({ stopped }) {
                let time = CACurrentMediaTime()
                let box = WindowCapture.outline(of: window)
                lock.withLock { shots.append(Shot(time: time, box: box)) }
                usleep(3000)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() -> [Shot] {
        lock.withLock {
            stopped = true
            return shots
        }
    }
}

private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

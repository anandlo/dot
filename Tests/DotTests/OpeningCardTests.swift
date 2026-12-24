import AVFoundation
import AppKit
import DotCore
import XCTest
@testable import Dot

/// The card that answers the press while the microphone is still being opened.
@MainActor
final class OpeningCardTests: XCTestCase {
    /// An engine that opens when the test says so.
    private final class HeldEngine: CaptureEngine, @unchecked Sendable {
        struct Refused: Error {}

        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        private var starting = false
        private var fails = false
        private var running = false

        var isOpening: Bool { lock.withLock { starting } }

        func open(failing: Bool = false) {
            lock.withLock { fails = failing }
            gate.signal()
        }

        func start() throws {
            lock.withLock { starting = true }
            _ = gate.wait(timeout: .now() + 20)
            gate.signal()
            if lock.withLock({ fails }) { throw Refused() }
            lock.withLock { running = true }
        }

        func inputFormat(forBus bus: AVAudioNodeBus) -> AVAudioFormat {
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        }

        func selectInputDevice(uid: String) throws {}
        func installTap(
            onBus bus: AVAudioNodeBus,
            bufferSize: AVAudioFrameCount,
            format: AVAudioFormat?,
            block: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
        ) {}
        func removeTap(onBus bus: AVAudioNodeBus) {}
        func prepare() {}
        func stop() { lock.withLock { running = false } }
        func reset() {}
        var isRunning: Bool { lock.withLock { running } }
        func currentDeviceUID() -> String? { nil }
        var configurationIdentity: AnyObject? { self }
    }

    private struct Rig {
        let hud: HUD
        let recorder: Recorder
        let app: AppDelegate
        let engine: HeldEngine
    }

    private func makeHUD() -> HUD {
        let hud = HUD(offscreen: true)
        hud.debugSetReduceMotion(false)
        hud.material = .black
        hud.actions = HUDActions(stop: {}, cancel: {})
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        return hud
    }

    private func makeRig() -> Rig {
        let previousCatalog = MicrophoneCatalog.cache
        MicrophoneCatalog.cache = CatalogCache(discovery: {
            CatalogCache.Snapshot(
                devices: [MicrophoneDevice(uid: "device", name: "Desk mic")],
                defaultInputUID: "device"
            )
        })
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-opening-card-\(UUID().uuidString)", isDirectory: true)
        let engine = HeldEngine()
        let recorder = Recorder(environment: Recorder.Environment(
            makeEngine: { engine },
            isAuthorized: { true },
            deliver: { MainThreadTick.run($0) }
        ))
        let hud = makeHUD()
        var config = DotConfig.default
        config.provider = ProviderIdentifier.apple
        config.recordingMode = .toggle
        let app = AppDelegate(
            hud: hud,
            recorder: recorder,
            historyURL: root.appendingPathComponent("history.json"),
            readsStoredConfiguration: false,
            configuration: config
        )
        app.microphoneAccess = AppDelegate.MicrophoneAccess(status: { .authorized }, request: { true })
        addTeardownBlock { @MainActor in
            engine.open()
            hud.hide()
            MicrophoneCatalog.cache = previousCatalog
            try? FileManager.default.removeItem(at: root)
        }
        return Rig(hud: hud, recorder: recorder, app: app, engine: engine)
    }

    private func spin(until done: () -> Bool, within seconds: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }

    /// The motion of the card's box on the render server.
    private func arrival(_ hud: HUD) -> CAAnimation? {
        func find(_ layer: CALayer) -> CAAnimation? {
            if layer.sublayers?.contains(where: { $0 is CAGradientLayer }) == true,
               let motion = layer.animation(forKey: "bounds.size") {
                return motion
            }
            return layer.sublayers?.lazy.compactMap(find).first
        }
        return hud.debugShellMotion.shell.layer.flatMap(find)
    }

    /// Presses and leaves the microphone opening.
    private func press(_ rig: Rig, line: UInt = #line) {
        rig.app.recordPressed(from: .keyboard)
        XCTAssertEqual(rig.hud.debugMode, .opening, "the press did not open the card", line: line)
        spin(until: { rig.engine.isOpening })
        XCTAssertTrue(rig.engine.isOpening, "the engine was never asked to start", line: line)
    }

    private func assertGone(_ rig: Rig, _ message: String, line: UInt = #line) {
        XCTAssertFalse(rig.hud.isVisible, "\(message): the card stayed", line: line)
        rig.engine.open()
        spin(until: { !rig.hud.debugPanelVisible && rig.recorder.state == .idle })
        XCTAssertFalse(rig.hud.debugPanelVisible, "\(message): the panel stayed", line: line)
        spin(until: { false }, within: 0.1)
        XCTAssertFalse(rig.hud.isVisible, "\(message): the late answer opened a card", line: line)
        XCTAssertEqual(rig.app.state, .idle, message, line: line)
    }

    // MARK: - The press

    func testThePressMovesTheCardInBeforeTheMicrophoneAnswers() throws {
        let rig = makeRig()
        rig.app.recordPressed(from: .keyboard)

        // Nothing has run since the press: this is its own turn of the main thread.
        XCTAssertEqual(rig.app.state, .starting)
        XCTAssertEqual(rig.hud.debugMode, .opening)
        XCTAssertTrue(rig.hud.debugPanelVisible, "the press left the panel off the screen")
        XCTAssertNotNil(arrival(rig.hud), "the press left the card standing still")

        spin(until: { rig.engine.isOpening && rig.hud.debugAppearanceAtRest })
        XCTAssertTrue(rig.hud.debugAppearanceAtRest, "the card waits for the microphone to arrive")
        XCTAssertEqual(rig.hud.debugMode, .opening, "the card says it records before the microphone runs")
        XCTAssertEqual(rig.app.state, .starting)

        rig.engine.open()
        spin(until: { rig.app.state == .recording })
        XCTAssertEqual(rig.app.state, .recording)
        guard case .recording = rig.hud.debugMode else {
            return XCTFail("the running microphone left the card at \(rig.hud.debugMode)")
        }
        XCTAssertTrue(rig.hud.debugAppearanceAtRest, "the card arrived a second time")
        rig.app.cancelRecordingForTesting()
    }

    func testTheAnswerDoesNotRestartACardOnItsWay() throws {
        let hud = makeHUD()
        defer { hud.hide() }
        hud.showOpening()
        let first = try XCTUnwrap(arrival(hud)).beginTime
        let size = hud.debugModel.cardSize
        let start = hud.debugTakeTheClock()
        hud.debugTick(now: start + 0.1)
        let reached = hud.debugEmergence
        XCTAssertGreaterThan(reached, 0)
        XCTAssertLessThan(reached, 1, "the card had arrived before the answer")

        hud.showRecording(elapsed: "0:00")
        XCTAssertGreaterThanOrEqual(hud.debugEmergence, reached)
        XCTAssertEqual(try XCTUnwrap(arrival(hud)).beginTime, first, "the arrival began again")
        XCTAssertEqual(hud.debugModel.cardSize, size)
    }

    func testTheAnswerDoesNotHoldUpAGlassCardOnItsWay() {
        let hud = makeHUD()
        hud.material = .glass
        defer { hud.hide() }
        hud.showOpening()
        var now = hud.debugTakeTheClock()
        for _ in 0 ..< 6 {
            now += 1.0 / 60
            hud.debugTick(now: now)
        }
        let reached = hud.debugEmergence
        XCTAssertGreaterThan(reached, 0)
        XCTAssertLessThan(reached, 1, "the card had arrived before the answer")

        hud.showRecording(elapsed: "0:00")
        _ = hud.debugTakeTheClock()
        hud.debugTick(now: now + 1.0 / 60)
        XCTAssertGreaterThan(hud.debugEmergence, reached, "the first frame after the answer did not move")
    }

    func testTheOpeningCardIsLaidOutWithoutTheLastTakesClock() {
        let hud = makeHUD()
        defer { hud.hide() }
        hud.showRecording(elapsed: "0:00")
        hud.updateRecording(elapsed: "12:34")
        hud.showOpening()
        XCTAssertEqual(hud.debugFrameModel.elapsedLabel, "0:00")
    }

    // MARK: - A start that comes to nothing

    func testCancelDuringTheStartClosesTheCard() {
        let rig = makeRig()
        press(rig)
        rig.app.cancelRecordingForTesting()
        assertGone(rig, "cancelled")
    }

    func testASecondPressDuringTheStartClosesTheCard() {
        let rig = makeRig()
        press(rig)
        rig.app.recordPressed(from: .keyboard)
        assertGone(rig, "pressed again")
    }

    func testAQuitDuringTheStartClosesTheCard() {
        let rig = makeRig()
        press(rig)
        rig.app.beginQuit()
        XCTAssertFalse(rig.hud.isVisible, "the quit left the card")
        rig.engine.open()
        spin(until: { !rig.hud.debugPanelVisible })
        XCTAssertFalse(rig.hud.debugPanelVisible, "the quit left the panel")
        XCTAssertFalse(rig.hud.isVisible, "the late answer opened a card")
    }

    func testAFailedStartTurnsTheCardIntoTheMessage() {
        let rig = makeRig()
        press(rig)
        rig.engine.open(failing: true)
        spin(until: { rig.app.state == .idle })
        XCTAssertEqual(rig.app.state, .idle)
        guard case .message = rig.hud.debugMode else {
            return XCTFail("the failed start left the card at \(rig.hud.debugMode)")
        }
        XCTAssertTrue(rig.hud.isVisible)
    }

    func testARefusedStartLeavesNoCard() {
        let rig = makeRig()
        rig.recorder.start(deviceUID: nil) { _ in }
        spin(until: { rig.engine.isOpening })
        rig.app.recordPressed(from: .keyboard)
        spin(until: { rig.app.state == .idle })
        XCTAssertEqual(rig.app.state, .idle, "a refused start left the app starting")
        XCTAssertFalse(rig.hud.isVisible, "a refused start left its card")
        rig.recorder.cancel()
    }

    func testARefusedStartLeavesTheTranscriptsChips() {
        let rig = makeRig()
        rig.recorder.start(deviceUID: nil) { _ in }
        spin(until: { rig.engine.isOpening })
        let concise = RewriteVersion(id: 2, origin: .style("concise"), title: "Concise", text: "Send it.", ordinal: 1)
        XCTAssertTrue(rig.app.rewriteRunner.restore(
            original: "Send the report to Priya.",
            saved: RewriteSnapshot(versions: [concise], selectedVersionID: 2),
            configuration: RewriteConfiguration()
        ))
        rig.app.recordPressed(from: .keyboard)
        spin(until: { rig.app.state == .idle })
        XCTAssertNotNil(rig.app.rewriteRunner.card, "a refused start cleared the transcript's rewrite layer")
        rig.recorder.cancel()
    }

    func testOnlyTheOpeningCardIsTakenBack() {
        let hud = makeHUD()
        defer { hud.hide() }
        hud.showOpening()
        hud.showMessage(text: "Something else.", symbol: "info.circle")
        hud.dismissOpening()
        XCTAssertTrue(hud.isVisible, "a card that replaced the opening one was closed")
    }

    // MARK: - What the card claims

    func testTheOpeningCardDrawsNothingThatSaysItRecords() throws {
        let hud = makeHUD()
        defer { hud.hide() }

        /// How far the brightness of the pixels spreads in the part left of
        /// Cancel, and in Cancel's own.
        func spread() throws -> (claims: Double, cancel: Double) {
            spin(until: { hud.debugAppearanceAtRest && hud.debugShellMotion.isSettled })
            spin(until: { false }, within: 0.3)
            // The server of a hosted runner can go on handing out an old picture
            // of a window off every display. A mark added now shows whether this
            // one is new.
            let mark = CALayer()
            mark.frame = CGRect(x: 0, y: 0, width: 10, height: 10)
            mark.backgroundColor = CGColor(red: 1, green: 0, blue: 0, alpha: 1)
            hud.debugPanel.contentView?.layer?.addSublayer(mark)
            CATransaction.flush()
            defer {
                mark.removeFromSuperlayer()
                CATransaction.flush()
            }
            let picture = try XCTUnwrap(WindowCapture.capture(hud.debugPanel))
            try WindowCapture.requireUsableCapture(picture, expectedScale: Int(picture.scale.rounded()))
            let corner = Int(5 * picture.scale)
            let shown = [corner, picture.height - 1 - corner].map { picture.pixel(corner, $0) }
            try XCTSkipUnless(
                shown.contains { $0.0 > 150 && $0.1 < 100 },
                "the window server returned an old picture of the window"
            )
            let card = hud.debugCardFrame
            let window = hud.debugPanel.frame
            let cancelX = card.maxX - HUDTheme.padding - HUDTheme.actionSize
            func range(_ from: CGFloat, _ to: CGFloat) -> Double {
                let box = WindowCapture.Rect.points(
                    CGRect(x: from - window.minX, y: window.maxY - card.midY - 11, width: to - from, height: 22),
                    scale: picture.scale
                )
                var low = 255.0, high = 0.0
                for y in box.y ..< box.y + box.height {
                    for x in box.x ..< box.x + box.width {
                        let (red, green, blue) = picture.pixel(x, y)
                        low = min(low, red, green, blue)
                        high = max(high, red, green, blue)
                    }
                }
                return high - low
            }
            return (range(card.minX + HUDTheme.padding, cancelX - 2), range(cancelX, cancelX + HUDTheme.actionSize))
        }

        hud.showOpening()
        let opening = try spread()
        XCTAssertLessThan(opening.claims, 12, "the opening card draws something besides Cancel")
        XCTAssertGreaterThan(opening.cancel, 60, "the opening card has no Cancel")

        hud.showRecording(elapsed: "0:00")
        let recording = try spread()
        XCTAssertGreaterThan(recording.claims, 100, "the check cannot see what a recording draws")
    }

    func testTheOpeningCardOffersOnlyCancel() {
        let hud = makeHUD()
        defer { hud.hide() }
        hud.showOpening()
        spin(until: { hud.debugAppearanceAtRest })
        let card = hud.debugCardFrame
        let cancel = CGPoint(x: card.maxX - HUDTheme.padding - HUDTheme.actionSize / 2, y: card.midY)
        let stop = CGPoint(x: cancel.x - HUDTheme.actionSize - 4, y: card.midY)

        hud.debugUpdatePointer(at: cancel)
        XCTAssertEqual(hud.debugModel.hoveredAction, .cancel)
        hud.debugUpdatePointer(at: stop)
        XCTAssertNil(hud.debugModel.hoveredAction, "a Stop nobody can see answers the pointer")

        hud.showRecording(elapsed: "0:00")
        hud.debugUpdatePointer(at: stop)
        XCTAssertEqual(hud.debugModel.hoveredAction, .stop)
    }

    // MARK: - The log's numbers

    func testAStartReportsItsStepsInOrder() throws {
        let rig = makeRig()
        press(rig)
        spin(until: { false }, within: 0.05)
        rig.engine.open()
        spin(until: { rig.app.state == .recording })
        let timing = try XCTUnwrap(rig.recorder.lastStartTiming)
        XCTAssertEqual(timing.steps.map(\.name), ["select", "format", "tap", "prepare", "start"])
        let times = timing.steps.map(\.milliseconds)
        XCTAssertEqual(times, times.sorted())
        XCTAssertGreaterThanOrEqual(times[4] - times[3], 40, "the wait inside the engine's start is not in its step")
        XCTAssertLessThanOrEqual(times[4], timing.engineMilliseconds + 1)
        rig.app.cancelRecordingForTesting()
    }
}

import AppKit
import DotCore
import SwiftUI
import XCTest
@testable import Dot

/// What the card does at Stop when live words are on it.
@MainActor
final class HUDLiveStopTests: XCTestCase {
    private static let words = "Send the Q3 numbers to Priya before the standup, and copy me on the reply."

    private func makeHUD() -> HUD {
        XCTAssertTrue(FontFixture.register())
        let hud = HUD(offscreen: true)
        hud.debugSetReduceMotion(false)
        hud.material = .black
        hud.actions = HUDActions(stop: {}, cancel: {}, copy: {}, paste: {}, history: {}, settings: {}, close: {})
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        addTeardownBlock { @MainActor in hud.hide() }
        return hud
    }

    private func spin(until done: () -> Bool = { false }, within seconds: TimeInterval = 0.4) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }

    private func views<V: NSView>(_ type: V.Type, under root: NSView) -> [V] {
        var found = (root as? V).map { [$0] } ?? []
        for child in root.subviews { found += views(type, under: child) }
        return found
    }

    private func record(_ hud: HUD, words: String?) {
        hud.showRecording(elapsed: "0:00")
        if let words { hud.showLiveText(words) }
        spin(until: { hud.debugAppearanceAtRest && hud.debugShellMotion.isSettled }, within: 5)
        spin(within: 0.2)
    }

    func testStoppingWithLiveWordsKeepsTheCardsSizeAndItsWords() throws {
        let hud = makeHUD()
        record(hud, words: Self.words)
        let before = try XCTUnwrap(views(NSScrollView.self, under: hud.debugRootView).first, "no live text")

        hud.showTranscribing()

        XCTAssertEqual(hud.debugMode, .working)
        XCTAssertEqual(hud.debugModel.cardSize, HUDState.liveCard.size, "the card shrank at Stop")
        XCTAssertEqual(hud.debugModel.liveText, Self.words, "the words left the card at Stop")
        XCTAssertEqual(hud.debugWordsOpacity, 1, accuracy: 0.001, "the kept words faded out and in again")
        spin(within: 0.3)
        let after = try XCTUnwrap(views(NSScrollView.self, under: hud.debugRootView).first, "no live text")
        XCTAssertTrue(before === after, "the words were laid out again, which can show their top for a frame")
        XCTAssertTrue(
            views(LiveVisualizerNSView.self, under: hud.debugRootView).isEmpty,
            "the meter is still on the card after Stop"
        )
    }

    func testStoppingWithoutLiveWordsShowsTheCompactCard() {
        let hud = makeHUD()
        record(hud, words: nil)

        hud.showTranscribing()

        XCTAssertEqual(
            hud.debugModel.cardSize,
            CGSize(width: HUDState.recordingWidth, height: HUDState.recordingHeight)
        )
        XCTAssertEqual(hud.debugModel.liveText, "")
    }

    func testTheTranscriptStillReplacesTheKeptWords() {
        let hud = makeHUD()
        record(hud, words: Self.words)
        hud.showTranscribing()

        hud.showTranscript(text: "Done.", delivery: .pasted, elapsed: "0:04", destination: "Notes")

        XCTAssertEqual(hud.debugModel.liveText, "")
        XCTAssertEqual(hud.debugModel.cardSize, HUD.transcriptSize(text: "Done."))
    }

    /// The pointer finds the cancel button in the header, not in the middle of
    /// the taller card.
    func testTheCancelButtonIsFoundInTheHeaderOfTheKeptCard() throws {
        let hud = makeHUD()
        record(hud, words: Self.words)
        hud.showTranscribing()
        spin(within: 0.3)
        let card = hud.debugCardFrame
        let x = card.maxX - HUDTheme.padding - HUDTheme.actionSize / 2

        hud.debugUpdatePointer(at: CGPoint(x: x, y: card.maxY - HUDState.headerHeight / 2))

        XCTAssertEqual(hud.debugModel.hoveredAction, .cancel)
    }

    /// The pictures of the two cards a stop can show. Written for review when
    /// DOT_STOP_PATH_DIR names a directory.
    func testTheTranscribingCardShowsTheKeptWordsUnderItsHeader() throws {
        let live = try HUDPreview.render(state: .live, showsShadow: false)
        let kept = try HUDPreview.render(state: .transcribingLive, showsShadow: false)
        let compact = try HUDPreview.render(state: .transcribing, showsShadow: false)

        XCTAssertEqual(kept.pixelsWide, live.pixelsWide)
        XCTAssertEqual(kept.pixelsHigh, live.pixelsHigh)
        let inset = Int(HUD.shadowPadding) * 2
        let bodyTop = inset + Int(HUDState.headerHeight) * 2
        let bodyBottom = inset + Int(HUDState.liveHeight - 6) * 2
        var differing = 0
        var bright = 0
        for y in bodyTop..<bodyBottom {
            for x in stride(from: inset + 40, to: live.pixelsWide - inset - 40, by: 2) {
                let one = try XCTUnwrap(live.colorAt(x: x, y: y))
                let other = try XCTUnwrap(kept.colorAt(x: x, y: y))
                if one.redComponent > 0.3 { bright += 1 }
                if abs(one.redComponent - other.redComponent) > 0.1 { differing += 1 }
            }
        }
        XCTAssertGreaterThan(bright, 200, "the live card drew no words to keep")
        XCTAssertLessThan(differing, bright / 50, "the words moved or changed at Stop")

        guard let path = ProcessInfo.processInfo.environment["DOT_STOP_PATH_DIR"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, image) in [("live", live), ("transcribing-live", kept), ("transcribing", compact)] {
            try XCTUnwrap(image.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("stop-\(name).png"))
        }
    }

    // MARK: - The prepared card and an early delivery

    private struct Turn {
        let preparedAtFrame: Int?
        let instructions: UInt64
        let cpuMicroseconds: Double
    }

    private func retiredInstructions() -> UInt64 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? info.ri_instructions : 0
    }

    /// One stop whose words arrive `delay` seconds later, on a clock the test
    /// owns. The turn that is measured hands the words to the card and draws it.
    private func deliveryTurn(words: String?, delay: Double, dropsPreparedCard: Bool) -> Turn {
        let hud = makeHUD()
        record(hud, words: words)
        hud.showTranscribing()
        var now = hud.debugTakeTheClock()
        var preparedAtFrame: Int?
        for frame in 1...Int((delay * 60).rounded()) {
            now += 1.0 / 60
            hud.debugTick(now: now)
            RunLoop.current.run(mode: .default, before: Date())
            if preparedAtFrame == nil, hud.debugModel.preparedTranscript != nil { preparedAtFrame = frame }
        }
        if dropsPreparedCard { hud.debugModel.preparedTranscript = nil }
        hud.debugRootView.layoutSubtreeIfNeeded()
        RunLoop.current.run(mode: .default, before: Date())

        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let instructions = retiredInstructions()
        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04", destination: "Notes")
        hud.debugRootView.layoutSubtreeIfNeeded()
        CATransaction.flush()
        RunLoop.current.run(mode: .default, before: Date())
        let turn = Turn(
            preparedAtFrame: preparedAtFrame,
            instructions: retiredInstructions() &- instructions,
            cpuMicroseconds: Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- cpu) / 1_000
        )
        hud.hide()
        return turn
    }

    /// Measurement, not a gate: written when DOT_STOP_PATH_DIR names a directory.
    func testWhatAnEarlyDeliveryCostsWithAndWithoutThePreparedCard() throws {
        guard let path = ProcessInfo.processInfo.environment["DOT_STOP_PATH_DIR"] else {
            throw XCTSkip("DOT_STOP_PATH_DIR is not set")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var rows = ["card\tdelay_s\tprepared_card\trun\tprepared_at_frame\tprocess_instructions\tmain_thread_cpu_us"]
        _ = deliveryTurn(words: nil, delay: 0.6, dropsPreparedCard: false)
        for run in 1...9 {
            for delay in [0.3, 0.45, 0.6] {
                for (card, words) in [("kept-words", Self.words as String?), ("compact", nil)] {
                    for drops in [false, true] {
                        let turn = deliveryTurn(words: words, delay: delay, dropsPreparedCard: drops)
                        rows.append([
                            card, "\(delay)", drops ? "dropped" : "as-built", "\(run)",
                            turn.preparedAtFrame.map(String.init) ?? "none",
                            "\(turn.instructions)", String(format: "%.0f", turn.cpuMicroseconds),
                        ].joined(separator: "\t"))
                    }
                }
            }
        }
        try (rows.joined(separator: "\n") + "\n")
            .write(to: directory.appendingPathComponent("stop-delivery-turn.tsv"), atomically: true, encoding: .utf8)
    }
}

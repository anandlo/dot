import AppKit
import DotCore
import QuartzCore
import XCTest
@testable import Dot

/// At delivery, live words already on the Black card stay visible until the
/// commit that carries the new transcript layout: no empty frame, no fade from
/// zero. All other card changes keep their original lead.
@MainActor
final class HUDWordsStayTests: XCTestCase {
    private static let words = "Send the Q3 numbers to Priya before the standup, and copy me on the "
        + "reply so the thread stays in one place for the finance review next week."

    override func setUp() async throws {
        XCTAssertTrue(FontFixture.register())
    }

    private func makeHUD() -> HUD {
        let hud = HUD(offscreen: true)
        hud.debugSetReduceMotion(false)
        hud.material = .black
        hud.dwell = 60
        hud.actions = HUDActions(
            stop: {}, cancel: {}, copy: {}, paste: {}, history: {}, settings: {}, close: {}, rewrite: { _ in }
        )
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        addTeardownBlock { @MainActor in hud.hide() }
        return hud
    }

    private func spin(until done: () -> Bool = { false }, within seconds: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }

    private func startTakeWithLiveWords(_ hud: HUD) {
        hud.showRecording(elapsed: "0:00")
        spin(until: { hud.debugAppearanceAtRest && hud.debugShellMotion.isSettled })
        hud.showLiveText(Self.words)
        spin(until: { hud.debugAppearanceAtRest })
        hud.showTranscribing()
        spin(until: { hud.debugAppearanceAtRest })
    }

    func testLiveWordsStayVisibleAtDelivery() throws {
        let hud = makeHUD()
        startTakeWithLiveWords(hud)
        XCTAssertFalse(hud.debugShellMotion.contentWaits, "the transcribing card was hiding its words")
        let holder = try XCTUnwrap(hud.debugShellMotion.holder.layer)
        XCTAssertEqual(holder.opacity, 1, "the words were not visible before delivery")

        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:12", destination: "Notes")
        XCTAssertFalse(hud.debugShellMotion.contentWaits, "the words were hidden at delivery")
        XCTAssertEqual(holder.opacity, 1, "the words faded from zero at delivery")
        spin(until: { hud.debugShellMotion.isSettled })
        XCTAssertEqual(holder.opacity, 1, "the words faded after delivery")
    }

    /// A second display with different notch geometry, matching
    /// `HUDShellMotionTests.otherNotch`.
    private static let otherNotch = HUDEmergence.Screen(
        frame: CGRect(x: -24_000, y: -20_000, width: 1728, height: 1117),
        visibleFrame: CGRect(x: -24_000, y: -20_000, width: 1728, height: 1079),
        safeTop: 38,
        leftArea: CGRect(x: -24_000, y: -20_000, width: 764, height: 38),
        rightArea: CGRect(x: -23_036, y: -20_000, width: 764, height: 38)
    )

    /// R1: an empty transcript becomes a message, which takes the original
    /// hidden-content lead even when live words were on the working card.
    func testEmptyTextAfterLiveWordsTakesTheMessagePath() throws {
        let hud = makeHUD()
        startTakeWithLiveWords(hud)
        hud.showTranscript(text: "  ", delivery: .pasted, elapsed: "0:12")
        XCTAssertTrue(hud.debugShellMotion.contentWaits, "the message did not wait for its layout")
        spin(until: { hud.debugShellMotion.isSettled })
    }

    /// R2: words that arrive while the working card is still opening or fading
    /// in keep the original hidden-content lead, so nothing jumps to full.
    func testWordsWhileOpeningKeepTheOriginalLead() throws {
        let hud = makeHUD()
        hud.showRecording(elapsed: "0:00")
        hud.showLiveText(Self.words)
        hud.showTranscribing()
        XCTAssertFalse(hud.debugAppearanceAtRest, "the card was already at rest")
        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:12", destination: "Notes")
        XCTAssertTrue(hud.debugShellMotion.contentWaits, "content appeared before the card had settled")
        spin(until: { hud.debugShellMotion.isSettled })
    }

    /// R3: a screen move or material change right after delivery must not
    /// replay a fade from zero on the kept words.
    func testKeptWordsSurviveScreenMoveAndMaterialChange() throws {
        let moved = makeHUD()
        startTakeWithLiveWords(moved)
        moved.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:12", destination: "Notes")
        let movedHolder = try XCTUnwrap(moved.debugShellMotion.holder.layer)
        moved.debugPlace(on: Self.otherNotch)
        var lowestOpacity: Float = 1
        let deadline = Date().addingTimeInterval(0.2)
        while Date() < deadline {
            lowestOpacity = min(lowestOpacity, movedHolder.presentation()?.opacity ?? movedHolder.opacity)
            spin(within: 0.01)
        }
        XCTAssertGreaterThanOrEqual(lowestOpacity, 0.95, "a screen move replayed a fade from zero")

        let glass = makeHUD()
        startTakeWithLiveWords(glass)
        glass.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:12", destination: "Notes")
        glass.material = .glass
        var lowestContent: Double = 1
        let glassDeadline = Date().addingTimeInterval(0.2)
        while Date() < glassDeadline {
            lowestContent = min(lowestContent, glass.debugFrameModel.content)
            spin(within: 0.01)
        }
        XCTAssertGreaterThanOrEqual(lowestContent, 0.99, "the material change faded the words")
    }

    func testOtherCardsStillHideContentOnLead() throws {
        let hud = makeHUD()
        hud.showRecording(elapsed: "0:00")
        spin(until: { hud.debugShellMotion.isSettled })
        hud.showMessage(text: "Nothing was heard.", symbol: "waveform.slash")
        XCTAssertTrue(hud.debugShellMotion.contentWaits, "a message no longer waits for its layout")
        spin(until: { hud.debugShellMotion.isSettled })

        let other = makeHUD()
        other.showTranscribing()
        spin(until: { other.debugShellMotion.isSettled })
        other.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
        XCTAssertTrue(other.debugShellMotion.contentWaits, "a no-live transcript no longer waits for its layout")
    }
}

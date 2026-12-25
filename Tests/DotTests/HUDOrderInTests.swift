import AppKit
import DotCore
import XCTest
@testable import Dot

/// Ordering the hidden panel in, which must not have AppKit search the card for
/// a first responder, and must leave the keyboard working afterwards.
@MainActor
final class HUDOrderInTests: XCTestCase {
    private static let words = "Send the Q3 numbers to Priya before the standup, and copy me on the reply."

    private func makeHUD() -> HUD {
        XCTAssertTrue(FontFixture.register())
        let hud = HUD(offscreen: true)
        hud.debugSetReduceMotion(true)
        hud.material = .black
        hud.dwell = 60
        hud.actions = HUDActions(
            stop: {}, cancel: {}, copy: {}, paste: {}, history: {}, settings: {},
            beginInlineEdit: { [weak hud] target in
                hud?.beginInlineEditing(target)
                return true
            },
            close: {}
        )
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

    private func orderOut(_ hud: HUD) {
        hud.hide()
        spin(until: { !hud.debugPanelVisible }, within: 3)
        XCTAssertFalse(hud.debugPanelVisible, "the panel is still in, so the next card does not order it in")
    }

    private func textView(under root: NSView) -> HUDTranscriptNSTextView? {
        (root as? HUDTranscriptNSTextView) ?? root.subviews.lazy.compactMap { self.textView(under: $0) }.first
    }

    private func keyViews(_ view: NSView) -> [NSView] {
        (view.canBecomeKeyView ? [view] : []) + view.subviews.flatMap(keyViews)
    }

    func testOrderingTheHiddenPanelInAsksNoViewForTheKeyboard() {
        let hud = makeHUD()
        let cards: [() -> Void] = [
            { hud.showRecording(elapsed: "0:00") },
            { hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04") },
            { hud.showMessage(text: "Recording cancelled.", symbol: "xmark.circle") },
        ]
        for (index, show) in cards.enumerated() {
            let before = hud.debugFirstResponderAsks
            show()
            XCTAssertEqual(hud.debugFirstResponderAsks, before, "card \(index) was searched as it came in")
            XCTAssertTrue(hud.debugPanelVisible)
            XCTAssertTrue(
                hud.debugPanel.firstResponder === hud.debugPanel,
                "card \(index) left the focus on \(String(describing: hud.debugPanel.firstResponder))"
            )
            spin()
            orderOut(hud)
        }
    }

    func testAfterAnOrderInTheKeyboardWorksAsBefore() throws {
        let hud = makeHUD()
        for round in 0..<2 {
            hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
            spin(within: 0.6)
            let panel = hud.debugPanel
            let words = try XCTUnwrap(textView(under: hud.debugRootView))
            let content = try XCTUnwrap(panel.contentView)
            XCTAssertTrue(panel.firstResponder === panel, "round \(round): something was focused by coming in")
            XCTAssertEqual(keyViews(content), [words], "round \(round): the key view loop is not the words alone")
            XCTAssertTrue(words.beginEditingIfAllowed(), "round \(round)")
            XCTAssertTrue(panel.firstResponder === words, "round \(round): the words did not take the keyboard")
            XCTAssertTrue(panel.allowsKey)
            panel.selectKeyView(following: words)
            XCTAssertTrue(panel.firstResponder === words, "round \(round): Tab's walk left the words")
            orderOut(hud)
        }
    }
}

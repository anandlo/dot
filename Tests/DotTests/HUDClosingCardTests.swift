import AppKit
import DotCore
import QuartzCore
import SwiftUI
import XCTest
@testable import Dot

/// What the card shows while it goes back into the notch, and what the card
/// that takes its place starts with.
@MainActor
final class HUDClosingCardTests: XCTestCase {
    private static let words = "Send the Q3 numbers to Priya before the standup, and copy me on the reply."

    private func makeHUD() -> HUD {
        AccessibleWords.listen(in: self)
        XCTAssertTrue(FontFixture.register())
        let hud = HUD(offscreen: true)
        hud.debugSetReduceMotion(false)
        hud.material = .black
        hud.actions = HUDActions(
            stop: {}, cancel: {}, copy: {}, paste: {}, history: {}, settings: {}, close: {}, rewrite: { _ in }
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

    /// A transcript card with its row of styles, at rest.
    private func showCardWithRow(_ hud: HUD) {
        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04", destination: "Notes")
        hud.setRewrite(RewriteCard(original: Self.words, choices: RewriteStyle.builtIns, destination: "Notes"))
        spin(within: 0.9)
    }

    // MARK: - The closing card

    func testAClosingCardKeepsWhatItShowed() throws {
        let hud = makeHUD()
        // What the app does when the card is hidden: the runner is reset, and
        // it tells the card that the take has no styles any more.
        hud.onHide = { [weak hud] in hud?.setRewrite(nil) }
        showCardWithRow(hud)
        let size = hud.debugModel.cardSize
        XCTAssertNotNil(HUD.chipRowScrollView(in: hud.debugRootView), "the card has no row, so the test proves nothing")

        hud.hide()
        spin(within: 0.05)

        XCTAssertNotNil(hud.debugModel.rewrite, "the closing card lost its styles")
        XCTAssertEqual(hud.debugModel.cardSize, size, "the closing card changed size")
        XCTAssertNotNil(HUD.chipRowScrollView(in: hud.debugRootView), "the closing card lost its row")
    }

    /// A pointer event that was already queued arrives after `hide()`.
    func testAQueuedPointerEventDoesNotGiveTheClosingCardTheMouse() {
        let hud = makeHUD()
        showCardWithRow(hud)
        let card = hud.debugCardFrame
        let point = CGPoint(x: card.midX, y: card.midY)
        hud.debugUpdatePointer(at: point)
        XCTAssertFalse(hud.debugPanel.ignoresMouseEvents, "the card never takes the mouse, so the test proves nothing")

        hud.hide()
        hud.debugUpdatePointer(at: point)

        XCTAssertTrue(hud.debugPanel.ignoresMouseEvents, "a closing card takes clicks")
    }

    func testAClosingCardCannotBeReadOrClicked() throws {
        let hud = makeHUD()
        showCardWithRow(hud)
        XCTAssertTrue(
            AccessibleWords.of(hud.debugRootView).contains("Close"),
            "the walk does not reach the card's buttons, so the test proves nothing"
        )

        hud.hide()
        spin(within: 0.05)

        XCTAssertEqual(AccessibleWords.of(hud.debugRootView), [], "VoiceOver can still read the closing card")
        XCTAssertTrue(hud.debugPanel.ignoresMouseEvents, "the closing card still takes clicks")
        XCTAssertFalse(hud.debugPanel.canBecomeKey, "the closing card can still take the keyboard")
    }

    func testTheCardIsReadableAgainWhenItIsShownAgain() throws {
        let hud = makeHUD()
        showCardWithRow(hud)
        hud.hide()
        spin(within: 0.05)
        showCardWithRow(hud)
        XCTAssertTrue(AccessibleWords.of(hud.debugRootView).contains("Close"))
    }

    func testTheCardIsEmptiedOnceItIsGone() throws {
        let hud = makeHUD()
        showCardWithRow(hud)
        hud.hide()
        spin(until: { !hud.debugPanelVisible }, within: 5)
        XCTAssertFalse(hud.debugPanelVisible)
        XCTAssertNil(hud.debugModel.rewrite)
    }

    func testAClosingMessageKeepsItsButtonUntilItIsGone() throws {
        let hud = makeHUD()
        hud.showMessage(text: "Dot cannot paste.", action: "Open Settings") {}
        spin(within: 0.6)
        hud.hide()
        spin(within: 0.05)
        XCTAssertNotNil(hud.debugMessageAction, "the closing message lost its button")
        spin(until: { !hud.debugPanelVisible }, within: 5)
        XCTAssertNil(hud.debugMessageAction)
    }

    // MARK: - The card that takes its place

    /// Leaves everything a card can hold on a transcript card, and hides it.
    private func hideAFullCard(_ hud: HUD) {
        hud.showTranscript(
            text: Self.words, delivery: .pasted, elapsed: "0:04", destination: "Notes",
            grammar: .commit, grammarWasLong: true
        )
        hud.setRewrite(RewriteCard(original: Self.words, choices: RewriteStyle.builtIns, destination: "Notes"))
        spin(within: 0.9)
        hud.debugModel.hoveredAction = .close
        hud.showActionFeedback(for: .copy, outcome: .copied)
        hud.hide()
        spin(within: 0.05)
    }

    private func assertNothingOfTheLastCard(_ hud: HUD, _ message: String, line: UInt = #line) {
        XCTAssertNil(hud.debugModel.rewrite, "\(message): styles", line: line)
        XCTAssertNil(hud.debugGrammar, "\(message): grammar", line: line)
        XCTAssertFalse(hud.debugGrammarWasLong, "\(message): grammar length", line: line)
        XCTAssertNil(hud.debugModel.hoveredAction, "\(message): hover", line: line)
        XCTAssertNil(hud.debugModel.actionFeedback, "\(message): feedback", line: line)
        XCTAssertNil(hud.debugMessageAction, "\(message): message button", line: line)
    }

    func testATranscriptThatTakesTheClosingCardsPlaceStartsEmpty() {
        let hud = makeHUD()
        hideAFullCard(hud)
        hud.showTranscript(text: "Another take.", delivery: .copied, elapsed: "0:02")
        assertNothingOfTheLastCard(hud, "transcript")
    }

    func testARecordingThatTakesTheClosingCardsPlaceStartsEmpty() {
        let hud = makeHUD()
        hideAFullCard(hud)
        hud.showRecording(elapsed: "0:00")
        assertNothingOfTheLastCard(hud, "recording")
    }

    func testAMessageThatTakesTheClosingCardsPlaceStartsEmpty() {
        let hud = makeHUD()
        hideAFullCard(hud)
        hud.showMessage(text: "Recording cancelled.", symbol: "xmark.circle")
        assertNothingOfTheLastCard(hud, "message")
    }

    /// The styles the runner publishes for the new take reach it.
    func testTheNewCardTakesItsOwnStyles() {
        let hud = makeHUD()
        hideAFullCard(hud)
        showCardWithRow(hud)
        XCTAssertEqual(hud.debugModel.rewrite?.original, Self.words)
    }

    // MARK: - What hides itself on a card that stays up

    /// The row stays mounted under a note. Nothing around the card may make it
    /// readable again.
    func testTheChipsUnderANoteAreNotRead() {
        let hud = makeHUD()
        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04", destination: "Notes")
        var card = RewriteCard(original: Self.words, choices: RewriteStyle.builtIns, destination: "Notes")
        hud.setRewrite(card)
        spin(within: 0.9)
        let style = RewriteStyle.builtIns[0].title
        XCTAssertTrue(
            AccessibleWords.of(hud.debugRootView).contains(style),
            "the walk does not reach the chips, so the test proves nothing"
        )

        card.note = "Dot could not reach the service."
        hud.setRewrite(card)
        spin(within: 0.6)

        XCTAssertFalse(AccessibleWords.of(hud.debugRootView).contains(style), "VoiceOver reads the covered chips")
    }

    /// The opening card says nothing about a recording that has not started.
    func testTheOpeningCardIsNotReadAsARecording() {
        let hud = makeHUD()
        hud.showOpening()
        spin(within: 0.6)
        XCTAssertEqual(AccessibleWords.of(hud.debugRootView), ["Cancel recording"], "there is nothing to stop yet")

        hud.showRecording(elapsed: "0:00")
        spin(within: 0.6)
        let live = AccessibleWords.of(hud.debugRootView)
        XCTAssertTrue(live.contains("Stop recording"), "the walk never hears it, so the test proves nothing: \(live)")
    }

    // MARK: - The pointer monitors

    func testTheMonitorsAreInstalledOnceForAllTheCardsOfOnePresentation() {
        let hud = makeHUD()
        hud.showRecording(elapsed: "0:00")
        hud.showTranscribing()
        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04")
        hud.showMessage(text: "Recording cancelled.", symbol: "xmark.circle")
        XCTAssertTrue(hud.debugPointerTrackingInstalled)
        XCTAssertEqual(hud.debugPointerTrackingInstallCount, 1, "a change of card reinstalled the monitors")
        hud.hide()
        XCTAssertFalse(hud.debugPointerTrackingInstalled)
        hud.showRecording(elapsed: "0:00")
        XCTAssertEqual(hud.debugPointerTrackingInstallCount, 2)
    }
}

/// The labels VoiceOver can reach under a view.
@MainActor
enum AccessibleWords {
    /// SwiftUI builds its accessibility tree only for an app that says an
    /// assistive client is listening, which VoiceOver does with this attribute.
    static func listen(in test: XCTestCase) {
        set(true)
        test.addTeardownBlock { @MainActor in set(false) }
    }

    private static func set(_ listening: Bool) {
        // By selector: the replacement protocol has no setter for this one.
        NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"),
            with: NSNumber(value: listening), with: "AXEnhancedUserInterface")
    }

    static func of(_ root: Any) -> [String] {
        guard let element = root as? NSObject else { return [] }
        if let view = element as? NSView, view.isHidden || view.isAccessibilityHidden() { return [] }
        var words: [String] = []
        if element.responds(to: #selector(NSAccessibilityProtocol.accessibilityLabel)),
           let label = element.value(forKey: "accessibilityLabel") as? String, !label.isEmpty {
            words.append(label)
        }
        if element.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)),
           let children = element.value(forKey: "accessibilityChildren") as? [Any] {
            words += children.flatMap(of)
        }
        return words
    }
}

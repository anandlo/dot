import AppKit
import DotCore
import QuartzCore
import SwiftUI
import XCTest
@testable import Dot

/// The transcript card that is built under the transcribing card, unseen, so
/// that the words land in a card that is already there.
@MainActor
final class HUDPreparedCardTests: XCTestCase {
    private static let words = "Send the Q3 numbers to Priya before the standup, and copy me on the reply."

    override func setUp() async throws {
        if #unavailable(macOS 15.0) { throw XCTSkip("nothing is prepared before macOS 15") }
    }

    private func makeHUD(styles: [RewriteStyle] = RewriteStyle.builtIns) -> HUD {
        AccessibleWords.listen(in: self)
        XCTAssertTrue(FontFixture.register())
        let hud = HUD(offscreen: true)
        hud.debugSetReduceMotion(false)
        hud.material = .black
        hud.dwell = 60
        hud.actions = HUDActions(
            stop: {}, cancel: {}, copy: {}, paste: {}, history: {}, settings: {}, close: {}, rewrite: { _ in }
        )
        hud.expectedRewriteStyles = { styles }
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

    /// A recording card at rest, the state Stop is pressed in.
    private func record(_ hud: HUD) {
        hud.showRecording(elapsed: "0:00")
        spin(until: { hud.debugAppearanceAtRest && hud.debugShellMotion.isSettled }, within: 5)
    }

    /// The transcribing card, resting long enough to have prepared the next one.
    private func transcribe(_ hud: HUD, file: StaticString = #filePath, line: UInt = #line) {
        record(hud)
        hud.showTranscribing()
        spin(until: { hud.debugModel.preparedTranscript != nil }, within: 5)
        XCTAssertNotNil(hud.debugModel.preparedTranscript, "nothing was prepared", file: file, line: line)
        spin(within: 0.3)
    }

    private func deliver(_ hud: HUD, text: String = HUDPreparedCardTests.words) {
        hud.showTranscript(text: text, delivery: .pasted, elapsed: "0:04", destination: "Notes")
        hud.setRewrite(RewriteCard(original: text, choices: RewriteStyle.builtIns, destination: "Notes"))
    }

    private func views<V: NSView>(_ type: V.Type, under root: NSView) -> [V] {
        var found = (root as? V).map { [$0] } ?? []
        for child in root.subviews { found += views(type, under: child) }
        return found
    }

    private func textViews(_ hud: HUD) -> [HUDTranscriptNSTextView] {
        views(HUDTranscriptNSTextView.self, under: hud.debugRootView)
    }

    /// Which view answers a click, at every point of a grid over the panel.
    private func hits(_ hud: HUD) throws -> [ObjectIdentifier?] {
        let content = try XCTUnwrap(hud.debugPanel.contentView)
        var found: [ObjectIdentifier?] = []
        for x in stride(from: CGFloat(4), to: content.bounds.width, by: 8) {
            for y in stride(from: CGFloat(4), to: content.bounds.height, by: 8) {
                found.append(content.hitTest(CGPoint(x: x, y: y)).map(ObjectIdentifier.init))
            }
        }
        return found
    }

    private func keyViews(_ hud: HUD) throws -> Set<ObjectIdentifier> {
        let content = try XCTUnwrap(hud.debugPanel.contentView)
        return Set(views(NSView.self, under: content).filter(\.canBecomeKeyView).map(ObjectIdentifier.init))
    }

    // MARK: - When it is built

    /// The clock is the test's, so what is true when the card is built can be
    /// read on the frame that built it.
    func testTheCardIsPreparedOnlyOnceTheTranscribingCardRests() {
        let hud = makeHUD()
        record(hud)
        hud.showTranscribing()
        var now = hud.debugTakeTheClock()
        XCTAssertNil(hud.debugModel.preparedTranscript, "the card was built in the turn that stopped")

        var frames = 0
        while hud.debugModel.preparedTranscript == nil, frames < 180 {
            now += 1.0 / 60
            frames += 1
            hud.debugTick(now: now)
        }

        XCTAssertNotNil(hud.debugModel.preparedTranscript, "nothing was prepared in three seconds")
        XCTAssertTrue(hud.debugAppearanceAtRest, "the card was built while the appearance moved")
        XCTAssertTrue(hud.debugShellMotion.isSettled, "the card was built while the shape moved")
        XCTAssertGreaterThan(frames, 10, "the card was built before the entrance could have ended")
    }

    func testTheFrameLoopStillSleepsUnderTheRestingCard() {
        let hud = makeHUD()
        hud.debugSleepsOffscreen = true
        transcribe(hud)
        spin(until: { hud.debugLoopSleeps }, within: 5)
        XCTAssertTrue(hud.debugLoopSleeps, "the prepared card keeps the loop awake")
        for textView in textViews(hud) {
            XCTAssertNil(textView.enclosingScrollView?.layer?.animationKeys(), "the prepared card animates")
        }
    }

    // MARK: - What it is until the words arrive

    func testNothingOfThePreparedCardCanBeSeenReadClickedOrFocused() throws {
        let hud = makeHUD()
        record(hud)
        hud.showTranscribing()
        // The card as it is before the next one is built.
        spin(within: 0.05)
        XCTAssertNil(hud.debugModel.preparedTranscript)
        let words = AccessibleWords.of(hud.debugRootView)
        let clicks = try hits(hud)
        let keys = try keyViews(hud)
        let focus = hud.debugPanel.firstResponder

        spin(until: { hud.debugModel.preparedTranscript != nil }, within: 5)
        spin(within: 0.3)

        let textView = try XCTUnwrap(textViews(hud).first, "no card was built, so the test proves nothing")
        XCTAssertTrue(textView.isHiddenOrHasHiddenAncestor, "the prepared text is on screen")
        XCTAssertEqual(AccessibleWords.of(hud.debugRootView), words, "VoiceOver can read the prepared card")
        XCTAssertEqual(try hits(hud), clicks, "the prepared card takes clicks")
        XCTAssertEqual(try keyViews(hud).subtracting(keys), [], "the key view loop reaches the prepared card")
        XCTAssertTrue(hud.debugPanel.firstResponder === focus, "preparing moved the focus")
        XCTAssertFalse(hud.debugPanel.canBecomeKey)
    }

    /// The prepared row is not yet the card's row, so a wheel delivered over
    /// the transcribing card moves nothing. The same wheels move it once it is.
    func testAWheelDoesNotMoveThePreparedRow() throws {
        let styles = RewriteStyle.builtIns + (1...6).map {
            RewriteStyle(CustomRewriteStyle(id: "own-\($0)", title: "Own style \($0)", instruction: "Rewrite."))
        }
        let hud = makeHUD(styles: styles)
        transcribe(hud)
        let rail = try XCTUnwrap(HUD.chipRowScrollView(in: hud.debugRootView))
        XCTAssertGreaterThan(
            try XCTUnwrap(rail.documentView).frame.width, rail.contentView.bounds.width + 100,
            "the row has nowhere to go, so the test proves nothing"
        )
        let panel = hud.debugPanel
        let content = try XCTUnwrap(panel.contentView)
        let wheel = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: -40, wheel3: 0
        ).flatMap(NSEvent.init(cgEvent:)))
        /// How far a wheel delivered at each point of the panel moves the row.
        func travel(_ rail: NSScrollView) -> CGFloat {
            var farthest: CGFloat = 0
            for x in stride(from: CGFloat(4), to: content.bounds.width, by: 24) {
                for y in stride(from: CGFloat(4), to: content.bounds.height, by: 6) {
                    let start = rail.contentView.bounds.origin.x
                    hud.debugDeliverWheel(wheel, at: panel.convertPoint(toScreen: CGPoint(x: x, y: y)))
                    farthest = max(farthest, abs(rail.contentView.bounds.origin.x - start))
                }
            }
            return farthest
        }

        XCTAssertEqual(travel(rail), 0, "a wheel moved the prepared row")

        hud.showTranscript(text: Self.words, delivery: .pasted, elapsed: "0:04", destination: "Notes")
        hud.setRewrite(RewriteCard(original: Self.words, choices: styles, destination: "Notes"))
        spin(within: 0.9)
        XCTAssertGreaterThan(travel(rail), 0, "no wheel here can move the row, so the test proves nothing")
    }

    // MARK: - The words arrive

    func testTheWordsLandInTheCardThatWasPrepared() throws {
        let hud = makeHUD()
        transcribe(hud)
        let textView = try XCTUnwrap(textViews(hud).first)
        let rail = try XCTUnwrap(HUD.chipRowScrollView(in: hud.debugRootView))
        let reuses = hud.debugModel.transcriptStacks.debugReuses
        XCTAssertEqual(textView.string, "")

        deliver(hud)
        spin(within: 0.9)

        XCTAssertEqual(textViews(hud).count, 1)
        XCTAssertTrue(textViews(hud).first === textView, "the words went into another view")
        XCTAssertEqual(hud.debugModel.transcriptStacks.debugReuses, reuses, "the card was built a second time")
        XCTAssertTrue(HUD.chipRowScrollView(in: hud.debugRootView) === rail, "the row was built a second time")
        XCTAssertEqual(textView.string, Self.words)
        XCTAssertFalse(textView.isHiddenOrHasHiddenAncestor, "the delivered card is still hidden")
        XCTAssertNil(hud.debugModel.preparedTranscript)
        let read = AccessibleWords.of(hud.debugRootView)
        XCTAssertTrue(read.contains("Transcript"), "VoiceOver cannot read the delivered words: \(read)")
        XCTAssertTrue(read.contains("Close"))
    }

    /// A take that needs no row drops the one that was prepared for it.
    func testATakeWithoutStylesDropsThePreparedRow() throws {
        let hud = makeHUD()
        transcribe(hud)
        hud.showTranscript(text: Self.words, delivery: .failed, elapsed: "0:04")
        spin(within: 0.9)
        XCTAssertNil(HUD.chipRowScrollView(in: hud.debugRootView))
        XCTAssertEqual(textViews(hud).first?.string, Self.words)
    }

    func testADeliveryBeforeThePreparationShowsTheCard() throws {
        let hud = makeHUD()
        record(hud)
        hud.showTranscribing()
        XCTAssertNil(hud.debugModel.preparedTranscript)
        deliver(hud)
        spin(within: 0.9)
        let textView = try XCTUnwrap(textViews(hud).first)
        XCTAssertEqual(textView.string, Self.words)
        XCTAssertFalse(textView.isHiddenOrHasHiddenAncestor)
        XCTAssertNil(hud.debugModel.preparedTranscript)
        XCTAssertTrue(AccessibleWords.of(hud.debugRootView).contains("Close"))
    }

    // MARK: - The words never arrive

    private func assertNoCardIsKept(_ hud: HUD, _ message: String, line: UInt = #line) {
        XCTAssertNil(hud.debugModel.preparedTranscript, message, line: line)
        XCTAssertEqual(textViews(hud).count, 0, "\(message): a hidden transcript view is left", line: line)
    }

    func testCancelDropsThePreparedCard() {
        let hud = makeHUD()
        transcribe(hud)
        hud.showMessage(text: "Recording cancelled.", symbol: "xmark.circle")
        spin(within: 0.6)
        assertNoCardIsKept(hud, "message")
    }

    func testClosingDropsThePreparedCard() {
        let hud = makeHUD()
        transcribe(hud)
        hud.hide()
        XCTAssertNil(hud.debugModel.preparedTranscript)
        spin(until: { !hud.debugPanelVisible }, within: 5)
        spin(within: 0.2)
        assertNoCardIsKept(hud, "closed")
    }

    func testCancelBeforeThePreparationPreparesNothing() {
        let hud = makeHUD()
        record(hud)
        hud.showTranscribing()
        hud.showMessage(text: "Recording cancelled.", symbol: "xmark.circle")
        spin(within: 1.2)
        assertNoCardIsKept(hud, "cancelled early")
    }

    func testANewTakeDropsThePreparedCard() {
        let hud = makeHUD()
        transcribe(hud)
        hud.showRecording(elapsed: "0:00")
        spin(within: 0.9)
        assertNoCardIsKept(hud, "new take")
    }

    /// Progress of the same take keeps what was built for it.
    func testProgressKeepsThePreparedCard() throws {
        let hud = makeHUD()
        transcribe(hud)
        let textView = try XCTUnwrap(textViews(hud).first)
        hud.showTranscribing()
        spin(within: 0.3)
        XCTAssertNotNil(hud.debugModel.preparedTranscript)
        XCTAssertTrue(textViews(hud).first === textView)
    }

    func testTheCardPreparedAfterAClosedOneHoldsNothingOfIt() throws {
        let hud = makeHUD()
        transcribe(hud)
        deliver(hud)
        spin(within: 0.9)
        hud.hide()
        spin(within: 0.05)

        transcribe(hud)

        let textView = try XCTUnwrap(textViews(hud).first)
        XCTAssertEqual(textViews(hud).count, 1)
        XCTAssertEqual(textView.string, "", "the last take's words are under the new one")
        XCTAssertEqual(hud.debugModel.preparedTranscript?.rewrite?.original, "")
        XCTAssertNil(hud.debugModel.rewrite)
        XCTAssertTrue(textView.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(AccessibleWords.of(hud.debugRootView).contains("Transcript"))
    }

    // MARK: - A card from History

    /// A remembered card opens on the style that was saved as selected, whether
    /// it lands in a prepared card or in a new one.
    func testARememberedCardOpensOnItsSavedStyle() throws {
        let custom = (0 ..< 6).map { index in
            RewriteStyle(CustomRewriteStyle(
                id: "custom-\(index)",
                title: String(repeating: "W", count: CustomRewriteStyle.maximumTitleLength),
                instruction: "Rewrite."
            ))
        }
        let styles = RewriteStyle.builtIns + custom
        var saved = RewriteCard(original: Self.words, choices: styles)
        saved.append(id: 1, style: styles[styles.count - 1], text: Self.words)

        func opening(prepared: Bool) throws -> CGFloat {
            let hud = makeHUD(styles: styles)
            record(hud)
            if prepared { transcribe(hud) }
            hud.showTranscript(text: Self.words, delivery: .copied, elapsed: "0:04")
            hud.setRewrite(saved)
            spin(until: { hud.debugRailPositionRestored }, within: 5)
            spin(within: 0.6)
            return try XCTUnwrap(HUD.chipRowScrollView(in: hud.debugRootView)).contentView.bounds.origin.x
        }

        let fresh = try opening(prepared: false)
        XCTAssertGreaterThan(fresh, 100, "the saved style is in view without scrolling, so the test proves nothing")
        XCTAssertEqual(try opening(prepared: true), fresh, accuracy: 2)
    }
}

/// The app tells the card which styles to build ahead of the words.
@MainActor
final class HUDPreparedCardWiringTests: XCTestCase {
    private func expected(enabled: Bool, hasKey: Bool) throws -> [RewriteStyle] {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-prepared-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        var config = DotConfig.default
        config.assistant.rewrite.enabled = enabled
        let factory = RewriteFactorySpy(provider: RewriteStreamSpy(deltas: []))
        factory.keyPresent = hasKey
        let hud = HUD(offscreen: true)
        let delegate = AppDelegate(
            hud: hud,
            recorder: Recorder(),
            historyURL: directory.appendingPathComponent("history.json"),
            readsStoredConfiguration: false,
            configuration: config
        )
        delegate.setRewriteRunnerForTesting(RewriteRunner(
            factory: factory, textFields: FakeTextFieldAccess(document: ""), copy: { _ in },
            sendPasteCommand: { _ in .failed }
        ))
        delegate.installHUDActions()
        return try XCTUnwrap(hud.expectedRewriteStyles, "the app never set it")()
    }

    func testTheAppExpectsTheRowOnlyWhenATakeCouldBeOfferedIt() throws {
        XCTAssertEqual(try expected(enabled: true, hasKey: true), DotConfig.default.assistant.rewrite.choices)
        XCTAssertFalse(DotConfig.default.assistant.rewrite.choices.isEmpty)
        XCTAssertEqual(try expected(enabled: false, hasKey: true), [])
        XCTAssertEqual(try expected(enabled: true, hasKey: false), [])
    }
}

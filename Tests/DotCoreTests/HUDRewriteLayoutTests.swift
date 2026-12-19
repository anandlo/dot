import CoreGraphics
import XCTest

@testable import DotCore

/// The row under the transcript body.
///
/// The layer is one row: the chips, or the strip that says why a rewrite did
/// not finish. A note takes the chip row's place, never a line above it, so the
/// card is the same height before, during and after a note.
final class HUDRewriteLayoutTests: XCTestCase {
    private var chipRow: CGFloat {
        HUDRewriteLayout.rowTopGap
            + HUDRewriteLayout.chipHeight
            + HUDState.verticalPadding
    }

    func testANoteCostsNothingWhenTheChipsAreShown() {
        XCTAssertEqual(
            HUDRewriteLayout.extraHeight(showsChips: true, showsNote: true),
            HUDRewriteLayout.extraHeight(showsChips: true, showsNote: false),
            "a note added height to a card that already paid for the chip row"
        )
        XCTAssertEqual(
            HUDRewriteLayout.extraHeight(showsChips: true, showsNote: false),
            chipRow
        )
    }

    func testANoteWithNoChipsTakesOneChipRow() {
        XCTAssertEqual(
            HUDRewriteLayout.extraHeight(showsChips: false, showsNote: true),
            chipRow,
            "a note with no chips did not take one chip row"
        )
    }

    func testALayerWithNeitherTheChipsNorANoteCostsNothing() {
        XCTAssertEqual(HUDRewriteLayout.extraHeight(showsChips: false, showsNote: false), 0)
    }

    /// The text width the strip leaves for its sentence.
    ///
    /// The strip is the chip row's width, inset by the card's padding, and what
    /// the leading padding, the glyph, the gap after it, the gap before the
    /// controls and the controls themselves take comes off the front.
    func testTheStripLeavesItsSentenceOneLineBesideTheControls() {
        let noRetry = HUDRewriteLayout.noteTextWidth(showsRetry: false)
        let retry = HUDRewriteLayout.noteTextWidth(showsRetry: true)
        XCTAssertEqual(retry, noRetry - HUDRewriteLayout.versionArrowWidth, accuracy: 0.001)
        XCTAssertEqual(
            noRetry,
            HUDState.transcriptWidth
                - HUDState.padding * 2
                - HUDRewriteLayout.chipHPadding
                - HUDRewriteLayout.noteGlyphWidth
                - HUDRewriteLayout.noteGlyphGap
                - HUDRewriteLayout.noteControlGap
                - HUDRewriteLayout.versionArrowWidth,
            accuracy: 0.001
        )
        XCTAssertGreaterThan(noRetry, 400, "the strip left too little room for a sentence")
        XCTAssertEqual(noRetry, 469, accuracy: 0.001)
    }
}

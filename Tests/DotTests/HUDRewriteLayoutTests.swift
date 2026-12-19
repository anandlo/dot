import AppKit
import DotCore
import XCTest

@testable import Dot

/// The rewrite layer's geometry, the header it renames and the panel it lives in.
///
/// The card is one budget: the header, the body the text needs, and the rows
/// under it. These tests are the arithmetic the render proved, so a change to
/// one measurement cannot silently clip the chips or push the header out of the
/// card.
@MainActor
final class HUDRewriteLayoutTests: XCTestCase {
    private func offeredCard(_ original: String) -> RewriteCard {
        RewriteCard(original: original, choices: RewriteStyle.builtIns, destination: "Mail")
    }

    private func notedCard(_ original: String) -> RewriteCard {
        var card = offeredCard(original)
        card.note = RewriteCard.clipboardNote
        return card
    }

    func testTheOfferedCardIsTheTranscriptCardPlusTheChipRow() {
        let text = HUDPreview.transcript
        let plain = HUD.transcriptSize(text: text)
        let offered = HUD.transcriptSize(text: text, rewrite: offeredCard(text))
        let expected = HUDRewriteLayout.rowTopGap
            + HUDRewriteLayout.chipHeight
            + HUDState.verticalPadding
        XCTAssertEqual(expected, 49, "12 pt above the chips, 24 pt of chips, 13 pt below")
        XCTAssertEqual(offered.width, HUDState.transcriptWidth)
        XCTAssertEqual(offered.height, plain.height + expected, accuracy: 1)
    }

    func testTheOfferedBodyIsTheSameBodyThePlainCardDraws() {
        // The chip row may not take a line from the words: the card grows, the
        // body keeps the height the transcript would have had.
        let text = HUDPreview.transcript
        let plain = HUD.transcriptSize(text: text)
        let offered = HUD.transcriptSize(text: text, rewrite: offeredCard(text))
        let plainBody = plain.height - HUDTheme.headerHeight - 1
        let offeredBody = offered.height - HUDTheme.headerHeight - 1
            - HUD.rewriteExtraHeight(offeredCard(text))
        XCTAssertEqual(offeredBody, plainBody, accuracy: 1)
    }

    /// The copied card pays for one row: the note strip replaces the chips.
    ///
    /// The note used to add a line above the chip row, so the card grew by
    /// 17 points when it appeared and shrank when the note went. Now the strip
    /// and the chips are the same row, and the card is the plain card plus that
    /// row.
    func testTheCopiedCardPaysForOneRow() {
        let text = HUDPreview.transcript
        var card = offeredCard(text)
        card.append(id: 1, style: .concise, text: text)
        card.phase = .copied(versionID: 1)
        card.note = RewriteCard.clipboardNote
        let plain = HUD.transcriptSize(text: text)
        let copied = HUD.transcriptSize(text: text, rewrite: card)
        let offered = HUD.transcriptSize(text: text, rewrite: offeredCard(text))
        let expected = HUDRewriteLayout.rowTopGap
            + HUDRewriteLayout.chipHeight
            + HUDState.verticalPadding
        XCTAssertEqual(copied.height, plain.height + expected, accuracy: 1)
        XCTAssertEqual(
            copied.height,
            offered.height,
            accuracy: 0.001,
            "the note grew the card past the chip row it replaced"
        )
    }

    /// A note never changes the card's size.
    ///
    /// The strip that says why a rewrite failed takes the chip row's place in
    /// the same 24 points, so the card is the height it was before the note,
    /// the height it is while the note shows, and the height it is when the
    /// note ends. The card used to grow by a note line and shrink again three
    /// seconds later, under the reader's eyes.
    func testAFailureNoteDoesNotChangeTheCardHeight() {
        let text = HUDPreview.transcript
        let plain = HUD.transcriptSize(text: text, rewrite: offeredCard(text))
        var noted = offeredCard(text)
        noted.note = RewriteCard.failureNote
        var refused = offeredCard(text)
        refused.note = "Rewrite refused: OpenCode Go usage limit reached (weekly, resets in 3d 13h)."
        let failed = HUD.transcriptSize(text: text, rewrite: noted)
        let refusal = HUD.transcriptSize(text: text, rewrite: refused)
        XCTAssertEqual(
            failed.height,
            plain.height,
            accuracy: 0.001,
            "the failure note grew the card by \(failed.height - plain.height) pt"
        )
        XCTAssertEqual(
            refusal.height,
            plain.height,
            accuracy: 0.001,
            "the refusal note grew the card by \(refusal.height - plain.height) pt"
        )
        XCTAssertEqual(refusal.width, plain.width)
        XCTAssertEqual(failed.width, plain.width)
    }

    /// The layer under the body costs one row whether it draws the chips, the
    /// strip, or neither part of anything.
    func testANoteCostsNoMoreThanTheChipRowItReplaces() {
        let row = HUDRewriteLayout.rowTopGap
            + HUDRewriteLayout.chipHeight
            + HUDState.verticalPadding
        XCTAssertEqual(
            HUDRewriteLayout.extraHeight(showsChips: true, showsNote: true),
            HUDRewriteLayout.extraHeight(showsChips: true, showsNote: false),
            "a note added height to a card that already paid for the chip row"
        )
        XCTAssertEqual(
            HUDRewriteLayout.extraHeight(showsChips: false, showsNote: true),
            row,
            "a note with no chips did not take one chip row"
        )
        XCTAssertEqual(
            HUDRewriteLayout.extraHeight(showsChips: false, showsNote: false),
            0,
            "an empty layer still cost the card height"
        )
    }

    /// The 429 the owner saw fits the strip it is drawn in.
    ///
    /// The note is one line that truncates at the tail, so a note wider than
    /// the strip loses the end of the reason it exists to give. The sentence is
    /// measured in the face and at the size the strip draws, against the width
    /// the strip leaves for it beside the dismiss control.
    func testTheFourTwoNineNoteFitsTheStrip() {
        XCTAssertTrue(
            FontFixture.register(),
            "the repository font did not register, so the note would be measured in the system font"
        )
        let note = RewriteCard.refusalNote(
            for: ProviderError.rejected(status: 429, message: HUDPreview.openCodeRefusal)
        )
        let font = DotType.nsFont(HUDRewriteLayout.noteFontSize, .regular)
        XCTAssertEqual(font.familyName, DotType.familyName, "the note was measured in the system font")
        let width = (note as NSString).size(withAttributes: [.font: font]).width
        // A refusal the service will repeat offers no retry, so only the
        // dismiss control takes width from the sentence.
        let available = HUDRewriteLayout.noteTextWidth(showsRetry: false)
        print("note width: \(note.count) characters, \(width) pt of \(available) pt")
        XCTAssertLessThanOrEqual(
            width,
            available,
            "the refusal note needs \(width) pt of the \(available) pt strip"
        )
        XCTAssertEqual(note, "Rewrite refused: OpenCode Go usage limit reached (weekly, resets in 3d 13h).")
        XCTAssertEqual(available, 469, accuracy: 0.001)
    }

    /// The width a sentence measures in the face the strip draws it in.
    private func noteWidth(_ text: String) -> CGFloat {
        let font = DotType.nsFont(HUDRewriteLayout.noteFontSize, .regular)
        return (text as NSString).size(withAttributes: [.font: font]).width
    }

    /// A refusal longer than the strip's line is fitted to the strip's width.
    ///
    /// The card's 240-character bound is a safety bound, not a measurement: a
    /// sentence of 240 characters is about 1,100 points of type, and the strip
    /// gives its text 469 points with no retry and 445 with one. The strip
    /// therefore fits the sentence to the width it has, in the face it draws,
    /// and marks the cut with one ellipsis; the sentence is never handed to the
    /// view to be cut a second time.
    func testALongRefusalFitsTheStripsTextWidth() {
        XCTAssertTrue(
            FontFixture.register(),
            "the repository font did not register, so the note would be measured in the system font"
        )
        let message = String(
            repeating: "the workspace quota is spent and the allowance resets on Monday ",
            count: 6
        ) + "morning."
        let note = RewriteCard.refusalNote(
            for: ProviderError.rejected(status: 429, message: message)
        )
        XCTAssertEqual(note.count, 240, "the card did not state the sentence up to its cap")
        XCTAssertGreaterThan(noteWidth(note), HUDRewriteLayout.noteTextWidth(showsRetry: true) * 2)

        for showsRetry in [false, true] {
            // On a26420a the note went to the strip as it was, cut by nothing
            // but its characters.
            let fitted = RewriteNoteFit.fitted(note, showsRetry: showsRetry)
            let width = noteWidth(fitted)
            let budget = HUDRewriteLayout.noteTextWidth(showsRetry: showsRetry)
            print("fitted note: \(fitted.count) characters, \(width) pt of \(budget) pt (retry: \(showsRetry))")
            XCTAssertLessThanOrEqual(
                width,
                budget,
                "a 240-character refusal needs \(width) pt of the \(budget) pt the strip gives its text (retry: \(showsRetry))"
            )
            XCTAssertTrue(fitted.hasSuffix("…"), "the fitted refusal does not say it was cut: \(fitted)")
            XCTAssertEqual(
                fitted.filter { $0 == "…" }.count,
                1,
                "the fitted refusal carries \(fitted.filter { $0 == "…" }.count) ellipses: \(fitted)"
            )
            XCTAssertTrue(
                note.hasPrefix(String(fitted.dropLast())),
                "the fitted refusal is not the sentence's own head: \(fitted)"
            )
        }

        // The 429 the owner saw already fits and is left whole, as is a short
        // note.
        let refusal = RewriteCard.refusalNote(
            for: ProviderError.rejected(status: 429, message: HUDPreview.openCodeRefusal)
        )
        XCTAssertEqual(refusal, "Rewrite refused: OpenCode Go usage limit reached (weekly, resets in 3d 13h).")
        XCTAssertEqual(
            RewriteNoteFit.fitted(refusal, showsRetry: false),
            refusal,
            "a refusal that fits was cut to the strip"
        )
        XCTAssertLessThanOrEqual(noteWidth(refusal), HUDRewriteLayout.noteTextWidth(showsRetry: false))
        let short = "Rewrite refused (HTTP 401)."
        XCTAssertEqual(
            RewriteNoteFit.fitted(short, showsRetry: true),
            short,
            "a short note was cut to the strip"
        )
        XCTAssertLessThanOrEqual(
            noteWidth(short),
            HUDRewriteLayout.noteTextWidth(showsRetry: true)
        )
    }

    /// A running card pays for the chip row and for nothing above the draft.
    ///
    /// The click frame and the hundredth token must measure the same card, or
    /// the card would jump under the pointer the instant the user presses a
    /// chip. The body therefore keeps the height of the words that were there
    /// before the request, and the only thing above the draft is the header the
    /// card has always drawn.
    func testTheClickKeepsTheCardHeightAndNothingSitsAboveTheDraft() {
        let text = HUDPreview.transcript
        var card = offeredCard(text)
        card.phase = .rewriting(styleID: "concise", title: "Concise")
        let atTheClick = HUD.transcriptSize(text: text, rewrite: card)
        card.draft = "Dot records the microphone and pastes the words back."
        let midStream = HUD.transcriptSize(text: text, rewrite: card)
        let plain = HUD.transcriptSize(text: text)
        XCTAssertEqual(
            midStream.height,
            atTheClick.height,
            accuracy: 0.001,
            "the first token may not resize the card"
        )
        XCTAssertEqual(
            midStream.height,
            plain.height
                + HUDRewriteLayout.rowTopGap
                + HUDRewriteLayout.chipHeight
                + HUDState.verticalPadding,
            accuracy: 1,
            "the running card pays for the chips and nothing above the draft"
        )
        let original = HUD.transcriptContentHeight(text: text)
        XCTAssertGreaterThan(original, HUDTranscript.minBodyHeight)
        XCTAssertEqual(
            HUDRewriteLayout.streamingContentHeight(originalContentHeight: original),
            max(original, HUDTranscript.minBodyHeight),
            accuracy: 0.001,
            "the streaming body keeps the height of the words from before the request"
        )
        XCTAssertEqual(
            HUDRewriteLayout.streamingContentHeight(originalContentHeight: original),
            original,
            accuracy: 0.001
        )
    }

    func testTheTallestRewriteCardStillFitsThePanel() {
        let long = HUDPreview.longTranscript
        let tallest = HUD.transcriptSize(text: long, rewrite: notedCard(long))
        XCTAssertLessThanOrEqual(
            tallest.height,
            HUD.maximumCardHeight,
            "the panel would cut a rewrite card of \(tallest.height) pt"
        )
        XCTAssertGreaterThan(HUD.maximumCardHeight, 300)
    }

    func testALongerTranscriptScrollsInsteadOfGrowingPastThePanel() {
        let veryLong = Array(repeating: HUDPreview.longTranscript, count: 4)
            .joined(separator: " ")
        let card = HUD.transcriptSize(text: veryLong, rewrite: notedCard(veryLong))
        XCTAssertLessThanOrEqual(card.height, HUD.maximumCardHeight)
        let body = card.height - HUDTheme.headerHeight - 1
            - HUD.rewriteExtraHeight(notedCard(veryLong))
        XCTAssertEqual(body, HUDTranscript.maxBodyHeight, accuracy: 1, "the body scrolls at its cap")
    }

    func testTheLayerOnlyShowsWhatItsPhaseAllows() {
        let text = "Send it."
        var card = offeredCard(text)
        XCTAssertTrue(card.showsChips)
        XCTAssertFalse(card.showsRewrite)
        XCTAssertFalse(card.isStreaming)

        card.phase = .rewriting(styleID: "concise", title: "Concise")
        XCTAssertTrue(card.isStreaming)
        XCTAssertTrue(card.showsChips, "another chip can be picked while one runs")
        XCTAssertEqual(card.activeStyleID, "concise")

        card.append(id: 1, style: .concise, text: text)
        card.phase = .applied(versionID: 1)
        XCTAssertTrue(card.showsChips, "a second style starts from the original")
        XCTAssertEqual(card.selectedVersion.styleID, "concise")
    }

    func testTheCardKeepsTheVersionsForAMinute() {
        XCTAssertEqual(HUDDwell.rewriteSeconds, 60)
        XCTAssertEqual(HUDDwell.rewriteLeaveSeconds, 60)
        XCTAssertGreaterThan(HUDDwell.rewriteSeconds, HUDDwell.maximumSeconds)
    }

    // MARK: - VoiceOver

    /// A note that appears is announced with its kind: a failure interrupts and
    /// information waits its turn. The same sentence shown again says nothing
    /// new, and a note going away is not announced.
    func testANoteAppearingIsAnnouncedWithItsKind() throws {
        _ = NSApplication.shared
        let previous = HUD.announce
        var said: [(String, RewriteCard.NoteKind)] = []
        HUD.announce = { note, kind in said.append((note, kind)) }
        defer { HUD.announce = previous }

        let hud = HUD(offscreen: true)
        defer {
            hud.hide()
            spin(for: 0.4)
        }
        hud.showTranscript(text: "A transcript.", delivery: .copied, elapsed: "0:04")
        var card = RewriteCard(original: "A transcript.", choices: RewriteStyle.builtIns)
        hud.setRewrite(card)
        XCTAssertTrue(said.isEmpty, "the offered card announced something")

        card.showNote("Rewrite refused: OpenCode Go usage limit reached (weekly, resets in 3d 13h).")
        hud.setRewrite(card)
        XCTAssertEqual(said.count, 1, "the note was not announced")
        XCTAssertEqual(
            said.first?.0,
            "Rewrite refused: OpenCode Go usage limit reached (weekly, resets in 3d 13h)."
        )
        XCTAssertEqual(said.first?.1, .failure)

        // The same note, shown again, is the same sentence: VoiceOver has
        // already said it.
        hud.setRewrite(card)
        XCTAssertEqual(said.count, 1, "the same note was announced twice")

        card.showNote(RewriteCard.rebaseNote, kind: .information)
        hud.setRewrite(card)
        XCTAssertEqual(said.count, 2, "a second note was not announced")
        XCTAssertEqual(said.last?.0, RewriteCard.rebaseNote)
        XCTAssertEqual(said.last?.1, .information)

        card.clearNote()
        hud.setRewrite(card)
        XCTAssertEqual(said.count, 2, "a cleared note was announced")
    }

    private func spin(for seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.01)))
        }
    }

    // MARK: - The header

    func testTheHeaderNamesTheRewriteAndTheApplication() {
        var card = offeredCard(HUDPreview.transcript)
        card.append(id: 1, style: .concise, text: HUDPreview.rewrite)
        card.phase = .applied(versionID: 1)
        card.deliveryDestination = "Mail"
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "REWRITTEN IN MAIL"
        )
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .copied, destination: "Mail"),
            "REWRITTEN IN MAIL",
            "the explicit paste named the field it actually wrote into"
        )
        XCTAssertEqual(
            HUDHeader.accessibilityLabel(for: card, delivery: .pasted, destination: "Mail"),
            "Rewritten into Mail"
        )
    }

    func testAppliedPasteWithoutARecordedTargetIsNeutral() {
        var card = offeredCard(HUDPreview.transcript)
        card.append(id: 1, style: .concise, text: HUDPreview.rewrite)
        card.phase = .applied(versionID: 1)
        // The take's destination is Mail, but no actual cursor target was
        // recorded. Naming Mail would claim a delivery that may have gone
        // elsewhere.
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "REWRITTEN"
        )
        XCTAssertEqual(
            HUDHeader.accessibilityLabel(for: card, delivery: .pasted, destination: "Mail"),
            "Rewritten"
        )
    }

    func testTheClipboardOutcomeKeepsTheWordCopied() {
        var card = offeredCard(HUDPreview.transcript)
        card.append(id: 1, style: .concise, text: HUDPreview.rewrite)
        card.phase = .copied(versionID: 1)
        XCTAssertEqual(HUDHeader.title(for: card, delivery: .copied, destination: nil), "COPIED")
        XCTAssertEqual(HUDHeader.accessibilityLabel(for: card, delivery: .copied, destination: nil), "Copied")
    }

    func testAnOfferedCardKeepsTheTranscriptHeader() {
        let card = offeredCard(HUDPreview.transcript)
        let deliveryTitle = HUDHeader.title(delivery: .pasted, destination: "Mail")
        XCTAssertEqual(HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"), deliveryTitle)
        XCTAssertEqual(deliveryTitle, "PASTED INTO MAIL")
    }

    // MARK: - What the header names on a versioned card

    func testAGeneratedVersionWithoutDeliverySaysPreview() {
        var card = offeredCard(HUDPreview.transcript)
        card.append(id: 1, style: .concise, text: HUDPreview.rewrite)
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "PREVIEW"
        )
        XCTAssertEqual(
            HUDHeader.accessibilityLabel(for: card, delivery: .pasted, destination: "Mail"),
            "Preview"
        )
    }

    func testTheOriginalVersionKeepsTheTakeDeliveryEvenWithVersions() {
        var card = offeredCard(HUDPreview.transcript)
        card.append(id: 1, style: .concise, text: HUDPreview.rewrite)
        card.select(versionID: 0)
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "PASTED INTO MAIL"
        )
        XCTAssertEqual(
            HUDHeader.accessibilityLabel(for: card, delivery: .pasted, destination: "Mail"),
            "Pasted into Mail"
        )
        // An explicit paste of the original says PASTED, and names only the
        // field it actually wrote into, never the take's old destination.
        card.phase = .applied(versionID: 0)
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "PASTED"
        )
        card.deliveryDestination = "Notes"
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "PASTED INTO NOTES"
        )
        XCTAssertEqual(
            HUDHeader.accessibilityLabel(for: card, delivery: .pasted, destination: "Mail"),
            "Pasted into Notes"
        )
    }

    func testAStreamingRewriteSaysRewriting() {
        var card = offeredCard(HUDPreview.transcript)
        card.phase = .rewriting(styleID: "concise", title: "Concise")
        card.draft = "Dot records"
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "REWRITING"
        )
        XCTAssertEqual(
            HUDHeader.accessibilityLabel(for: card, delivery: .pasted, destination: "Mail"),
            "Rewriting"
        )
    }

    func testCopyThenNavigatingAwayAndBackSaysPreview() {
        var card = offeredCard(HUDPreview.transcript)
        card.append(id: 1, style: .concise, text: HUDPreview.rewrite)
        card.phase = .copied(versionID: 1)
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "COPIED"
        )
        XCTAssertEqual(
            HUDHeader.accessibilityLabel(for: card, delivery: .pasted, destination: "Mail"),
            "Copied"
        )

        card.select(versionID: 0)
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "PASTED INTO MAIL"
        )
        card.select(versionID: 1)
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "PREVIEW",
            "the copy of another selection is still being reported"
        )
        XCTAssertEqual(
            HUDHeader.accessibilityLabel(for: card, delivery: .pasted, destination: "Mail"),
            "Preview"
        )
    }

    func testPasteThenNavigatingAwayAndBackSaysPreview() {
        var card = offeredCard(HUDPreview.transcript)
        card.append(id: 1, style: .concise, text: HUDPreview.rewrite)
        card.phase = .applied(versionID: 1)
        card.deliveryDestination = "Mail"
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "REWRITTEN IN MAIL"
        )
        XCTAssertEqual(
            HUDHeader.accessibilityLabel(for: card, delivery: .pasted, destination: "Mail"),
            "Rewritten into Mail"
        )

        card.select(versionID: 0)
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "PASTED INTO MAIL"
        )
        card.select(versionID: 1)
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "PREVIEW",
            "the paste of another selection is still being reported"
        )
    }

    func testADeliveryPhaseForAnotherVersionDoesNotDescribeTheSelection() {
        var card = offeredCard(HUDPreview.transcript)
        card.append(id: 1, style: .concise, text: HUDPreview.rewrite)
        card.append(id: 2, style: .formal, text: HUDPreview.rewrite)
        card.phase = .copied(versionID: 1)
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "PREVIEW"
        )
        card.phase = .applied(versionID: 1)
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "PREVIEW"
        )
        XCTAssertEqual(
            HUDHeader.accessibilityLabel(for: card, delivery: .pasted, destination: "Mail"),
            "Preview"
        )
    }

    func testCopyingTheOriginalSaysCopied() {
        var card = offeredCard(HUDPreview.transcript)
        card.append(id: 1, style: .concise, text: HUDPreview.rewrite)
        card.select(versionID: 0)
        card.phase = .copied(versionID: 0)
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "COPIED"
        )
        XCTAssertEqual(
            HUDHeader.accessibilityLabel(for: card, delivery: .pasted, destination: "Mail"),
            "Copied"
        )
    }

    func testCursorPasteIntoAnotherAppNamesThatApp() {
        var card = offeredCard(HUDPreview.transcript)
        card.append(id: 1, style: .concise, text: HUDPreview.rewrite)
        card.phase = .applied(versionID: 1)
        card.deliveryDestination = "Notes"
        // The take was pasted into Mail originally; the explicit cursor paste
        // went to Notes and that is the only application the header may name.
        XCTAssertEqual(
            HUDHeader.title(for: card, delivery: .pasted, destination: "Mail"),
            "REWRITTEN IN NOTES"
        )
        XCTAssertEqual(
            HUDHeader.accessibilityLabel(for: card, delivery: .pasted, destination: "Mail"),
            "Rewritten into Notes"
        )
    }

    func testTheRewrittenTitleIsCutToTheHeaderCap() {
        var card = offeredCard(HUDPreview.transcript)
        card.append(id: 1, style: .concise, text: HUDPreview.rewrite)
        card.phase = .applied(versionID: 1)
        let long = String(repeating: "Wide Application ", count: 8)
        card.deliveryDestination = long
        let title = HUDHeader.title(for: card, delivery: .pasted, destination: "Mail")
        XCTAssertLessThanOrEqual(HUDHeader.width(of: title), HUDHeader.maximumTitleWidth)
        XCTAssertTrue(title.hasSuffix("…"))
    }
}

extension HUDRewriteLayoutTests {
    // MARK: - The chip row

    /// Every built-in chip at its label's width, gaps included.
    private func chipRowWidth(_ styles: [RewriteStyle]) -> CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: HUDRewriteLayout.chipFontSize, weight: .medium),
        ]
        let widths = styles.map { style in
            ceil((style.title as NSString).size(withAttributes: attributes).width)
                + HUDRewriteLayout.chipHPadding * 2
        }
        return widths.reduce(0, +)
            + CGFloat(max(0, widths.count - 1)) * HUDRewriteLayout.chipGap
    }

    /// The five shipped chips still draw in one row.
    ///
    /// The card's height is the height of one chip row (``HUDRewriteLayout``
    /// budgets it once), so a sixth built-in style would have to be measured
    /// here before it ships. The styles that were absorbed left room in the
    /// budget rather than taking it.
    func testTheFiveChipsFitOneRow() {
        let width = chipRowWidth(RewriteStyle.builtIns)
        let available = HUDState.transcriptWidth - HUDTheme.padding * 2
        XCTAssertLessThanOrEqual(
            width,
            available,
            "the chips need \(width) pt of a \(available) pt row"
        )
        XCTAssertEqual(RewriteStyle.builtIns.map(\.title), [
            "Agent prompt", "Concise", "Professional", "Casual", "Gen Z",
        ])
        XCTAssertEqual(
            HUD.rewriteExtraHeight(offeredCard(HUDPreview.transcript)),
            HUDRewriteLayout.rowTopGap + HUDRewriteLayout.chipHeight + HUDState.verticalPadding,
            "a sixth chip may not add a second row to the card"
        )
    }

    func testAnAppliedPromptCardFitsThePanel() {
        let text = HUDPreview.transcript
        var card = offeredCard(text)
        card.append(
            id: 1,
            style: .prompt,
            text: HUDPreview.promptRewrite
        )
        card.phase = .applied(versionID: 1)
        let size = HUD.transcriptSize(text: text, rewrite: card)
        XCTAssertLessThanOrEqual(size.height, HUD.maximumCardHeight)
        let body = size.height - HUDTheme.headerHeight - 1
            - HUD.rewriteExtraHeight(card)
        XCTAssertEqual(body, HUDTranscript.maxBodyHeight, accuracy: 1, "the body scrolls at its cap")
    }
}

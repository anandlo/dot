import XCTest

@testable import DotCore

/// The sentence the card shows for an attempt that threw.
///
/// A refusal is the one failure the person can act on, so the note carries the
/// service's own reason instead of the generic sentence. The message is the
/// service's, so it is redacted, flattened and capped before it reaches the
/// card.
final class RewriteCardTests: XCTestCase {
    /// What OpenCode Go answers when the weekly allowance is spent.
    private let openCodeRefusal = "OpenCode Go usage limit reached (weekly, resets in 3d 13h). To keep going now, an owner or admin can turn on Use balance at https://opencode.ai/console/org_X/go (it switches back to your Go allowance when the limit resets)."

    func testARefusalNamesTheFirstSentenceOfTheServiceMessage() {
        XCTAssertEqual(
            RewriteCard.refusalNote(
                for: ProviderError.rejected(status: 429, message: openCodeRefusal)
            ),
            "Rewrite refused: OpenCode Go usage limit reached (weekly, resets in 3d 13h)."
        )
    }

    func testAMessageWithNoSentenceBreakIsKeptWhole() {
        XCTAssertEqual(
            RewriteCard.refusalNote(
                for: ProviderError.rejected(status: 400, message: "quota exceeded, ask an owner")
            ),
            "Rewrite refused: quota exceeded, ask an owner"
        )
    }

    /// The character cap is a safety bound, not the line's measurement: the
    /// strip fits the note to its width, and the card states the sentence up to
    /// the sanitizer's own 240 characters.
    func testALongRefusalIsCutToTheCardsCapAndMarkedAsCut() {
        let reason = String(repeating: "allowance ", count: 30) + "spent."
        let note = RewriteCard.refusalNote(
            for: ProviderError.rejected(status: 429, message: reason)
        )

        XCTAssertEqual(note.count, RewriteCard.refusalNoteMaximumCharacters)
        XCTAssertEqual(note.count, 240)
        XCTAssertEqual(note.count, ProviderErrorText.maximumCharacters)
        XCTAssertTrue(note.hasSuffix("…"), "a cut note has to say it was cut")
        XCTAssertTrue(note.hasPrefix("Rewrite refused: allowance "))
        XCTAssertEqual(
            note.filter { $0 == "…" }.count,
            1,
            "a cut note carries one ellipsis"
        )
    }

    func testARefusalAtTheCapIsNotCut() {
        let prefix = "Rewrite refused: "
        let reason = String(repeating: "a", count: 240 - prefix.count)
        let note = RewriteCard.refusalNote(
            for: ProviderError.rejected(status: 429, message: reason)
        )

        XCTAssertEqual(note, prefix + reason)
        XCTAssertEqual(note.count, 240)
        XCTAssertFalse(note.hasSuffix("…"), "a note that fits was marked as cut")
    }

    func testACredentialInTheMessageNeverReachesTheCard() {
        let note = RewriteCard.refusalNote(
            for: ProviderError.rejected(status: 401, message: "rejected key api_key=abcd1234efgh")
        )

        XCTAssertFalse(note.contains("abcd1234efgh"), note)
        XCTAssertTrue(note.contains(ProviderErrorText.redaction), note)
        XCTAssertTrue(note.hasPrefix("Rewrite refused: rejected key"), note)
    }

    func testARefusalWithNoMessageNamesTheStatus() {
        XCTAssertEqual(
            RewriteCard.refusalNote(for: ProviderError.rejected(status: 401, message: nil)),
            "Rewrite refused (HTTP 401)."
        )
        XCTAssertEqual(
            RewriteCard.refusalNote(for: ProviderError.rejected(status: 500, message: "   \n ")),
            "Rewrite refused (HTTP 500)."
        )
    }

    func testAnUnreachableServiceSaysSoOnTheCard() {
        XCTAssertEqual(
            RewriteCard.refusalNote(for: ProviderError.transport("offline")),
            "Couldn't reach the service for the rewrite."
        )
    }

    func testEveryOtherFailureKeepsTheGenericNote() {
        let others: [Error] = [
            ProviderError.unavailable("There is no provider."),
            ProviderError.missingCredential("Add a key."),
            ProviderError.invalidResponse("no HTTP status"),
            ProviderError.unsupported("This provider needs macOS 15."),
            ProviderError.noSpeech,
            UnexpectedFailure(),
        ]
        for error in others {
            XCTAssertEqual(
                RewriteCard.refusalNote(for: error),
                RewriteCard.failureNote,
                "\(error)"
            )
        }
    }

    // MARK: - The note's kind and its retry

    /// A new card has no note, and the kind left behind is the failure mark.
    func testANewCardHasNoNote() {
        let card = RewriteCard(original: "Send it.", choices: RewriteStyle.builtIns)
        XCTAssertNil(card.note)
        XCTAssertEqual(card.noteKind, .failure)
        XCTAssertNil(card.noteRetryStyleID)
    }

    /// A note carries how it is drawn and what a retry would run, and clearing
    /// it takes both away.
    func testANoteKeepsItsKindAndRetryUntilItIsCleared() {
        var card = RewriteCard(original: "Send it.", choices: RewriteStyle.builtIns)
        card.showNote("Rewrite refused: overloaded", kind: .failure, retryStyleID: "concise")
        XCTAssertEqual(card.note, "Rewrite refused: overloaded")
        XCTAssertEqual(card.noteKind, .failure)
        XCTAssertEqual(card.noteRetryStyleID, "concise")

        card.showNote("The transcript changed, so the earlier versions were cleared.", kind: .information)
        XCTAssertEqual(card.noteKind, .information)
        XCTAssertNil(card.noteRetryStyleID, "an information note kept the retry of the failure before it")

        card.clearNote()
        XCTAssertNil(card.note)
        XCTAssertEqual(card.noteKind, .failure, "a cleared note kept the information's kind")
        XCTAssertNil(card.noteRetryStyleID)
    }

    /// A cleared version is explained as information, with no retry: the words
    /// are not the service's to answer.
    func testARebaseIsInformationWithNoRetry() {
        var card = RewriteCard(original: "Send it.", choices: RewriteStyle.builtIns)
        card.append(id: 1, style: .concise, text: "Send it now.")
        card.showNote("Rewrite refused: overloaded", retryStyleID: "concise")
        XCTAssertTrue(card.rebase(original: "Send it today."))
        XCTAssertEqual(card.note, RewriteCard.rebaseNote)
        XCTAssertEqual(card.noteKind, .information)
        XCTAssertNil(card.noteRetryStyleID)
    }

    /// A new version and the original both clear the note with its kind and
    /// its retry.
    func testAppendingAndKeepingTheOriginalClearTheNote() {
        var card = RewriteCard(
            original: "Send it.",
            choices: RewriteStyle.builtIns,
            note: "Rewrite refused: overloaded",
            noteKind: .failure,
            noteRetryStyleID: "concise"
        )
        card.append(id: 1, style: .concise, text: "Send it now.")
        XCTAssertNil(card.note)
        XCTAssertEqual(card.noteKind, .failure)
        XCTAssertNil(card.noteRetryStyleID)

        card.showNote(RewriteCard.rebaseNote, kind: .information)
        card.keepOriginal()
        XCTAssertNil(card.note)
        XCTAssertEqual(card.noteKind, .failure, "the original kept the information's kind")
        XCTAssertNil(card.noteRetryStyleID)
    }

    /// A failure Dot does not know.
    private struct UnexpectedFailure: Error {}
}

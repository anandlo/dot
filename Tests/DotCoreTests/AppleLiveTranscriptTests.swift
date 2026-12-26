import XCTest
@testable import DotCore

/// What the words of a live take are, result by result.
final class AppleLiveTranscriptTests: XCTestCase {
    private func result(
        _ text: String,
        final: Bool,
        _ start: Double,
        _ end: Double,
        through: Double? = nil
    ) -> AppleLiveSpeechResult {
        AppleLiveSpeechResult(
            text: text,
            isFinal: final,
            range: AppleLiveAudioRange(start: start, duration: end - start),
            // The recognizer's own pattern: a final is finalized up to its
            // end, a volatile result up to where it starts.
            finalizedThrough: through ?? (final ? end : start)
        )
    }

    private func samples(_ seconds: Double) -> Int { Int((seconds * 16_000).rounded()) }

    /// A transcript whose recognizer has been given a minute of audio.
    private func transcript(given seconds: Double = 60) -> AppleLiveTranscript {
        let transcript = AppleLiveTranscript()
        transcript.willFeed(upTo: samples(seconds))
        return transcript
    }

    func testTheCardFollowsEveryRevisionOfTheOpenPhrase() {
        let live = transcript()
        live.record(result("hello", final: false, 0, 1))
        XCTAssertEqual(live.displayText, "hello")
        live.record(result("hello there", final: false, 0, 1.5))
        XCTAssertEqual(live.displayText, "hello there")
        XCTAssertEqual(live.snapshot().text, "", "an open phrase counted as confirmed")
    }

    func testAFinalThatRevisesTheOpenPhraseIsSaidOnce() {
        let live = transcript()
        live.record(result("first", final: false, 0, 2))
        live.record(result("first phrase.", final: true, 0.2, 1.9))
        XCTAssertEqual(live.displayText, "first phrase.")
        live.record(result("second", final: false, 1.9, 3))
        XCTAssertEqual(live.displayText, "first phrase. second")
        live.finishedWithoutError()
        XCTAssertEqual(live.snapshot().text, "first phrase. second")
        XCTAssertEqual(live.snapshot().samples, samples(3))
        XCTAssertEqual(live.snapshot().finals, 1)
    }

    func testAPhraseThatGetsNoFinalAppearsOnceWhenTheNextResultStartsAfterIt() {
        let live = transcript()
        live.record(result("left out", final: false, 0, 2))
        live.record(result("next", final: false, 2, 3))
        XCTAssertEqual(live.snapshot().text, "left out")
        XCTAssertEqual(live.snapshot().samples, samples(2))
        live.record(result("next words", final: true, 2, 4))
        XCTAssertEqual(live.snapshot().text, "left out next words")
        XCTAssertEqual(live.displayText, "left out next words")
    }

    func testAPhraseThatGetsNoFinalAppearsBeforeTheFinalThatFollowsIt() {
        let live = transcript()
        live.record(result("left out", final: false, 0, 2))
        live.record(result("then this.", final: true, 2.5, 4))
        XCTAssertEqual(live.snapshot().text, "left out then this.")
        XCTAssertFalse(live.snapshot().isIrregular)
    }

    func testAPhraseTheRecognizerFinalizesByTimeAloneAppearsOnce() {
        let live = transcript()
        live.record(result("settled", final: false, 0, 2))
        live.record(result("open", final: false, 1.6, 3, through: 2))
        XCTAssertEqual(live.snapshot().text, "settled")
        XCTAssertEqual(live.snapshot().samples, samples(1.6), "the boundary passed the start of the next phrase")
        live.record(result("open words", final: true, 2, 4))
        XCTAssertEqual(live.snapshot().text, "settled open words")
    }

    /// A volatile range runs past the end of its words, into the next phrase.
    func testAPhraseWhoseRangeRunsIntoTheNextOneIsKept() {
        let live = transcript()
        live.record(result("FIRST PHRASE", final: false, 0, 13.6))
        live.record(result("SECOND", final: false, 12.6, 14.7, through: 12.6))
        XCTAssertEqual(live.snapshot().text, "FIRST PHRASE")
        XCTAssertEqual(live.snapshot().samples, samples(12.6))
        live.record(result("SECOND PHRASE", final: true, 12.6, 14.7))
        live.finishedWithoutError()
        XCTAssertEqual(live.snapshot().text, "FIRST PHRASE SECOND PHRASE")
        XCTAssertFalse(live.snapshot().isIrregular)
    }

    /// Nothing tells whether such a final revises the open phrase or skipped
    /// it, so the audio of both is transcribed again.
    func testASkippedPhraseFollowedByAFinalWithoutItsWordsIsTranscribedAgain() {
        let live = transcript()
        live.record(result("Hello.", final: true, 0, 1))
        live.record(result("we meet at noon", final: false, 1, 4))
        live.record(result("bring the slides", final: true, 3, 5))
        live.finishedWithoutError()
        XCTAssertTrue(live.snapshot().isIrregular)
        XCTAssertEqual(live.snapshot().text, "Hello.")
        XCTAssertEqual(live.snapshot().samples, samples(1), "the boundary passed words that were not taken")
        XCTAssertEqual(live.displayText, "Hello. we meet at noon bring the slides")
    }

    /// A word or a first letter in common does not make a final a revision.
    func testASkippedPhraseIsNotLostToAFinalThatSharesALittleOfIt() {
        for (skipped, next) in [
            ("we meet at the office", "Bring the slides."), ("we meet at noon", "Will you come?"),
            ("the office", "The slides."), ("yes", "You."),
        ] {
            let live = transcript()
            live.record(result(skipped, final: false, 0, 4.8))
            live.record(result(next, final: true, 4, 6))
            live.finishedWithoutError()
            XCTAssertTrue(live.snapshot().isIrregular, "\(skipped), then \(next)")
            XCTAssertEqual(live.snapshot().samples, 0, "the boundary passed words that were not taken")
            XCTAssertEqual(live.displayText, "\(skipped) \(next)")
        }
    }

    /// The start of a phrase moved although nothing ahead of it was settled.
    func testAPhraseWhoseStartMovesBeforeItIsSettledIsNotSaidTwice() {
        let live = transcript()
        live.record(result("Hello.", final: true, 0, 1))
        live.record(result("we meet", final: false, 1, 3, through: 1))
        live.record(result("we meet at noon", final: false, 1.5, 4, through: 1))
        XCTAssertEqual(live.displayText, "Hello. we meet at noon")
        live.record(result("We meet at noon.", final: true, 1.5, 4))
        live.finishedWithoutError()
        XCTAssertTrue(live.snapshot().isIrregular)
        XCTAssertEqual(live.snapshot().text, "Hello.")
        XCTAssertEqual(live.snapshot().samples, samples(1))
        XCTAssertEqual(live.displayText, "Hello. We meet at noon.")
    }

    func testAPhraseIsNotLostToAFinalWithoutWords() {
        for wordless in [" ", "?"] {
            let live = transcript()
            live.record(result("Hello.", final: true, 0, 1))
            live.record(result("we meet at noon", final: false, 1, 4.8))
            live.record(result(wordless, final: true, 4, 6))
            live.finishedWithoutError()
            XCTAssertTrue(live.snapshot().isIrregular)
            XCTAssertEqual(live.snapshot().text, "Hello.")
            XCTAssertEqual(live.snapshot().samples, samples(1), "the boundary passed words that were not taken")
            XCTAssertTrue(live.displayText.hasPrefix("Hello. we meet at noon"))
        }
    }

    func testAPhraseWhoseStartMovesPastItsFirstRangeIsNotSaidTwice() {
        let live = transcript()
        live.record(result("we", final: false, 0, 0.4, through: 0))
        live.record(result("we meet", final: false, 0.5, 2, through: 0))
        XCTAssertEqual(live.displayText, "we meet")
        live.record(result("We meet.", final: true, 0.5, 2))
        XCTAssertTrue(live.snapshot().isIrregular)
        XCTAssertEqual(live.snapshot().samples, 0)
        XCTAssertEqual(live.displayText, "We meet.")
    }

    func testAFinalThatStartsLateAfterAPauseIsTheSamePhrase() {
        let live = transcript()
        live.record(result("see you there", final: false, 0, 21))
        live.record(result("See you there.", final: true, 20, 20.9))
        live.finishedWithoutError()
        XCTAssertEqual(live.snapshot().text, "See you there.")
        XCTAssertFalse(live.snapshot().isIrregular)
    }

    /// Real revisions that share no whole word begin with the same letters.
    func testARespelledPhraseIsSaidOnce() {
        for (heard, meant) in [("Ambros?", "Ambrosch?"), ("O!", "Out."), ("...", "Yes.")] {
            let live = transcript()
            live.record(result(heard, final: false, 0, 2))
            live.record(result(meant, final: true, 0.2, 1.5))
            XCTAssertEqual(live.displayText, meant)
            XCTAssertFalse(live.snapshot().isIrregular, "\(heard) to \(meant)")
        }
    }

    func testAPhraseWithNoFinalIsThereWhenTheSessionFinishes() {
        let live = transcript()
        live.record(result("said last", final: false, 0, 2))
        XCTAssertEqual(live.snapshot().text, "")
        live.finishedWithoutError()
        XCTAssertEqual(live.snapshot().text, "said last")
        XCTAssertEqual(live.snapshot().samples, samples(2))
    }

    func testAFinalThatStartsInsideTheConfirmedWordsIsNotSaidTwice() {
        let live = transcript()
        live.record(result("one two", final: true, 0, 2))
        live.record(result("two three", final: true, 1, 3))
        XCTAssertEqual(live.snapshot().text, "one two")
        XCTAssertEqual(live.snapshot().samples, samples(2), "the boundary moved over words that were not taken")
        XCTAssertTrue(live.snapshot().isIrregular)
        live.record(result("four", final: true, 3, 4))
        live.finishedWithoutError()
        XCTAssertEqual(live.snapshot().text, "one two", "words were taken after the order broke")
        XCTAssertEqual(live.snapshot().samples, samples(2))
    }

    func testAFinalThatRunsBackwardsIsNotAdded() {
        let live = transcript()
        live.record(result("one", final: true, 0, 2))
        live.record(result("back", final: true, 3, 2.5))
        XCTAssertEqual(live.snapshot().text, "one")
        XCTAssertTrue(live.snapshot().isIrregular)
    }

    func testAFinalStartingATwentiethOfASecondEarlyIsStillTaken() {
        let live = transcript()
        live.record(result("one", final: true, 0, 2))
        live.record(result("two", final: true, 1.95, 3))
        XCTAssertEqual(live.snapshot().text, "one two")
        XCTAssertFalse(live.snapshot().isIrregular)
    }

    func testConfirmedWordsNeverCoverAudioTheRecognizerWasNotGiven() {
        let live = transcript(given: 2)
        live.record(result("one", final: true, 0, 2.4))
        XCTAssertEqual(live.snapshot().samples, samples(2))
    }

    func testAnEmptyFinalMovesTheBoundaryAndAddsNothing() {
        let live = transcript()
        live.record(result("  ", final: true, 0, 1))
        XCTAssertEqual(live.displayText, "")
        XCTAssertEqual(live.snapshot().samples, samples(1))
    }

    func testTheLongestSilenceBetweenWordsIsCounted() {
        let live = transcript()
        live.record(result("one", final: true, 0.5, 2))
        live.record(result("two", final: true, 3.2, 4))
        live.record(result("three", final: true, 4.1, 5))
        XCTAssertEqual(live.snapshot().longestGapSamples, samples(3.2) - samples(2))
    }

    func testABurstOfResultsAsksTheCardForOneRedraw() {
        let live = transcript()
        var asked = 0
        for word in 0..<20 {
            live.record(result("word \(word)", final: false, 0, 1))
            if live.claimPublish() { asked += 1 }
        }
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(live.textToPublish(), "word 19", "the redraw did not read the newest words")
        XCTAssertTrue(live.claimPublish(), "nothing could be published after the first redraw")
        XCTAssertEqual(live.resultCount, 20)
    }
}

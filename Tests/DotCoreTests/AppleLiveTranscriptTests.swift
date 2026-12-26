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
        XCTAssertEqual(live.snapshot().samples, samples(2))
        live.record(result("open words", final: true, 2, 4))
        XCTAssertEqual(live.snapshot().text, "settled open words")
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
        live.record(result("noise", final: false, 0, 1))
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

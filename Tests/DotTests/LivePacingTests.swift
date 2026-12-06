@testable import Dot
import XCTest

/// The live loop's waits between passes. No provider or recording is involved.
final class LivePacingTests: XCTestCase {
    func testAReplyThatMovedTheTranscriptIsFollowedWithoutAWait() {
        XCTAssertEqual(LivePacing.delay(after: .advanced), .zero)
    }

    func testAPartialWithTextAdvances() {
        XCTAssertEqual(LivePacing.Step(isCommit: false, text: "Hey Priya"), .advanced)
    }

    /// The ledger keeps the open audio when a partial comes back empty, so the
    /// same request is due again.
    func testAnEmptyPartialStalls() {
        XCTAssertEqual(LivePacing.Step(isCommit: false, text: ""), .stalled)
    }

    /// A commit moves the ledger past its audio even when it carries no words.
    func testAnEmptyCommitAdvances() {
        XCTAssertEqual(LivePacing.Step(isCommit: true, text: ""), .advanced)
    }

    func testTheLoopRechecksQuicklyWhileNoRequestIsDue() {
        XCTAssertEqual(LivePacing.delay(after: .nothingDue), .milliseconds(100))
    }

    /// An empty reply or a failure leaves the same audio due. Without a wait the
    /// next pass would send it again at once, back to back with the last one.
    func testAReplyThatDidNotMoveTheTranscriptWaitsBeforeTheAudioIsSentAgain() {
        XCTAssertEqual(LivePacing.delay(after: .stalled), .milliseconds(350))
        XCTAssertGreaterThan(LivePacing.delay(after: .stalled), LivePacing.delay(after: .nothingDue))
    }
}

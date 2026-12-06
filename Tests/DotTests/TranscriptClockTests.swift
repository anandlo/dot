@testable import Dot
import DotCore
import XCTest

/// The transcript card shows a length only when one was measured and it is at
/// least a second: a "0:00" reads as a recording of nothing.
@MainActor
final class TranscriptClockTests: XCTestCase {
    private let historyDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("TranscriptClockTests-\(UUID().uuidString)")

    override func tearDown() {
        try? FileManager.default.removeItem(at: historyDirectory)
        super.tearDown()
    }

    func testAFinishedTakeUnderASecondShowsNoLength() {
        XCTAssertNil(HUDClock.takeLength(0))
        XCTAssertNil(HUDClock.takeLength(0.99))
        XCTAssertEqual(HUDClock.takeLength(1.0), "0:01")
        XCTAssertEqual(HUDClock.takeLength(88.08), "1:28")
    }

    /// The running clock still starts at 0:00 while the take is going.
    func testTheRunningClockIsUnchanged() {
        XCTAssertEqual(HUDClock.string(for: 0), "0:00")
        XCTAssertEqual(HUDClock.string(for: 0.99), "0:00")
    }

    /// Paste last, Copy last, the palette and the history show words the
    /// history kept without their length, so the card has no clock.
    func testATranscriptShownAgainHasNoClock() throws {
        let hud = HUD(offscreen: true)
        let delegate = AppDelegate(
            hud: hud,
            recorder: Recorder(),
            historyURL: historyDirectory.appendingPathComponent("history.json")
        )
        delegate.showRememberedTranscript("Words from the history.", delivery: .copied)

        guard case .transcript(let text, let delivery, let elapsed, _) = hud.debugMode else {
            return XCTFail("the remembered words are not on a transcript card")
        }
        XCTAssertEqual(text, "Words from the history.")
        XCTAssertEqual(delivery, HUDDelivery.copied)
        XCTAssertNil(elapsed, "a remembered transcript claimed a recording length")
        hud.hide()
    }
}

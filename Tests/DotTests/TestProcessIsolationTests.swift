import DotCore
@testable import Dot
import XCTest

/// A test process shares the Mac with the person running it, so it keeps out
/// of their log and their keyboard shortcuts.
@MainActor
final class TestProcessIsolationTests: XCTestCase {
    func testThisProcessIsSeenAsATest() {
        XCTAssertTrue(SingleInstance.runsUnderXCTest())
    }

    func testATestLaunchLogsToAFileOfItsOwn() {
        let url = AppDelegate.launchLogURL()
        XCTAssertNotEqual(url.standardizedFileURL.path, Log.defaultURL().standardizedFileURL.path)
        XCTAssertTrue(
            url.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path),
            "the test log is not in the temporary directory: \(url.path)"
        )
        XCTAssertEqual(url.lastPathComponent, Log.fileName)
    }

    func testTheAppItselfStillLogsToTheUsualFile() {
        XCTAssertEqual(AppDelegate.launchLogURL(underTest: false), Log.defaultURL())
    }

    func testATestProcessClaimsNoGlobalInput() {
        XCTAssertFalse(AppDelegate.claimsGlobalInput())
        XCTAssertTrue(AppDelegate.claimsGlobalInput(underTest: false))
    }
}

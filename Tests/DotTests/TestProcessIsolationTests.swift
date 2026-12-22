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

    /// Runs in a home folder of its own, so a broken redirect meets stand-ins
    /// and never the person's files.
    func testATestReadsAndWritesNoneOfThePersonsFiles() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("DotTests-home-\(UUID().uuidString)", isDirectory: true)
        let previousHome = getenv("CFFIXED_USER_HOME").map { String(cString: $0) }
        setenv("CFFIXED_USER_HOME", home.path, 1)
        let scratch = [DotConfig.defaultURL(), HistoryStore.defaultURL()].map { AppDelegate.launchFileURL($0) }
        defer {
            if let previousHome { setenv("CFFIXED_USER_HOME", previousHome, 1) } else { unsetenv("CFFIXED_USER_HOME") }
            for url in scratch + [home] { try? FileManager.default.removeItem(at: url) }
        }
        let files = [DotConfig.defaultURL(), HistoryStore.defaultURL()]
        guard files.allSatisfy({ $0.path.hasPrefix(home.path) }) else {
            return XCTFail("the home folder did not move, so the test stops before it touches a file")
        }
        for url in scratch { try? FileManager.default.removeItem(at: url) }

        var theirs = DotConfig.default
        theirs.wordReplacements = [WordReplacement(write: "Theirs", heard: "theirs")]
        try theirs.save(to: files[0])
        HistoryStore.save(["their transcript"], to: files[1])
        let before = try files.map { try Data(contentsOf: $0) }

        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        let delegate = AppDelegate(hud: hud, recorder: Recorder())
        XCTAssertEqual(delegate.historyTextsForTesting, [], "the app under test read the person's history")
        delegate.loadConfigurationForTesting()
        XCTAssertEqual(delegate.configurationForTesting.wordReplacements, [], "the app under test read the person's configuration")
        XCTAssertEqual(delegate.historyTextsForTesting, [], "loading read the person's history")

        for debounced in [false, true] {
            let marker = "Saved \(debounced)"
            delegate.updateConfigurationForTesting {
                $0.wordReplacements = [WordReplacement(write: marker, heard: "saved")]
            }
            delegate.saveConfigurationForTesting(debounced: debounced)
            let deadline = Date(timeIntervalSinceNow: 10)
            func saved() -> Bool {
                files.map({ try? Data(contentsOf: $0) }) != before
                    || DotConfig.load(from: scratch[0]).wordReplacements.first?.write == marker
            }
            while !saved(), Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            }
            XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before, "a save reached the person's files, debounced: \(debounced)")
            XCTAssertEqual(DotConfig.load(from: scratch[0]).wordReplacements.first?.write, marker, "the save went nowhere, debounced: \(debounced)")
        }
    }

    func testTheAppItselfStillUsesTheUsualFiles() {
        for url in [DotConfig.defaultURL(), HistoryStore.defaultURL()] {
            XCTAssertEqual(AppDelegate.launchFileURL(url, underTest: false), url)
            XCTAssertNotEqual(AppDelegate.launchFileURL(url), url)
        }
    }
}

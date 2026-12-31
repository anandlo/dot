import AppKit
import DotCore
import XCTest
@testable import Dot

@MainActor
final class HUDWarmUpLaunchTests: XCTestCase {
    private var directory: URL!
    private var hud: HUD!
    private var delegate: AppDelegate!
    private var previousLogURL: URL?

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-warmup-launch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        previousLogURL = Log.shared.url
        XCTAssertTrue(Log.shared.openFile(at: directory.appendingPathComponent(Log.fileName)))
        hud = HUD(offscreen: true)
        hud.visualizer = .matrix
        hud.material = .black
        delegate = AppDelegate(hud: hud, recorder: Recorder())
        delegate.installHUDActions()
        AppDelegate.firstUseWarmUpSchedulingOverride = true
        AppDelegate.firstUseWarmUpWindowStatesOverride = []
        AppDelegate.settingsOffscreenForTesting = true
    }

    override func tearDown() async throws {
        AppDelegate.firstUseWarmUpSchedulingOverride = false
        AppDelegate.firstUseWarmUpWindowStatesOverride = nil
        AppDelegate.settingsOffscreenForTesting = false
        delegate = nil
        hud = nil
        Log.shared.flush()
        if let previousLogURL { _ = Log.shared.openFile(at: previousLogURL) }
        previousLogURL = nil
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    func testLaunchCardHideSchedulesOneWarmUpAfterTheDelay() throws {
        showLaunchCardThenHide()
        waitUntil { (try? self.warmUpLines().count == 1) ?? false }
        XCTAssertTrue(delegate.debugFirstUseWarmUpRan)
        XCTAssertEqual(try warmUpLines().count, 1)
        XCTAssertTrue(delegate.debugCodePages.debugIsRunning, "the drawn code is not kept in memory")
        XCTAssertFalse(delegate.debugCodePages.debugPages.isEmpty)
    }

    func testATakeKeepsItsCodeOnTheFastBeat() {
        delegate.debugNoteTakeStarted()
        XCTAssertFalse(delegate.debugCodePages.debugCardIsUp, "a start that shows no card would never leave the fast beat")
        delegate.debugOpenIsland()
        XCTAssertTrue(delegate.debugCodePages.debugCardIsUp)
        hud.showTranscribing()
        hud.hide()
        XCTAssertFalse(delegate.debugCodePages.debugCardIsUp)
    }

    func testACardShownBeforeTheWarmUpKeepsItsCode() {
        hud.showTranscribing()
        hud.hide()
        XCTAssertTrue(delegate.debugCodePages.debugIsRunning)
        XCTAssertFalse(delegate.debugCodePages.debugPages.isEmpty)
    }

    func testTakeStartedInsideTheDelayCancelsWarmUp() throws {
        showLaunchCardThenHide()
        delegate.debugNoteTakeStarted()
        RunLoop.main.run(until: Date().addingTimeInterval(1.4))
        XCTAssertEqual(try warmUpLines().count, 0, "a take that started inside the delay still got a warm-up")
        delegate.debugMarkLaunchCardShown()
        hud.showReady(shortcut: "⌘⇧M")
        hud.hide()
        RunLoop.main.run(until: Date().addingTimeInterval(1.4))
        XCTAssertEqual(try warmUpLines().count, 0, "a later hide ran the warm-up after a take had built the cards")
    }

    func testVisibleMainWindowBlocksAndCloseRearms() throws {
        AppDelegate.firstUseWarmUpWindowStatesOverride = [
            .init(isVisible: true, canBecomeMain: true),
        ]
        showLaunchCardThenHide()
        RunLoop.main.run(until: Date().addingTimeInterval(1.3))
        XCTAssertFalse(delegate.debugFirstUseWarmUpRan)

        AppDelegate.firstUseWarmUpWindowStatesOverride = []
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: nil)
        waitUntil { (try? self.warmUpLines().count == 1) ?? false }
        XCTAssertTrue(delegate.debugFirstUseWarmUpRan)
        XCTAssertEqual(try warmUpLines().count, 1)
    }

    func testSettingsIsBuiltOutOfSightAfterTheWarmUp() throws {
        showLaunchCardThenHide()
        waitUntil({ (try? self.lines("settings.built_ahead").count == 1) ?? false }, timeout: 30)
        // Waits for the keeper's queue, which writes the line.
        _ = delegate.debugCodePages.debugPages
        XCTAssertEqual(try lines("code_pages.learned").count, 2, "the code Settings was built with is not kept")
        XCTAssertEqual(try lines("hud.warmup").count, 1)
        XCTAssertEqual(try lines("settings.built_ahead").first?["steps"] as? Int, 6)
        XCTAssertFalse(NSApp.windows.contains { $0.title == "Dot Settings" && $0.isVisible })
    }

    func testATakeStopsTheSettingsBuildAndTheNextHiddenCardResumesIt() throws {
        showLaunchCardThenHide()
        waitUntil { self.delegate.debugSettingsIsBuilt }
        XCTAssertTrue(delegate.debugSettingsIsBuilt)
        delegate.debugNoteTakeStarted()
        waitUntil { (try? self.lines("settings.built_ahead").count == 1) ?? false }
        let first = try XCTUnwrap(lines("settings.built_ahead").first?["steps"] as? Int)
        XCTAssertLessThan(first, 6, "the build ran on after a take had started")

        hud.showReady(shortcut: "⌘⇧M")
        hud.hide()
        waitUntil({ (try? self.lines("settings.built_ahead").count == 2) ?? false }, timeout: 30)
        let steps = try lines("settings.built_ahead").compactMap { $0["steps"] as? Int }
        XCTAssertEqual(steps.reduce(0, +), 6, "the build did not go on where it stopped")
    }

    func testAVisibleWindowKeepsSettingsFromBeingBuilt() throws {
        delegate.debugNoteTakeStarted()
        AppDelegate.firstUseWarmUpWindowStatesOverride = [
            .init(isVisible: true, canBecomeMain: true),
        ]
        hud.showReady(shortcut: "⌘⇧M")
        hud.hide()
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        XCTAssertFalse(delegate.debugSettingsIsBuilt)

        AppDelegate.firstUseWarmUpWindowStatesOverride = []
        hud.showReady(shortcut: "⌘⇧M")
        hud.hide()
        waitUntil { self.delegate.debugSettingsIsBuilt }
        XCTAssertTrue(delegate.debugSettingsIsBuilt)
    }

    func testXCTestIsolationStillSuppressesSchedulingByDefault() throws {
        AppDelegate.firstUseWarmUpSchedulingOverride = false
        showLaunchCardThenHide()
        RunLoop.main.run(until: Date().addingTimeInterval(1.3))
        XCTAssertFalse(delegate.debugFirstUseWarmUpRan)
        XCTAssertEqual(try warmUpLines().count, 0)
    }

    private func showLaunchCardThenHide() {
        hud.showReady(shortcut: "⌘⇧M")
        delegate.debugMarkLaunchCardShown()
        hud.hide()
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func warmUpLines() throws -> [[String: Any]] { try lines("hud.warmup") }

    private func lines(_ event: String) throws -> [[String: Any]] {
        Log.shared.flush()
        let text = try String(contentsOf: directory.appendingPathComponent(Log.fileName), encoding: .utf8)
        return try text.split(separator: "\n").compactMap { line in
            guard let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["event"] as? String == event else { return nil }
            return object
        }
    }
}

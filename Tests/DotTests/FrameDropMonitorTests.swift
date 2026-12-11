import AppKit
import DotCore
import XCTest
@testable import Dot

/// Every display frame the main thread misses is counted and logged, during
/// scroll tracking too, and the log cannot be flooded.
@MainActor
final class FrameDropMonitorTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        FrameDropMonitor.shared.debugReset()
        DotScrollInteraction.debugReset()
    }

    override func tearDown() async throws {
        FrameDropMonitor.shared.debugReset()
        DotScrollInteraction.debugReset()
        try await super.tearDown()
    }

    func testAGapCountsTheFramesItMissed() {
        let frame60 = 1.0 / 60
        XCTAssertNil(FrameDropMonitor.hitch(previous: 1, current: 1 + frame60, frameDuration: frame60))
        XCTAssertNil(FrameDropMonitor.hitch(previous: 1, current: 1 + frame60 * 1.4, frameDuration: frame60))
        XCTAssertEqual(FrameDropMonitor.hitch(previous: 1, current: 1 + frame60 * 2, frameDuration: frame60)?.dropped, 1)
        XCTAssertEqual(FrameDropMonitor.hitch(previous: 1, current: 1 + frame60 * 5, frameDuration: frame60)?.dropped, 4)
        let frame120 = 1.0 / 120
        let hitch = FrameDropMonitor.hitch(previous: 2, current: 2 + 0.1, frameDuration: frame120)
        XCTAssertEqual(hitch?.dropped, 11)
        XCTAssertEqual(hitch?.gapMS ?? 0, 100, accuracy: 0.01)
        XCTAssertNil(FrameDropMonitor.hitch(previous: 2, current: 2, frameDuration: frame60))
        XCTAssertNil(FrameDropMonitor.hitch(previous: 2, current: 3, frameDuration: 0))
    }

    func testEveryHitchIsCountedButTheLogHasABudget() {
        let monitor = FrameDropMonitor.shared
        let hitch = FrameDropMonitor.Hitch(dropped: 2, gapMS: 50, frameMS: 16.7)
        let count = FrameDropMonitor.linesPerMinute + 60
        for index in 0..<count {
            monitor.record(hitch, at: 1_000 + Double(index) * 0.01)
        }
        XCTAssertEqual(monitor.totalHitches, count)
        XCTAssertEqual(monitor.totalDroppedFrames, count * 2)
        XCTAssertEqual(monitor.debugLinesInWindow, FrameDropMonitor.linesPerMinute)
        XCTAssertEqual(monitor.debugSuppressedHitches, 60)

        monitor.record(hitch, at: 1_000 + 61)
        XCTAssertEqual(monitor.debugLinesInWindow, 1, "a new minute did not reopen the budget")
        XCTAssertEqual(monitor.debugSuppressedHitches, 0)
    }

    func testADropNamesTheAnimationsThatWereRunning() {
        let monitor = FrameDropMonitor.shared
        XCTAssertEqual(monitor.sourceLabel, "idle")
        monitor.begin("swatch")
        monitor.begin("swatch")
        monitor.setHUDActive(true)
        DotScrollInteraction.beginLiveScroll()
        XCTAssertEqual(monitor.sourceLabel, "hud,scroll,swatch")
        monitor.end("swatch")
        XCTAssertEqual(monitor.sourceLabel, "hud,scroll,swatch", "one of two swatches is still running")
        monitor.end("swatch")
        DotScrollInteraction.endLiveScroll()
        monitor.setHUDActive(false)
        XCTAssertEqual(monitor.sourceLabel, "idle")
    }

    /// Runs the main run loop in the mode AppKit uses while a scroll tracks.
    private func runTracking(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            _ = RunLoop.main.run(mode: .eventTracking, before: deadline)
        }
    }

    private func blockMainThread(milliseconds: UInt32) {
        usleep(milliseconds * 1_000)
    }

    func testABlockedMainThreadIsCountedFromTheDisplayLink() throws {
        try XCTSkipIf(NSScreen.main == nil, "no display to link to")
        let monitor = FrameDropMonitor.shared
        monitor.start()
        monitor.setHUDActive(true)
        XCTAssertTrue(monitor.debugIsLinked, "the monitor did not link while the HUD was rendering")
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertGreaterThan(monitor.debugCallbacks, 5, "the display link is not firing")
        let before = monitor.totalDroppedFrames
        blockMainThread(milliseconds: 120)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertGreaterThanOrEqual(
            monitor.totalDroppedFrames - before,
            5,
            "a 120 ms main-thread block was not counted as missed frames"
        )
        monitor.setHUDActive(false)
        if !NSApplication.shared.isActive {
            XCTAssertFalse(monitor.debugIsLinked, "the link kept running with nothing on screen")
        }
    }

    func testDropsAreCountedWhileAScrollIsTracking() throws {
        try XCTSkipIf(NSScreen.main == nil, "no display to link to")
        let monitor = FrameDropMonitor.shared
        monitor.start()
        monitor.setHUDActive(true)
        runTracking(0.25)
        let callbacks = monitor.debugCallbacks
        runTracking(0.25)
        XCTAssertGreaterThan(monitor.debugCallbacks - callbacks, 3, "the link stops while a scroll is tracking")
        let before = monitor.totalDroppedFrames
        blockMainThread(milliseconds: 120)
        runTracking(0.15)
        XCTAssertGreaterThanOrEqual(monitor.totalDroppedFrames - before, 5)
    }

    // MARK: - What filled a gap

    /// Links the monitor to the HUD's clock and lets it settle, or skips.
    private func linkedMonitor() throws -> FrameDropMonitor {
        try XCTSkipIf(NSScreen.main == nil, "no display to link to")
        let monitor = FrameDropMonitor.shared
        monitor.start()
        monitor.setHUDActive(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertGreaterThan(monitor.debugCallbacks, 5, "the display link is not firing")
        return monitor
    }

    /// The longest gap counted after the first `skipping` hitches.
    private func longestGap(
        _ monitor: FrameDropMonitor,
        after skipping: Int
    ) throws -> FrameDropMonitor.DebugHitch {
        try XCTUnwrap(
            monitor.debugHitches.dropFirst(skipping).max { $0.gapMS < $1.gapMS },
            "the block was not counted as a drop"
        )
    }

    func testABusyMainThreadIsChargedToTheGap() throws {
        let monitor = try linkedMonitor()
        let before = monitor.debugHitches.count
        burnThreadCPU(milliseconds: 120)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let gap = try longestGap(monitor, after: before)
        let execution = try XCTUnwrap(gap.execution, "the drop carried no reading of the main thread")
        XCTAssertGreaterThanOrEqual(gap.gapMS, 120)
        XCTAssertGreaterThanOrEqual(
            execution.mainCPUMS,
            115,
            "120 ms of main-thread work was not charged to the gap it caused"
        )
        XCTAssertLessThanOrEqual(execution.mainCPUMS, gap.gapMS + 1, "one thread ran for longer than the gap")
    }

    func testASleepingMainThreadIsNotChargedAsWork() throws {
        let monitor = try linkedMonitor()
        let before = monitor.debugHitches.count
        blockMainThread(milliseconds: 120)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let gap = try longestGap(monitor, after: before)
        let execution = try XCTUnwrap(gap.execution, "the drop carried no reading of the main thread")
        XCTAssertGreaterThanOrEqual(gap.gapMS, 120)
        XCTAssertLessThan(execution.mainCPUMS, 20, "a main thread that waited was charged as working")
    }

    func testADropNamesTheChangesThatLandedInIt() throws {
        let monitor = try linkedMonitor()
        monitor.mark("live_text")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(
            monitor.debugPendingEvents.isEmpty,
            "a change followed by frames on time was kept for a later drop"
        )
        let before = monitor.debugHitches.count
        monitor.mark("card")
        blockMainThread(milliseconds: 120)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let gap = try longestGap(monitor, after: before)
        XCTAssertEqual(gap.events, ["card"])
    }

    func testADropLineSaysWhatFilledTheGap() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-frame-drop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Never reopen the default log here: that is the user's real
        // ~/Library/Logs/Dot/Dot.log, and every later test would write to it.
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(Log.fileName)
        XCTAssertTrue(Log.shared.openFile(at: url))

        FrameDropMonitor.shared.record(
            FrameDropMonitor.Hitch(dropped: 5, gapMS: 100, frameMS: 16.7),
            at: 1_000,
            execution: ExecutionDelta(mainCPUMS: 81.25, mainSystemMS: 3.04, faults: 120, pageins: 7, cpuWaitMS: 12.36),
            events: ["mode", "card"]
        )
        Log.shared.flush()

        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        let drops = try lines.compactMap {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }.filter { $0["event"] as? String == "frame.drop" }
        let line = try XCTUnwrap(drops.last, "no frame.drop line was written")
        XCTAssertEqual(line["main_cpu_ms"] as? Double ?? -1, 81.3, accuracy: 0.000_1)
        XCTAssertEqual(line["main_sys_ms"] as? Double ?? -1, 3.0, accuracy: 0.000_1)
        XCTAssertEqual(line["proc_faults"] as? Int, 120)
        XCTAssertEqual(line["proc_pageins"] as? Int, 7)
        XCTAssertEqual(line["proc_cpu_wait_ms"] as? Double ?? -1, 12.4, accuracy: 0.000_1)
        XCTAssertEqual(line["events"] as? String, "card,mode")
    }

    func testTheIslandMarksTheChangesItMakes() {
        let monitor = FrameDropMonitor.shared
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.showRecording(elapsed: "0:00")
        XCTAssertTrue(monitor.debugPendingEvents.contains("mode"), "the recording card did not mark its mode")

        monitor.debugReset()
        hud.showLiveText("hello there")
        XCTAssertEqual(monitor.debugPendingEvents, ["partial", "live_text", "card"])

        monitor.debugReset()
        hud.showLiveText("hello there, and more")
        XCTAssertEqual(
            monitor.debugPendingEvents,
            ["partial", "live_text"],
            "a partial that only changed the words was marked as more than new text"
        )
    }

    func testAGestureTraceMeasuresBothEdges() {
        var trace = ScrollGestureTrace(surface: "settings", now: 10)
        trace.record(originY: 0, maxY: 400, now: 10.016)
        trace.record(originY: -28.4, maxY: 400, now: 10.032)
        trace.record(originY: 200, maxY: 400, now: 10.120)
        trace.record(originY: 431.25, maxY: 400, now: 10.136)
        XCTAssertEqual(trace.updates, 4)
        XCTAssertEqual(trace.topOverscroll, 28.4, accuracy: 0.001)
        XCTAssertEqual(trace.bottomOverscroll, 31.25, accuracy: 0.001)
        XCTAssertEqual(trace.maxBoundsGapMS, 88, accuracy: 0.01)
        let fields = trace.fields(now: 10.2, elastic: true)
        guard case .string("settings") = fields["surface"],
              case .int(4) = fields["updates"],
              case .bool(true) = fields["elastic"],
              case .double(let ms) = fields["ms"] else {
            return XCTFail("the gesture line is missing fields: \(fields)")
        }
        XCTAssertEqual(ms, 200, accuracy: 0.5)
    }
}

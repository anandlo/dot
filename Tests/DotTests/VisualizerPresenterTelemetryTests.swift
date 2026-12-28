import AppKit
import DotCore
import QuartzCore
import XCTest
@testable import Dot

/// Each take the visualizer's thread drew ends with one line that says how
/// its frames reached the screen, and every frame-drop and stall line says how
/// many visualizer frames reached the screen while the main thread was away.
@MainActor
final class VisualizerPresenterTelemetryTests: XCTestCase {
    private var log: TemporaryLog!

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        log = try TemporaryLog()
        FrameDropMonitor.shared.debugReset()
        VisualizerPresenterStatistics.isDrivingTake = false
    }

    override func tearDown() async throws {
        VisualizerPresenterStatistics.isDrivingTake = false
        FrameDropMonitor.shared.debugReset()
        log.remove()
        try await super.tearDown()
    }

    func testATakeEndsWithItsFrameLine() throws {
        let statistics = VisualizerPresenterStatistics()
        statistics.beginTake()
        // 100 frames at 120 Hz, one 40 ms gap, then 20 more at 120 Hz.
        var time = 1_000.0
        for index in 0..<121 {
            if index > 0 { time += index == 100 ? 0.040 : 1.0 / 120 }
            statistics.recordPresented(at: time)
        }
        for index in 0..<50 {
            statistics.recordRaster(milliseconds: index == 49 ? 6.5 : 1.0 + Double(index % 5) * 0.1)
        }
        statistics.recordSkipped()
        statistics.recordSkipped()

        let summary = try XCTUnwrap(statistics.finishTake())
        XCTAssertNil(statistics.finishTake(), "a finished take was written twice")
        let line = try XCTUnwrap(log.lines("visualizer.presenter.frames").last)
        XCTAssertEqual(line["presented"] as? Int, 121)
        XCTAssertEqual(line["interval_p50_ms"] as? Double ?? -1, 1000.0 / 120, accuracy: 0.01)
        XCTAssertEqual(line["interval_p95_ms"] as? Double ?? -1, 1000.0 / 120, accuracy: 0.01)
        XCTAssertEqual(line["interval_max_ms"] as? Double ?? -1, 40, accuracy: 0.01)
        XCTAssertEqual(line["over_25_ms"] as? Int, 1)
        XCTAssertEqual(line["raster_max_ms"] as? Double ?? -1, 6.5, accuracy: 0.001)
        XCTAssertEqual(line["raster_p95_ms"] as? Double ?? -1, summary.rasterP95, accuracy: 0.001)
        XCTAssertEqual(line["skipped"] as? Int, 2)
        XCTAssertEqual(summary.presented, 121)
    }

    /// A take's line says when the thread first committed and when the
    /// display first reported one of its frames, measured from the take's
    /// start, and how many frames the island drew under the thread's layer.
    func testATakeSaysWhenTheThreadFirstCommittedAndFirstPresented() throws {
        let statistics = VisualizerPresenterStatistics()
        let start = 1_000.0
        statistics.beginTake(now: start)
        statistics.recordCommit(now: start + 0.012)
        statistics.recordOverlap()
        statistics.recordOverlap()
        statistics.recordPresented(at: start + 0.030, reportedAt: start + 0.071)
        // A later commit and a later report do not move the firsts.
        statistics.recordCommit(now: start + 0.100)
        statistics.recordPresented(at: start + 0.100, reportedAt: start + 0.120)
        let summary = try XCTUnwrap(statistics.finishTake())
        XCTAssertEqual(summary.firstCommitMS, 12, accuracy: 0.001)
        XCTAssertEqual(summary.firstPresentedMS, 71, accuracy: 0.001)
        XCTAssertEqual(summary.overlapFrames, 2)
        let line = try XCTUnwrap(log.lines("visualizer.presenter.frames").last)
        XCTAssertEqual(line["first_commit_ms"] as? Double ?? -1, 12, accuracy: 0.001)
        XCTAssertEqual(line["first_presented_ms"] as? Double ?? -1, 71, accuracy: 0.001)
        XCTAssertEqual(line["overlap_frames"] as? Int, 2)
    }

    /// A take whose frames the display never reported says -1 for the first
    /// report, still says when the thread committed, and counts the frames
    /// the island drew under the thread's shown layer.
    func testATakeThatNeverPresentedSaysSo() throws {
        let statistics = VisualizerPresenterStatistics()
        let start = 2_000.0
        statistics.beginTake(now: start)
        statistics.recordOverlap()
        statistics.recordCommit(now: start + 0.020)
        // A dropped drawable reports presentedTime 0, which is no report.
        statistics.recordPresented(at: 0)
        let summary = try XCTUnwrap(statistics.finishTake())
        XCTAssertEqual(summary.firstCommitMS, 20, accuracy: 0.001)
        XCTAssertEqual(summary.firstPresentedMS, -1)
        XCTAssertEqual(summary.overlapFrames, 1)
        let line = try XCTUnwrap(log.lines("visualizer.presenter.frames").last)
        XCTAssertEqual(line["first_commit_ms"] as? Double ?? -1, 20, accuracy: 0.001)
        XCTAssertEqual(line["first_presented_ms"] as? Double ?? 0, -1)
        XCTAssertEqual(line["overlap_frames"] as? Int, 1)
    }

    /// A take that commits nothing says -1 for the first commit too.
    func testATakeThatNeverCommittedSaysSo() throws {
        let statistics = VisualizerPresenterStatistics()
        let start = 3_000.0
        statistics.beginTake(now: start)
        statistics.recordOverlap()
        statistics.recordOverlap()
        statistics.recordOverlap()
        let summary = try XCTUnwrap(statistics.finishTake())
        XCTAssertEqual(summary.firstCommitMS, -1)
        XCTAssertEqual(summary.firstPresentedMS, -1)
        XCTAssertEqual(summary.overlapFrames, 3)
        let line = try XCTUnwrap(log.lines("visualizer.presenter.frames").last)
        XCTAssertEqual(line["first_commit_ms"] as? Double ?? 0, -1)
        XCTAssertEqual(line["first_presented_ms"] as? Double ?? 0, -1)
        XCTAssertEqual(line["overlap_frames"] as? Int, 3)
    }

    /// A drawable or a report of the take before, still in flight when the
    /// next take begins, cannot set the new take's first commit or first
    /// report, and is not counted as one of its frames.
    func testAFrameOfTheTakeBeforeCannotSetThisTakesFirsts() throws {
        let statistics = VisualizerPresenterStatistics()
        let start = 4_000.0
        statistics.beginTake(now: start, take: 1)
        statistics.recordCommit(now: start + 0.010, take: 1)
        _ = statistics.finishTake()
        statistics.beginTake(now: start + 1, take: 2)
        statistics.recordCommit(now: start + 1.010, take: 1)
        statistics.recordPresented(at: start + 1.050, reportedAt: start + 1.060, take: 1)
        let before = statistics.current()
        XCTAssertEqual(before.firstCommitMS, -1, "a frame of the take before set this take's first commit")
        XCTAssertEqual(before.firstPresentedMS, -1, "a report of the take before set this take's first report")
        XCTAssertEqual(before.presented, 0, "a report of the take before was counted in this take")
        statistics.recordCommit(now: start + 1.020, take: 2)
        statistics.recordPresented(at: start + 1.100, reportedAt: start + 1.130, take: 2)
        let summary = try XCTUnwrap(statistics.finishTake())
        XCTAssertEqual(summary.firstCommitMS, 20, accuracy: 0.001)
        XCTAssertEqual(summary.firstPresentedMS, 130, accuracy: 0.001)
        XCTAssertEqual(summary.presented, 1)
    }

    /// The frame line says why the picture was held, what came back unshown
    /// and in what state the machine ended the take.
    func testTheFrameLineSaysWhyThePictureWasHeld() throws {
        let statistics = VisualizerPresenterStatistics(countsPresentedFrames: false)
        statistics.beginTake(now: 100, take: 1)
        let period = 1.0 / 60
        func frame(_ number: Int, shown: Int?) {
            let woke = 100 + Double(number) * period + 0.001
            statistics.recordCallback(at: woke, interval: period, clock: "refresh", due: woke)
            statistics.recordFrameCommit(
                frame: number, epoch: 1, at: woke + 0.001, deadline: woke + period,
                period: period, take: 1
            )
            statistics.recordFrameGPU(frame: number, epoch: 1, end: woke + 0.004, take: 1)
            statistics.recordFrameReport(
                frame: number, epoch: 1, presentedTime: shown.map { 100 + Double($0) * period } ?? 0, take: 1)
        }
        statistics.recordNoDrawable()
        frame(1, shown: 4)
        frame(2, shown: 5)
        frame(3, shown: nil)
        statistics.setWindowHidden(true)
        frame(4, shown: nil)
        statistics.setWindowHidden(false)
        statistics.recordNoDrawable()
        frame(5, shown: 9)
        frame(6, shown: 12)
        // A frame of the take before.
        statistics.recordFrameReport(frame: 6, epoch: 1, presentedTime: 200, take: 0)
        let summary = try XCTUnwrap(statistics.finishTake())
        let line = try XCTUnwrap(log.lines("visualizer.presenter.frames").last)
        XCTAssertEqual(line["held"] as? Int, 1)
        XCTAssertEqual(line["held_unshown"] as? Int, 1)
        XCTAssertEqual(line["held_undecided"] as? Int, 0)
        XCTAssertEqual(line["held_wake_late"] as? Int, 0)
        XCTAssertEqual(line["held_no_drawable"] as? Int, 0)
        XCTAssertEqual(line["held_commit_late"] as? Int, 0)
        XCTAssertEqual(line["held_gpu_late"] as? Int, 0)
        XCTAssertEqual(line["held_shown_late"] as? Int, 1)
        XCTAssertEqual(line["unshown_stretches"] as? Int, 1)
        XCTAssertEqual(line["unshown_longest_ms"] as? Double ?? -1, 2000 * period, accuracy: 0.001)
        XCTAssertEqual(line["unshown_hidden"] as? Int, 1)
        XCTAssertEqual(line["commit_to_gpu_end_longest_ms"] as? Double ?? -1, 3, accuracy: 0.001)
        XCTAssertTrue(["nominal", "fair", "serious", "critical"].contains(line["thermal_state"] as? String))
        XCTAssertEqual(line["low_power"] as? Bool, ProcessInfo.processInfo.isLowPowerModeEnabled)
        XCTAssertEqual(summary.pictures.held, 1)
        statistics.beginTake(now: 300, take: 2)
        XCTAssertEqual(statistics.current().pictures, VisualizerHeldPictures.Counts())
    }

    /// A pause is not an interval between two frames.
    func testAPauseIsNotCountedAsAGap() throws {
        let statistics = VisualizerPresenterStatistics()
        statistics.beginTake()
        statistics.recordPresented(at: 10)
        statistics.recordPresented(at: 10 + 1.0 / 60)
        statistics.resetCadence()
        statistics.recordPresented(at: 12)
        statistics.recordPresented(at: 12 + 1.0 / 60)
        let summary = statistics.current()
        XCTAssertEqual(summary.presented, 4)
        XCTAssertEqual(summary.intervalMax, 1000.0 / 60, accuracy: 0.01)
        XCTAssertEqual(summary.over25ms, 0)
    }

    func testEveryPresentedFrameIsCountedForTheProcess() {
        let statistics = VisualizerPresenterStatistics()
        let before = VisualizerPresenterStatistics.presentedFrames
        for index in 0..<7 {
            statistics.recordPresented(at: 20 + Double(index) / 120)
        }
        XCTAssertEqual(VisualizerPresenterStatistics.presentedFrames - before, 7)
    }

    /// A frame-drop line counts the visualizer frames presented across its gap.
    func testAFrameDropSaysHowManyVisualizerFramesReachedTheScreen() throws {
        let monitor = FrameDropMonitor.shared
        let statistics = VisualizerPresenterStatistics()
        let start = 5_000.0
        VisualizerPresenterStatistics.isDrivingTake = true
        monitor.debugFrameFired(timestamp: start, frameDuration: 1.0 / 120)
        for index in 0..<11 {
            statistics.recordPresented(at: start + Double(index + 1) / 120)
        }
        monitor.debugFrameFired(timestamp: start + 0.1, frameDuration: 1.0 / 120)

        let line = try XCTUnwrap(log.lines("frame.drop").last, "no frame.drop line was written")
        XCTAssertEqual(line["visualizer_presented"] as? Int, 11)
    }

    /// A stall line counts the visualizer frames presented across the stall.
    func testAStallSaysHowManyVisualizerFramesReachedTheScreen() throws {
        let heartbeat = MainThreadHeartbeat()
        let statistics = VisualizerPresenterStatistics()
        let start = CACurrentMediaTime()
        VisualizerPresenterStatistics.isDrivingTake = true
        heartbeat.debugTick(at: start)
        for index in 0..<24 {
            statistics.recordPresented(at: start + Double(index + 1) / 120)
        }
        heartbeat.debugTick(at: start + 0.2)

        let line = try XCTUnwrap(log.lines("thread.stall").last, "no thread.stall line was written")
        XCTAssertEqual(line["visualizer_presented"] as? Int, 24)
        XCTAssertEqual(line["ms"] as? Double ?? -1, 200, accuracy: 0.5)
    }

    /// Without a take on the visualizer's thread, neither line carries the key.
    func testTheLinesLeaveTheCountOutWhenNoThreadDrawsTheTake() throws {
        let monitor = FrameDropMonitor.shared
        let start = 6_000.0
        monitor.debugFrameFired(timestamp: start, frameDuration: 1.0 / 120)
        monitor.debugFrameFired(timestamp: start + 0.1, frameDuration: 1.0 / 120)
        let heartbeat = MainThreadHeartbeat()
        let now = CACurrentMediaTime()
        heartbeat.debugTick(at: now)
        heartbeat.debugTick(at: now + 0.2)

        let drop = try XCTUnwrap(log.lines("frame.drop").last, "no frame.drop line was written")
        let stall = try XCTUnwrap(log.lines("thread.stall").last, "no thread.stall line was written")
        XCTAssertNil(drop["visualizer_presented"])
        XCTAssertNil(stall["visualizer_presented"])
    }

    /// A take's rings are allocated once: a second take reuses them and
    /// starts from zero.
    func testASecondTakeStartsFromZero() throws {
        let statistics = VisualizerPresenterStatistics()
        statistics.beginTake()
        statistics.recordPresented(at: 1)
        statistics.recordPresented(at: 1.05)
        statistics.recordRaster(milliseconds: 9)
        statistics.recordSkipped()
        _ = statistics.finishTake()
        statistics.beginTake()
        statistics.recordPresented(at: 2)
        statistics.recordPresented(at: 2 + 1.0 / 120)
        let summary = statistics.current()
        XCTAssertEqual(summary.presented, 2)
        XCTAssertEqual(summary.intervalMax, 1000.0 / 120, accuracy: 0.01)
        XCTAssertEqual(summary.over25ms, 0)
        XCTAssertEqual(summary.rasterMax, 0)
        XCTAssertEqual(summary.skipped, 0)
    }
}

/// What the line says about frames that were late, and whose lateness it was.
@MainActor
final class VisualizerPresenterLateFrameTests: XCTestCase {
    private var log: TemporaryLog!
    private let frame = 1.0 / 60

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        log = try TemporaryLog()
        FrameDropMonitor.shared.debugReset()
    }

    override func tearDown() async throws {
        FrameDropMonitor.shared.debugReset()
        log.remove()
        try await super.tearDown()
    }

    private func line() throws -> [String: Any] {
        try XCTUnwrap(log.lines("visualizer.presenter.frames").last)
    }

    func testTheLineCountsCallbacksThatCameMoreThanEightMillisecondsLate() throws {
        let statistics = VisualizerPresenterStatistics()
        statistics.beginTake()
        var time = 7_000.0
        // On time, 7 ms late, 13 ms late, on time, then after a pause.
        for gap in [0, frame, frame + 0.007, frame + 0.013, frame] {
            time += gap
            statistics.recordCallback(at: time, interval: frame)
        }
        statistics.resetCadence()
        statistics.recordCallback(at: time + 5, interval: frame)
        statistics.recordCallback(at: time + 5 + frame, interval: frame)
        statistics.finishTake()
        XCTAssertEqual(try line()["late_callbacks"] as? Int, 1)
        XCTAssertEqual(try line()["late_callbacks_with_main"] as? Int, 0)
    }

    /// The main thread's link reports its own gap after it ends, which is
    /// after the visualizer's late callback inside it.
    func testALateCallbackDuringALateMainThreadFrameIsSaidToCoincide() throws {
        let statistics = VisualizerPresenterStatistics()
        statistics.beginTake()
        let start = 8_000.0
        statistics.recordCallback(at: start, interval: frame)
        statistics.recordCallback(at: start + 0.050, interval: frame)
        statistics.resetCadence()
        statistics.recordCallback(at: start + 2, interval: frame)
        statistics.recordCallback(at: start + 2.050, interval: frame)
        // A 40 ms hole of the main thread that overlaps the first alone.
        FrameDropMonitor.shared.record(
            FrameDropMonitor.Hitch(dropped: 1, gapMS: 40, frameMS: frame * 1000), at: start + 0.060
        )
        statistics.finishTake()
        XCTAssertEqual(try line()["late_callbacks"] as? Int, 2)
        XCTAssertEqual(try line()["late_callbacks_with_main"] as? Int, 1)
    }

    /// A frame shown after its time counts when it was committed in time, and
    /// not when the commit was already late.
    func testTheLineSeparatesLateCommitsFromLatePresentation() throws {
        let statistics = VisualizerPresenterStatistics()
        statistics.beginTake()
        let target = 9_000.0
        statistics.recordPresented(at: target, target: target, committedInTime: true)
        statistics.recordPresented(at: target + 2 * frame, target: target + frame, committedInTime: true)
        statistics.recordPresented(at: target + 4 * frame, target: target + 2 * frame, committedInTime: false)
        statistics.recordLateCommit()
        statistics.finishTake()
        XCTAssertEqual(try line()["late_presented"] as? Int, 1)
        XCTAssertEqual(try line()["late_commits"] as? Int, 1)
    }

    /// The count is taken on the thread that draws, once per refresh: it may
    /// neither allocate nor cost more than 0.05 ms.
    func testCountingACallbackCostsNoAllocationAndNoTime() throws {
        try XCTSkipUnless(MainThreadAllocations.isAvailable, "malloc_logger is not available")
        let statistics = VisualizerPresenterStatistics()
        statistics.beginTake()
        statistics.recordCallback(at: 100, interval: frame)
        var time = 100.0
        let started = CACurrentMediaTime()
        let counted = MainThreadAllocations.count {
            // A `while` loop: an unoptimised `for` over a range allocates
            // once each time round, which is not what is counted here.
            var left = 2_000
            while left > 0 {
                time += 0.040
                statistics.recordCallback(at: time, interval: 1.0 / 60)
                statistics.recordLateCommit()
                left -= 1
            }
        }
        let each = (CACurrentMediaTime() - started) / 2_000 * 1000
        XCTAssertEqual(counted.allocations, 0)
        XCTAssertLessThan(each, 0.05, "milliseconds a callback")
        statistics.finishTake()
        XCTAssertEqual(try line()["late_callbacks"] as? Int, 2_000)
    }

    /// The link's callback counts what it was given: a commit after the
    /// commit deadline is late although the frame is not dropped.
    func testAFrameCommittedAfterItsDeadlineIsCounted() throws {
        let channel = VisualizerPresenterChannel()
        let worker = VisualizerPresenterWorker(
            channel: channel,
            reader: VisualizerAudioReader { ScriptedVoice.reading(at: 1) },
            options: VisualizerWorkerOptions(
                clock: .manual, delivery: nil, reportsPresentation: { false },
                makeDevice: { presenterTestDevice() }
            )
        )
        var config = VisualizerPresenterConfig()
        config.generation = 1
        config.boundsSize = CGSize(width: 316, height: 26)
        config.backingScale = 2
        config.visualizer = .matrix
        config.visible = true
        config.isRecording = true
        config.take = 1
        let initial = config
        channel.state.withLock { state in
            state.config = initial
            state.running = true
            state.epoch = 1
        }
        channel.statistics.beginTake(take: 1)
        XCTAssertTrue(worker.reconcile())
        let now = CACurrentMediaTime()
        worker.linkFired(at: now, commitDeadline: now - 0.001, presentation: now + 1, drawable: nil)
        worker.linkFired(at: now + 0.040, commitDeadline: now + 2, presentation: now + 2, drawable: nil)
        channel.statistics.finishTake()
        XCTAssertEqual(try line()["late_commits"] as? Int, 1)
        XCTAssertEqual(try line()["late_callbacks"] as? Int, 1)
    }
}

import XCTest
@testable import Dot

/// Why a picture was held, and the stretches no frame was shown in.
final class VisualizerHeldPicturesTests: XCTestCase {
    private let period = 1.0 / 60

    private func moment(_ refresh: Int) -> Double { 100 + Double(refresh) * period }

    /// One frame a refresh, asked 1 ms after it and shown three refreshes
    /// after it.
    private struct Run {
        var held = VisualizerHeldPictures()
        var causes: [VisualizerHeldPictures.Cause] = []
    }

    private func commit(
        _ run: inout Run, _ frame: Int, epoch: Int = 1, late: Double = 0, commitAfter: Double = 0.002,
        gpu: Double? = 0.003
    ) {
        let woke = moment(frame) + 0.001 + late
        run.held.woke(at: woke, due: moment(frame) + 0.001, interval: period)
        run.held.committed(
            frame: frame, epoch: epoch, at: woke - 0.001 + commitAfter,
            deadline: moment(frame + 1) + late, expected: moment(frame + 3), period: period
        )
        if let gpu { run.held.finishedGPU(frame: frame, epoch: epoch, at: moment(frame) + gpu) }
    }

    private func report(_ run: inout Run, _ frame: Int, epoch: Int = 1, at refresh: Int?) {
        if let cause = run.held.reported(frame: frame, epoch: epoch, presentedAt: refresh.map(moment) ?? 0) {
            run.causes.append(cause)
        }
    }

    /// Frames 1...4 on time, then frame 5 as given, shown a refresh late.
    private func held(_ fifth: (inout Run) -> Void) -> Run {
        var run = Run()
        for frame in 1...4 { commit(&run, frame) }
        for frame in 1...4 { report(&run, frame, at: frame + 3) }
        fifth(&run)
        report(&run, 5, at: 9)
        return run
    }

    func testFramesShownARefreshApartHoldNothing() {
        var run = Run()
        for frame in 1...40 {
            commit(&run, frame)
            if frame > 3 { report(&run, frame - 3, at: frame) }
        }
        XCTAssertEqual(run.causes, [])
        XCTAssertEqual(run.held.counts.held, 0)
    }

    func testAHeldPictureIsMoreThanARefreshAndAHalf() {
        var run = Run()
        for frame in 1...3 { commit(&run, frame) }
        _ = run.held.reported(frame: 1, epoch: 1, presentedAt: moment(4))
        _ = run.held.reported(frame: 2, epoch: 1, presentedAt: moment(4) + 1.49 * period)
        XCTAssertEqual(run.held.counts.held, 0)
        _ = run.held.reported(frame: 3, epoch: 1, presentedAt: moment(4) + 3 * period)
        XCTAssertEqual(run.held.counts.held, 1)
    }

    func testAWakeMoreThanEightMillisecondsLate() {
        let run = held { commit(&$0, 5, late: 0.009) }
        XCTAssertEqual(run.causes, [.lateWake])
        XCTAssertEqual(run.held.counts.lateWake, 1)
        XCTAssertEqual(run.held.counts.held, 1)
    }

    func testAWakeMoreThanEightMillisecondsAfterTheOneBeforeItWasDue() {
        let run = held { run in
            run.held.woke(at: moment(4) + 0.001 + period + 0.009, due: moment(5) + 0.001 + 0.009, interval: period)
            run.held.committed(
                frame: 5, epoch: 1, at: moment(5) + 0.012, deadline: moment(6), expected: moment(8), period: period)
        }
        XCTAssertEqual(run.causes, [.lateWake])
    }

    func testTheIntervalOfARestIsNotALateWake() {
        let run = held { run in
            run.held.woke(at: moment(10) + 0.001, due: moment(10) + 0.001, interval: 6 * period)
            run.held.committed(
                frame: 5, epoch: 1, at: moment(10) + 0.002, deadline: moment(11), expected: moment(13), period: period)
        }
        XCTAssertEqual(run.causes, [.shownLate])
    }

    func testAWakeThatFoundNoDrawable() {
        let run = held { run in
            run.held.noDrawable()
            commit(&run, 5)
        }
        XCTAssertEqual(run.causes, [.noDrawable])
        XCTAssertEqual(run.held.counts.noDrawable, 1)
    }

    func testACommitAfterItsDeadline() {
        let run = held { commit(&$0, 5, commitAfter: 0.02) }
        XCTAssertEqual(run.causes, [.lateCommit])
        XCTAssertEqual(run.held.counts.lateCommit, 1)
    }

    /// The frame was drawn for refresh 8, so the display had to take it in
    /// refresh 7.
    func testGPUWorkThatEndedAfterTheRefreshBeforeTheOneItWasDrawnFor() {
        let late = held { commit(&$0, 5, gpu: 2 * period + 0.0001) }
        XCTAssertEqual(late.causes, [.lateGPU])
        XCTAssertEqual(late.held.counts.lateGPU, 1)
        let inTime = held { commit(&$0, 5, gpu: 2 * period - 0.0001) }
        XCTAssertEqual(inTime.causes, [.shownLate])
        XCTAssertEqual(inTime.held.counts.shownLate, 1)
    }

    func testAFrameWithNoGPUTimeThatWasShownLate() {
        XCTAssertEqual(held { commit(&$0, 5, gpu: nil) }.causes, [.shownLate])
    }

    func testEachHeldPictureHasOneCauseTheEarliestInTheOrder() {
        let all = held { run in
            run.held.noDrawable()
            commit(&run, 5, late: 0.009, commitAfter: 0.02, gpu: 0.05)
        }
        XCTAssertEqual(all.causes, [.lateWake])
        XCTAssertEqual(all.held.counts.held, 1)
        let drawable = held { run in
            run.held.noDrawable()
            commit(&run, 5, commitAfter: 0.02, gpu: 0.05)
        }
        XCTAssertEqual(drawable.causes, [.noDrawable])
        XCTAssertEqual(held { commit(&$0, 5, commitAfter: 0.02, gpu: 0.05) }.causes, [.lateCommit])
    }

    /// A fault after the commit of the frame that ends a held picture belongs
    /// to the next one.
    func testAFaultBelongsToTheFramesUpToTheOneShown() {
        var run = Run()
        for frame in 1...4 { commit(&run, frame) }
        commit(&run, 5, late: 0.009)
        report(&run, 1, at: 4)
        report(&run, 2, at: 6)
        report(&run, 3, at: 7)
        report(&run, 4, at: 8)
        report(&run, 5, at: 10)
        XCTAssertEqual(run.causes, [.shownLate, .lateWake])
    }

    /// Frames dropped between two shown are counted with the picture held
    /// across them, however many they are.
    func testAFaultEarlyInALongHeldPictureIsNotForgotten() {
        var run = Run()
        commit(&run, 1)
        report(&run, 1, at: 4)
        commit(&run, 2, late: 0.009)
        report(&run, 2, at: nil)
        for frame in 3...40 {
            commit(&run, frame)
            report(&run, frame, at: nil)
        }
        commit(&run, 41)
        report(&run, 41, at: 44)
        XCTAssertEqual(run.causes, [.lateWake])
    }

    func testReportsOfAClockBeforeAreLeftOut() {
        var run = Run()
        commit(&run, 1)
        report(&run, 1, at: 4)
        run.held.restart()
        commit(&run, 1, epoch: 2)
        commit(&run, 2, epoch: 2)
        report(&run, 2, epoch: 1, at: 20)
        report(&run, 1, epoch: 2, at: 30)
        report(&run, 2, epoch: 2, at: 31)
        XCTAssertEqual(run.causes, [], "a picture was held across two clocks")
    }

    func testStretchesWithoutAShownFrame() {
        var run = Run()
        // Never yet shown: the card may not be up.
        commit(&run, 1)
        report(&run, 1, at: nil)
        commit(&run, 2)
        report(&run, 2, at: 5)
        for frame in 3...5 {
            commit(&run, frame)
            report(&run, frame, at: nil)
        }
        commit(&run, 6)
        report(&run, 6, at: 9)
        XCTAssertEqual(run.held.counts.unshownStretches, 1)
        XCTAssertEqual(run.held.counts.unshownHidden, 0)
        XCTAssertEqual(run.held.counts.unshownLongest, 3 * period, accuracy: 1e-9)
        commit(&run, 7)
        report(&run, 7, at: nil)
        run.held.setHidden(true)
        commit(&run, 8)
        report(&run, 8, at: nil)
        run.held.setHidden(false)
        commit(&run, 9)
        report(&run, 9, at: 12)
        XCTAssertEqual(run.held.counts.unshownStretches, 2)
        XCTAssertEqual(run.held.counts.unshownHidden, 1)
        XCTAssertEqual(run.held.counts.unshownLongest, 3 * period, accuracy: 1e-9)
    }

    func testAStretchStillOpenWhenTheClockStopsIsCounted() {
        var run = Run()
        commit(&run, 1)
        report(&run, 1, at: 4)
        run.held.setHidden(true)
        for frame in 2...7 {
            commit(&run, frame)
            report(&run, frame, at: nil)
        }
        run.held.restart()
        XCTAssertEqual(run.held.counts.unshownStretches, 1)
        XCTAssertEqual(run.held.counts.unshownHidden, 1)
        XCTAssertEqual(run.held.counts.unshownLongest, 5 * period, accuracy: 1e-9)
    }

    func testTheLongestTimeFromCommitToTheEndOfTheGPUWork() {
        var run = Run()
        commit(&run, 1, gpu: 0.003)
        commit(&run, 2, gpu: 0.012)
        commit(&run, 3, gpu: 0.004)
        XCTAssertEqual(run.held.counts.gpuLongest, 0.010, accuracy: 1e-9)
    }

    func testANewTakeStartsFromNothingButKeepsWhatTheWindowSaid() {
        var run = held { commit(&$0, 5) }
        run.held.setHidden(true)
        run.held.reset()
        XCTAssertEqual(run.held.counts, VisualizerHeldPictures.Counts())
        commit(&run, 1)
        report(&run, 1, at: 4)
        commit(&run, 2)
        report(&run, 2, at: nil)
        run.held.restart()
        XCTAssertEqual(run.held.counts.unshownHidden, 1)
    }
}

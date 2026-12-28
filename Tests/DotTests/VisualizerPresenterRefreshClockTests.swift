import AppKit
import DotCore
import Metal
import os
import QuartzCore
import XCTest
@testable import Dot

/// The clock of the visualizer's thread that is its own: a timer locked to the
/// display's refreshes, drawing one frame at each and showing it at once.
///
/// The tests are its timer. They call ``VisualizerPresenterWorker/refreshFired(at:)``
/// with times of their choosing and read the frames from the delivery.
@MainActor
final class VisualizerPresenterRefreshClockTests: XCTestCase {
    private nonisolated let period = 1.0 / 60
    private nonisolated let start = 500.0

    /// What a worker on the refresh clock delivered, and the switches a test
    /// turns while it runs.
    private final class Display: Sendable {
        private struct State {
            var frames: [VisualizerDeliveredFrame] = []
            var free = true
            var reads = 0
            var time = 500.0
            var wait = 0.0
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        var frames: [VisualizerDeliveredFrame] { state.withLock { $0.frames } }
        var moments: [Double] { frames.map(\.timestamp) }
        /// What the thread reads as the time now.
        var time: Double {
            get { state.withLock { $0.time } }
            set { state.withLock { $0.time = newValue } }
        }
        /// How long the next drawable is waited for.
        var wait: Double {
            get { state.withLock { $0.wait } }
            set { state.withLock { $0.wait = newValue } }
        }
        var free: Bool {
            get { state.withLock { $0.free } }
            set { state.withLock { $0.free = newValue } }
        }
        func append(_ frame: VisualizerDeliveredFrame) { state.withLock { $0.frames.append(frame) } }

        /// A voice that moves on with each read, so two runs that read as
        /// often hear the same.
        func read() -> VisualizerAudioReading {
            let read = state.withLock { state in
                state.reads += 1
                return state.reads
            }
            return ScriptedVoice.reading(at: Double(read) / 60)
        }
    }

    private struct Rig {
        let channel: VisualizerPresenterChannel
        let worker: VisualizerPresenterWorker
        let display: Display
    }

    private func makeRig(
        clock: VisualizerPresenterClock = .refreshByHand,
        style: HUDVisualizer = .matrix,
        device: (any MTLDevice)? = presenterTestDevice(),
        layer: CAMetalLayer? = nil,
        refreshInterval: CFTimeInterval = 1.0 / 60,
        countsReports: Bool = false,
        drawableIsFree: (@Sendable () -> Bool)? = nil,
        delivered: (@Sendable (VisualizerDeliveredFrame) -> Void)? = nil,
        trace: (@Sendable (VisualizerFrameEvent) -> Void)? = nil
    ) -> Rig {
        let channel = VisualizerPresenterChannel()
        let display = Display()
        let worker = VisualizerPresenterWorker(
            channel: channel,
            reader: VisualizerAudioReader { display.read() },
            options: VisualizerWorkerOptions(
                clock: clock,
                delivery: {
                    display.append($0)
                    delivered?($0)
                },
                reportsPresentation: { true },
                makeDevice: { device },
                now: { display.time },
                drawableIsFree: countsReports ? nil : drawableIsFree ?? { display.free },
                drawableObtained: { $0 + display.wait },
                trace: trace
            )
        )
        var config = VisualizerPresenterConfig()
        config.generation = 1
        config.boundsSize = CGSize(width: 316, height: 26)
        config.backingScale = 2
        config.maximumFramesPerSecond = 60
        config.refreshInterval = refreshInterval
        config.visualizer = style
        config.visible = true
        config.isRecording = true
        config.revealTarget = 1
        config.take = 1
        let initial = config
        channel.statistics.beginTake(take: 1)
        let handle = layer.map { VisualizerMetalLayerHandle($0) }
        channel.state.withLock { state in
            state.config = initial
            state.running = true
            state.epoch = 1
            state.layer = handle
        }
        XCTAssertTrue(worker.reconcile())
        return Rig(channel: channel, worker: worker, display: display)
    }

    /// The wake-up of refresh `index`, two milliseconds after it: one the clock
    /// asks for and one the timer is late by.
    private nonisolated func wake(_ index: Int) -> Double { start + Double(index) * period + 0.002 }

    private nonisolated func moment(_ index: Int) -> Double { start + Double(index) * period }

    /// The refreshes the delivered frames were drawn for.
    private nonisolated func indices(_ moments: [Double]) -> [Int] {
        moments.map { Int((($0 - start) / period).rounded()) }
    }

    /// Each wake-up draws one frame, for the refresh at which it will be seen.
    func testEachWakeDrawsOneFrameForTheRefreshItWillBeSeenAt() {
        let rig = makeRig()
        for index in 0..<6 {
            rig.worker.refreshFired(at: wake(index))
            XCTAssertEqual(rig.display.frames.count, index + 1)
        }
        XCTAssertEqual(indices(rig.display.moments), Array(2...7))
        for (a, b) in zip(rig.display.moments, rig.display.moments.dropFirst()) {
            XCTAssertEqual(b - a, period, accuracy: 1e-9)
        }
    }

    func testTheClockAsksToBeWokenJustAfterTheNextRefresh() throws {
        let rig = makeRig()
        let next = try XCTUnwrap(rig.worker.refreshFired(at: wake(3)))
        XCTAssertEqual(next, moment(4) + 0.001, accuracy: 1e-9)
    }

    /// A timer that fires again within one refresh draws nothing more.
    func testASecondWakeInOneRefreshDrawsNothing() throws {
        let rig = makeRig()
        rig.worker.refreshFired(at: wake(0))
        let next = try XCTUnwrap(rig.worker.refreshFired(at: wake(0) + 0.003))
        XCTAssertEqual(rig.display.frames.count, 1)
        XCTAssertEqual(next, moment(1) + 0.001, accuracy: 1e-9)
    }

    /// A late wake-up draws the current moment only, and the refreshes it ran
    /// over are left out and counted.
    func testALateWakeDrawsOnlyTheCurrentMoment() {
        let rig = makeRig()
        for index in 0..<10 { rig.worker.refreshFired(at: wake(index)) }
        rig.worker.refreshFired(at: wake(10) + 0.040)
        XCTAssertEqual(rig.display.frames.count, 11)
        rig.worker.refreshFired(at: wake(13))
        XCTAssertEqual(indices(rig.display.moments), Array(2...11) + [14, 15])
        XCTAssertEqual(rig.channel.statistics.finishTake()?.skipped, 2)
    }

    // MARK: - The drawn moment

    /// A display that shows every frame a refresh later than the clock first
    /// reckons with: the drawn moments reach what it shows by at most half a
    /// millisecond a frame, so the picture never jumps.
    func testTheDrawnMomentReachesTheDisplayWithoutAJump() {
        let rig = makeRig()
        for index in 0..<90 {
            rig.worker.refreshFired(at: wake(index))
            rig.worker.debugReports.report(frame: index + 1, presentedTime: moment(index + 3))
        }
        let drawn = rig.display.moments
        XCTAssertEqual(drawn.count, 90)
        XCTAssertEqual(drawn[0], moment(2), accuracy: 1e-9)
        for (a, b) in zip(drawn, drawn.dropFirst()) {
            XCTAssertEqual(b - a, period, accuracy: 0.0005 + 1e-9)
        }
        XCTAssertEqual(drawn[89], moment(89 + 3), accuracy: 1e-9)
    }

    /// A prediction more than two refreshes behind is made up at once, one
    /// too far ahead only slowly: the moments never step back.
    func testALargeErrorIsMadeUpAtOnceForwardOnly() {
        var forward = VisualizerDrawnMoments(period: period, phase: start)
        let first = forward.moment(frame: 1, at: wake(0))
        forward.shown(frame: 1, at: first + 6 * period)
        XCTAssertEqual(forward.moment(frame: 2, at: wake(1)), first + 7 * period, accuracy: 1e-9)

        var backward = VisualizerDrawnMoments(period: period, phase: start)
        var drawn: [Double] = []
        for index in 0..<8 { drawn.append(backward.moment(frame: index + 1, at: wake(index))) }
        // The first is reported shown late by 8 refreshes, then the next ones
        // on time again.
        backward.shown(frame: 1, at: drawn[0] + 8 * period)
        drawn.append(backward.moment(frame: 9, at: wake(8)))
        backward.shown(frame: 9, at: moment(10))
        for index in 9..<600 { drawn.append(backward.moment(frame: index + 1, at: wake(index))) }
        for (a, b) in zip(drawn, drawn.dropFirst()) { XCTAssertGreaterThan(b, a) }
    }

    /// The display and the thread stall for eight refreshes with two frames
    /// out. The frame asked for after the stall already has the wait in its
    /// time, so the late report must not add it again: the next frame is not
    /// drawn for a time far past the one it is shown at.
    func testALateReportDoesNotCountAStallTwice() {
        var moments = VisualizerDrawnMoments(period: period, phase: start)
        var drawn: [Double] = []
        for frame in 1...11 {
            // Shown two refreshes after the one it was asked for in.
            if frame > 3 { moments.shown(frame: frame - 3, at: moment(frame - 2)) }
            drawn.append(moments.moment(frame: frame, at: wake(frame - 1)))
        }
        moments.shown(frame: 9, at: moment(10))
        XCTAssertEqual(moments.moment(frame: 12, at: wake(18)), moment(20), accuracy: 1e-9)
        moments.shown(frame: 10, at: moment(19))
        XCTAssertEqual(moments.moment(frame: 13, at: wake(19)), moment(21) + 0.0005, accuracy: 1e-9)
        XCTAssertEqual(moments.expectedShowing ?? 0, moment(22), accuracy: 1e-9)
    }

    /// Only the thread stalls, and the report then shows frame 10 a refresh
    /// late. The frame asked for after the stall cannot be shown right after
    /// the ones before it, so it keeps the time its own ask allowed.
    func testACorrectionKeepsAFrameAskedForAfterAStallWhereItIs() {
        var moments = VisualizerDrawnMoments(period: period, phase: start)
        for frame in 1...11 {
            if frame > 3 { moments.shown(frame: frame - 3, at: moment(frame - 2)) }
            _ = moments.moment(frame: frame, at: wake(frame - 1))
        }
        moments.shown(frame: 9, at: moment(10))
        XCTAssertEqual(moments.moment(frame: 12, at: wake(18)), moment(20), accuracy: 1e-9)
        moments.shown(frame: 10, at: moment(12))
        XCTAssertEqual(moments.moment(frame: 13, at: wake(19)), moment(21), accuracy: 1e-9)
        XCTAssertEqual(moments.expectedShowing ?? 0, moment(21), accuracy: 1e-9)
    }

    /// Frames that wait for their report and had no stall all move with a
    /// correction.
    func testACorrectionMovesTheFramesThatWait() {
        var moments = VisualizerDrawnMoments(period: period, phase: start)
        for frame in 1...3 { _ = moments.moment(frame: frame, at: wake(frame - 1)) }
        // The first is shown a refresh later than expected.
        moments.shown(frame: 1, at: moment(3))
        _ = moments.moment(frame: 4, at: wake(3))
        XCTAssertEqual(moments.expectedShowing ?? 0, moment(6), accuracy: 1e-9)
    }

    /// Reports of dropped or lost frames, wake-ups that draw nothing and a new
    /// clock never move the drawn moment back.
    func testTheDrawnMomentNeverStepsBack() {
        var moments = VisualizerDrawnMoments(period: period, phase: start)
        var drawn: [Double] = []
        for index in 0..<200 where index % 7 != 3 {
            drawn.append(moments.moment(frame: index + 1, at: wake(index) + (index == 50 ? 0.2 : 0)))
            if index % 5 == 0 { moments.shown(frame: index + 1, at: moment(index + 2 + (index / 40) % 3)) }
        }
        let next = VisualizerDrawnMoments(period: period, phase: wake(0), after: moments.last)
        var restarted = next
        drawn.append(restarted.moment(frame: 1, at: wake(100)))
        for (a, b) in zip(drawn, drawn.dropFirst()) { XCTAssertGreaterThanOrEqual(b, a) }
    }

    /// Four seconds of a take the timer drew on screen, as recorded: when each
    /// frame had its drawable and was committed, and when it was shown, in
    /// milliseconds from the start of the clock. The rule gives the same uneven
    /// steps as the analysis that chose it (late-probe/policy.py): 4 gaps over
    /// 25 ms and 5 uneven steps, against 9 for what the build drew.
    func testARecordedTakeHasTheUnevenStepsTheRuleWasChosenWith() {
        let recorded: [(obtained: Double, committed: Double, shown: Double)] = Self.recordedTake
        var moments = VisualizerDrawnMoments(period: period, phase: 0)
        var oldest = 0
        var shown: [(time: Double, moment: Double)] = []
        for (index, frame) in recorded.enumerated() {
            while oldest < index {
                let time = recorded[oldest].shown / 1000
                if time > 0 {
                    // A report arrives a few milliseconds after the refresh.
                    guard time + 0.004 <= frame.obtained / 1000 else { break }
                    moments.shown(frame: oldest + 1, at: time)
                }
                oldest += 1
            }
            let moment = moments.moment(frame: index + 1, at: frame.committed / 1000)
            if frame.shown > 0 { shown.append((frame.shown / 1000, moment)) }
        }
        shown.sort { $0.time < $1.time }
        var gaps = 0, off = 0, events = 0
        for (a, b) in zip(shown, shown.dropFirst()) {
            let gap = b.time - a.time > 0.025
            let uneven = abs((b.moment - a.moment) - (b.time - a.time)) > period / 2
            gaps += gap ? 1 : 0
            off += uneven ? 1 : 0
            events += gap || uneven ? 1 : 0
        }
        XCTAssertEqual([gaps, off, events], [4, 5, 5])
    }

    /// A display three refreshes behind, with the drawables counted as the app
    /// counts them: no frame is lost, no drawable is missed and no step of the
    /// picture is a jump.
    func testADisplayThreeRefreshesBehindCostsNoFrameAndNoJump() {
        let rig = makeRig(countsReports: true)
        var held: [Int: Double] = [:]
        for index in 0..<600 {
            for (frame, time) in held.sorted(by: { $0.key < $1.key }) where time <= wake(index) - 0.001 {
                rig.worker.debugReports.report(frame: frame, presentedTime: time)
                held[frame] = nil
            }
            rig.worker.refreshFired(at: wake(index))
            let frame = rig.display.frames.count
            guard frame == index + 1 else { return XCTFail("refresh \(index) drew no frame") }
            rig.worker.debugReports.commit(frame: frame, at: wake(index))
            held[frame] = moment(index + 3)
        }
        let drawn = rig.display.moments
        for (a, b) in zip(drawn, drawn.dropFirst()) { XCTAssertEqual(b - a, period, accuracy: 0.0005 + 1e-9) }
        XCTAssertEqual(drawn[599], moment(599 + 3), accuracy: 1e-9)
        XCTAssertEqual(rig.channel.statistics.finishTake()?.noDrawable, 0)
    }

    /// A wait for a drawable runs past refreshes: the clock is read again and
    /// the frame drawn for the refresh it is then, and the wait is counted.
    func testAWaitForADrawableDrawsForTheRefreshItIsThen() throws {
        let rig = makeRig()
        for index in 0..<10 { rig.worker.refreshFired(at: wake(index)) }
        rig.display.wait = 0.050
        let next = try XCTUnwrap(rig.worker.refreshFired(at: wake(10)))
        XCTAssertEqual(next, moment(14) + 0.001, accuracy: 1e-9)
        XCTAssertEqual(rig.display.moments.last ?? 0, moment(15), accuracy: 1e-9)
        rig.display.wait = 0
        rig.worker.refreshFired(at: wake(14))
        XCTAssertEqual(rig.display.moments.last ?? 0, moment(16), accuracy: 1e-9)
        let summary = rig.channel.statistics.finishTake()
        XCTAssertEqual(summary?.longWaits, 1)
        XCTAssertEqual(summary?.skipped, 3)
    }

    // MARK: - The grid's phase

    /// Drives a rig as its timer would, against a display that refreshes
    /// `phase` seconds after the clock's first guess and shows each frame two
    /// refreshes after the one it was committed in. `late` is how long after
    /// its time each wake-up comes.
    private struct DisplayRun {
        /// The display's refresh each wake-up that drew fell in.
        var drewIn: [Int] = []
        /// How long after that refresh it was.
        var after: [Double] = []
        var shown: [Int: Double] = [:]
        var now = 0.0
    }

    private func drive(
        _ rig: Rig, _ run: inout DisplayRun, wakes: Int, phase: Double, late: Double,
        free: Bool = true, dropped: Bool = false
    ) throws {
        let origin = start + phase
        for _ in 0..<wakes {
            for (frame, time) in run.shown.sorted(by: { $0.key < $1.key }) where time <= run.now {
                rig.worker.debugReports.report(frame: frame, presentedTime: time)
                run.shown[frame] = nil
            }
            rig.display.time = run.now
            let before = rig.display.frames.count
            let next = try XCTUnwrap(rig.worker.refreshFired(at: run.now))
            let count = rig.display.frames.count
            if count > before {
                let refresh = Int(((run.now - origin) / period).rounded(.down))
                run.drewIn.append(refresh)
                run.after.append(run.now - origin - Double(refresh) * period)
                if dropped {
                    rig.worker.debugReports.report(frame: count, presentedTime: 0)
                } else {
                    run.shown[count] = origin + Double(refresh + 2) * period
                }
            }
            XCTAssertGreaterThan(next, run.now, "the clock asked for a wake-up in the past")
            run.now = next + late
        }
    }

    /// The phase the clock starts with is a guess. The first frame shown says
    /// what it is: from then on the clock wakes just after each of the
    /// display's refreshes, no refresh gets two frames or none because of the
    /// shift, and the drawn moment steps on as before.
    func testTheFirstFrameShownSetsThePhaseAtOnce() throws {
        for phase in [-0.0075, -0.0045, -0.002, 0.003, 0.0055, 0.0075] {
            for late in [0.0, 0.004, 0.011] {
                let rig = makeRig()
                var run = DisplayRun(now: start + 0.001 + late)
                try drive(rig, &run, wakes: 90, phase: phase, late: late)
                let name = "phase \(Int(phase * 1000)) ms, \(Int(late * 1000)) ms late"
                for (a, b) in zip(run.drewIn, run.drewIn.dropFirst()) {
                    XCTAssertEqual(b - a, 1, "a refresh drawn twice or left out, \(name)")
                }
                for value in run.after.suffix(80) {
                    XCTAssertEqual(value, 0.001 + late, accuracy: 0.0005, name)
                }
                for (a, b) in zip(rig.display.moments, rig.display.moments.dropFirst()) {
                    XCTAssertEqual(b - a, period, accuracy: 0.0005 + 1e-9, name)
                }
                XCTAssertEqual(rig.channel.statistics.finishTake()?.skipped, 0, name)
            }
        }
    }

    /// The display's phase can be another after a rest: the first frame shown
    /// then sets it at once again.
    func testTheFirstFrameShownAfterARestSetsThePhaseAgain() throws {
        let rig = makeRig()
        var run = DisplayRun(now: start + 0.001)
        try drive(rig, &run, wakes: 30, phase: 0, late: 0)
        run.shown = [:]
        try drive(rig, &run, wakes: 320, phase: 0, late: 0, dropped: true)
        let rested = run.after.count
        try drive(rig, &run, wakes: 1, phase: 0.006, late: 0)
        rig.worker.reconcile()
        try drive(rig, &run, wakes: 30, phase: 0.006, late: 0)
        XCTAssertGreaterThan(run.after.count, rested + 20)
        for value in run.after.suffix(20) { XCTAssertEqual(value, 0.001, accuracy: 0.0005) }
    }

    /// The report that sets the phase can come between the two asks for a
    /// drawable. The refresh asked for twice is then known by its new index,
    /// and is not asked for a third time.
    func testAPhaseSetBetweenTheTwoAsksAllowsNoThird() throws {
        let rig = makeRig()
        rig.worker.refreshFired(at: start + 0.001)
        rig.display.free = false
        let again = try XCTUnwrap(rig.worker.refreshFired(at: moment(1) + 0.001))
        rig.worker.debugReports.report(frame: 1, presentedTime: moment(1) + 0.008)
        let next = try XCTUnwrap(rig.worker.refreshFired(at: again))
        XCTAssertEqual(next, moment(1) + 0.009, accuracy: 1e-9)
        let summary = rig.channel.statistics.finishTake()
        XCTAssertEqual(summary?.noDrawable, 1)
        XCTAssertEqual(summary?.lateCallbacks, 0)
    }

    // MARK: - A card that is not seen

    /// Frames that are all reported dropped for half a second belong to a
    /// card that is not seen: it is drawn ten times a second, which keeps the
    /// voice's history going, and at the full rate as soon as one is shown.
    func testAnUnseenCardIsDrawnTenTimesASecondUntilAFrameIsShown() throws {
        let rig = makeRig()
        var now = wake(0)
        func fire() throws {
            rig.display.time = now
            now = try XCTUnwrap(rig.worker.refreshFired(at: now)) + 0.001
        }
        try fire()
        rig.worker.debugReports.report(frame: 1, presentedTime: moment(2))
        // Dropped for five seconds.
        for frame in 2...301 {
            try fire()
            rig.worker.debugReports.report(frame: frame, presentedTime: 0)
        }
        let drawnBefore = rig.display.frames.count
        let began = now
        while now < began + 2 {
            try fire()
            rig.worker.debugReports.report(frame: rig.display.frames.count, presentedTime: 0)
        }
        XCTAssertEqual(rig.display.frames.count - drawnBefore, 20, accuracy: 1)
        let unseen = Array(rig.display.moments.suffix(10))
        for (a, b) in zip(unseen, unseen.dropFirst()) { XCTAssertEqual(b - a, 0.1, accuracy: 0.002) }

        // Seen again: the next wake is at the next refresh.
        let shown = rig.display.frames.count
        try fire()
        // Shown at a refresh.
        rig.worker.debugReports.report(
            frame: shown + 1, presentedTime: start + ((now - start) / period).rounded(.down) * period
        )
        rig.display.time = now - 0.09
        XCTAssertTrue(rig.worker.reconcile())
        let soon = try XCTUnwrap(rig.worker.debugNextWake)
        XCTAssertLessThanOrEqual(soon - rig.display.time, period + 0.001)
        now = soon
        try fire()
        XCTAssertEqual(now - soon, period, accuracy: 0.002)
        let last = Array(rig.display.moments.suffix(2))
        XCTAssertLessThan(last[1] - last[0], 0.1)
        XCTAssertGreaterThan(last[1], last[0])
        let summary = rig.channel.statistics.finishTake()
        XCTAssertEqual(summary?.skipped, 0)
        XCTAssertEqual(summary?.lateCallbacks, 0)
    }

    /// A card hidden for a few seconds comes back without a picture held for
    /// the clock's sake: it was drawn at every refresh all along.
    func testACardUnseenForLessThanFiveSecondsIsDrawnAtEveryRefresh() throws {
        let rig = makeRig()
        XCTAssertNotNil(rig.worker.refreshFired(at: wake(0)))
        rig.worker.debugReports.report(frame: 1, presentedTime: moment(2))
        for index in 1..<299 {
            let next = try XCTUnwrap(rig.worker.refreshFired(at: wake(index)))
            XCTAssertEqual(next, moment(index + 1) + 0.001, accuracy: 0.002, "rested after \(index) drops")
            rig.worker.debugReports.report(frame: index + 1, presentedTime: 0)
        }
    }

    /// A take that has not been seen yet is not slowed down: the presenter's
    /// own check hands it back after a second.
    func testATakeNotYetSeenKeepsTheFullRate() throws {
        let rig = makeRig()
        for index in 0..<100 {
            let next = try XCTUnwrap(rig.worker.refreshFired(at: wake(index)))
            XCTAssertEqual(next, moment(index + 1) + 0.001, accuracy: 1e-9)
            rig.worker.debugReports.report(frame: index + 1, presentedTime: 0)
        }
    }

    /// The same take at the same moments is the same pixels, whether the
    /// refresh clock drew them or a step for each moment, as the link's
    /// callbacks make.
    func testTheRefreshClockDrawsTheLinksPixels() throws {
        let styles: [HUDVisualizer] = [.stretch, .filament, .silk, .matrix, .haloEdge]
        // With no reports, a frame is for two refreshes after the one it was
        // woken in. One wake-up stalls for 70 ms, so both sides step over a gap.
        var wakes: [Double] = []
        var expected: [Double] = []
        var index = 0
        while index < 90 {
            wakes.append(wake(index) + (index == 40 ? 0.070 : 0))
            expected.append(moment(index + 2 + (index == 40 ? 4 : 0)))
            index += index == 40 ? 5 : 1
        }
        for style in styles {
            let refresh = makeRig(style: style)
            for now in wakes { refresh.worker.refreshFired(at: now) }
            let link = makeRig(clock: .manual, style: style)
            for moment in expected {
                XCTAssertEqual(link.worker.step(timestamp: moment, deadline: nil, drawable: nil), .drawn)
            }
            XCTAssertEqual(refresh.display.frames.count, link.display.frames.count, "\(style)")
            XCTAssertGreaterThan(refresh.display.frames.count, 80)
            for (a, b) in zip(refresh.display.frames, link.display.frames) {
                XCTAssertEqual(a.timestamp, b.timestamp, accuracy: 1e-9)
                XCTAssertFalse(a.pixels.isEmpty)
                XCTAssertTrue(a.pixels == b.pixels, "\(style) at \(b.timestamp)")
            }
        }
    }

    /// A layer of three drawables on a display that gives each back a refresh
    /// later than it should, as the display did on screen: each frame is shown
    /// two refreshes after the one it was committed in instead of at the next,
    /// or a refresh after the time asked, and stays held until the next one is
    /// shown.
    private final class LateSupply: Sendable {
        private struct State {
            var now = 0
            var shownAt: [Int] = []
            var misses = 0
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        var misses: Int { state.withLock { $0.misses } }

        func advance(to refresh: Int) {
            state.withLock { $0.now = refresh }
        }

        /// A drawable is held until a later one is on screen.
        func isFree() -> Bool {
            state.withLock { state in
                let held = state.shownAt.indices.filter { index in
                    !state.shownAt[(index + 1)...].contains { $0 <= state.now }
                }.count
                if held >= 3 { state.misses += 1 }
                return held < 3
            }
        }

        /// - Parameter asked: the refresh the frame was asked to be shown at,
        ///   or `nil` for as soon as it can be.
        func commit(asked: Int?) {
            state.withLock { state in
                let late = (asked ?? state.now + 1) + 1
                state.shownAt.append(max(late, (state.shownAt.last ?? 0) + 1))
            }
        }
    }

    func testADisplayThatIsARefreshLateCostsNoDrawable() {
        let supply = LateSupply()
        let rig = makeRig(
            drawableIsFree: { supply.isFree() },
            delivered: { _ in supply.commit(asked: nil) }
        )
        for index in 0..<600 {
            supply.advance(to: index)
            rig.worker.refreshFired(at: wake(index))
        }
        XCTAssertEqual(supply.misses, 0)
        XCTAssertEqual(rig.display.frames.count, 600)
    }

    /// With no drawable free the thread asks once more a few milliseconds
    /// later, when the report of the frame just shown has come, and then
    /// leaves the refresh. It does not ask the layer meanwhile.
    func testARefreshWithoutADrawableIsAskedForAgainAndThenLeft() throws {
        let rig = makeRig()
        rig.worker.refreshFired(at: wake(0))
        rig.display.free = false
        let again = try XCTUnwrap(rig.worker.refreshFired(at: wake(1)))
        XCTAssertEqual(again, wake(1) + 0.003, accuracy: 1e-9)
        let next = try XCTUnwrap(rig.worker.refreshFired(at: again))
        XCTAssertEqual(next, moment(2) + 0.001, accuracy: 1e-9)
        rig.display.free = true
        rig.worker.refreshFired(at: wake(2))
        XCTAssertEqual(indices(rig.display.moments), [2, 4])
        let summary = rig.channel.statistics.finishTake()
        XCTAssertEqual(summary?.noDrawable, 1)
        XCTAssertEqual(summary?.skipped, 0)
    }

    /// A report that comes a moment after the wake-up costs no frame.
    func testAReportThatComesLateCostsNoFrame() throws {
        let rig = makeRig()
        rig.worker.refreshFired(at: wake(0))
        rig.display.free = false
        let again = try XCTUnwrap(rig.worker.refreshFired(at: wake(1)))
        rig.display.free = true
        rig.worker.refreshFired(at: again)
        XCTAssertEqual(indices(rig.display.moments), [2, 3])
        XCTAssertEqual(rig.channel.statistics.finishTake()?.noDrawable, 0)
    }

    /// A card that is not seen for a while, as on another desktop, has no
    /// frame reported shown. The timer keeps drawing, and the display link is
    /// not taken for it.
    func testAQuietStretchKeepsTheTimer() throws {
        let device = try requirePresenterTestDevice()
        let layer = VisualizerPresenter.makeLayer()
        layer.device = device
        let rig = makeRig(device: device, layer: layer)
        for index in 0..<30 {
            rig.worker.refreshFired(at: wake(index))
            rig.worker.debugReports.report(frame: index + 1, presentedTime: moment(index + 2))
        }
        for index in 30..<240 { rig.worker.refreshFired(at: wake(index)) }
        XCTAssertEqual(rig.worker.debugClockName, "refresh")
        XCTAssertEqual(rig.display.frames.count, 240)
        rig.worker.stopClock()
    }

    /// A take that starts unseen keeps the timer too, and draws on once the
    /// card is seen.
    func testATakeStartedUnseenKeepsTheTimer() throws {
        let device = try requirePresenterTestDevice()
        let layer = VisualizerPresenter.makeLayer()
        layer.device = device
        let rig = makeRig(device: device, layer: layer)
        for index in 0..<150 { rig.worker.refreshFired(at: wake(index)) }
        XCTAssertEqual(rig.worker.debugClockName, "refresh")
        XCTAssertEqual(rig.display.frames.count, 150)
        rig.worker.stopClock()
    }

    /// Drawables whose report never comes are given up after a second, so
    /// that they do not stop the clock for good.
    func testReportsThatNeverComeStopTheClockForASecondAtMost() {
        let rig = makeRig(countsReports: true)
        for index in 0..<3 {
            rig.worker.refreshFired(at: wake(index))
            rig.worker.debugReports.commit(frame: index + 1, at: wake(index))
        }
        for index in 3..<62 { rig.worker.refreshFired(at: wake(index)) }
        XCTAssertEqual(rig.display.frames.count, 3, "all three drawables are out")
        rig.worker.refreshFired(at: wake(63))
        XCTAssertEqual(rig.display.frames.count, 4)
    }

    /// The timer runs at the display's own rate, also below 60 Hz and at the
    /// rates that are no whole number.
    func testTheClockRunsAtTheDisplaysRate() throws {
        for interval in [1.0 / 30, 1.0 / 50, 1001.0 / 60_000, 1.0 / 120] {
            let rig = makeRig(refreshInterval: interval)
            var now = start + 0.002
            for _ in 0..<20 {
                let next = try XCTUnwrap(rig.worker.refreshFired(at: now))
                now = next + 0.001
            }
            let steps = zip(rig.display.moments, rig.display.moments.dropFirst()).map { $1 - $0 }
            XCTAssertEqual(steps.count, 19, "\(1 / interval) Hz")
            for step in steps { XCTAssertEqual(step, interval, accuracy: 1e-9, "\(1 / interval) Hz") }
        }
    }

    /// The presenter tells the thread the rate of the display the view is on,
    /// and starts a new clock when a take moves to another.
    func testAMoveToADisplayOfAnotherRateStartsANewClock() {
        _ = NSApplication.shared
        let interval = OSAllocatedUnfairLock(initialState: 1.0 / 60)
        var environment = VisualizerPresenter.Environment()
        environment.clock = .manual
        environment.isOnScreen = { _ in true }
        environment.refreshInterval = { _ in interval.withLock { $0 } }
        let presenter = VisualizerPresenter(reader: ScriptedVoice.liveReader, environment: environment)
        defer { presenter.shutdown() }
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 316, height: 26))
        view.wantsLayer = true
        presenter.beginTake(calibration: nil)
        presenter.show(on: view)
        let first = presenter.reading().epoch
        XCTAssertEqual(presenter.currentConfig.refreshInterval, 1.0 / 60)
        presenter.show(on: view)
        XCTAssertEqual(presenter.reading().epoch, first)
        interval.withLock { $0 = 1.0 / 50 }
        presenter.show(on: view)
        XCTAssertEqual(presenter.reading().epoch, first + 1)
        XCTAssertEqual(presenter.currentConfig.refreshInterval, 1.0 / 50)
    }

    /// The frame is published as it is committed, as on the link, and the
    /// thread takes the card over once the display has reported it.
    func testAFrameIsPublishedAsItIsCommitted() {
        let rig = makeRig()
        rig.worker.refreshFired(at: wake(0))
        let publication = rig.channel.state.withLock { $0.publication }
        XCTAssertEqual(publication?.frame.time, rig.display.moments.last)
        XCTAssertEqual(rig.channel.state.withLock { $0.takenOverEpoch }, 1)
    }

    func testTheSummaryLineNamesTheClock() throws {
        let log = try TemporaryLog()
        defer { log.remove() }
        let rig = makeRig()
        for index in 0..<4 { rig.worker.refreshFired(at: wake(index)) }
        // One wake-up 13 ms late.
        rig.worker.refreshFired(at: wake(4) + 0.013)
        rig.channel.statistics.finishTake()
        let line = try XCTUnwrap(log.lines("visualizer.presenter.frames").last)
        XCTAssertEqual(line["clock"] as? String, "refresh")
        XCTAssertEqual(line["late_callbacks"] as? Int, 1)
        XCTAssertEqual(line["no_drawable"] as? Int, 0)
        XCTAssertEqual(line["long_waits"] as? Int, 0)
    }

    /// The second ask for a drawable is not a wake-up of its own: a late
    /// wake-up after it is still counted late.
    func testALateWakeAfterASecondAskIsCounted() throws {
        let rig = makeRig()
        rig.worker.refreshFired(at: wake(0))
        rig.display.free = false
        let again = try XCTUnwrap(rig.worker.refreshFired(at: wake(1)))
        rig.worker.refreshFired(at: again)
        rig.display.free = true
        rig.worker.refreshFired(at: moment(2) + 0.012)
        XCTAssertEqual(rig.channel.statistics.finishTake()?.lateCallbacks, 1)
    }

    /// A take whose clock never ran is not named for the clock of the take
    /// before.
    func testTheClocksNameIsNotCarriedIntoTheNextTake() {
        let statistics = VisualizerPresenterStatistics(countsPresentedFrames: false)
        statistics.beginTake(take: 1)
        statistics.recordCallback(at: start, interval: period, clock: "refresh")
        XCTAssertEqual(statistics.finishTake()?.clock, "refresh")
        statistics.beginTake(take: 2)
        XCTAssertEqual(statistics.finishTake()?.clock, "none")
    }

    // MARK: - The grid

    /// The phase is corrected by small steps toward the times the display
    /// reports, and never by a jump.
    func testTheGridMovesTowardThePresentedTimesWithoutAJump() {
        var grid = VisualizerRefreshGrid(origin: start, period: period)
        // The display's refreshes are 7 ms after the rough phase.
        let phase = 0.007
        var previous = grid.moment(1)
        for index in 2..<200 {
            let before = grid.moment(index)
            grid.correct(presentedAt: start + Double(index - 1) * period + phase)
            XCTAssertLessThanOrEqual(abs(grid.moment(index) - before), 0.00025 + 1e-12)
            XCTAssertGreaterThan(grid.moment(index), previous + period / 2)
            previous = grid.moment(index)
        }
        let error = (grid.origin - start - phase).remainder(dividingBy: period)
        XCTAssertEqual(error, 0, accuracy: 0.0002)
    }

    /// The layer is not asked for a drawable while all three are committed
    /// and none has been reported: it would hold the thread.
    func testThreeUnreportedFramesAreAllTheDrawables() {
        let reports = VisualizerPresentationReports()
        for frame in 1...3 {
            XCTAssertFalse(reports.allUnreported(at: start))
            reports.commit(frame: frame, at: start)
        }
        XCTAssertTrue(reports.allUnreported(at: start))
        reports.report(frame: 1, presentedTime: 0)
        XCTAssertFalse(reports.allUnreported(at: start))
        reports.commit(frame: 4, at: start)
        reports.report(frame: 2, presentedTime: start)
        var shown: [VisualizerPresentationReports.Shown] = []
        reports.drain { shown.append($0) }
        reports.drain { shown.append($0) }
        XCTAssertEqual(shown, [.init(frame: 2, time: start)])
    }

    /// A report that never comes is given up once later frames are reported,
    /// so lost reports do not add up, and one given up that comes after all
    /// frees no newer drawable.
    func testLostReportsDoNotAddUp() {
        let reports = VisualizerPresentationReports()
        for frame in 1...3 { reports.commit(frame: frame, at: start) }
        reports.report(frame: 3, presentedTime: start)
        for frame in 4...5 { reports.commit(frame: frame, at: start) }
        reports.report(frame: 4, presentedTime: start)
        reports.commit(frame: 6, at: start)
        XCTAssertFalse(reports.allUnreported(at: start), "frames 1 and 2 were given up")
        reports.commit(frame: 7, at: start)
        XCTAssertTrue(reports.allUnreported(at: start))
        reports.report(frame: 1, presentedTime: start)
        XCTAssertTrue(reports.allUnreported(at: start))
    }

    func testTheAppsClockIsTheRefreshClock() {
        XCTAssertEqual(VisualizerPresenter.Environment().clock, .refresh)
    }

    /// One wake-up of a clock that owes a frame, as the trace tells it.
    private struct Beat {
        let at: Double
        /// How long after the later of the time it was due and the end of the
        /// work before it came.
        let late: Double
        var rastered: Double?
        var drawable: Double?
        var raster: Double?
        var commit: Double?
        var rest: Double?
        var committed: Double?
        /// From the wake-up to the return.
        var work: Double?
        var frames = 0
        var missed = 0
        var missedWithADrawableFree = 0
    }

    /// One second of one of the app's clocks in a window off every display.
    private struct Second {
        var clock: String
        var duration = 0.0
        var instructions = 0.0
        var processor = 0.0
        var longWaits = 0
        var beats: [Beat] = []
        var frames: Int {
            var total = 0
            for beat in beats { total += beat.frames }
            return total
        }

        /// The figures of the second, in milliseconds as p50/p95/max.
        var line: String {
            var missed = 0
            var missedWithOneFree = 0
            var longest: Double = 0
            for (index, beat) in beats.enumerated() {
                missed += beat.missed
                missedWithOneFree += beat.missedWithADrawableFree
                if index > 0 { longest = max(longest, beat.at - beats[index - 1].at) }
            }
            var line: String = "PRESENTER-BEATS \(clock): \(beats.count) beats in \(Int(duration * 1000)) ms"
            line += ", \(frames) frames, \(missed) without a drawable (\(missedWithOneFree) with one free)"
            line += ", \(longWaits) long waits, longest gap \(Int(longest * 1000)) ms; p50/p95/max ms:"
            let lateness: [Double] = beats.map { $0.late }
            line += " wake late " + Self.spread(lateness)
            let parts: [(String, KeyPath<Beat, Double?>)] = [
                ("drawable", \Beat.drawable), ("raster", \Beat.raster), ("commit", \Beat.commit),
                ("return", \Beat.rest), ("whole", \Beat.work),
            ]
            for (name, part) in parts {
                let values: [Double] = beats.compactMap { $0[keyPath: part] }
                line += ", " + name + " " + Self.spread(values)
            }
            return line
        }

        private static func spread(_ values: [Double]) -> String {
            guard !values.isEmpty else { return "-" }
            let sorted: [Double] = values.sorted()
            let last: Int = sorted.count - 1
            let ninetyFifth: Int = min(last, sorted.count * 95 / 100)
            let picked: [Double] = [sorted[sorted.count / 2], sorted[ninetyFifth], sorted[last]]
            let texts: [String] = picked.map { String(format: "%.1f", $0 * 1000) }
            return texts.joined(separator: "/")
        }
    }

    func testMeasureWaits() throws {
        _ = try requirePresenterTestDevice()
        let timer = VisualizerPresenterClock.refresh
        let candidates: [(String, VisualizerPresenterClock, VisualizerWait)] = [
            ("a-runloop", timer, VisualizerWait()),
            ("b-activity", timer, VisualizerWait(source: .runLoopTimer, activity: true)),
            ("c-strict", timer, VisualizerWait(source: .strictSource)),
            ("d-mach", timer, VisualizerWait(source: .machWait)),
            ("bc", timer, VisualizerWait(source: .strictSource, activity: true)),
            ("bd", timer, VisualizerWait(source: .machWait, activity: true)),
            ("link", .displayLink, VisualizerWait()),
        ]
        let rounds = candidates.count
        var late: [String: [Double]] = [:]
        var beats: [String: Int] = [:]
        var time: [String: Double] = [:]
        var instructions: [String: Double] = [:]
        var processor: [String: Double] = [:]
        var frames: [String: Int] = [:]
        let display = CGDisplayIsAsleep(CGMainDisplayID())
        print("WAIT display_asleep \(display) low_power \(ProcessInfo.processInfo.isLowPowerModeEnabled)")
        let offset = Int(ProcessInfo.processInfo.environment["GITHUB_RUN_NUMBER"] ?? "") ?? 0
        for round in 0..<rounds {
            for slot in 0..<candidates.count {
                let (name, clock, wait) = candidates[(round + slot + offset) % candidates.count]
                let second = oneSecond(of: clock, wait: wait, name: name, saying: round == 0)
                late[name, default: []] += second.beats.map { $0.late }
                beats[name, default: 0] += second.beats.count
                time[name, default: 0] += second.duration
                instructions[name, default: 0] += second.instructions
                processor[name, default: 0] += second.processor
                frames[name, default: 0] += second.frames
                print("WAIT-SECOND r\(round) \(second.line)")
            }
        }
        for (name, _, _) in candidates {
            let sorted: [Double] = (late[name] ?? []).sorted()
            let count = sorted.count
            let seconds: Double = time[name] ?? 1
            var figures = "-"
            if count > 0 {
                let median: Double = sorted[count / 2] * 1000
                let high: Double = sorted[min(count - 1, count * 95 / 100)] * 1000
                let most: Double = sorted[count - 1] * 1000
                figures = String(format: "%.2f/%.2f/%.2f", median, high, most)
            }
            let rate: Double = Double(beats[name] ?? 0) / seconds
            let drawn: Double = Double(frames[name] ?? 0) / seconds
            let perSecond: Double = (instructions[name] ?? 0) / seconds / 1e6
            let busy: Double = (processor[name] ?? 0) / seconds * 1000
            var line = "WAIT-TOTAL \(name) seconds " + String(format: "%.1f", seconds)
            line += " late_ms " + figures
            line += String(format: " beats_per_s %.1f frames_per_s %.1f Minstr_per_s %.1f cpu_ms_per_s %.1f", rate, drawn, perSecond, busy)
            print(line)
        }
    }

    private static func usage() -> (instructions: Double, processor: Double) {
        var info = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let ticks = Double(info.ri_user_time + info.ri_system_time)
        return (Double(info.ri_instructions), ticks * Double(base.numer) / Double(base.denom) / 1e9)
    }

    /// What the kernel says of the calling thread and its task.
    nonisolated private static func scheduling() -> String {
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        var latency = thread_latency_qos_policy_data_t()
        var latencyCount = mach_msg_type_number_t(
            MemoryLayout<thread_latency_qos_policy_data_t>.size / MemoryLayout<integer_t>.size)
        var isDefault: boolean_t = 0
        let latencyResult = withUnsafeMutablePointer(to: &latency) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(latencyCount)) {
                thread_policy_get(thread, thread_policy_flavor_t(THREAD_LATENCY_QOS_POLICY), $0, &latencyCount, &isDefault)
            }
        }
        var extended = thread_extended_info()
        var extendedCount = mach_msg_type_number_t(
            MemoryLayout<thread_extended_info>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &extended) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(extendedCount)) {
                thread_info(thread, thread_flavor_t(THREAD_EXTENDED_INFO), $0, &extendedCount)
            }
        }
        var task = task_qos_policy()
        var taskCount = mach_msg_type_number_t(
            MemoryLayout<task_qos_policy>.size / MemoryLayout<integer_t>.size)
        var taskDefault: boolean_t = 0
        _ = withUnsafeMutablePointer(to: &task) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(taskCount)) {
                task_policy_get(mach_task_self_, task_policy_flavor_t(TASK_BASE_QOS_POLICY), $0, &taskCount, &taskDefault)
            }
        }
        var role = task_category_policy_data_t()
        var roleCount = mach_msg_type_number_t(
            MemoryLayout<task_category_policy_data_t>.size / MemoryLayout<integer_t>.size)
        var roleDefault: boolean_t = 0
        _ = withUnsafeMutablePointer(to: &role) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(roleCount)) {
                task_policy_get(mach_task_self_, task_policy_flavor_t(TASK_CATEGORY_POLICY), $0, &roleCount, &roleDefault)
            }
        }
        var text = "qos_class \(qos_class_self().rawValue)"
        text += " latency_tier \(latency.thread_latency_qos_tier) result \(latencyResult)"
        text += " priority \(extended.pth_curpri)/base \(extended.pth_priority)/max \(extended.pth_maxpriority)"
        text += " task_latency_tier \(task.task_latency_qos_tier) task_throughput_tier \(task.task_throughput_qos_tier)"
        text += " task_role \(role.role) nice \(getpriority(PRIO_PROCESS, 0))"
        return text
    }

    private func oneSecond(
        of clock: VisualizerPresenterClock, wait: VisualizerWait = VisualizerWait(), name: String? = nil,
        saying: Bool = false
    ) -> Second {
        _ = NSApplication.shared
        let events = OSAllocatedUnfairLock(initialState: [VisualizerFrameEvent]())
        var environment = VisualizerPresenter.Environment()
        environment.clock = clock
        environment.isOnScreen = { _ in true }
        environment.maximumFramesPerSecond = { _ in 60 }
        environment.refreshInterval = { _ in 1.0 / 60 }
        environment.fallbackDelay = 3600
        environment.presentationDelay = 3600
        environment.wait = wait
        let said = OSAllocatedUnfairLock(initialState: !saying)
        environment.trace = { event in
            events.withLock { $0.append(event) }
            if case .rastered = event, said.withLock({ done in defer { done = true }; return !done }) {
                print("WAIT-THREAD \(name ?? "") \(Self.scheduling())")
            }
        }
        let presenter = VisualizerPresenter(reader: ScriptedVoice.liveReader, environment: environment)
        defer { presenter.shutdown() }
        let (window, view) = offscreenView()
        defer { window.orderOut(nil) }
        liveTake(presenter)
        presenter.show(on: view)
        // A display link may give a window off every display nothing at all.
        _ = spinMainRunLoop(upTo: clock == .refresh ? 30 : 2) {
            events.withLock { $0.filter { if case .committed = $0 { true } else { false } }.count } > 5
        }
        let started = CACurrentMediaTime()
        let longWaitsBefore = presenter.statistics.current().longWaits
        let before = Self.usage()
        spinMainRunLoop(upTo: 1)
        let after = Self.usage()
        var second = Second(clock: name ?? (clock == .refresh ? "timer" : "link"))
        second.instructions = after.instructions - before.instructions
        second.processor = after.processor - before.processor
        let ended = CACurrentMediaTime()
        second.duration = ended - started
        // The last beat of the second gets its outcome.
        spinMainRunLoop(upTo: 0.2)
        second.longWaits = presenter.statistics.current().longWaits - longWaitsBefore
        presenter.pause()

        // As the thread counts them: a frame two behind a reported one has no
        // report coming.
        var unreported: Set<Int> = []
        var returned: Double?
        var beat: Beat?
        func close() {
            if let beat, beat.at >= started, beat.at < ended { second.beats.append(beat) }
            beat = nil
        }
        for event in events.withLock({ $0 }) {
            switch event {
            case .beat(let at, let due):
                close()
                beat = Beat(at: at, late: at - max(due, returned ?? due))
            case .rastered(let at):
                beat?.rastered = at
            case .committed(let id, _, let woke, let obtained, _, let committed, _):
                unreported.insert(id)
                beat?.frames += 1
                beat?.drawable = obtained - woke
                if let rastered = beat?.rastered {
                    beat?.raster = rastered - obtained
                    beat?.commit = committed - rastered
                }
                beat?.committed = committed
            case .noDrawable:
                beat?.missed += 1
                if unreported.count < VisualizerPresentationReports.drawableCount {
                    beat?.missedWithADrawableFree += 1
                }
            case .returned(let at):
                returned = at
                if let open = beat, open.frames + open.missed > 0, open.work == nil {
                    beat?.work = at - open.at
                    beat?.rest = open.committed.map { at - $0 }
                }
            case .presented(let id, _):
                unreported = unreported.filter { $0 != id && $0 >= id - 1 }
            case .completed:
                break
            }
        }
        close()
        return second
    }

    /// The thread's own timer, in a window off every display: each beat ends
    /// in a frame or, with every drawable held, in a counted miss; beats come
    /// on time; and it draws as many frames as the display link does there, or
    /// as many as the work of a frame allows.
    ///
    /// Sixty frames a second is a timing gate, hard on this Mac and only
    /// printed on a hosted runner (``FrameTiming``).
    func testTheTimerBeatsEachRefreshAndDrawsWheneverADrawableIsFree() throws {
        _ = try requirePresenterTestDevice()
        // Each goes first once.
        let first = oneSecond(of: .refresh)
        let others = [oneSecond(of: .displayLink), oneSecond(of: .displayLink)]
        let seconds: [Second] = [first, others[0], others[1], oneSecond(of: .refresh)]
        for second in seconds { print(second.line) }
        let lines: [String] = seconds.map { $0.line }
        let figures: String = lines.joined(separator: "; ")
        var beats: [Beat] = []
        var timed: Double = 0
        var drawn = 0
        var linked = 0
        for second in seconds {
            guard second.clock == "timer" else {
                linked += second.frames
                continue
            }
            beats += second.beats
            timed += second.duration
            drawn += second.frames
        }
        XCTAssertGreaterThan(beats.count, 0, figures)
        var unaccounted = 0
        var missedWithOneFree = 0
        for beat in beats {
            if beat.frames + beat.missed != 1 { unaccounted += 1 }
            missedWithOneFree += beat.missedWithADrawableFree
        }
        XCTAssertEqual(unaccounted, 0, "a beat ended in neither or both: \(figures)")
        XCTAssertEqual(missedWithOneFree, 0, "a free drawable was not drawn into: \(figures)")
        let late: [Double] = beats.map { $0.late }.sorted()
        let medianLate: Double = late.isEmpty ? 0 : late[late.count / 2]
        XCTAssertLessThanOrEqual(medianLate, VisualizerPresenterStatistics.lateAllowance, "beats come late: \(figures)")
        // What the work allows: a frame each refresh, or one after another
        // when a frame takes longer than that.
        let work: [Double] = beats.compactMap { $0.work }.sorted()
        let medianWork: Double = work.isEmpty ? 0 : work[work.count / 2]
        let allowed: Double = timed / max(1.0 / 60, medianWork)
        let wanted: Double = 0.9 * (linked > 0 ? min(allowed, Double(linked)) : allowed)
        XCTAssertGreaterThanOrEqual(
            Double(drawn), wanted, "the link drew \(linked), the work allows \(Int(allowed)): \(figures)")
        if FrameTiming.isEnforced {
            for second in seconds where second.clock == "timer" {
                XCTAssertEqual(Double(second.beats.count) / second.duration, 60, accuracy: 6, figures)
            }
        }
    }

    /// A second ask that wakes after its refresh has passed leaves that refresh
    /// counted as without a drawable, not as one the thread slept through.
    func testASecondAskThatComesTooLateLeavesItsRefreshWithoutADrawable() throws {
        let events = OSAllocatedUnfairLock(initialState: [VisualizerFrameEvent]())
        let rig = makeRig(trace: { event in events.withLock { $0.append(event) } })
        rig.display.free = false
        XCTAssertNotNil(rig.worker.refreshFired(at: wake(0)))
        rig.display.free = true
        XCTAssertNotNil(rig.worker.refreshFired(at: wake(1)))
        XCTAssertEqual(
            events.withLock { $0.filter { if case .rastered = $0 { false } else { true } } },
            [
                .beat(at: wake(0), due: wake(0)), .noDrawable(due: moment(0) + 0.001, woke: wake(0)),
                // Due when the second ask was.
                .beat(at: wake(1), due: wake(0) + 0.003),
            ]
        )
        let summary = rig.channel.statistics.finishTake()
        XCTAssertEqual(summary?.noDrawable, 1)
        XCTAssertEqual(summary?.skipped, 0)
    }

    // MARK: - The app's clock through the card's changes

    /// What the thread did with each frame on the app's clock, for the message
    /// of a test that waited for frames and did not get them.
    private let steps = OSAllocatedUnfairLock(initialState: [(at: Double, what: String)]())

    /// A presenter on the app's clock, in a window off every display, with the
    /// watchdogs held: nothing there is ever reported on screen.
    private func makeAppPresenter(
        device: (any MTLDevice)? = presenterTestDevice(),
        held: Bool = true,
        gate: HoldGate? = nil
    ) -> (presenter: VisualizerPresenter, drawn: OSAllocatedUnfairLock<Int>) {
        _ = NSApplication.shared
        let drawn = OSAllocatedUnfairLock(initialState: 0)
        var environment = VisualizerPresenter.Environment()
        environment.isOnScreen = { _ in true }
        environment.maximumFramesPerSecond = { _ in 60 }
        environment.refreshInterval = { _ in 1.0 / 60 }
        environment.frameDelivered = {
            drawn.withLock { $0 += 1 }
            gate?.pass()
        }
        environment.trace = { [steps] event in
            let what: String
            switch event {
            case .committed(let id, _, let woke, let obtained, _, _, _):
                what = "committed \(id), drawable after \(Int((obtained - woke) * 1000)) ms"
            case .presented(let id, let time): what = "\(time > 0 ? "shown" : "dropped") \(id)"
            case .noDrawable: what = "no drawable"
            case .beat, .rastered, .returned: return
            case .completed(let id, _, _, _): what = "GPU done \(id)"
            }
            let at = CACurrentMediaTime()
            steps.withLock { $0.append((at, what)) }
        }
        environment.makeDevice = { device }
        if held {
            environment.fallbackDelay = 3600
            environment.presentationDelay = 3600
        }
        return (VisualizerPresenter(reader: ScriptedVoice.liveReader, environment: environment), drawn)
    }

    private func drawsOn(
        _ presenter: VisualizerPresenter, _ drawn: OSAllocatedUnfairLock<Int>, _ message: String, line: UInt = #line
    ) {
        let before = drawn.withLock { $0 }
        let started = CACurrentMediaTime()
        steps.withLock { $0.removeAll() }
        // A deadline for a clock that draws nothing, far above the time five
        // frames take when each waits for its drawable.
        let drew = spinMainRunLoop(upTo: 30) { drawn.withLock { $0 } >= before + 5 }
        let figures = presenter.statistics.current()
        XCTAssertTrue(
            drew,
            "\(message): \(drawn.withLock { $0 } - before) frames, \(figures.longWaits) long waits,"
                + " \(figures.noDrawable) refreshes without a drawable, display asleep"
                + " \(CGDisplayIsAsleep(CGMainDisplayID())), steps "
                + steps.withLock { steps in
                    steps.prefix(40).map { "\(Int(($0.at - started) * 1000)): \($0.what)" }.joined(separator: "; ")
                },
            line: line
        )
    }

    private func offscreenView() -> (window: NSWindow, view: NSView) {
        let frame = NSRect(x: 0, y: 0, width: 316, height: 26)
        let window = OffscreenWindow(size: frame.size, styleMask: [.borderless])
        let view = NSView(frame: frame)
        view.wantsLayer = true
        window.contentView = view
        window.orderFrontRegardless()
        return (window, view)
    }

    private func liveTake(_ presenter: VisualizerPresenter) {
        presenter.beginTake(calibration: nil)
        presenter.update { config in
            config.visualizer = .matrix
            config.visible = true
            config.isRecording = true
            config.revealTarget = 1
        }
    }

    func testTheAppsClockStartsAgainAfterAPauseATakeAndAHandBack() throws {
        _ = try requirePresenterTestDevice()
        let (presenter, drawn) = makeAppPresenter()
        defer { presenter.shutdown() }
        let (window, view) = offscreenView()
        defer { window.orderOut(nil) }
        liveTake(presenter)
        presenter.show(on: view)
        drawsOn(presenter, drawn, "the first show")

        presenter.pause()
        spinMainRunLoop(upTo: 0.1)
        let paused = drawn.withLock { $0 }
        spinMainRunLoop(upTo: 0.2)
        XCTAssertEqual(drawn.withLock { $0 }, paused, "frames were drawn while paused")
        presenter.show(on: view)
        drawsOn(presenter, drawn, "after hide and show")

        presenter.pause()
        liveTake(presenter)
        presenter.show(on: view)
        drawsOn(presenter, drawn, "a new take")
        XCTAssertEqual(presenter.reading().publication?.generation, presenter.currentConfig.generation)

        _ = presenter.takeBack()
        XCTAssertTrue(spinMainRunLoop(upTo: 2) { presenter.collectHandoff() != nil }, "the take never came back")
        liveTake(presenter)
        presenter.show(on: view)
        drawsOn(presenter, drawn, "after a hand-back")
    }

    /// With every drawable of the layer held elsewhere, as by a window server
    /// that is slow to give them back, the clock of a new show starts and
    /// asks. The layer answers each ask only after its timeout of a second, so
    /// the frames come slowly, and at the full rate once the drawables are back.
    func testDrawablesHeldBackSlowTheAppsClockAndDoNotStopIt() throws {
        _ = try requirePresenterTestDevice()
        let (presenter, drawn) = makeAppPresenter()
        defer { presenter.shutdown() }
        let (window, view) = offscreenView()
        defer { window.orderOut(nil) }
        liveTake(presenter)
        presenter.show(on: view)
        drawsOn(presenter, drawn, "the first show")
        presenter.pause()
        spinMainRunLoop(upTo: 0.1)

        let layer = try XCTUnwrap(presenter.debugMetalLayer)
        var taken: [any CAMetalDrawable] = []
        let deadline = Date().addingTimeInterval(10)
        while taken.count < layer.maximumDrawableCount, Date() < deadline {
            if let drawable = layer.nextDrawable() { taken.append(drawable) }
        }
        XCTAssertEqual(taken.count, 3)
        let before = drawn.withLock { $0 }
        presenter.show(on: view)
        XCTAssertTrue(
            spinMainRunLoop(upTo: 30) { drawn.withLock { $0 } > before }, "the clock of the new show drew nothing"
        )
        XCTAssertGreaterThan(presenter.statistics.current().longWaits, 0, "no drawable was waited for")

        taken.removeAll()
        drawsOn(presenter, drawn, "after the drawables came back")
    }

    /// A pause and a show that come while the thread is inside a frame, with
    /// its old timer falling due: the old clock is left and the new one starts.
    func testTheAppsClockStartsAfterAPauseAndShowWhileItsThreadIsBusy() throws {
        _ = try requirePresenterTestDevice()
        let gate = HoldGate()
        let (presenter, drawn) = makeAppPresenter(gate: gate)
        defer {
            gate.release()
            presenter.shutdown()
        }
        let (window, view) = offscreenView()
        defer { window.orderOut(nil) }
        liveTake(presenter)
        presenter.show(on: view)
        drawsOn(presenter, drawn, "the first show")
        gate.close()
        XCTAssertTrue(gate.waitUntilHeld(seconds: 30), "the thread drew no further frame")
        presenter.pause()
        presenter.show(on: view)
        let epoch = presenter.channel.state.withLock { $0.epoch }
        spinMainRunLoop(upTo: 0.1)
        gate.release()
        drawsOn(presenter, drawn, "after a pause and show while the thread was busy")
        XCTAssertEqual(presenter.reading().publication?.epoch, epoch)
    }

    func testTheAppsClockStartsAgainAfterTheDisplaysSleep() throws {
        _ = try requirePresenterTestDevice()
        let log = try TemporaryLog()
        defer { log.remove() }
        HUD.debugResetPresenterFallback()
        let (presenter, drawn) = makeAppPresenter()
        let hud = HUD(offscreen: true)
        defer {
            hud.hide()
            presenter.shutdown()
            HUD.debugResetPresenterFallback()
        }
        hud.visualizer = .matrix
        hud.setLevelProvider { ScriptedVoice.reading(at: CACurrentMediaTime()).level }
        hud.setSpectrumProvider { ScriptedVoice.reading(at: CACurrentMediaTime()).spectrum }
        hud.debugInstallVisualizerPresenter(presenter)
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        hud.showRecording(elapsed: "0:00")
        hud.debugRootView.layoutSubtreeIfNeeded()
        drawsOn(presenter, drawn, "the take")
        hud.debugDisplaysDidSleep()
        spinMainRunLoop(upTo: 0.1)
        let asleep = drawn.withLock { $0 }
        spinMainRunLoop(upTo: 0.2)
        XCTAssertEqual(drawn.withLock { $0 }, asleep, "frames were drawn for a sleeping display")
        hud.debugDisplaysDidWake()
        drawsOn(presenter, drawn, "after waking")
    }

    func testTheAppsClockSaysThereIsNoMetalDevice() {
        let (presenter, _) = makeAppPresenter(device: nil, held: false)
        defer { presenter.shutdown() }
        var reasons: [String] = []
        presenter.onFallback = { reasons.append($0) }
        let (window, view) = offscreenView()
        defer { window.orderOut(nil) }
        liveTake(presenter)
        presenter.show(on: view)
        XCTAssertTrue(spinMainRunLoop(upTo: 2) { !reasons.isEmpty }, "it never fell back")
        XCTAssertEqual(reasons.first, "no_metal_device")
    }

    /// Each drawable the app's clock commits is counted, which is what keeps
    /// it from asking the layer for a fourth.
    func testTheAppsClockCountsWhatItCommits() throws {
        let device = try requirePresenterTestDevice()
        let layer = VisualizerPresenter.makeLayer()
        layer.device = device
        let rig = makeRig(clock: .refresh, device: device, layer: layer, countsReports: true)
        defer { rig.worker.stopClock() }
        for index in 0..<3 {
            let now = CACurrentMediaTime() + Double(index) * period
            rig.display.time = now
            rig.worker.refreshFired(at: now)
        }
        XCTAssertEqual(rig.worker.debugReports.commits, 3)
    }

    /// The command buffer's times reach the trace and the take's line.
    func testTheAppsClockTimesTheGPUWorkOfWhatItCommits() throws {
        let device = try requirePresenterTestDevice()
        let layer = VisualizerPresenter.makeLayer()
        layer.device = device
        let times = OSAllocatedUnfairLock(initialState: [(kernel: Double, start: Double, end: Double)]())
        let rig = makeRig(clock: .refresh, device: device, layer: layer, countsReports: true, trace: { event in
            guard case .completed(_, let kernel, let start, let end) = event else { return }
            times.withLock { $0.append((kernel, start, end)) }
        })
        defer { rig.worker.stopClock() }
        let began = CACurrentMediaTime()
        for index in 0..<3 {
            let now = CACurrentMediaTime() + Double(index) * period
            rig.display.time = now
            rig.worker.refreshFired(at: now)
        }
        XCTAssertTrue(spinMainRunLoop(upTo: 5) { times.withLock { $0.count } == 3 }, "no GPU times")
        for time in times.withLock({ $0 }) {
            XCTAssertGreaterThan(time.kernel, began)
            XCTAssertGreaterThan(time.start, began)
            XCTAssertGreaterThanOrEqual(time.end, time.start)
        }
        let summary = rig.channel.statistics.finishTake()
        XCTAssertGreaterThan(summary?.pictures.commitToGPUEndLongest ?? 0, 0)
        XCTAssertLessThan(summary?.pictures.commitToGPUEndLongest ?? 0, 5)
    }

    /// What the window says of being seen reaches the take's figures when it
    /// changes, from the window of the view shown on.
    func testTheWindowsOcclusionIsNoted() throws {
        let (presenter, _) = makeAppPresenter()
        defer { presenter.shutdown() }
        let window = OccludedWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 316, height: 26),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 316, height: 26))
        view.wantsLayer = true
        window.contentView = view
        window.seen = false
        liveTake(presenter)
        presenter.show(on: view)
        XCTAssertTrue(presenter.statistics.debugWindowHidden)
        window.seen = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(presenter.statistics.debugWindowHidden)
        window.seen = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(presenter.statistics.debugWindowHidden)
        // Let go with the layer.
        _ = presenter.takeBack()
        window.seen = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(presenter.statistics.debugWindowHidden, "a window left behind still counts")
    }

    /// Taking the take back removes the layer, which drops what was on its way
    /// to it, before the take's line is written.
    func testTakingTheTakeBackCountsNoUnshownStretch() {
        let (presenter, _) = makeAppPresenter()
        defer { presenter.shutdown() }
        let statistics = presenter.statistics
        statistics.beginTake(take: 1)
        for frame in 1...2 {
            statistics.recordFrameCommit(
                frame: frame, epoch: 1, at: Double(frame), deadline: nil, period: period, take: 1)
        }
        statistics.recordFrameReport(frame: 1, epoch: 1, presentedTime: 3, take: 1)
        _ = presenter.takeBack()
        statistics.recordFrameReport(frame: 2, epoch: 1, presentedTime: 0, take: 1)
        XCTAssertEqual(statistics.finishTake()?.pictures.unshownStretches, 0)
    }

    private final class OccludedWindow: NSWindow {
        var seen = true
        override var occlusionState: NSWindow.OcclusionState { seen ? [.visible] : [] }
    }

    private static let recordedTake: [(obtained: Double, committed: Double, shown: Double)] = [
        (5.545, 17.572, 0), (18.460, 19.631, 0), (35.024, 36.232, 0),
        (51.571, 52.578, 0), (68.784, 69.527, 0), (85.429, 86.157, 0),
        (102.090, 102.852, 0), (117.825, 118.532, 0), (138.334, 139.059, 182.030),
        (152.677, 155.730, 198.697), (168.817, 173.772, 215.363), (185.345, 186.796, 232.030),
        (201.105, 203.041, 248.696), (217.972, 221.309, 265.363), (235.070, 239.693, 282.029),
        (251.648, 252.857, 298.695), (268.322, 269.839, 315.362), (285.577, 289.749, 348.695),
        (301.418, 304.329, 382.028), (318.610, 323.076, 398.694), (351.258, 352.687, 415.361),
        (386.904, 391.328, 432.027), (401.604, 408.371, 465.360), (417.882, 420.782, 482.027),
        (436.697, 437.290, 498.693), (467.189, 468.324, 515.359), (484.465, 486.380, 532.026),
        (501.115, 503.085, 548.692), (517.711, 518.453, 565.359), (534.311, 534.921, 582.025),
        (551.014, 552.507, 598.692), (567.672, 568.467, 615.358), (583.597, 584.450, 632.025),
        (600.739, 601.470, 648.691), (617.583, 618.023, 665.358), (633.589, 634.297, 682.024),
        (650.384, 651.059, 698.691), (667.525, 667.969, 715.357), (684.247, 685.482, 732.024),
        (700.860, 701.442, 748.690), (716.794, 717.252, 765.356), (734.009, 734.499, 782.023),
        (749.973, 750.787, 798.689), (767.486, 767.939, 815.356), (784.174, 784.757, 832.022),
        (800.817, 801.400, 848.689), (817.289, 817.768, 865.355), (834.135, 834.560, 882.022),
        (850.729, 851.683, 898.688), (867.521, 868.761, 915.355), (884.135, 890.961, 932.021),
        (900.805, 904.954, 948.687), (917.543, 918.794, 965.354), (934.168, 935.238, 982.020),
        (950.839, 953.514, 998.687), (967.535, 968.027, 1015.353), (987.335, 988.549, 1032.020),
        (1000.845, 1004.142, 1048.686), (1017.449, 1018.482, 1065.353), (1034.090, 1036.673, 1082.019),
        (1049.967, 1052.845, 1098.686), (1067.324, 1068.890, 1115.352), (1083.778, 1084.634, 1132.019),
        (1100.770, 1102.878, 1148.685), (1117.496, 1118.726, 1165.351), (1133.623, 1135.344, 1182.018),
        (1150.774, 1152.913, 1198.684), (1167.445, 1167.944, 1215.351), (1184.245, 1184.857, 1232.017),
        (1200.771, 1201.469, 1248.684), (1216.620, 1217.154, 1265.350), (1233.747, 1234.368, 1282.017),
        (1250.763, 1251.485, 1298.683), (1267.439, 1268.101, 1315.350), (1283.923, 1284.781, 1332.016),
        (1300.297, 1302.288, 1348.682), (1317.348, 1319.101, 1365.349), (1334.106, 1336.075, 1382.015),
        (1350.855, 1355.377, 1398.682), (1367.198, 1369.770, 1415.348), (1384.150, 1384.878, 1432.015),
        (1400.773, 1401.385, 1448.681), (1416.610, 1417.053, 1465.348), (1434.101, 1434.577, 1482.014),
        (1450.767, 1451.918, 1498.681), (1467.457, 1468.840, 1515.347), (1484.107, 1484.506, 1532.014),
        (1500.757, 1501.157, 1548.680), (1517.467, 1518.172, 1565.347), (1534.091, 1534.526, 1582.013),
        (1550.788, 1551.171, 1598.679), (1567.432, 1567.922, 1615.346), (1584.125, 1585.073, 1632.012),
        (1600.761, 1601.210, 1648.679), (1617.431, 1617.904, 1665.345), (1634.097, 1634.536, 1682.012),
        (1649.891, 1650.636, 1698.678), (1667.452, 1668.105, 1715.345), (1684.113, 1684.497, 1732.011),
        (1700.755, 1701.176, 1748.678), (1717.449, 1718.202, 1765.344), (1734.133, 1734.781, 1782.011),
        (1750.772, 1751.311, 1798.677), (1766.624, 1767.466, 1815.343), (1783.193, 1783.871, 1832.010),
        (1800.344, 1800.823, 1848.676), (1816.517, 1817.190, 1865.343), (1834.090, 1835.905, 1882.009),
        (1850.059, 1850.603, 1898.676), (1867.452, 1867.909, 1915.342), (1884.130, 1885.272, 1932.009),
        (1900.673, 1901.171, 1948.675), (1917.421, 1918.863, 1965.342), (1934.108, 1934.893, 1982.008),
        (1950.386, 1951.203, 1998.674), (1967.568, 1968.076, 2015.341), (1984.172, 1985.495, 2032.007),
        (2000.758, 2001.265, 2048.674), (2017.474, 2018.202, 2065.340), (2034.113, 2038.706, 2082.007),
        (2049.863, 2053.326, 2098.673), (2067.433, 2068.061, 2115.340), (2084.102, 2084.630, 2132.006),
        (2100.759, 2101.378, 2148.673), (2117.510, 2118.413, 2165.339), (2134.091, 2134.657, 2182.006),
        (2150.761, 2151.481, 2198.672), (2167.424, 2167.827, 2215.338), (2184.108, 2184.938, 2232.005),
        (2200.314, 2200.804, 2248.671), (2217.422, 2217.923, 2265.338), (2234.078, 2234.653, 2282.004),
        (2250.790, 2251.475, 2298.671), (2267.422, 2267.872, 2315.337), (2284.091, 2284.644, 2332.004),
        (2300.270, 2300.919, 2348.670), (2317.462, 2317.986, 2365.337), (2334.155, 2334.968, 2382.003),
        (2350.058, 2350.760, 2398.669), (2367.524, 2368.326, 2415.336), (2384.099, 2384.946, 2432.002),
        (2400.984, 2402.120, 2448.669), (2417.367, 2417.832, 2465.335), (2433.650, 2434.434, 2482.002),
        (2450.759, 2451.400, 2498.668), (2467.424, 2468.206, 2532.001), (2484.269, 2487.123, 2548.668),
        (2500.763, 2503.698, 2565.334), (2533.788, 2535.658, 2582.001), (2550.754, 2551.262, 2598.667),
        (2567.423, 2568.113, 2615.334), (2583.614, 2584.625, 2632.000), (2600.787, 2601.431, 2648.666),
        (2617.422, 2617.907, 2665.333), (2633.802, 2634.427, 2681.999), (2650.828, 2651.471, 2698.666),
        (2666.680, 2667.470, 2715.332), (2684.088, 2684.854, 2731.999), (2700.147, 2700.839, 2748.665),
        (2717.454, 2718.149, 2765.332), (2734.131, 2735.139, 2781.998), (2750.818, 2751.494, 2798.665),
        (2767.306, 2770.645, 2815.331), (2784.296, 2785.901, 2831.997), (2800.777, 2801.656, 2848.664),
        (2817.059, 2817.816, 2865.330), (2834.172, 2834.952, 2881.997), (2850.376, 2851.383, 2898.663),
        (2867.427, 2868.106, 2915.330), (2884.097, 2884.881, 2931.996), (2900.227, 2902.110, 2948.663),
        (2917.493, 2918.418, 2965.329), (2934.091, 2934.556, 2981.996), (2950.788, 2951.511, 2998.662),
        (2967.431, 2968.518, 3015.329), (2984.133, 2985.528, 3031.995), (3000.774, 3001.613, 3048.661),
        (3017.098, 3018.772, 3065.328), (3034.093, 3034.960, 3081.994), (3050.784, 3052.840, 3098.661),
        (3067.461, 3068.799, 3115.327), (3084.105, 3084.797, 3131.994), (3100.800, 3101.530, 3148.660),
        (3117.450, 3118.275, 3165.327), (3133.313, 3134.074, 3181.993), (3150.360, 3151.346, 3198.660),
        (3167.465, 3168.266, 3215.326), (3183.972, 3184.498, 3231.992), (3200.750, 3201.348, 3248.659),
        (3217.453, 3218.151, 3265.325), (3234.086, 3234.565, 3281.992), (3250.832, 3251.719, 3298.658),
        (3267.424, 3267.889, 3315.325), (3284.081, 3284.546, 3331.991), (3300.746, 3301.318, 3348.658),
        (3317.072, 3318.269, 3365.324), (3334.070, 3334.608, 3381.991), (3350.820, 3351.668, 3398.657),
        (3366.629, 3367.278, 3415.324), (3384.092, 3384.562, 3431.990), (3400.769, 3401.418, 3448.656),
        (3417.745, 3419.492, 3465.323), (3434.087, 3435.163, 3481.989), (3450.790, 3451.882, 3498.656),
        (3467.469, 3468.506, 3515.322), (3483.885, 3484.778, 3531.989), (3500.934, 3503.154, 3548.655),
        (3517.542, 3518.824, 3565.322), (3534.115, 3534.622, 3581.988), (3550.754, 3551.793, 3598.655),
        (3567.339, 3567.822, 3615.321), (3584.077, 3584.601, 3631.988), (3600.778, 3601.580, 3648.654),
        (3617.282, 3618.528, 3665.320), (3634.103, 3635.138, 3681.987), (3650.864, 3651.951, 3698.653),
        (3666.907, 3667.729, 3715.320), (3684.151, 3685.083, 3731.986), (3700.781, 3701.798, 3748.653),
        (3717.423, 3717.943, 3765.319), (3733.770, 3734.663, 3781.986), (3750.872, 3751.743, 3798.652),
        (3767.466, 3768.208, 3815.319), (3784.011, 3784.969, 3831.985), (3800.965, 3801.421, 3848.652),
        (3817.690, 3818.719, 3865.318), (3834.155, 3834.975, 3881.984), (3850.754, 3851.589, 3898.651),
        (3867.417, 3868.393, 3915.317), (3883.856, 3884.531, 3931.984), (3900.782, 3901.885, 3948.650),
        (3917.432, 3918.127, 3965.317), (3934.088, 3934.819, 3981.983), (3950.785, 3951.617, 3998.650),
        (3967.539, 3968.486, 4015.316), (3984.119, 3985.067, 4031.983), (4000.833, 4001.622, 4048.649),
        (4017.461, 4018.405, 4065.316), (4034.102, 4034.946, 4081.982), (4050.814, 4051.710, 4098.648),
    ]
}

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
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        var frames: [VisualizerDeliveredFrame] { state.withLock { $0.frames } }
        var moments: [Double] { frames.map(\.timestamp) }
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
        delivered: (@Sendable (VisualizerDeliveredFrame) -> Void)? = nil
    ) -> Rig {
        let channel = VisualizerPresenterChannel()
        let display = Display()
        let start = self.start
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
                now: { start },
                drawableIsFree: countsReports ? nil : drawableIsFree ?? { display.free }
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

    /// A display that shows frames a refresh later than the clock reckons with
    /// moves the moments on only once it has done so for half a second, and
    /// one late frame moves nothing.
    func testTheDistanceToTheDisplayChangesOnlyWhenItHasReallyChanged() {
        var lag = VisualizerPresentationLag()
        XCTAssertEqual(lag.refreshes, 2)
        for _ in 0..<100 { lag.observe(2) }
        lag.observe(3)
        lag.observe(2)
        for _ in 0..<29 { lag.observe(3) }
        XCTAssertEqual(lag.refreshes, 2)
        lag.observe(3)
        XCTAssertEqual(lag.refreshes, 3)
        for _ in 0..<60 { lag.observe(9) }
        XCTAssertEqual(lag.refreshes, 3, "bounded")
        for _ in 0..<30 { lag.observe(1) }
        XCTAssertEqual(lag.refreshes, 1)
    }

    /// The presented times the display reports move the frames' moments to
    /// what the display does, a refresh at a time.
    func testTheClockFollowsTheDistanceTheDisplayReports() {
        let rig = makeRig()
        for index in 0..<60 {
            rig.worker.refreshFired(at: wake(index))
            // Shown three refreshes after the one it was committed in.
            rig.worker.debugReports.report(refresh: index, presentedTime: moment(index + 3))
        }
        let drawn = indices(rig.display.moments)
        XCTAssertEqual(drawn.first, 2)
        XCTAssertEqual(drawn.last, 59 + 3)
        let steps = zip(drawn, drawn.dropFirst()).map { $1 - $0 }
        XCTAssertEqual(steps.filter { $0 != 1 }, [2], "one step of two refreshes, once")
    }

    /// The same take at the same moments is the same pixels, whether the
    /// refresh clock drew them or a step for each moment, as the link's
    /// callbacks make.
    func testTheRefreshClockDrawsTheLinksPixels() throws {
        let styles: [HUDVisualizer] = [.stretch, .filament, .silk, .matrix, .haloEdge]
        for style in styles {
            let refresh = makeRig(style: style)
            var index = 0
            while index < 90 {
                // One stall, so both sides also step over a gap.
                refresh.worker.refreshFired(at: wake(index) + (index == 40 ? 0.070 : 0))
                index += index == 40 ? 5 : 1
            }
            let link = makeRig(clock: .manual, style: style)
            for moment in refresh.display.moments {
                XCTAssertEqual(link.worker.step(timestamp: moment, deadline: nil, drawable: nil), .drawn)
            }
            XCTAssertEqual(refresh.display.frames.count, link.display.frames.count, "\(style)")
            XCTAssertGreaterThan(refresh.display.frames.count, 80)
            for (a, b) in zip(refresh.display.frames, link.display.frames) {
                XCTAssertFalse(a.pixels.isEmpty)
                XCTAssertTrue(a.pixels == b.pixels, "\(style) at \(a.timestamp)")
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
    /// leaves the refresh. It never waits in the layer.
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
            rig.worker.debugReports.report(refresh: index, presentedTime: moment(index + 2))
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
            rig.worker.debugReports.commit(at: wake(index))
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
        for _ in 0..<3 {
            XCTAssertFalse(reports.allUnreported(at: start))
            reports.commit(at: start)
        }
        XCTAssertTrue(reports.allUnreported(at: start))
        reports.report(refresh: 1, presentedTime: 0)
        XCTAssertFalse(reports.allUnreported(at: start))
        reports.commit(at: start)
        reports.report(refresh: 2, presentedTime: start)
        var shown: [VisualizerPresentationReports.Shown] = []
        reports.drain { shown.append($0) }
        reports.drain { shown.append($0) }
        XCTAssertEqual(shown, [.init(refresh: 2, time: start)])
    }

    func testTheAppsClockIsTheRefreshClock() {
        XCTAssertEqual(VisualizerPresenter.Environment().clock, .refresh)
    }

    /// The thread's own timer, in a window off every display: a frame for
    /// each refresh of a 60 Hz display, committed to a Metal layer.
    func testTheTimerDrawsAFrameEachRefresh() throws {
        _ = try requirePresenterTestDevice()
        _ = NSApplication.shared
        let drawn = OSAllocatedUnfairLock(initialState: 0)
        var environment = VisualizerPresenter.Environment()
        environment.isOnScreen = { _ in true }
        environment.maximumFramesPerSecond = { _ in 60 }
        environment.frameDelivered = { drawn.withLock { $0 += 1 } }
        let presenter = VisualizerPresenter(reader: ScriptedVoice.liveReader, environment: environment)
        defer { presenter.shutdown() }
        let frame = NSRect(x: 0, y: 0, width: 316, height: 26)
        let window = OffscreenWindow(size: frame.size, styleMask: [.borderless])
        let view = NSView(frame: frame)
        view.wantsLayer = true
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        presenter.beginTake(calibration: nil)
        presenter.update { config in
            config.visualizer = .matrix
            config.visible = true
            config.isRecording = true
            config.revealTarget = 1
        }
        presenter.show(on: view)
        XCTAssertTrue(spinMainRunLoop(upTo: 5) { drawn.withLock { $0 > 5 } }, "the timer drew nothing")
        let before = drawn.withLock { $0 }
        let started = CACurrentMediaTime()
        spinMainRunLoop(upTo: 1)
        let rate = Double(drawn.withLock { $0 } - before) / (CACurrentMediaTime() - started)
        XCTAssertEqual(rate, 60, accuracy: 6)
    }
}

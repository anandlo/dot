import AppKit
import DotCore
import Metal
import os
import QuartzCore
import XCTest
@testable import Dot

/// The island's demonstration and the Settings tile are drawn by the
/// visualizer's own thread: the frames the main thread would draw, and still
/// drawn while the main thread is busy.
@MainActor
final class VisualizerDemonstrationTests: XCTestCase {
    private var log: TemporaryLog!
    private var windows: [NSWindow] = []
    private var workersAtStart = 0

    private final class VisibleOffscreenWindow: OffscreenWindow {
        override var occlusionState: NSWindow.OcclusionState { .visible }
    }

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        log = try TemporaryLog()
        workersAtStart = VisualizerPresenter.liveWorkerCount
        HUD.debugResetPresenterFallback()
    }

    override func tearDown() async throws {
        for window in windows { window.close() }
        windows.removeAll()
        spinMainRunLoop(upTo: 2) { VisualizerPresenter.liveWorkerCount == workersAtStart }
        HUD.debugResetPresenterFallback()
        log.remove()
        try await super.tearDown()
    }

    private func environment(
        _ base: VisualizerPresenter.Environment = VisualizerPresenter.Environment(),
        clock: VisualizerPresenterClock = .timer(interval: 1.0 / 60),
        collector: DeliveredFrameCollector? = nil,
        presents: @escaping @Sendable () -> Bool = { true }
    ) -> VisualizerPresenter.Environment {
        var environment = base
        environment.clock = clock
        environment.isOnScreen = { _ in true }
        environment.maximumFramesPerSecond = { _ in 60 }
        environment.backingScale = { _ in 2 }
        environment.delivery = collector?.delivery
        environment.reportsPresentation = presents
        environment.makeDevice = { presenterTestDevice() }
        environment.fallbackDelay = 3600
        environment.presentationDelay = 3600
        return environment
    }

    private func makeTileView(width: CGFloat = 239) -> LiveVisualizerNSView {
        let window = VisibleOffscreenWindow(size: CGSize(width: width + 40, height: 62), styleMask: [.borderless])
        windows.append(window)
        let view = LiveVisualizerNSView(
            frame: CGRect(x: 20, y: 20, width: width, height: VisualizerTilePerformance.height)
        )
        window.contentView?.addSubview(view)
        return view
    }

    private func start(_ driver: VisualizerSwatchDriver, on view: LiveVisualizerNSView, _ visualizer: HUDVisualizer = .matrix) {
        driver.configure(activeVisualizer: visualizer, isRunning: true, headless: false)
        view.bind(sink: driver.frameSink) { driver.currentFrame(visualizer: visualizer, material: .black) }
        driver.attach(hostView: view)
    }

    /// How long the main thread is blocked: 300 ms here. A hosted runner can
    /// starve every thread for longer than that, so it is watched for three
    /// times as long, and there the check only tells a moving demonstration
    /// from one that stands still.
    private let blockMilliseconds = FrameTiming.observationSeconds(0.3) * 1000

    private func blockMainThread(milliseconds: Double) -> (start: CFTimeInterval, end: CFTimeInterval) {
        let start = CACurrentMediaTime()
        while (CACurrentMediaTime() - start) * 1000 < milliseconds { burnThreadCPU(milliseconds: 1) }
        return (start, CACurrentMediaTime())
    }

    // MARK: - The same frames

    func testTheThreadMakesTheFramesOfTheIslandsDemonstration() throws {
        for style in HUDVisualizer.allCases {
            let hud = HUD(offscreen: true)
            defer { hud.hide() }
            hud.debugStopRenderLoop()
            hud.material = .black
            hud.debugSetReduceMotion(false)
            // The thread never shows a frame here, so the island draws all of
            // its own, and the presenter only says which take it was given.
            let presenter = VisualizerPresenter(
                reader: VisualizerAudioReader { .silence },
                environment: environment(clock: .manual, presents: { false })
            )
            defer { presenter.shutdown() }
            hud.debugInstallVisualizerPresenter(presenter)
            let producer = VisualizerFrameProducer()
            let sink = hud.debugFrameModel.visualizerSink
            var differences: [String] = []
            // The second demonstration starts over the first, whose shape has
            // already arrived.
            for round in 0..<2 {
                hud.previewVisualizer(style)
                hud.debugStopRenderLoop()
                let config = presenter.currentConfig
                guard case .card(let startedAt, let arrived) = config.demonstration else {
                    return XCTFail("the thread was not given the demonstration")
                }
                XCTAssertEqual(arrived, round == 0 ? 0 : 1, accuracy: 0.01)
                var now = startedAt
                for index in 0..<400 {
                    now += index % 9 == 4 ? 1.0 / 30 : (index < 120 ? 1.0 / 120 : 1.0 / 60)
                    let before = sink.debugPushCount
                    hud.debugTick(now: now)
                    XCTAssertEqual(sink.debugPushCount, before + 1, "\(style) step \(index)")
                    let produced = try XCTUnwrap(producer.step(
                        now: now,
                        config: config,
                        read: { XCTFail("a demonstration read the microphone"); return .silence },
                        readBins: { _, _ in .empty }
                    ))
                    let found = visualizerFrameDifferences(try XCTUnwrap(sink.latestFrame), produced)
                    if !found.isEmpty { differences.append("round \(round) step \(index): \(found.joined(separator: ","))") }
                }
            }
            XCTAssertTrue(differences.isEmpty, "\(style): \(differences.count) differ: \(differences.prefix(5))")
        }
    }

    func testTheThreadMakesTheFramesOfTheTile() throws {
        for style in HUDVisualizer.allCases {
            let driver = VisualizerSwatchDriver()
            defer { driver.stop() }
            driver.configure(activeVisualizer: style, isRunning: true, headless: false)
            let producer = VisualizerFrameProducer()
            var config = VisualizerPresenterConfig()
            config.take = 1
            config.visualizer = style
            config.material = .black
            config.visible = true
            config.isRecording = true
            var now = 500.0
            config.demonstration = .tile(elapsed: 0, asOf: now)
            var differences: [String] = []
            for index in 0..<400 {
                driver.debugTick(at: now)
                let produced = try XCTUnwrap(producer.step(
                    now: now, config: config, read: { .silence }, readBins: { _, _ in .empty }
                ))
                let found = visualizerFrameDifferences(try XCTUnwrap(driver.frameSink.latestFrame), produced)
                if !found.isEmpty { differences.append("step \(index): \(found.joined(separator: ","))") }
                now += index == 200 ? 0.4 : (index < 120 ? 1.0 / 120 : 1.0 / 60)
            }
            XCTAssertTrue(differences.isEmpty, "\(style): \(differences.count) differ: \(differences.prefix(5))")
        }
    }

    func testATilePerformanceTakenUpHalfWayShowsTheVoiceWhereItWas() {
        let whole = VisualizerTilePerformance(elapsed: 0, asOf: 10)
        for index in 1...300 { whole.advance(to: 10 + Double(index) / 60) }
        let resumed = VisualizerTilePerformance(elapsed: whole.elapsed, asOf: 15)
        XCTAssertEqual(resumed.feed.time, whole.feed.time, accuracy: 1e-9)
        XCTAssertEqual(resumed.feed.phase, whole.feed.phase, accuracy: 1e-6)
        let tail = zip(resumed.feed.history.suffix(60), whole.feed.history.suffix(60))
        XCTAssertLessThan(tail.map { abs($0 - $1) }.max() ?? 1, 0.02)
    }

    /// The thread takes the tile up at the moment the main thread had reached.
    func testTheThreadGoesOnFromTheMainThreadsTile() throws {
        let onScreen = OSAllocatedUnfairLock(initialState: false)
        var manual = environment(
            VisualizerSwatchDriver.tilePresenterEnvironment, clock: .manual, presents: { false }
        )
        manual.isOnScreen = { _ in onScreen.withLock { $0 } }
        let driver = VisualizerSwatchDriver(presenterEnvironment: manual)
        defer { driver.stop() }
        start(driver, on: makeTileView())
        var now = 700.0
        for _ in 0..<90 {
            driver.debugTick(at: now)
            now += 1.0 / 60
        }
        XCTAssertNil(driver.debugPresenter)
        onScreen.withLock { $0 = true }
        driver.debugTick(at: now)
        let config = try XCTUnwrap(driver.debugPresenter?.currentConfig)
        let producer = VisualizerFrameProducer()
        for _ in 0..<60 {
            now += 1.0 / 60
            driver.debugTick(at: now)
            let main = try XCTUnwrap(driver.frameSink.latestFrame)
            let produced = try XCTUnwrap(producer.step(
                now: now, config: config, read: { .silence }, readBins: { _, _ in .empty }
            ))
            XCTAssertEqual(produced.time, main.time, accuracy: 1e-9)
            XCTAssertEqual(produced.phase, main.phase, accuracy: 1e-6)
        }
        XCTAssertGreaterThan(driver.time, VisualizerTilePerformance.startOffset + 2)

        // A clock that restarts loses no time, because the main thread went on.
        let before = driver.time
        producer.resetTimebase()
        now += 0.15
        let resumed = try XCTUnwrap(producer.step(
            now: now, config: config, read: { .silence }, readBins: { _, _ in .empty }
        ))
        XCTAssertEqual(resumed.time, before + 0.15, accuracy: 1e-9)
    }

    /// The first frame of a performance covers the time its thread took to
    /// start, and no later frame may jump that far.
    func testTheFirstFrameCoversTheTimeTheThreadTookToStart() {
        let performance = VisualizerTilePerformance(elapsed: 1, asOf: 20)
        performance.advance(to: 20.3)
        XCTAssertEqual(performance.elapsed, 1.3, accuracy: 1e-9)
        performance.advance(to: 21.3)
        XCTAssertEqual(performance.elapsed, 1.3 + VisualizerTilePerformance.maxFrameDelta, accuracy: 1e-9)
    }

    // MARK: - The same pixels

    func testTheThreadDrawsTheTilesPixels() throws {
        let device = presenterTestDevice()
        for style in HUDVisualizer.allCases {
            for (width, scale) in [(CGFloat(148), CGFloat(2)), (239.5, 2), (239.5, 1)] {
                let size = CGSize(width: width, height: VisualizerTilePerformance.height)
                let delivered = OSAllocatedUnfairLock<VisualizerDeliveredFrame?>(initialState: nil)
                let channel = VisualizerPresenterChannel(countsPresentedFrames: false)
                let worker = VisualizerPresenterWorker(
                    channel: channel,
                    reader: VisualizerAudioReader { .silence },
                    options: VisualizerWorkerOptions(
                        clock: .manual,
                        canvasSize: VisualizerTilePerformance.maximumSize,
                        delivery: { frame in delivered.withLock { $0 = frame } },
                        reportsPresentation: { false },
                        makeDevice: { device }
                    )
                )
                var config = VisualizerPresenterConfig()
                config.generation = 1
                config.boundsSize = size
                config.backingScale = scale
                config.visualizer = style
                config.material = .black
                config.visible = true
                config.isRecording = true
                config.take = 1
                config.demonstration = .tile(elapsed: 0, asOf: 50)
                let initial = config
                channel.state.withLock { state in
                    state.config = initial
                    state.running = true
                    state.epoch = 1
                }
                XCTAssertTrue(worker.reconcile())
                let reference = StoreCaptureLayer()
                reference.isGeometryFlipped = true
                reference.isOpaque = false
                reference.contentsScale = scale
                reference.bounds = CGRect(origin: .zero, size: size)
                reference.live.bounds = CGRect(origin: .zero, size: size)
                var inked = 0
                for index in 0..<60 {
                    XCTAssertEqual(worker.step(timestamp: 50 + Double(index) / 60, deadline: nil, drawable: nil), .drawn)
                    let frame = try XCTUnwrap(delivered.withLock { $0 })
                    reference.live.enqueue(frame.frame)
                    reference.setNeedsDisplay()
                    reference.display()
                    XCTAssertTrue(reference.pixels == frame.pixels, "\(style) w\(width) s\(scale) step \(index)")
                    if frame.pixels.contains(where: { $0 > 0 }) { inked += 1 }
                }
                XCTAssertEqual(inked, 60, "\(style) drew empty frames")
            }
        }
    }

    // MARK: - A busy main thread

    func testTheIslandsDemonstrationMovesWhileTheMainThreadIsBlocked() throws {
        let collector = DeliveredFrameCollector()
        let presenter = VisualizerPresenter(
            reader: VisualizerAudioReader { .silence },
            environment: environment(collector: collector)
        )
        defer { presenter.shutdown() }
        presenter.warmUp()
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.material = .black
        hud.debugSetReduceMotion(false)
        hud.debugInstallVisualizerPresenter(presenter)
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        hud.previewVisualizer(.matrix)
        hud.debugRootView.layoutSubtreeIfNeeded()
        XCTAssertTrue(spinMainRunLoop(upTo: 10) { hud.debugPresenterShowing }, "the thread never took the demonstration")
        let sink = hud.debugFrameModel.visualizerSink
        XCTAssertTrue(sink.debugLayerIsHidden)

        let pushes = sink.debugPushCount
        let block = blockMainThread(milliseconds: blockMilliseconds)
        let during = collector.all.filter { $0.timestamp >= block.start && $0.timestamp <= block.end }
        XCTAssertEqual(sink.debugPushCount, pushes)

        let control = HUD(offscreen: true)
        defer { control.hide() }
        control.material = .black
        control.debugSetReduceMotion(false)
        control.previewVisualizer(.matrix)
        spinMainRunLoop(upTo: 0.3)
        let controlSink = control.debugFrameModel.visualizerSink
        let controlBefore = controlSink.debugPushCount
        XCTAssertGreaterThan(controlBefore, 0)
        _ = blockMainThread(milliseconds: blockMilliseconds)
        XCTAssertEqual(controlSink.debugPushCount, controlBefore)

        print("DEMO-BLOCK card frames \(during.count) of \(Int((blockMilliseconds * 0.06).rounded())), main path \(controlSink.debugPushCount - controlBefore)")
        XCTAssertGreaterThanOrEqual(Set(during.map(\.level.bitPattern)).count, FrameTiming.minimumCount(15))
    }

    func testTheTileMovesWhileTheMainThreadIsBlocked() throws {
        let collector = DeliveredFrameCollector()
        let driver = VisualizerSwatchDriver(presenterEnvironment: environment(
            VisualizerSwatchDriver.tilePresenterEnvironment, collector: collector
        ))
        defer { driver.stop() }
        start(driver, on: makeTileView())
        XCTAssertTrue(spinMainRunLoop(upTo: 10) { driver.debugActiveClockCount == 0 }, "the thread never took the tile")
        XCTAssertTrue(driver.debugThreadShows)
        let pushes = driver.frameSink.debugPushCount
        let block = blockMainThread(milliseconds: blockMilliseconds)
        let during = collector.all.filter { $0.timestamp >= block.start && $0.timestamp <= block.end }
        XCTAssertEqual(driver.frameSink.debugPushCount, pushes)

        var offScreens = environment(VisualizerSwatchDriver.tilePresenterEnvironment)
        offScreens.isOnScreen = { _ in false }
        let control = VisualizerSwatchDriver(presenterEnvironment: offScreens)
        defer { control.stop() }
        start(control, on: makeTileView())
        spinMainRunLoop(upTo: 0.3)
        let controlBefore = control.frameSink.debugPushCount
        XCTAssertGreaterThan(controlBefore, 1)
        _ = blockMainThread(milliseconds: blockMilliseconds)
        XCTAssertEqual(control.frameSink.debugPushCount, controlBefore)

        print("DEMO-BLOCK tile frames \(during.count) of \(Int((blockMilliseconds * 0.06).rounded())), main path \(control.frameSink.debugPushCount - controlBefore)")
        XCTAssertGreaterThanOrEqual(during.count, FrameTiming.minimumCount(15))
    }

    // MARK: - One clock

    func testTheTileHasOneClockThroughPauseResumeAndANewStyle() throws {
        let driver = VisualizerSwatchDriver(presenterEnvironment: environment(
            VisualizerSwatchDriver.tilePresenterEnvironment
        ))
        defer { driver.stop() }
        let view = makeTileView()
        func waitForThread(_ line: UInt = #line) {
            XCTAssertTrue(spinMainRunLoop(upTo: 10) { driver.debugActiveClockCount == 0 }, "no hand-over", line: line)
            XCTAssertTrue(driver.debugThreadShows, line: line)
            XCTAssertTrue(driver.frameSink.debugLayerIsHidden, line: line)
        }
        start(driver, on: view)
        waitForThread()
        let layer = try XCTUnwrap(driver.debugPresenter?.debugMetalLayer)
        XCTAssertTrue(spinMainRunLoop(upTo: 2) { layer.drawableSize == CGSize(width: 640, height: 44) })

        spinMainRunLoop(upTo: 0.3)
        let shown = try XCTUnwrap(driver.debugPresenter?.reading().publication?.frame.time)
        driver.configure(activeVisualizer: .matrix, isRunning: false, headless: false)
        XCTAssertEqual(driver.debugActiveClockCount, 0)
        XCTAssertEqual(driver.debugPresenter?.isRunning, false)
        XCTAssertFalse(driver.frameSink.debugLayerIsHidden)
        XCTAssertGreaterThanOrEqual(driver.time, shown)
        XCTAssertEqual(driver.frameSink.latestFrame?.time, driver.time)
        let paused = driver.time
        spinMainRunLoop(upTo: 0.1)
        XCTAssertEqual(driver.time, paused)

        driver.configure(activeVisualizer: .matrix, isRunning: true, headless: false)
        waitForThread()
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(driver.debugPresenter?.reading().publication?.frame.time), paused)

        driver.configure(activeVisualizer: .filament, isRunning: true, headless: false)
        waitForThread()
        let restyled = try XCTUnwrap(driver.debugPresenter?.reading().publication?.frame)
        XCTAssertEqual(restyled.visualizer, .filament)

        // The new style's tile is another view: the old one leaves after it.
        let next = makeTileView(width: 148)
        next.bind(sink: driver.frameSink) { driver.currentFrame(visualizer: .filament, material: .black) }
        view.unbind()
        waitForThread()
        XCTAssertNil(view.layer?.sublayers?.first { $0 is CAMetalLayer })
        XCTAssertNotNil(next.layer?.sublayers?.first { $0 is CAMetalLayer })

        driver.stop()
        XCTAssertEqual(driver.debugActiveClockCount, 0)
        XCTAssertNil(driver.debugPresenter)
        XCTAssertTrue(spinMainRunLoop(upTo: 2) { VisualizerPresenter.liveWorkerCount == workersAtStart })
        let surfaces = try log.lines("visualizer.presenter.frames").compactMap { $0["surface"] as? String }
        XCTAssertEqual(surfaces, ["tile_demo", "tile_demo", "tile_demo"])
    }

    func testTheMainThreadDrawsTheTileWhenTheThreadShowsNothing() throws {
        var silent = environment(VisualizerSwatchDriver.tilePresenterEnvironment, presents: { false })
        silent.presentationDelay = 0.05
        silent.fallbackDelay = 0.2
        let driver = VisualizerSwatchDriver(presenterEnvironment: silent)
        defer { driver.stop() }
        start(driver, on: makeTileView())
        XCTAssertEqual(driver.debugActiveClockCount, 1)
        XCTAssertTrue(spinMainRunLoop(upTo: 10) { driver.debugPresenter == nil }, "the driver never gave up")
        let pushes = driver.frameSink.debugPushCount
        XCTAssertTrue(spinMainRunLoop(upTo: 5) { driver.frameSink.debugPushCount > pushes + 3 })
        XCTAssertEqual(driver.debugActiveClockCount, 1)
        XCTAssertFalse(driver.frameSink.debugLayerIsHidden)
        let falls = try log.lines("visualizer.presenter.fallback")
        XCTAssertEqual(falls.map { $0["consecutive"] as? Int }, [1, 2, 3])
        XCTAssertEqual(falls.last?["sticky"] as? Bool, true)

        // A window that is shown again is another chance for the thread.
        let window = try XCTUnwrap(windows.first)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(spinMainRunLoop(upTo: 5) { driver.debugPresenter != nil }, "the thread was never asked again")
    }

    func testADemonstrationThatShowsNothingLeavesTheRecordingsTheirThread() throws {
        var silent = environment(presents: { false })
        silent.presentationDelay = 0.05
        silent.fallbackDelay = 0.2
        let presenter = VisualizerPresenter(reader: VisualizerAudioReader { .silence }, environment: silent)
        defer { presenter.shutdown() }
        let hud = HUD(offscreen: true)
        defer { hud.hide() }
        hud.material = .black
        hud.debugSetReduceMotion(false)
        hud.debugInstallVisualizerPresenter(presenter)
        for count in 1...3 {
            hud.previewVisualizer(.matrix)
            XCTAssertTrue(spinMainRunLoop(upTo: 10) {
                (try? log.lines("visualizer.presenter.fallback").count) == count
            })
        }
        XCTAssertEqual(HUD.debugNoPresentationStreak, 0)
        XCTAssertNotNil(hud.debugVisualizerPresenter)
        let surfaces = try log.lines("visualizer.presenter.fallback").compactMap { $0["surface"] as? String }
        XCTAssertEqual(surfaces, ["card_demo", "card_demo", "card_demo"])
    }

    func testATileOutOfViewIsDrawnByTheMainThreadUntilItScrollsIn() throws {
        let driver = VisualizerSwatchDriver(presenterEnvironment: environment(
            VisualizerSwatchDriver.tilePresenterEnvironment
        ))
        defer { driver.stop() }
        let window = VisibleOffscreenWindow(size: CGSize(width: 300, height: 100), styleMask: [.borderless])
        windows.append(window)
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 100))
        let page = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 1000))
        scroll.documentView = page
        window.contentView = scroll
        let view = LiveVisualizerNSView(frame: CGRect(x: 20, y: 600, width: 239, height: 22))
        page.addSubview(view)
        page.scroll(.zero)
        XCTAssertFalse(view.visibleRect.intersects(view.bounds))
        start(driver, on: view)
        spinMainRunLoop(upTo: 0.3)
        XCTAssertNil(driver.debugPresenter)
        XCTAssertEqual(driver.debugActiveClockCount, 1)
        page.scroll(CGPoint(x: 0, y: 580))
        XCTAssertTrue(view.visibleRect.intersects(view.bounds))
        XCTAssertTrue(spinMainRunLoop(upTo: 10) { driver.debugActiveClockCount == 0 })
        XCTAssertTrue(driver.debugThreadShows)
    }
}

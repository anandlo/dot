import AppKit
import DotCore
import Metal
import os
import QuartzCore

/// What drives the visualizer's thread from one frame to the next.
enum VisualizerPresenterClock: Sendable, Equatable {
    /// A timer of the thread's own, locked to the display's refreshes, which
    /// draws one frame just after each and shows it at once. This is the app's
    /// clock: the display link calls late, a timer of the same priority rarely
    /// does.
    case refresh
    /// The refresh clock with no timer: a test calls
    /// ``VisualizerPresenterWorker/refreshFired(at:)``.
    case refreshByHand
    /// A `CAMetalDisplayLink` on the visualizer's run loop, which hands each
    /// frame the drawable it is presented in.
    case displayLink
    /// A timer on the visualizer's run loop. Nothing is presented: each frame
    /// is handed to ``VisualizerPresenter/Environment/delivery``. Tests use it,
    /// because a window off every display gets no display link.
    case timer(interval: TimeInterval)
    /// No clock: a test calls ``VisualizerPresenterWorker/step(timestamp:deadline:drawable:)``.
    case manual
}

/// One frame the visualizer's thread drew without a drawable to present it in.
struct VisualizerDeliveredFrame: Sendable {
    let timestamp: CFTimeInterval
    let generation: Int
    let epoch: Int
    let frame: VisualizerFrame
    /// The visualizer's size and scale for this frame.
    let geometry: VisualizerRasterGeometry
    /// The drawn pixels at `geometry`, `geometry.width × 4` bytes a row, top
    /// row first: the top-left corner of the canvas the frame was drawn on.
    let pixels: [UInt8]
}

/// The last frame the visualizer's thread committed.
struct VisualizerPresenterPublication: Sendable {
    /// Counts frames committed, so the main thread can tell a new one.
    let sequence: Int
    let generation: Int
    let epoch: Int
    let frame: VisualizerFrame
    let values: VisualizerPresenterValues
    /// The thread's meter as it was at `frame`, without its rings, which the
    /// frame carries oldest first. The main thread restores its own meter from
    /// it, so the meter it goes on drawing from is the one that drew the frame.
    let meter: VoiceMeter.State
    /// The Wave row's tracker as it was at `frame`, so the main thread's marks
    /// go on from the pairing that drew the frame.
    let wave: WaveDynamicsTracker
}

/// What the main thread reads from the visualizer's thread once per frame.
struct VisualizerPresenterReading: Sendable {
    /// The last frame committed this take, if any.
    let publication: VisualizerPresenterPublication?
    /// The thread's epoch as the main thread last asked for it. It changes
    /// whenever the thread restarts its clock: a new view, a new scale or a
    /// new display, a resume after a pause.
    let epoch: Int
    /// Whether the thread is drawing and the display has reported a frame of
    /// its current clock on screen, which is when it hid the main thread's
    /// layer: only then are its frames what the person sees. Until then the
    /// main thread's layer is shown and the main thread draws the take. The
    /// frame that took the take over is published before the take is reported
    /// showing, so a take reported showing has a publication to take back.
    let isShowing: Bool
    /// Whether the display has reported a frame of the current clock on
    /// screen.
    let hasPresented: Bool
    /// Whether the thread has committed a drawable of its current clock, which
    /// is when its layer is shown: the main thread draws the take beside it
    /// until the display reports one of its frames. A clock the thread
    /// restarts mid-take has committed nothing until its own first drawable.
    let hasCommitted: Bool
    /// Why the thread cannot draw at all, when it cannot.
    let failure: String?
}

/// The surface the visualizer's thread presents to.
///
/// `@unchecked Sendable`: the main thread makes the layer, configures it and
/// places it in the view's layer tree before any other thread can see it, and
/// the visualizer's thread then presents to it. Core Animation layers may be
/// used from any thread. The main thread sets the Metal layer's frame, scale
/// and place in the tree; the visualizer's thread its device, its drawable
/// size, the drawables, and which of the two layers is hidden while a take
/// runs. The references never change.
///
/// `sinkLayer.isHidden` has two writers. The visualizer's thread hides it in
/// `handOverIfPresented()` and shows it in `showMainLayer()`; the main
/// thread shows it in ``VisualizerPresenter``'s `removeLayer()` when it takes
/// the Metal layer away. If the thread's hide lands just after main's show,
/// the island's layer stays hidden for at most one turn of the thread: the
/// same call that removes the layer clears `running` and rings the thread,
/// whose next `reconcile()` finds it not running, still holding this handle,
/// and calls `showMainLayer()`, which shows the island's layer again before it
/// lets the handle go.
final class VisualizerMetalLayerHandle: @unchecked Sendable {
    let layer: CAMetalLayer
    /// The layer the main thread's frames are drawn in, beside the Metal
    /// layer. Hidden and shown by the visualizer's thread, and shown by the
    /// main thread when it takes the Metal layer away.
    let sinkLayer: CALayer?

    init(_ layer: CAMetalLayer, sinkLayer: CALayer? = nil) {
        self.layer = layer
        self.sinkLayer = sinkLayer
    }
}

/// Wakes the visualizer's run loop from another thread.
///
/// `@unchecked Sendable`: the run loop and the source are set once, on the
/// visualizer's thread, and never change. Other threads only call
/// `CFRunLoopSourceSignal` and `CFRunLoopWakeUp` on them, which Core Foundation
/// documents as safe from any thread; adding and removing the source happen on
/// the visualizer's thread alone.
final class VisualizerWorkerDoorbell: @unchecked Sendable {
    private let runLoop: CFRunLoop
    private let source: CFRunLoopSource

    /// Adds a source to the calling thread's run loop whose only work is to end
    /// the loop's wait.
    init?() {
        var context = CFRunLoopSourceContext(
            version: 0,
            info: nil,
            retain: nil,
            release: nil,
            copyDescription: nil,
            equal: nil,
            hash: nil,
            schedule: nil,
            cancel: nil,
            perform: { _ in }
        )
        guard let source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context),
              let runLoop = CFRunLoopGetCurrent()
        else { return nil }
        CFRunLoopAddSource(runLoop, source, .defaultMode)
        self.runLoop = runLoop
        self.source = source
    }

    /// Wakes the run loop. Safe from any thread.
    func ring() {
        CFRunLoopSourceSignal(source)
        CFRunLoopWakeUp(runLoop)
    }

    /// Takes the source off the run loop. The visualizer's thread only.
    func uninstall() {
        CFRunLoopRemoveSource(runLoop, source, .defaultMode)
        CFRunLoopSourceInvalidate(source)
    }
}

/// What the main thread and the visualizer's thread share.
///
/// Everything sits behind one lock and every critical section only copies
/// values: no drawing and no framework call is made while it is held. The main
/// thread writes the configuration and the run state; the visualizer's thread
/// writes the last frame it committed, the take when asked for it, and
/// anything it found it cannot do.
final class VisualizerPresenterChannel: Sendable {
    struct State: Sendable {
        var config = VisualizerPresenterConfig()
        /// Whether the visualizer's thread should draw frames.
        var running = false
        /// Changes when the thread must rebuild its clock and start a new
        /// timebase: a new surface, a new display, a resume.
        var epoch = 0
        var exiting = false
        var layer: VisualizerMetalLayerHandle?
        var doorbell: VisualizerWorkerDoorbell?
        /// The last frame the thread committed in this take.
        var publication: VisualizerPresenterPublication?
        var sequence = 0
        /// Set by the main thread when it takes the take back; the thread
        /// answers with ``handoff`` the next time it wakes.
        var handoffRequested = false
        var handoff: VisualizerHandoff?
        /// The newest epoch a frame of which the display reported on screen.
        var presentedEpoch = -1
        /// The newest epoch a drawable of which was committed, which is when
        /// the thread's layer was shown, and when.
        var committedEpoch = -1
        var committedAt: CFTimeInterval = 0
        /// The newest epoch whose frames took the card over: a frame of it was
        /// reported on screen and the main thread's layer was hidden.
        var takenOverEpoch = -1
        /// Why the thread cannot draw at all, when it cannot.
        var failure: String?
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    let statistics: VisualizerPresenterStatistics

    init(countsPresentedFrames: Bool = true) {
        statistics = VisualizerPresenterStatistics(countsPresentedFrames: countsPresentedFrames)
    }

    /// Wakes the visualizer's thread to read the state again.
    func ring() {
        let doorbell = state.withLock { $0.doorbell }
        doorbell?.ring()
    }

    /// Asks the visualizer's thread to finish. It never waits for it.
    func requestExit() {
        let doorbell = state.withLock { state -> VisualizerWorkerDoorbell? in
            state.exiting = true
            state.running = false
            return state.doorbell
        }
        doorbell?.ring()
    }

    /// Notes that a frame drawn in `epoch` reached the screen.
    ///
    /// - Returns: whether it is the first frame of `epoch` reported.
    @discardableResult
    func notePresented(epoch: Int) -> Bool {
        state.withLock { state in
            guard epoch > state.presentedEpoch else { return false }
            state.presentedEpoch = epoch
            return true
        }
    }
}

/// What a step of the visualizer's thread did, for the tests that drive it.
enum VisualizerStepOutcome: Equatable {
    /// Not running, or running on a clock that was replaced.
    case idle
    /// Past its presentation time before it began.
    case late
    /// The island would draw nothing on this frame.
    case nothingToDraw
    /// Drawn and handed to the display or the test.
    case drawn
    /// Not drawn: no free surface, an empty or mismatched drawable, no
    /// command buffer, or a take the main thread took back while it was drawn.
    case skipped
}

/// What the visualizer's thread is started with.
/// Measurement only: how the refresh clock waits.
struct VisualizerWait: Sendable, Equatable {
    enum Source: Sendable, Equatable { case runLoopTimer, strictSource, machWait }
    var source: Source = .runLoopTimer
    var activity = false
}

struct VisualizerWorkerOptions: Sendable {
    var clock: VisualizerPresenterClock
    var wait = VisualizerWait()
    /// The largest visualizer the thread is asked to draw, in points.
    var canvasSize: CGSize = VisualizerRasterGeometry.maximumSize
    var delivery: (@Sendable (VisualizerDeliveredFrame) -> Void)?
    /// On the timer and manual clocks, whether a delivered frame counts as on
    /// screen. Read once per frame.
    var reportsPresentation: @Sendable () -> Bool
    /// Called on the visualizer's thread once a frame has been handed off,
    /// committed to a drawable or handed to the test's delivery, and before it
    /// is published; `nil` in the app.
    var frameDelivered: (@Sendable () -> Void)?
    var makeDevice: @Sendable () -> (any MTLDevice)?
    /// When the refresh clock starts, on the media clock.
    var now: @Sendable () -> CFTimeInterval = { CACurrentMediaTime() }
    /// Overrides whether the refresh clock finds a drawable free; `nil` in the
    /// app.
    var drawableIsFree: (@Sendable () -> Bool)?
    /// Overrides when the refresh clock has its drawable, given when it woke;
    /// `nil` in the app, which reads the media clock.
    var drawableObtained: (@Sendable (CFTimeInterval) -> CFTimeInterval)?
    /// Told of each step of each frame, on the visualizer's thread and Metal's;
    /// `nil` in the app.
    var trace: (@Sendable (VisualizerFrameEvent) -> Void)?
}

private struct VisualizerStrictRing: @unchecked Sendable {
    let loop: CFRunLoop
    let source: CFRunLoopSource
    func ring() {
        CFRunLoopSourceSignal(source)
        CFRunLoopWakeUp(loop)
    }
}

/// The visualizer's own thread: its clock, its frames and its surfaces.
///
/// It is made on the thread it runs on and never leaves it. Each frame reads
/// the main thread's configuration once, advances ``VisualizerFrameProducer``,
/// draws with ``VisualizerRasterizer`` into a surface of ``VisualizerRasterPool``
/// and has Metal copy the bytes into a drawable. The app's clock is the
/// refresh clock, one frame at each wake-up. A frame that is late, or finds no
/// free surface or drawable, is dropped; nothing is queued and nothing catches
/// up. A frame is never dropped because the card changed
/// size: surfaces and drawables have the size of the largest visualizer, and
/// each frame is drawn at the size of its moment in their top-left corner.
///
/// A test makes one on its own thread with the manual clock and calls ``step``
/// with timestamps of its choosing.
final class VisualizerPresenterWorker: NSObject, CAMetalDisplayLinkDelegate {
    private let channel: VisualizerPresenterChannel
    private let reader: VisualizerAudioReader
    private let options: VisualizerWorkerOptions
    private let producer = VisualizerFrameProducer()
    private let rasterizer = VisualizerRasterizer()
    private let device: (any MTLDevice)?
    private let queue: (any MTLCommandQueue)?
    private let pool: VisualizerRasterPool
    private var link: CAMetalDisplayLink?
    private var timer: Timer?
    /// How long after a refresh the refresh clock asks to be woken: late
    /// enough that a slightly early timer does not fall before the refresh,
    /// early enough to leave the rest of the refresh to draw and commit in.
    private static let wakeAfterRefresh = 0.001
    /// How long the refresh clock waits to ask again when no drawable is free:
    /// the report of a frame shown at a refresh comes a few milliseconds after
    /// it, and until then its drawable counts as held.
    private static let askAgainAfter = 0.003
    /// How long a card that was seen has every frame dropped before the clock
    /// rests, and how long it then rests between two frames. A rest costs a
    /// held picture when the card comes back, so it starts only once the card
    /// has been away for a while; each time it is hidden costs that much
    /// drawing at the full rate first. The voice's history needs more than
    /// four frames a second (``VoiceMeter``).
    private static let unseenAfter = 5.0
    private static let unseenInterval = 0.1
    /// The refresh the clock is asking a second time for.
    private var askedAgain: Int?
    private var grid: VisualizerRefreshGrid?
    private var refreshTimer: CFRunLoopTimer?
    var machWake: CFTimeInterval?
    private var strictTimer: (any DispatchSourceTimer)?
    private var strictSignal: CFRunLoopSource?
    private var waitActivity: (any NSObjectProtocol)?
    private var reports = VisualizerPresentationReports()
    /// The moments the refresh clock draws for. Kept when the clock stops, so
    /// the next one does not draw an earlier moment.
    private var moments: VisualizerDrawnMoments?
    /// The last refresh the refresh clock drew or gave up on.
    private var lastRefresh: Int?
    /// When the frame of that refresh was committed, or given up, from which
    /// its index is found again when the grid's phase is set.
    private var lastFrameAt: CFTimeInterval = 0
    /// When the drawable that is asked for a second time was first asked for.
    private var askedAt: CFTimeInterval = 0
    /// Whether the next frame reported shown sets the grid's phase: none was
    /// since the clock started or last came out of a rest.
    private var phaseUnknown = true
    /// When the refresh clock asked to be woken.
    private var nextWake: CFTimeInterval?
    /// How long the refresh clock is resting, when the card is not seen.
    private var resting: CFTimeInterval?
    /// The number of the last frame of a clock, which its report names.
    private var frameNumber = 0
    /// The number of the frame being drawn, on the refresh clock.
    private var commitFrame: Int?
    /// When the frame being drawn is expected on screen, on the refresh clock.
    private var expectedShowing: CFTimeInterval?
    /// For a measurement: when the frame being drawn was due, when the thread
    /// woke for it and when it had its drawable.
    private var traced: (due: CFTimeInterval, woke: CFTimeInterval, obtained: CFTimeInterval)?
    private var previousCallback: CFTimeInterval?
    private var clockName = "link"
    /// The time the link leaves between two callbacks, at its preferred rate.
    private var linkInterval: CFTimeInterval = 1.0 / 60
    /// When the frame being drawn has to be committed, when its clock says.
    private var commitDeadline: CFTimeInterval?
    private var layerHandle: VisualizerMetalLayerHandle?
    private var appliedEpoch = -1
    /// The epoch whose frames the Metal layer is showing, or `nil` while the
    /// Metal layer is hidden.
    private var shownEpoch: Int?
    /// The epoch whose frames took the card over, which is when the main
    /// thread's layer was hidden, or `nil` while that layer is shown.
    private var takenOverEpoch: Int?

    init(channel: VisualizerPresenterChannel, reader: VisualizerAudioReader, options: VisualizerWorkerOptions) {
        self.channel = channel
        self.reader = reader
        self.options = options
        let device = options.makeDevice()
        self.device = device
        self.queue = device?.makeCommandQueue()
        self.pool = VisualizerRasterPool(device: device)
        super.init()
        if options.clock == .displayLink || options.clock == .refresh, device == nil || queue == nil {
            channel.state.withLock { $0.failure = "no_metal_device" }
        }
    }

    /// The thread's body: waits on its run loop and follows the shared state
    /// until the main thread asks it to finish.
    static func run(
        channel: VisualizerPresenterChannel,
        reader: VisualizerAudioReader,
        options: VisualizerWorkerOptions
    ) {
        defer { VisualizerPresenter.workerDidFinish() }
        autoreleasepool {
            guard let doorbell = VisualizerWorkerDoorbell() else {
                channel.state.withLock { $0.failure = "start_failed" }
                return
            }
            let worker = VisualizerPresenterWorker(channel: channel, reader: reader, options: options)
            channel.state.withLock { $0.doorbell = doorbell }
            while worker.reconcile() {
                autoreleasepool {
                    if let wake = worker.machWake {
                        _ = RunLoop.current.run(mode: .default, before: Date())
                        guard worker.reconcile(), worker.machWake != nil else { return }
                        var base = mach_timebase_info_data_t()
                        mach_timebase_info(&base)
                        mach_wait_until(UInt64(wake * 1e9 * Double(base.denom) / Double(base.numer)))
                        worker.fire()
                    } else {
                        _ = RunLoop.current.run(mode: .default, before: .distantFuture)
                    }
                }
            }
            worker.stopClock()
            channel.state.withLock { $0.doorbell = nil }
            doorbell.uninstall()
        }
    }

    /// The surfaces the thread draws into, for the tests that count them.
    var debugPool: VisualizerRasterPool { pool }
    /// The take as it is now, including anything not yet on screen.
    var debugLiveHandoff: VisualizerHandoff { producer.liveHandoff }

    /// Brings the clock and the layer in line with what the main thread asked
    /// for, and answers a request for the take.
    ///
    /// - Returns: `false` once the thread should finish.
    @discardableResult
    func reconcile() -> Bool {
        let wanted = channel.state.withLock { state in
            (
                exiting: state.exiting,
                running: state.running,
                epoch: state.epoch,
                layer: state.layer,
                framesPerSecond: state.config.maximumFramesPerSecond,
                scale: state.config.backingScale,
                handoffRequested: state.handoffRequested
            )
        }
        if wanted.handoffRequested {
            let handoff = producer.handoff
            channel.state.withLock { state in
                guard state.handoffRequested else { return }
                state.handoffRequested = false
                state.handoff = handoff
            }
        }
        if wanted.exiting {
            stopClock()
            showMainLayer()
            adopt(nil)
            return false
        }
        guard wanted.running else {
            stopClock()
            // A pause shows the main thread's layer again, and a layer the
            // main thread took away is let go now, not when the next take
            // brings another.
            showMainLayer()
            if wanted.layer == nil { adopt(nil) }
            return true
        }
        if wanted.epoch != appliedEpoch {
            appliedEpoch = wanted.epoch
            producer.resetTimebase()
            channel.statistics.resetCadence()
            stopClock()
            // A drawable of the old clock is never shown over the main
            // thread's frames: the Metal layer is hidden until this clock
            // commits its first one.
            showMainLayer()
            adopt(wanted.layer)
            // Sized before the clock starts, so its first drawable is the
            // size a frame is drawn at and is not dropped.
            fitDrawable(scale: wanted.scale)
            startClock(framesPerSecond: wanted.framesPerSecond)
        }
        // Woken by the display's report of a frame on screen.
        handOverIfPresented()
        wakeIfSeenAgain()
        return true
    }

    /// Shows the Metal layer at the first committed drawable of an epoch.
    ///
    /// The main thread's layer stays shown beside it, and the main thread
    /// keeps drawing the take in it, until the display reports one of this
    /// epoch's frames on screen (``handOverIfPresented()``). A layer that is
    /// hidden has none of its drawables presented, so the Metal layer cannot
    /// wait for that report; and a commit says nothing about the screen: a
    /// card whose content is at opacity 0, as it is through the first 0.30 s
    /// of the notch emergence, has every drawable dropped. Until its first
    /// drawable lands the Metal layer holds no contents and the main thread's
    /// layer shows through it.
    ///
    /// The switch this records is the thread's layer shown at the epoch's
    /// first commit, once per show, as it always has; the main thread's layer
    /// is hidden later, at the report (``handOverIfPresented()``), which the
    /// pause can win, so it is not a switch every show makes.
    private func showThreadLayer(epoch: Int, take: Int) {
        guard shownEpoch != epoch else { return }
        shownEpoch = epoch
        let started = CACurrentMediaTime()
        if let handle = layerHandle {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            handle.layer.isHidden = false
            CATransaction.commit()
        }
        let now = CACurrentMediaTime()
        channel.statistics.recordHandover(milliseconds: (now - started) * 1000)
        channel.statistics.recordCommit(now: now, take: take)
        channel.state.withLock { state in
            if epoch > state.committedEpoch {
                state.committedEpoch = epoch
                state.committedAt = now
            }
        }
    }

    /// Hides the main thread's layer once the display has reported a frame
    /// of the epoch the Metal layer is showing on screen: from then on the
    /// thread's frames are the card's, and the main thread stops drawing.
    ///
    /// The take is marked taken over before the layer is hidden, so a main
    /// thread that finds the island's layer hidden also finds the take the
    /// thread's, and never stops drawing in between. The thread only says it
    /// is showing once the frame that took the take over is published, so a
    /// card that sees the thread showing always has that frame to take back.
    private func handOverIfPresented() {
        guard let epoch = shownEpoch, takenOverEpoch != epoch else { return }
        let ready = channel.state.withLock { state -> Bool in
            guard state.running, state.epoch == epoch, state.presentedEpoch >= epoch else { return false }
            state.takenOverEpoch = max(state.takenOverEpoch, epoch)
            return true
        }
        guard ready else { return }
        takenOverEpoch = epoch
        if let handle = layerHandle {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            handle.layer.isHidden = false
            handle.sinkLayer?.isHidden = true
            CATransaction.commit()
        }
    }

    /// Shows the main thread's layer and hides the Metal layer, in one
    /// transaction, when the thread stops showing frames.
    private func showMainLayer() {
        guard shownEpoch != nil else { return }
        shownEpoch = nil
        takenOverEpoch = nil
        guard let handle = layerHandle else { return }
        let started = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        handle.layer.isHidden = true
        handle.sinkLayer?.isHidden = false
        CATransaction.commit()
        channel.statistics.recordHandover(milliseconds: (CACurrentMediaTime() - started) * 1000)
    }

    /// Sets the drawable size for a scale.
    ///
    /// This thread is the only writer of the drawable size. It is asserted on
    /// every frame, so nothing the main thread does to the layer's frame or
    /// scale can leave a drawable of another size in the queue.
    private func fitDrawable(scale: CGFloat) {
        let canvas = VisualizerRasterGeometry.canvas(size: options.canvasSize, scale: scale)
        guard let layer = layerHandle?.layer, !canvas.isEmpty else { return }
        let size = CGSize(width: canvas.width, height: canvas.height)
        guard layer.drawableSize != size else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.drawableSize = size
        CATransaction.commit()
    }

    /// The clock the thread is drawing on, as the frame line names it.
    var debugClockName: String { clockName }
    /// What the display reports to the refresh clock.
    var debugReports: VisualizerPresentationReports { reports }
    var debugNextWake: CFTimeInterval? { nextWake }

    func stopClock() {
        if let refreshTimer { CFRunLoopTimerInvalidate(refreshTimer) }
        refreshTimer = nil
        machWake = nil
        strictTimer?.cancel()
        strictTimer = nil
        if let strictSignal { CFRunLoopSourceInvalidate(strictSignal) }
        strictSignal = nil
        if let waitActivity { ProcessInfo.processInfo.endActivity(waitActivity) }
        waitActivity = nil
        grid = nil
        previousCallback = nil
        link?.invalidate()
        link = nil
        timer?.invalidate()
        timer = nil
    }

    private func adopt(_ handle: VisualizerMetalLayerHandle?) {
        guard handle !== layerHandle else { return }
        layerHandle = handle
        guard let layer = handle?.layer, let device else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.device = device
        CATransaction.commit()
    }

    private func startClock(framesPerSecond: Int) {
        switch options.clock {
        case .refresh, .refreshByHand:
            startRefreshClock()
        case .displayLink:
            startDisplayLink(framesPerSecond: framesPerSecond)
        case .timer(let interval):
            let timer = Timer(
                timeInterval: interval,
                target: self,
                selector: #selector(timerFired(_:)),
                userInfo: nil,
                repeats: true
            )
            timer.tolerance = 0
            RunLoop.current.add(timer, forMode: .default)
            self.timer = timer
        case .manual:
            break
        }
    }

    private func startDisplayLink(framesPerSecond: Int) {
        guard device != nil, queue != nil else { return }
        guard let layer = layerHandle?.layer else {
            channel.state.withLock { $0.failure = "link_failed" }
            return
        }
        clockName = "link"
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.delegate = self
        let rate = Float(max(60, framesPerSecond))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: rate, preferred: rate)
        linkInterval = 1 / CFTimeInterval(rate)
        channel.statistics.resetCadence()
        link.add(to: .current, forMode: .default)
        self.link = link
    }

    private func startRefreshClock() {
        if options.clock == .refresh {
            guard device != nil, queue != nil else { return }
            guard layerHandle != nil else {
                channel.state.withLock { $0.failure = "link_failed" }
                return
            }
        }
        clockName = "refresh"
        let interval = channel.state.withLock { $0.config.refreshInterval }
        grid = VisualizerRefreshGrid(origin: options.now(), period: interval > 0 ? interval : 1.0 / 60)
        askedAgain = nil
        // New ones: a report for a drawable of the clock before this one says
        // nothing about this one.
        let period = grid?.period ?? 1.0 / 60
        reports = VisualizerPresentationReports(unseenAfter: max(1, Int((Self.unseenAfter / period).rounded())))
        moments = VisualizerDrawnMoments(period: period, phase: grid?.origin ?? 0, after: moments?.last)
        frameNumber = 0
        lastRefresh = nil
        nextWake = nil
        resting = nil
        phaseUnknown = true
        channel.statistics.resetCadence()
        guard options.clock == .refresh else { return }
        if options.wait.activity {
            waitActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Draw the visualizer"
            )
        }
        switch options.wait.source {
        case .runLoopTimer:
            // Repeats only so that it outlives its first shot; each shot sets
            // the next.
            let timer = CFRunLoopTimerCreateWithHandler(
                kCFAllocatorDefault, CFAbsoluteTimeGetCurrent(), 1e9, 0, 0
            ) { [weak self] _ in self?.fire() }
            CFRunLoopTimerSetTolerance(timer, 0)
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
            refreshTimer = timer
        case .strictSource:
            var context = CFRunLoopSourceContext()
            context.info = Unmanaged.passUnretained(self).toOpaque()
            context.perform = { info in
                guard let info else { return }
                Unmanaged<VisualizerPresenterWorker>.fromOpaque(info).takeUnretainedValue().fire()
            }
            let signal = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)!
            let loop = CFRunLoopGetCurrent()!
            CFRunLoopAddSource(loop, signal, .defaultMode)
            strictSignal = signal
            let ring = VisualizerStrictRing(loop: loop, source: signal)
            let timer = DispatchSource.makeTimerSource(
                flags: .strict, queue: DispatchQueue(label: "dot.visualizer.wait", qos: .userInteractive)
            )
            timer.setEventHandler { ring.ring() }
            timer.schedule(deadline: .now(), leeway: .nanoseconds(0))
            timer.resume()
            strictTimer = timer
        case .machWait:
            machWake = CACurrentMediaTime()
        }
    }

    func fire() {
        autoreleasepool {
            if let next = refreshFired(at: CACurrentMediaTime()) { arm(at: next) }
        }
        options.trace?(.returned(at: CACurrentMediaTime()))
    }

    private func arm(at next: CFTimeInterval) {
        let delay = max(0, next - CACurrentMediaTime())
        if let refreshTimer {
            CFRunLoopTimerSetNextFireDate(refreshTimer, CFAbsoluteTimeGetCurrent() + delay)
        }
        strictTimer?.schedule(deadline: .now() + delay, leeway: .nanoseconds(0))
        if machWake != nil { machWake = next }
    }

    /// One wake-up of the refresh clock: draws at most one frame. A wake-up
    /// that comes late draws for the refresh it came in, and those it ran over
    /// are left out.
    ///
    /// The clock goes on however long no frame is reported shown, because a
    /// card that is not seen, as on another desktop, is seen again later. It
    /// goes on at ``unseenInterval`` once a card that was seen has had its
    /// frames dropped for ``unseenAfter``. A take that never reaches the
    /// screen is handed back by the presenter.
    ///
    /// - Parameter now: when the wake-up began, on the media clock.
    /// - Returns: when to wake next, or `nil` when the clock is stopped.
    @discardableResult
    func refreshFired(at now: CFTimeInterval) -> CFTimeInterval? {
        let snapshot = channel.state.withLock { state in
            (running: state.running, epoch: state.epoch, config: state.config)
        }
        guard snapshot.running, snapshot.epoch == appliedEpoch, var grid else { return nil }
        var aligned = false
        reports.drain { shown in
            if phaseUnknown {
                grid.align(presentedAt: shown.time)
                phaseUnknown = false
                aligned = true
            } else {
                grid.correct(presentedAt: shown.time)
            }
            moments?.shown(frame: shown.frame, at: shown.time)
        }
        self.grid = grid
        if aligned {
            // The refreshes have other indices now, and other times.
            if lastRefresh != nil {
                let last = grid.index(at: lastFrameAt)
                lastRefresh = last
                nextWake = grid.moment(last + 1) + Self.wakeAfterRefresh
            }
            if askedAgain != nil { askedAgain = grid.index(at: askedAt) }
        }
        let current = grid.index(at: now)
        // A second ask that woke after its refresh had passed: that refresh
        // got no drawable.
        if let asked = askedAgain, asked < current, asked > lastRefresh ?? .min {
            leaveWithoutDrawable(asked, on: grid, woke: askedAt)
        }
        if let last = lastRefresh, current <= last {
            return nextWake
        }
        // The second ask for a drawable is part of the wake-up before it.
        if askedAgain != current {
            options.trace?(.beat(at: now, due: nextWake ?? now))
            channel.statistics.recordCallback(
                at: now, interval: resting ?? grid.period, clock: clockName, due: nextWake
            )
            // The refreshes of a rest were left out on purpose.
            if let last = lastRefresh, resting == nil {
                for _ in (last + 1)..<max(current, last + 1) { channel.statistics.recordSkipped() }
            }
        }
        let next = grid.moment(current + 1) + Self.wakeAfterRefresh
        guard let drawn = drawFrame(in: current, on: grid, woke: now, config: snapshot.config) else {
            let again = now + Self.askAgainAfter
            if askedAgain != current, again < next {
                askedAgain = current
                askedAt = now
                nextWake = again
                return again
            }
            leaveWithoutDrawable(current, on: grid, woke: now)
            nextWake = next
            return next
        }
        lastRefresh = drawn
        let refreshes = reports.isUnseen ? max(1, Int((Self.unseenInterval / grid.period).rounded())) : 1
        resting = refreshes > 1 ? Double(refreshes) * grid.period : nil
        // The display's phase may be another when the card is seen again.
        if resting != nil { phaseUnknown = true }
        let wake = grid.moment(drawn + refreshes) + Self.wakeAfterRefresh
        nextWake = wake
        return wake
    }

    /// Counts a refresh that got no drawable and leaves it.
    private func leaveWithoutDrawable(_ refresh: Int, on grid: VisualizerRefreshGrid, woke: CFTimeInterval) {
        channel.statistics.recordNoDrawable()
        options.trace?(.noDrawable(due: grid.moment(refresh) + Self.wakeAfterRefresh, woke: woke))
        lastRefresh = refresh
        lastFrameAt = woke
        resting = nil
    }

    /// Wakes a resting clock at the next refresh once a frame of it was shown.
    private func wakeIfSeenAgain() {
        guard resting != nil, !reports.isUnseen, let grid, let nextWake else { return }
        let now = options.now()
        let soon = grid.moment(grid.index(at: now) + 1) + Self.wakeAfterRefresh
        guard soon < nextWake else { return }
        self.nextWake = soon
        arm(at: soon)
    }

    /// Draws the frame of one wake-up.
    ///
    /// - Returns: the refresh it was drawn in, or `nil` when no drawable was
    ///   free and nothing was drawn.
    private func drawFrame(
        in woken: Int,
        on grid: VisualizerRefreshGrid,
        woke: CFTimeInterval,
        config: VisualizerPresenterConfig
    ) -> Int? {
        let due = grid.moment(woken) + Self.wakeAfterRefresh
        // The layer is asked only when the count says a drawable is free, so
        // it usually answers at once. It can still hold the thread, for up to
        // its timeout of a second, so the clock is read again afterwards.
        var drawable: (any CAMetalDrawable)?
        var free = options.drawableIsFree?() ?? !reports.allUnreported(at: woke)
        if free, options.clock == .refresh {
            fitDrawable(scale: config.backingScale)
            drawable = layerHandle?.layer.nextDrawable()
            free = drawable != nil
        }
        let obtained = options.drawableObtained?(woke) ?? CACurrentMediaTime()
        if obtained - woke > grid.period { channel.statistics.recordLongWait() }
        guard free else { return nil }
        // After a wait the frame is for the refresh it is now.
        let refresh = max(woken, grid.index(at: obtained))
        for _ in woken..<refresh { channel.statistics.recordSkipped() }
        // The frame has to be committed before the next refresh.
        let deadline = grid.moment(refresh + 1)
        frameNumber += 1
        guard let timestamp = moments?.moment(frame: frameNumber, at: obtained) else { return nil }
        commitFrame = frameNumber
        commitDeadline = deadline
        expectedShowing = moments?.expectedShowing
        if options.trace != nil { traced = (due, woke, CACurrentMediaTime()) }
        defer {
            commitFrame = nil
            commitDeadline = nil
            expectedShowing = nil
            traced = nil
        }
        let outcome = step(timestamp: timestamp, deadline: nil, drawable: drawable)
        // The time of the commit, which a late one has in the next refresh.
        lastFrameAt = options.drawableObtained == nil ? CACurrentMediaTime() : obtained
        if drawable != nil, outcome == .drawn, CACurrentMediaTime() > deadline {
            channel.statistics.recordLateCommit()
        }
        return refresh
    }

    @objc private func timerFired(_ timer: Timer) {
        step(timestamp: CACurrentMediaTime(), deadline: nil, drawable: nil)
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        autoreleasepool {
            linkFired(
                at: CACurrentMediaTime(),
                commitDeadline: update.targetTimestamp,
                presentation: update.targetPresentationTimestamp,
                drawable: update.drawable
            )
        }
        options.trace?(.returned(at: CACurrentMediaTime()))
    }

    /// One callback of the display link: draws the frame and counts what of it
    /// was late.
    ///
    /// - Parameters:
    ///   - now: when the callback began, on the media clock.
    ///   - commitDeadline: when the link wants the frame committed.
    ///   - presentation: the moment the frame is for.
    ///   - drawable: the drawable to present in, or `nil` as in ``step``.
    func linkFired(
        at now: CFTimeInterval,
        commitDeadline: CFTimeInterval,
        presentation: CFTimeInterval,
        drawable: (any CAMetalDrawable)?
    ) {
        options.trace?(.beat(at: now, due: previousCallback.map { $0 + linkInterval } ?? now))
        channel.statistics.recordCallback(at: now, interval: linkInterval, clock: clockName)
        frameNumber += 1
        self.commitDeadline = commitDeadline
        if options.trace != nil { traced = (previousCallback.map { $0 + linkInterval } ?? now, now, now) }
        previousCallback = now
        defer {
            self.commitDeadline = nil
            traced = nil
        }
        let outcome = step(timestamp: presentation, deadline: presentation, drawable: drawable)
        if outcome == .drawn, CACurrentMediaTime() > commitDeadline {
            channel.statistics.recordLateCommit()
        }
    }

    /// Draws one frame.
    ///
    /// - Parameters:
    ///   - timestamp: the moment the frame is for, on the media clock.
    ///   - deadline: the moment after which the frame is dropped, or `nil`.
    ///   - drawable: the drawable to present in, or `nil` to hand the frame to
    ///     the test's delivery instead.
    /// - Returns: what the step did.
    @discardableResult
    func step(
        timestamp: CFTimeInterval,
        deadline: CFTimeInterval?,
        drawable: (any CAMetalDrawable)?
    ) -> VisualizerStepOutcome {
        let snapshot = channel.state.withLock { state in
            (running: state.running, epoch: state.epoch, config: state.config)
        }
        guard snapshot.running, snapshot.epoch == appliedEpoch else { return .idle }
        if let deadline, CACurrentMediaTime() > deadline {
            channel.statistics.recordSkipped()
            return .late
        }
        let config = snapshot.config
        let take = config.take
        let geometry = VisualizerRasterGeometry(size: config.boundsSize, scale: config.backingScale)
        let canvas = VisualizerRasterGeometry.canvas(size: options.canvasSize, scale: config.backingScale)
        fitDrawable(scale: config.backingScale)

        guard let frame = producer.step(
            now: timestamp,
            config: config,
            read: reader.read,
            readBins: reader.waveBins
        ) else {
            return .nothingToDraw
        }
        guard !geometry.isEmpty, !canvas.isEmpty else { return skip() }
        if let drawable {
            let texture = drawable.texture
            guard texture.width == canvas.width,
                  texture.height == canvas.height,
                  texture.pixelFormat == .bgra8Unorm
            else { return skip() }
        }
        guard let acquired = pool.acquire(canvas) else { return skip() }
        let (index, surface) = acquired
        let started = CACurrentMediaTime()
        rasterizer.render(frame, into: surface.context, geometry: geometry, canvas: canvas)
        channel.statistics.recordRaster(milliseconds: (CACurrentMediaTime() - started) * 1000)
        options.trace?(.rastered(at: CACurrentMediaTime()))

        // A take the main thread has taken back, or a pause, is never shown.
        let epoch = appliedEpoch
        let generation = config.generation
        guard isCurrent(epoch: epoch, generation: generation) else {
            pool.claims.release(index)
            return skip()
        }
        if let drawable {
            guard present(
                surface, index: index, in: drawable, canvas: canvas, target: timestamp, epoch: epoch, take: take
            ) else {
                return skip()
            }
        } else {
            deliver(
                frame,
                surface: surface,
                index: index,
                geometry: geometry,
                timestamp: timestamp,
                generation: generation,
                epoch: epoch,
                take: take
            )
        }
        options.frameDelivered?()
        // Published once it is on its way to the screen, so the frame the main
        // thread takes back is a frame that was committed.
        let values = producer.values
        let meter = producer.meterScalars
        let wave = producer.waveState
        let published = channel.state.withLock { state -> Bool in
            guard state.running, state.epoch == epoch, state.config.generation == generation else { return false }
            state.sequence += 1
            state.publication = VisualizerPresenterPublication(
                sequence: state.sequence,
                generation: generation,
                epoch: epoch,
                frame: frame,
                values: values,
                meter: meter,
                wave: wave
            )
            return true
        }
        // The take handed back is the take as of the frame published last.
        // The take is the thread's only once that frame is published, so a
        // card that sees the thread showing always has its frame to take back
        // and a thread asked to stop before then never showed the take.
        if published {
            producer.commit(frame)
            handOverIfPresented()
        }
        return .drawn
    }

    private func isCurrent(epoch: Int, generation: Int) -> Bool {
        channel.state.withLock { state in
            state.running && state.epoch == epoch && state.config.generation == generation
        }
    }

    private func skip() -> VisualizerStepOutcome {
        channel.statistics.recordSkipped()
        return .skipped
    }

    private func present(
        _ surface: VisualizerRasterPool.Surface,
        index: Int,
        in drawable: any CAMetalDrawable,
        canvas: VisualizerRasterGeometry,
        target: CFTimeInterval,
        epoch: Int,
        take: Int
    ) -> Bool {
        guard let queue,
              let buffer = surface.buffer,
              let commandBuffer = queue.makeCommandBuffer(),
              let blit = commandBuffer.makeBlitCommandEncoder()
        else {
            pool.claims.release(index)
            return false
        }
        // A copy of bytes, not a draw: no sampling, no blending and no colour
        // conversion, so the drawable holds exactly what the layer would.
        blit.copy(
            from: buffer,
            sourceOffset: 0,
            sourceBytesPerRow: canvas.bytesPerRow,
            sourceBytesPerImage: canvas.bytesPerRow * canvas.height,
            sourceSize: MTLSize(width: canvas.width, height: canvas.height, depth: 1),
            to: drawable.texture,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()
        let claims = pool.claims
        let channel = self.channel
        let trace = options.trace
        let id = frameNumber
        commandBuffer.addCompletedHandler { buffer in
            claims.release(index)
            channel.statistics.recordFrameGPU(frame: id, epoch: epoch, end: buffer.gpuEndTime, take: take)
            trace?(.completed(
                id: id, kernelEnd: buffer.kernelEndTime,
                gpuStart: buffer.gpuStartTime, gpuEnd: buffer.gpuEndTime
            ))
        }
        let committedInTime = commitDeadline.map { CACurrentMediaTime() <= $0 } ?? false
        let reports = self.reports
        let refreshFrame = commitFrame
        if let refreshFrame { reports.commit(frame: refreshFrame, at: CACurrentMediaTime()) }
        let expected = expectedShowing ?? target
        let period = grid?.period ?? linkInterval
        let halfRefresh = period / 2
        drawable.addPresentedHandler { presented in
            // 0 for a drawable that was dropped and never reached the screen.
            let time = presented.presentedTime
            let seenAgain = refreshFrame.map { reports.report(frame: $0, presentedTime: time) } ?? false
            trace?(.presented(id: id, time: time))
            channel.statistics.recordFrameReport(frame: id, epoch: epoch, presentedTime: time, take: take)
            guard time > 0 else { return }
            channel.statistics.recordPresented(
                at: time, target: expected, committedInTime: committedInTime,
                halfRefresh: halfRefresh, take: take
            )
            // The first frame of an epoch on screen wakes the thread to hide
            // the main thread's layer, and one of a card not seen for a while
            // wakes it to draw at the full rate.
            let first = channel.notePresented(epoch: epoch)
            if first || seenAgain { channel.ring() }
        }
        commandBuffer.present(drawable)
        channel.statistics.recordFrameCommit(
            frame: id, epoch: epoch, at: CACurrentMediaTime(), deadline: commitDeadline,
            period: period, take: take
        )
        commandBuffer.commit()
        if let trace, let traced {
            trace(.committed(
                id: id, due: traced.due, woke: traced.woke, obtained: traced.obtained,
                deadline: commitDeadline ?? 0, committed: CACurrentMediaTime(), target: target
            ))
        }
        showThreadLayer(epoch: epoch, take: take)
        return true
    }

    private func deliver(
        _ frame: VisualizerFrame,
        surface: VisualizerRasterPool.Surface,
        index: Int,
        geometry: VisualizerRasterGeometry,
        timestamp: CFTimeInterval,
        generation: Int,
        epoch: Int,
        take: Int
    ) {
        if let delivery = options.delivery {
            delivery(VisualizerDeliveredFrame(
                timestamp: timestamp,
                generation: generation,
                epoch: epoch,
                frame: frame,
                geometry: geometry,
                pixels: Self.pixels(of: surface.context, geometry: geometry)
            ))
        }
        pool.claims.release(index)
        showThreadLayer(epoch: epoch, take: take)
        if options.reportsPresentation() {
            channel.statistics.recordPresented(at: timestamp, take: take)
            channel.notePresented(epoch: epoch)
        }
    }

    /// The top-left `geometry` corner of a canvas, row by row.
    private static func pixels(of context: CGContext, geometry: VisualizerRasterGeometry) -> [UInt8] {
        guard let data = context.data else { return [] }
        let width = min(geometry.width, context.width)
        let height = min(geometry.height, context.height)
        let rowBytes = width * 4
        var pixels = [UInt8](repeating: 0, count: rowBytes * height)
        let source = data.assumingMemoryBound(to: UInt8.self)
        pixels.withUnsafeMutableBufferPointer { destination in
            guard let base = destination.baseAddress else { return }
            for row in 0..<height {
                memcpy(base + row * rowBytes, source + row * context.bytesPerRow, rowBytes)
            }
        }
        return pixels
    }
}

/// Draws a live visualizer, the island's or the Settings tile's, on a thread of
/// its own.
///
/// A main thread busy for tens of milliseconds at a card transition would
/// freeze a visualizer drawn on it. The presenter moves the whole frame off it:
/// the meter and the spectrum are advanced, the frame is drawn and it is
/// presented on ``VisualizerPresenterWorker``'s thread, at the display's own
/// rate, into a `CAMetalLayer` placed over the live view.
///
/// The main thread only says what to draw (``VisualizerPresenterConfig``, one
/// value under one lock), where to draw it, and when to stop. It never waits
/// for the visualizer's thread: every call here returns after copying a few
/// values. When the thread cannot show frames, ``onFallback`` hands the take
/// back to the main thread's own path.
@MainActor
final class VisualizerPresenter {
    struct Environment {
        var clock: VisualizerPresenterClock = .refresh
        /// The largest visualizer the presenter draws, in points. Its height is
        /// the height of every view it draws on, because a frame is pinned to
        /// the view's left edge and centred between its top and its bottom.
        var canvasSize: CGSize = VisualizerRasterGeometry.maximumSize
        /// Whether its frames are the ones the main thread's watchdogs count
        /// across a gap, which are the island's.
        var countsPresentedFrames = true
        /// Whether a view is on a display that can show the presenter's frames.
        var isOnScreen: @MainActor (NSView) -> Bool = { $0.window?.screen != nil }
        /// The pixels per point of the window a view is in.
        var backingScale: @MainActor (NSView) -> CGFloat? = { $0.window?.backingScaleFactor }
        /// The time between two refreshes of the display a view is on.
        var refreshInterval: @MainActor (NSView) -> CFTimeInterval = { view in
            view.window?.screen?.minimumRefreshInterval ?? 1.0 / 60
        }
        /// The fastest refresh of the display a view is on.
        var maximumFramesPerSecond: @MainActor (NSView) -> Int = { view in
            view.window?.screen?.maximumFramesPerSecond ?? 120
        }
        /// How long a start may go without committing a drawable before the
        /// take is handed back to the main thread.
        var fallbackDelay: TimeInterval = 0.35
        /// How long after its first commit a start may go without a frame
        /// reported on screen before the take is handed back.
        ///
        /// The card's content is at opacity 0 for the first 0.30 s of the
        /// notch emergence and reaches 0.93 at 0.45 s (`HUDEmergence`, spring
        /// 0.65 s), and the compositor reports no drawable presented while it
        /// cannot be seen; a windowed frame then reaches the screen several
        /// refreshes after its callback. The main thread draws the take until
        /// the report comes, so waiting longer costs no frame.
        var presentationDelay: TimeInterval = 1.0
        /// Where frames go on the timer clock.
        var delivery: (@Sendable (VisualizerDeliveredFrame) -> Void)?
        /// Whether the timer clock counts a delivered frame as presented.
        var reportsPresentation: @Sendable () -> Bool = { false }
        /// Called on the visualizer's thread once a frame has been handed off,
        /// committed to a drawable or handed to the test's delivery, and before
        /// it is published. A test uses it to step in between the two; the app
        /// leaves it `nil`.
        var frameDelivered: (@Sendable () -> Void)?
        var makeDevice: @Sendable () -> (any MTLDevice)? = { MTLCreateSystemDefaultDevice() }
        /// See ``VisualizerWorkerOptions/trace``.
        var trace: (@Sendable (VisualizerFrameEvent) -> Void)?
        var wait = VisualizerWait()
    }

    nonisolated private static let workers = OSAllocatedUnfairLock(initialState: 0)

    /// How many visualizer threads are alive in the process.
    nonisolated static var liveWorkerCount: Int {
        workers.withLock { $0 }
    }

    nonisolated static func workerDidFinish() {
        workers.withLock { $0 -= 1 }
    }

    let channel: VisualizerPresenterChannel
    let environment: Environment
    private let reader: VisualizerAudioReader
    private var thread: Thread?
    private var config = VisualizerPresenterConfig()
    private var running = false
    private var epoch = 0
    private var metalLayer: CAMetalLayer?
    /// A layer made ahead of the take that needs it, so a take's first frame
    /// does not pay for making one.
    private var spareLayer: CAMetalLayer?
    private var isArmingSpare = false
    private var layerHandle: VisualizerMetalLayerHandle?
    private weak var hostLayer: CALayer?
    /// The window of the view shown on, whose occlusion the take notes.
    private weak var watchedWindow: NSWindow?
    private var occlusionObserver: (any NSObjectProtocol)?
    private var fallbackTimer: Timer?
    private var isShutDown = false

    /// Called on the main thread with a reason when a start committed no
    /// drawable within ``Environment/fallbackDelay`` (`no_commit`), or put no
    /// frame on screen within ``Environment/presentationDelay`` of its first
    /// commit (`no_presentation`), or with the failure the thread found
    /// (`no_metal_device`, `start_failed`, `link_failed`).
    var onFallback: ((String) -> Void)?

    init(reader: VisualizerAudioReader, environment: Environment = Environment()) {
        self.reader = reader
        self.environment = environment
        channel = VisualizerPresenterChannel(countsPresentedFrames: environment.countsPresentedFrames)
    }

    deinit {
        channel.requestExit()
    }

    /// Whether the visualizer's thread is drawing.
    var isRunning: Bool { running }
    /// The configuration as the main thread last published it.
    var currentConfig: VisualizerPresenterConfig { config }
    var statistics: VisualizerPresenterStatistics { channel.statistics }
    /// The layer the frames are presented in, while there is one.
    var debugMetalLayer: CAMetalLayer? { metalLayer }
    /// Whether a layer is ready for the next take.
    var debugHasSpareLayer: Bool { spareLayer != nil }

    /// Whether a view is somewhere the presenter's frames can be seen.
    func canShow(on view: NSView) -> Bool {
        environment.isOnScreen(view)
    }

    /// Starts the visualizer's thread, idle, so the first take does not wait
    /// for the thread or its Metal device.
    func warmUp() {
        guard thread == nil, !isShutDown else { return }
        if metalLayer == nil, spareLayer == nil {
            spareLayer = Self.makeLayer()
        }
        Self.workers.withLock { $0 += 1 }
        let channel = channel
        let reader = reader
        var options = VisualizerWorkerOptions(
            clock: environment.clock,
            canvasSize: environment.canvasSize,
            delivery: environment.delivery,
            reportsPresentation: environment.reportsPresentation,
            frameDelivered: environment.frameDelivered,
            makeDevice: environment.makeDevice,
            trace: environment.trace
        )
        options.wait = environment.wait
        let configured = options
        let thread = Thread {
            VisualizerPresenterWorker.run(channel: channel, reader: reader, options: configured)
        }
        thread.name = "Dot visualizer"
        thread.qualityOfService = .userInteractive
        thread.start()
        self.thread = thread
    }

    /// Starts a new take: the meter starts from zero on the microphone's
    /// learned window and the take's frame statistics begin.
    ///
    /// - Parameters:
    ///   - calibration: what Dot learned about the microphone, clamped.
    ///   - demonstration: the scripted performance the take is, if it is one.
    ///   - surface: where the take is shown, for its frame line.
    func beginTake(
        calibration: MicrophoneCalibration?,
        demonstration: VisualizerDemonstration? = nil,
        surface: VisualizerPresenterSurface = .take
    ) {
        config.take += 1
        config.demonstration = demonstration
        config.calibration = calibration
        config.calibrationRevision = 0
        let config = config
        channel.state.withLock { state in
            state.config = config
            state.publication = nil
            state.handoff = nil
            state.handoffRequested = false
        }
        channel.statistics.beginTake(take: config.take, surface: surface)
    }

    /// Tells the take's meter the microphone's calibration changed.
    func setCalibration(_ calibration: MicrophoneCalibration?) {
        config.calibration = calibration
        config.calibrationRevision += 1
        publish()
    }

    /// Changes what the frames are drawn with.
    ///
    /// The size, the scale and the generation are the presenter's own; set
    /// them through ``show(on:)``.
    func update(_ change: (inout VisualizerPresenterConfig) -> Void) {
        var next = config
        change(&next)
        next.generation = config.generation
        next.boundsSize = config.boundsSize
        next.backingScale = config.backingScale
        next.maximumFramesPerSecond = config.maximumFramesPerSecond
        next.refreshInterval = config.refreshInterval
        next.take = config.take
        next.demonstration = config.demonstration
        next.calibration = config.calibration
        next.calibrationRevision = config.calibrationRevision
        guard next != config else { return }
        config = next
        publish()
    }

    /// Draws on a view, starting or resuming the visualizer's thread there.
    ///
    /// The frames are presented in a `CAMetalLayer` added over the view's own
    /// layer. A new size is drawn from the next frame on and drops nothing; a
    /// new view, a new scale, a new display and a resume rebuild the thread's
    /// clock and start a new timebase.
    func show(on view: NSView) {
        guard !isShutDown, let host = view.layer else {
            pause()
            return
        }
        warmUp()
        let scale = environment.backingScale(view) ?? config.backingScale
        let size = view.bounds.size
        let framesPerSecond = max(60, environment.maximumFramesPerSecond(view))
        let refreshInterval = environment.refreshInterval(view)
        var restart = !running
        if metalLayer == nil || hostLayer !== host {
            removeLayer()
            let layer = spareLayer ?? Self.makeLayer()
            spareLayer = nil
            host.addSublayer(layer)
            metalLayer = layer
            layerHandle = VisualizerMetalLayerHandle(
                layer,
                sinkLayer: (view as? LiveVisualizerNSView)?.drawingLayer
            )
            hostLayer = host
            restart = true
            armSpareLayerLater()
        }
        watchOcclusion(of: view.window)
        guard let layer = metalLayer else { return }
        if layer.frame != host.bounds || layer.contentsScale != scale {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.frame = host.bounds
            layer.contentsScale = scale
            CATransaction.commit()
        }
        if scale != config.backingScale || framesPerSecond != config.maximumFramesPerSecond
            || refreshInterval != config.refreshInterval {
            restart = true
        }
        let resized = size != config.boundsSize
        guard restart || resized else { return }
        config.boundsSize = size
        config.backingScale = scale
        config.maximumFramesPerSecond = framesPerSecond
        config.refreshInterval = refreshInterval
        if restart {
            config.generation += 1
            epoch += 1
        }
        running = true
        let config = config
        let epoch = epoch
        let handle = layerHandle
        let doorbell = channel.state.withLock { state -> VisualizerWorkerDoorbell? in
            state.config = config
            state.running = true
            state.epoch = epoch
            state.layer = handle
            return state.doorbell
        }
        doorbell?.ring()
        if restart { scheduleFallbackCheck(epoch: epoch) }
    }

    /// Stops drawing and invalidates every frame drawn so far. The layer keeps
    /// the last frame it showed; ``show(on:)`` resumes.
    func pause() {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        guard running else { return }
        running = false
        channel.statistics.recordWithdrawal()
        config.generation += 1
        let config = config
        let doorbell = channel.state.withLock { state -> VisualizerWorkerDoorbell? in
            state.config = config
            state.running = false
            return state.doorbell
        }
        doorbell?.ring()
    }

    /// Stops drawing, takes the layer away and returns the last frame that
    /// was committed. The rest of the take (the meter, the spectrum and their
    /// rings, as of that frame) arrives through ``collectHandoff()`` as soon as
    /// the visualizer's thread wakes; this call never waits for it.
    func takeBack() -> VisualizerPresenterPublication? {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        running = false
        channel.statistics.recordWithdrawal()
        config.generation += 1
        let config = config
        let (publication, doorbell) = channel.state.withLock { state in
            state.config = config
            state.running = false
            state.layer = nil
            state.handoff = nil
            state.handoffRequested = true
            let publication = state.publication
            state.publication = nil
            return (publication, state.doorbell)
        }
        doorbell?.ring()
        removeLayer()
        return publication
    }

    /// The take the visualizer's thread handed back, once it has.
    func collectHandoff() -> VisualizerHandoff? {
        channel.state.withLock { state in
            let handoff = state.handoff
            state.handoff = nil
            return handoff
        }
    }

    /// What the main thread reads once per frame.
    func reading() -> VisualizerPresenterReading {
        let epoch = epoch
        let running = running
        return channel.state.withLock { state in
            VisualizerPresenterReading(
                publication: state.publication,
                epoch: epoch,
                isShowing: running && state.takenOverEpoch >= epoch,
                hasPresented: state.presentedEpoch >= epoch,
                hasCommitted: running && state.committedEpoch >= epoch,
                failure: state.failure
            )
        }
    }

    /// Lets the visualizer's thread finish. Never waits for it.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        running = false
        removeLayer()
        spareLayer = nil
        channel.requestExit()
        thread = nil
    }

    private func publish() {
        let config = config
        let doorbell = channel.state.withLock { state -> VisualizerWorkerDoorbell? in
            state.config = config
            return state.doorbell
        }
        doorbell?.ring()
    }

    /// Makes the next spare layer on a later turn of the main run loop, after
    /// the frame that used this one.
    private func armSpareLayerLater() {
        guard !isArmingSpare else { return }
        isArmingSpare = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isArmingSpare = false
                guard !self.isShutDown, self.spareLayer == nil else { return }
                self.spareLayer = Self.makeLayer()
            }
        }
    }

    /// Takes the Metal layer away and shows the main thread's layer, in one
    /// transaction, so the card never shows neither or both.
    private func removeLayer() {
        if let metalLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layerHandle?.sinkLayer?.isHidden = false
            metalLayer.removeFromSuperlayer()
            CATransaction.commit()
        }
        metalLayer = nil
        layerHandle = nil
        hostLayer = nil
        watchOcclusion(of: nil)
    }

    /// Notes whether the window says it is hidden, now and each time it says
    /// otherwise. Nothing is done while it says nothing.
    private func watchOcclusion(of window: NSWindow?) {
        guard window !== watchedWindow else { return }
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = nil
        watchedWindow = window
        noteOcclusion()
        guard let window else { return }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: nil
        ) { [weak self] _ in
            // AppKit posts it on the main thread.
            MainActor.assumeIsolated { self?.noteOcclusion() }
        }
    }

    private func noteOcclusion() {
        channel.statistics.setWindowHidden(watchedWindow.map { !$0.occlusionState.contains(.visible) } ?? false)
    }

    /// Watches a new clock: it must commit a drawable within the fallback
    /// delay (`no_commit`), and the display must report one of its frames on
    /// screen within the presentation delay of that first commit
    /// (`no_presentation`). The Metal layer is shown from that commit, because
    /// a hidden layer has none of its drawables presented, which is why the
    /// commit starts the second watch.
    private func scheduleFallbackCheck(epoch: Int) {
        scheduleCheck(after: environment.fallbackDelay) { [weak self] in
            self?.checkCommit(epoch: epoch)
        }
    }

    private func scheduleCheck(after delay: TimeInterval, _ check: @escaping @MainActor () -> Void) {
        fallbackTimer?.invalidate()
        let timer = Timer(timeInterval: max(0, delay), repeats: false) { _ in
            MainActor.assumeIsolated { check() }
        }
        RunLoop.main.add(timer, forMode: .common)
        fallbackTimer = timer
    }

    private func checkCommit(epoch: Int) {
        fallbackTimer = nil
        guard running, epoch == self.epoch else { return }
        let (committed, committedAt, failure) = channel.state.withLock { state in
            (state.committedEpoch >= epoch, state.committedAt, state.failure)
        }
        guard committed else {
            onFallback?(failure ?? "no_commit")
            return
        }
        let remaining = committedAt + environment.presentationDelay - CACurrentMediaTime()
        scheduleCheck(after: remaining) { [weak self] in
            self?.checkPresentation(epoch: epoch)
        }
    }

    private func checkPresentation(epoch: Int) {
        fallbackTimer = nil
        guard running, epoch == self.epoch else { return }
        let (presented, failure) = channel.state.withLock { state in
            (state.presentedEpoch >= epoch, state.failure)
        }
        guard !presented else { return }
        onFallback?(failure ?? "no_presentation")
    }

    /// The layer frames are presented in.
    ///
    /// It holds bytes in the colour space and the layout the renderer draws
    /// them in, so the copy into a drawable is the frame unchanged. Its
    /// drawables have the size of the largest visualizer and each frame sits
    /// in their top-left corner, so the contents are pinned to the layer's
    /// left edge at their own scale and clipped at its bounds: as the card
    /// springs between widths, every frame lines up with the view it is drawn
    /// for. The height never changes, so pinning the left edge pins the frame.
    static func makeLayer() -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.pixelFormat = .bgra8Unorm
        layer.maximumDrawableCount = VisualizerPresentationReports.drawableCount
        layer.framebufferOnly = false
        layer.presentsWithTransaction = false
        layer.colorspace = VisualizerRasterizer.colorSpace
        layer.isOpaque = false
        layer.contentsGravity = .left
        layer.masksToBounds = true
        // Hidden until the visualizer's thread commits its first drawable.
        layer.isHidden = true
        layer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "contents": NSNull(),
            "contentsScale": NSNull(),
            "hidden": NSNull(),
            "onOrderIn": NSNull(),
            "onOrderOut": NSNull(),
            "sublayers": NSNull(),
        ]
        return layer
    }
}

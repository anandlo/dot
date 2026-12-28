import DotCore
import Foundation
import QuartzCore
import os

/// Where a presenter's take is shown, as its frame line names it.
enum VisualizerPresenterSurface: String, Sendable {
    case take
    case cardDemo = "card_demo"
    case tileDemo = "tile_demo"
}

/// The visualizer's frames, measured where they reach the screen.
///
/// Each take ends with one `visualizer.presenter.frames` line: how many frames
/// the display reported presented, how evenly they arrived, how long drawing
/// them took and how many were skipped. Presentation is reported by Metal on a
/// thread of its own and drawing by the visualizer's thread, so every record
/// takes a lock.
///
/// It also keeps the process-wide count of presented frames that the main
/// thread's watchdogs read across a gap (see ``presentedFrames``).
final class VisualizerPresenterStatistics: Sendable {
    struct Summary: Equatable, Sendable {
        let presented: Int
        let intervalP50: Double
        let intervalP95: Double
        let intervalMax: Double
        let over25ms: Int
        let rasterP95: Double
        let rasterMax: Double
        let skipped: Int
        /// How long after the take began the thread committed its first
        /// drawable, in milliseconds, or -1 when it committed none.
        let firstCommitMS: Double
        /// How long after the take began the display first reported one of
        /// the thread's frames on screen, in milliseconds, or -1 when it
        /// reported none.
        let firstPresentedMS: Double
        /// How many frames the main thread drew while the thread's layer was
        /// shown and its frames had not yet taken the card over.
        let overlapFrames: Int
        /// Wake-ups of the thread's clock that came more than
        /// ``lateAllowance`` after their time.
        let lateCallbacks: Int
        /// Those of them that fell in a gap of the main thread's link.
        let lateCallbacksWithMain: Int
        /// Frames committed after their clock's commit deadline.
        let lateCommits: Int
        /// Frames committed in time and shown a refresh after they were
        /// expected.
        let latePresented: Int
        /// The clock the callbacks came from: `refresh` or `link`.
        let clock: String
        /// Refreshes left without a frame because no drawable was free.
        let noDrawable: Int
        /// Frames whose drawable was waited for longer than a refresh.
        let longWaits: Int
        /// Why the picture was held, the frames that came back unshown and the
        /// longest GPU work.
        let pictures: VisualizerHeldPictures.Counts
    }

    /// How late a callback may come before it counts, in seconds.
    static let lateAllowance = 0.008
    /// How many late callbacks a take, and how many gaps of the main thread,
    /// are kept for matching one against the other.
    static let lateCapacity = 512

    /// A stretch of the media clock in which a frame was missing.
    private struct Gap: Sendable {
        var from = 0.0
        var to = 0.0
    }

    private struct Gaps: Sendable {
        var ring = [Gap](repeating: Gap(), count: VisualizerPresenterStatistics.lateCapacity)
        var cursor = 0
        var stored = 0

        mutating func append(_ gap: Gap) {
            ring[cursor] = gap
            cursor = (cursor + 1) % ring.count
            stored = min(stored + 1, ring.count)
        }
    }

    /// The last gaps of the main thread's display link, whichever take they
    /// fell in.
    private static let mainGaps = OSAllocatedUnfairLock(initialState: Gaps())

    /// Notes a stretch in which the main thread's display link missed frames.
    static func noteMainThreadGap(from: CFTimeInterval, to: CFTimeInterval) {
        mainGaps.withLock { $0.append(Gap(from: from, to: to)) }
    }

    /// How many intervals and draw times a take keeps for its percentiles:
    /// sixty seconds at 120 Hz. The counts and the maxima cover the whole take.
    static let capacity = 7_200

    private static let presentedCounter = OSAllocatedUnfairLock(initialState: 0)

    /// Every frame the island's presenter has put on screen since launch.
    ///
    /// It only grows. `FrameDropMonitor` and `MainThreadHeartbeat` read it at
    /// both ends of a gap, so their lines can say how many visualizer frames
    /// reached the screen while the main thread was away.
    static var presentedFrames: Int {
        presentedCounter.withLock { $0 }
    }

    private static let driving = OSAllocatedUnfairLock(initialState: false)

    /// Whether a presenter is drawing the live take, which is when the
    /// watchdogs' lines say how many of its frames reached the screen.
    static var isDrivingTake: Bool {
        get { driving.withLock { $0 } }
        set { driving.withLock { $0 = newValue } }
    }

    /// The take's measurements. The two rings are allocated once and reused
    /// take after take; a take only moves the cursors back.
    private struct Window: Sendable {
        var active = false
        /// Which take this window measures. A frame or a report that arrives
        /// for an earlier take is not counted here: a drawable of the take
        /// before can still be in flight when the next take begins.
        var take = 0
        var surface = VisualizerPresenterSurface.take
        /// When the take began, on the media clock, for the two firsts below.
        var startedAt: CFTimeInterval = 0
        var presented = 0
        var lastPresentedAt: CFTimeInterval?
        var intervals = [Double](repeating: 0, count: VisualizerPresenterStatistics.capacity)
        var intervalCursor = 0
        var intervalStored = 0
        var intervalMax = 0.0
        var over25ms = 0
        var rasters = [Double](repeating: 0, count: VisualizerPresenterStatistics.capacity)
        var rasterCursor = 0
        var rasterStored = 0
        var rasterMax = 0.0
        var skipped = 0
        /// When the thread's first drawable was committed, if one was.
        var firstCommitAt: CFTimeInterval?
        /// When the display first reported one of its frames on screen, if it
        /// ever did.
        var firstPresentedAt: CFTimeInterval?
        /// Frames the main thread drew under the thread's shown layer.
        var overlapFrames = 0
        var lastCallbackAt: CFTimeInterval?
        var lateCallbacks = 0
        var lateGaps = Gaps()
        var lateCommits = 0
        var latePresented = 0
        var clock = "none"
        var noDrawable = 0
        var longWaits = 0
        var pictures = VisualizerHeldPictures()

        /// Starts over without letting go of the rings.
        mutating func reset(active: Bool) {
            self.active = active
            presented = 0
            lastPresentedAt = nil
            intervalCursor = 0
            intervalStored = 0
            intervalMax = 0
            over25ms = 0
            rasterCursor = 0
            rasterStored = 0
            rasterMax = 0
            skipped = 0
            firstCommitAt = nil
            firstPresentedAt = nil
            overlapFrames = 0
            lastCallbackAt = nil
            lateCallbacks = 0
            lateGaps.cursor = 0
            lateGaps.stored = 0
            lateCommits = 0
            latePresented = 0
            clock = "none"
            noDrawable = 0
            longWaits = 0
            pictures.reset()
        }

        /// The figures of the take so far. The stored values are copied out,
        /// so the rings stay the window's own and are never copied on write.
        var snapshot: Snapshot {
            Snapshot(
                presented: presented,
                intervals: Array(intervals[0..<intervalStored]),
                intervalMax: intervalMax,
                over25ms: over25ms,
                rasters: Array(rasters[0..<rasterStored]),
                rasterMax: rasterMax,
                skipped: skipped,
                firstCommitAt: firstCommitAt,
                firstPresentedAt: firstPresentedAt,
                startedAt: startedAt,
                overlapFrames: overlapFrames,
                lateCallbacks: lateCallbacks,
                lateGaps: Array(lateGaps.ring[0..<lateGaps.stored]),
                lateCommits: lateCommits,
                latePresented: latePresented,
                clock: clock,
                noDrawable: noDrawable,
                longWaits: longWaits,
                pictures: pictures.counts
            )
        }
    }

    private struct Snapshot {
        let presented: Int
        let intervals: [Double]
        let intervalMax: Double
        let over25ms: Int
        let rasters: [Double]
        let rasterMax: Double
        let skipped: Int
        let firstCommitAt: CFTimeInterval?
        let firstPresentedAt: CFTimeInterval?
        let startedAt: CFTimeInterval
        let overlapFrames: Int
        let lateCallbacks: Int
        let lateGaps: [Gap]
        let lateCommits: Int
        let latePresented: Int
        let clock: String
        let noDrawable: Int
        let longWaits: Int
        let pictures: VisualizerHeldPictures.Counts
    }

    private let window = OSAllocatedUnfairLock(initialState: Window())
    /// Whether these frames count in ``presentedFrames``.
    private let countsPresentedFrames: Bool

    init(countsPresentedFrames: Bool = true) {
        self.countsPresentedFrames = countsPresentedFrames
    }

    /// How long each switch between the two layers took, in milliseconds,
    /// the last 1024 of them.
    private let handovers = OSAllocatedUnfairLock(initialState: [Double]())

    /// Records one switch between the Metal layer and the main thread's.
    func recordHandover(milliseconds: Double) {
        handovers.withLock { times in
            if times.count >= 1024 { times.removeFirst() }
            times.append(milliseconds)
        }
    }

    /// The switches recorded so far, oldest first.
    var handoverTimes: [Double] {
        handovers.withLock { $0 }
    }

    /// Starts a take's window.
    ///
    /// - Parameters:
    ///   - now: when the take began, on the media clock.
    ///   - take: which take the window measures; frames and reports that name
    ///     another take are not counted in it.
    ///   - surface: where the take is shown.
    func beginTake(
        now: CFTimeInterval = CACurrentMediaTime(),
        take: Int = 0,
        surface: VisualizerPresenterSurface = .take
    ) {
        window.withLock {
            $0.reset(active: true)
            $0.startedAt = now
            $0.take = take
            $0.surface = surface
        }
    }

    /// Notes that the thread committed its first drawable of the take.
    ///
    /// - Parameters:
    ///   - now: when it was committed, on the media clock.
    ///   - take: the take the frame belongs to.
    func recordCommit(now: CFTimeInterval = CACurrentMediaTime(), take: Int = 0) {
        window.withLock { window in
            guard window.active, window.take == take, window.firstCommitAt == nil else { return }
            window.firstCommitAt = now
        }
    }

    /// Records one frame the main thread drew while the thread's layer was
    /// shown and had not yet taken the card over.
    func recordOverlap() {
        window.withLock { window in
            guard window.active else { return }
            window.overlapFrames += 1
        }
    }

    /// Starts the next interval afresh, after the presenter was paused: the
    /// time the display slept is not an interval between two frames.
    func resetCadence() {
        window.withLock {
            $0.lastPresentedAt = nil
            $0.lastCallbackAt = nil
            $0.pictures.restart()
        }
    }

    /// Records one callback of the thread's clock.
    ///
    /// - Parameters:
    ///   - now: when it began, on the media clock.
    ///   - interval: the time the clock leaves between two callbacks.
    ///   - clock: the clock's name, as the frame line gives it.
    ///   - due: when the callback was asked for, when the clock says.
    func recordCallback(
        at now: CFTimeInterval, interval: CFTimeInterval, clock: String = "link", due: CFTimeInterval? = nil
    ) {
        window.withLock { window in
            guard window.active else { return }
            window.clock = clock
            if let last = window.lastCallbackAt, now - last > interval + Self.lateAllowance {
                window.lateCallbacks += 1
                window.lateGaps.append(Gap(from: last, to: now))
            }
            window.lastCallbackAt = now
            window.pictures.woke(at: now, due: due, interval: interval)
        }
    }

    /// Records a frame committed after its clock's commit deadline.
    func recordLateCommit() {
        window.withLock { window in
            guard window.active else { return }
            window.lateCommits += 1
        }
    }

    /// Records a refresh left without a frame: no drawable was free.
    func recordNoDrawable() {
        window.withLock { window in
            guard window.active else { return }
            window.noDrawable += 1
            window.pictures.noDrawable()
        }
    }

    /// Records a drawable waited for longer than a refresh.
    func recordLongWait() {
        window.withLock { window in
            guard window.active else { return }
            window.longWaits += 1
        }
    }

    /// Records a frame the display reported on screen.
    ///
    /// - Parameters:
    ///   - time: the drawable's `presentedTime`, on the media clock.
    ///   - reportedAt: when the report arrived, on the media clock, for the
    ///     take's first report.
    ///   - target: when the frame was expected on screen, when its clock says.
    ///   - committedInTime: whether it was committed by the clock's deadline.
    ///   - halfRefresh: how much later than `target` counts as a refresh late.
    ///   - take: the take the frame belongs to.
    func recordPresented(
        at time: CFTimeInterval,
        reportedAt: CFTimeInterval = CACurrentMediaTime(),
        target: CFTimeInterval? = nil,
        committedInTime: Bool = false,
        halfRefresh: CFTimeInterval = 1.0 / 120,
        take: Int = 0
    ) {
        guard time > 0 else { return }
        if countsPresentedFrames { Self.presentedCounter.withLock { $0 += 1 } }
        window.withLock { window in
            guard window.active, window.take == take else { return }
            if window.firstPresentedAt == nil { window.firstPresentedAt = reportedAt }
            window.presented += 1
            // Half a refresh: the next refresh, and not jitter.
            if committedInTime, let target, time > target + halfRefresh { window.latePresented += 1 }
            if let last = window.lastPresentedAt, time > last {
                let interval = (time - last) * 1000
                window.intervals[window.intervalCursor] = interval
                window.intervalCursor = (window.intervalCursor + 1) % Self.capacity
                window.intervalStored = min(window.intervalStored + 1, Self.capacity)
                window.intervalMax = max(window.intervalMax, interval)
                if interval > 25 { window.over25ms += 1 }
            }
            if window.lastPresentedAt.map({ time > $0 }) ?? true {
                window.lastPresentedAt = time
            }
        }
    }

    /// Records how long one frame took to draw, in milliseconds.
    func recordRaster(milliseconds: Double) {
        window.withLock { window in
            guard window.active else { return }
            window.rasters[window.rasterCursor] = milliseconds
            window.rasterCursor = (window.rasterCursor + 1) % Self.capacity
            window.rasterStored = min(window.rasterStored + 1, Self.capacity)
            window.rasterMax = max(window.rasterMax, milliseconds)
        }
    }

    /// Records a frame that was not drawn or not presented.
    func recordSkipped() {
        window.withLock { window in
            guard window.active else { return }
            window.skipped += 1
        }
    }

    /// Records a frame as it is committed to a drawable. See
    /// ``VisualizerHeldPictures`` for the parameters; `take` is the take the
    /// frame belongs to.
    func recordFrameCommit(
        frame: Int, epoch: Int, at now: CFTimeInterval, deadline: CFTimeInterval?,
        period: CFTimeInterval, take: Int
    ) {
        window.withLock { window in
            guard window.active, window.take == take else { return }
            window.pictures.committed(
                frame: frame, epoch: epoch, at: now, deadline: deadline, period: period)
        }
    }

    /// Records when a frame's GPU work ended.
    func recordFrameGPU(frame: Int, epoch: Int, end: CFTimeInterval, take: Int) {
        window.withLock { window in
            guard window.active, window.take == take else { return }
            window.pictures.finishedGPU(frame: frame, epoch: epoch, at: end)
        }
    }

    /// Records the display's report of a frame, shown or not.
    func recordFrameReport(frame: Int, epoch: Int, presentedTime: CFTimeInterval, take: Int) {
        window.withLock { window in
            guard window.active, window.take == take else { return }
            window.pictures.reported(frame: frame, epoch: epoch, presentedAt: presentedTime)
        }
    }

    /// Records that the take was taken back from the thread or paused: a
    /// frame that comes back unshown from now on says nothing of the card.
    func recordWithdrawal() {
        window.withLock { $0.pictures.withdraw() }
    }

    /// Records what the window the frames are shown in says of being seen.
    func setWindowHidden(_ hidden: Bool) {
        window.withLock { $0.pictures.setHidden(hidden) }
    }

    var debugWindowHidden: Bool {
        window.withLock { $0.pictures.isHidden }
    }

    /// The statistics of the take so far.
    func current() -> Summary {
        let snapshot = window.withLock { $0.snapshot }
        return Self.summary(of: snapshot)
    }

    /// Ends the take's window and writes its line.
    ///
    /// - Returns: the summary, or `nil` when no take was being measured.
    @discardableResult
    func finishTake() -> Summary? {
        let finished: (Snapshot, VisualizerPresenterSurface)? = window.withLock { window in
            guard window.active else { return nil }
            let snapshot = window.snapshot
            window.reset(active: false)
            return (snapshot, window.surface)
        }
        guard let (snapshot, surface) = finished else { return nil }
        let summary = Self.summary(of: snapshot)
        Log.shared.info("visualizer.presenter.frames", [
            "surface": .string(surface.rawValue),
            "presented": .int(summary.presented),
            "interval_p50_ms": .double(summary.intervalP50),
            "interval_p95_ms": .double(summary.intervalP95),
            "interval_max_ms": .double(summary.intervalMax),
            "over_25_ms": .int(summary.over25ms),
            "raster_p95_ms": .double(summary.rasterP95),
            "raster_max_ms": .double(summary.rasterMax),
            "skipped": .int(summary.skipped),
            "first_commit_ms": .double(summary.firstCommitMS),
            "first_presented_ms": .double(summary.firstPresentedMS),
            "overlap_frames": .int(summary.overlapFrames),
            "late_callbacks": .int(summary.lateCallbacks),
            "late_callbacks_with_main": .int(summary.lateCallbacksWithMain),
            "late_commits": .int(summary.lateCommits),
            "late_presented": .int(summary.latePresented),
            "clock": .string(summary.clock),
            "no_drawable": .int(summary.noDrawable),
            "long_waits": .int(summary.longWaits),
            "held": .int(summary.pictures.held),
            "held_wake_late": .int(summary.pictures.lateWake),
            "held_no_drawable": .int(summary.pictures.noDrawable),
            "held_commit_late": .int(summary.pictures.lateCommit),
            "held_gpu_late": .int(summary.pictures.lateGPU),
            "held_shown_late": .int(summary.pictures.shownLate),
            "held_undecided": .int(summary.pictures.undecided),
            "held_unshown": .int(summary.pictures.heldUnshown),
            "unshown_stretches": .int(summary.pictures.unshownStretches),
            "unshown_longest_ms": .double(summary.pictures.unshownLongest * 1000),
            "unshown_hidden": .int(summary.pictures.unshownHidden),
            "commit_to_gpu_end_longest_ms": .double(summary.pictures.commitToGPUEndLongest * 1000),
            "thermal_state": .string(Self.name(of: ProcessInfo.processInfo.thermalState)),
            "low_power": .bool(ProcessInfo.processInfo.isLowPowerModeEnabled),
        ])
        return summary
    }

    private static func name(of state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    private static func summary(of snapshot: Snapshot) -> Summary {
        let main = mainGaps.withLock { Array($0.ring[0..<$0.stored]) }
        let withMain = snapshot.lateGaps.filter { late in
            main.contains { $0.from < late.to && $0.to > late.from }
        }.count
        return Summary(
            presented: snapshot.presented,
            intervalP50: HUDFrameStatistics.percentile(snapshot.intervals, 0.50),
            intervalP95: HUDFrameStatistics.percentile(snapshot.intervals, 0.95),
            intervalMax: snapshot.intervalMax,
            over25ms: snapshot.over25ms,
            rasterP95: HUDFrameStatistics.percentile(snapshot.rasters, 0.95),
            rasterMax: snapshot.rasterMax,
            skipped: snapshot.skipped,
            firstCommitMS: snapshot.firstCommitAt.map { ($0 - snapshot.startedAt) * 1000 } ?? -1,
            firstPresentedMS: snapshot.firstPresentedAt.map { ($0 - snapshot.startedAt) * 1000 } ?? -1,
            overlapFrames: snapshot.overlapFrames,
            lateCallbacks: snapshot.lateCallbacks,
            lateCallbacksWithMain: withMain,
            lateCommits: snapshot.lateCommits,
            latePresented: snapshot.latePresented,
            clock: snapshot.clock,
            noDrawable: snapshot.noDrawable,
            longWaits: snapshot.longWaits,
            pictures: snapshot.pictures
        )
    }
}

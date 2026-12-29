import os
import QuartzCore

/// The display's refreshes as the refresh clock reckons them: one every
/// `period` seconds, counted from `origin`.
///
/// The period comes from the screen. The phase starts as a guess, the moment
/// the clock started. The first time at which the display says it showed a
/// frame sets it, and so does the first after a rest; later times move it by
/// small steps. It says when to wake and which refresh it is; the moment a
/// frame is drawn for comes from ``VisualizerDrawnMoments``.
struct VisualizerRefreshGrid: Equatable, Sendable {
    /// The most one reported time moves the phase, in seconds.
    static let maximumStep = 0.00025

    private(set) var origin: CFTimeInterval
    let period: CFTimeInterval

    /// The moment of refresh `index`.
    func moment(_ index: Int) -> CFTimeInterval {
        origin + Double(index) * period
    }

    /// The last refresh at or before `time`.
    func index(at time: CFTimeInterval) -> Int {
        Int(((time - origin) / period + 1e-6).rounded(.down))
    }

    /// Sets the phase to that of a time at which a frame was shown. The
    /// indices of the refreshes change by it, by less than one either way.
    mutating func align(presentedAt time: CFTimeInterval) {
        origin += (time - origin).remainder(dividingBy: period)
    }

    /// Moves the phase a step toward a time at which a frame was shown.
    mutating func correct(presentedAt time: CFTimeInterval) {
        let error = (time - origin).remainder(dividingBy: period)
        origin += min(max(error * 0.1, -Self.maximumStep), Self.maximumStep)
    }
}

/// The moment each frame of the refresh clock is drawn for.
///
/// The picture moves evenly when the drawn moments of two frames are as far
/// apart as the times at which they are shown. So each frame is drawn for the
/// time it is expected on screen: a refresh after the one before, and no
/// earlier than the second refresh from now, on the phase of the last time the
/// display reported. A report that shows the expectation was wrong by whole
/// refreshes corrects it at once. The drawn moment follows by at most
/// ``slew`` a frame, and jumps only when it is more than ``limit`` refreshes
/// behind. It never steps back, so being ahead is only ever made up slowly.
///
/// Only a fixed number of frames waiting for their report is kept.
struct VisualizerDrawnMoments: Sendable {
    /// The most one frame's step differs from the refreshes it covers, in
    /// seconds.
    static let slew = 0.0005
    /// How far behind the drawn moment may fall, in refreshes, before it is
    /// brought up at once.
    static let limit = 2.5
    /// How many frames can wait for their report.
    static let capacity = 8

    private struct Pending: Sendable {
        let frame: Int
        /// When it is expected on screen.
        var showing: CFTimeInterval
        /// The earliest it could be shown, as of when it was asked for.
        let earliest: CFTimeInterval
    }

    let period: CFTimeInterval
    /// A time at which the display refreshes.
    private var phase: CFTimeInterval
    private var pending: [Pending] = []
    /// When the last frame is expected on screen.
    private var expected: CFTimeInterval?
    /// The moment the last frame was drawn for, of this clock or the one
    /// before.
    private(set) var last: CFTimeInterval?

    /// - Parameters:
    ///   - period: the time between two refreshes.
    ///   - phase: a guess at a time of a refresh, until a frame is reported.
    ///   - last: the moment the clock before drew last.
    init(period: CFTimeInterval, phase: CFTimeInterval, after last: CFTimeInterval? = nil) {
        self.period = period
        self.phase = phase
        self.last = last
        pending.reserveCapacity(Self.capacity)
    }

    /// When the frame asked for last is expected on screen.
    var expectedShowing: CFTimeInterval? { expected }

    /// Takes in the display's report that `frame` was shown at `time`. A
    /// dropped frame needs no report: it is let go with the next one shown.
    mutating func shown(frame: Int, at time: CFTimeInterval) {
        while let first = pending.first, first.frame < frame { pending.removeFirst() }
        guard let first = pending.first, first.frame == frame else { return }
        pending.removeFirst()
        phase = time
        let error = time - first.showing
        guard abs(error) > period / 2 else { return }
        // Each frame still waiting is placed again, a refresh after the one
        // before and no earlier than its own ask allowed. A frame asked for
        // after a stall has the wait in that time already.
        var previous = time
        for index in pending.indices {
            previous = max(previous + period, pending[index].earliest)
            pending[index].showing = previous
        }
        expected = previous
    }

    /// The moment to draw `frame` for, asked at `now`.
    mutating func moment(frame: Int, at now: CFTimeInterval) -> CFTimeInterval {
        let refresh = phase + ((now - phase) / period - 0.001).rounded(.up) * period
        let earliest = refresh + period
        let showing = expected.map { max($0 + period, earliest) } ?? earliest
        var moment: CFTimeInterval
        if let last, let expected {
            moment = last + ((showing - expected) / period).rounded() * period
            let error = showing - moment
            if error > Self.limit * period {
                moment = showing
            } else {
                moment += min(max(error, -Self.slew), Self.slew)
            }
        } else {
            // A new clock: not before what the clock before it drew.
            moment = max(showing, last ?? showing)
        }
        expected = showing
        last = moment
        if pending.count == Self.capacity { pending.removeFirst() }
        pending.append(Pending(frame: frame, showing: showing, earliest: earliest))
        return moment
    }
}

/// What the display reported of the drawables one clock committed.
///
/// The thread counts what it commits; Core Animation reports each drawable
/// shown or dropped on a thread of its own. One belongs to one clock: a report
/// that comes after the clock was replaced changes a count nobody reads.
final class VisualizerPresentationReports: Sendable {
    /// How many drawables the layer has.
    static let drawableCount = 3
    /// How long after the last commit drawables still unreported are given up:
    /// reports that stop coming must not stop the clock for good.
    static let lostAfter: CFTimeInterval = 1

    struct Shown: Sendable, Equatable {
        let frame: Int
        /// When the display showed it, on the media clock.
        let time: CFTimeInterval
    }

    private struct State {
        /// The frames committed and neither reported nor given up.
        var outstanding: [Int] = []
        var shown: [Shown] = []
        var lastCommitAt: CFTimeInterval = 0
        var commits = 0
        var droppedInARow = 0
        var everShown = false
    }

    private let state: OSAllocatedUnfairLock<State>
    /// How many frames dropped in a row mean the card is no longer seen.
    private let unseenAfter: Int

    init(unseenAfter: Int = 30) {
        self.unseenAfter = unseenAfter
        var initial = State()
        initial.outstanding.reserveCapacity(8)
        initial.shown.reserveCapacity(8)
        state = OSAllocatedUnfairLock(initialState: initial)
    }

    /// How many drawables were committed.
    var commits: Int { state.withLock { $0.commits } }

    /// Whether the card was seen and then had every frame dropped for a
    /// while. A card never seen is the presenter's to judge.
    var isUnseen: Bool {
        state.withLock { $0.everShown && $0.droppedInARow >= unseenAfter }
    }

    /// Whether every drawable of the layer is committed and not yet reported,
    /// so that asking the layer for one could wait.
    func allUnreported(at now: CFTimeInterval) -> Bool {
        state.withLock { state in
            guard state.outstanding.count >= Self.drawableCount else { return false }
            guard now - state.lastCommitAt >= Self.lostAfter else { return true }
            state.outstanding.removeAll(keepingCapacity: true)
            return false
        }
    }

    func commit(frame: Int, at now: CFTimeInterval) {
        state.withLock { state in
            if state.outstanding.count == 8 { state.outstanding.removeFirst() }
            state.outstanding.append(frame)
            state.commits += 1
            state.lastCommitAt = now
        }
    }

    /// Records what became of the drawable of `frame`: the time it was shown,
    /// or `0` when it was dropped.
    ///
    /// - Returns: whether this frame shows a card that was not seen again.
    @discardableResult
    func report(frame: Int, presentedTime: CFTimeInterval) -> Bool {
        state.withLock { state in
            // A frame two or more behind a reported one has no report coming.
            // One behind may only be out of order.
            state.outstanding.removeAll { $0 == frame || $0 < frame - 1 }
            guard presentedTime > 0 else {
                state.droppedInARow += 1
                return false
            }
            let back = state.everShown && state.droppedInARow >= unseenAfter
            state.everShown = true
            state.droppedInARow = 0
            // The thread reads them every refresh; more than a few waiting
            // means it was away, and the oldest tell nothing new.
            if state.shown.count == 8 { state.shown.removeFirst() }
            state.shown.append(Shown(frame: frame, time: presentedTime))
            return back
        }
    }

    /// Calls `body` for each frame shown since the last call, oldest first.
    func drain(_ body: (Shown) -> Void) {
        let shown = state.withLock { state in
            let shown = state.shown
            state.shown.removeAll(keepingCapacity: true)
            return shown
        }
        shown.forEach(body)
    }
}

/// One step in the life of one frame of the visualizer's thread, on the media
/// clock. The app keeps none; a measurement asks for them.
enum VisualizerFrameEvent: Sendable, Equatable {
    /// Frame `id` was committed: when its wake-up was due, when the thread
    /// woke, when it had a drawable, when it had to be committed and when it
    /// was, and the moment drawn.
    case committed(
        id: Int, due: CFTimeInterval, woke: CFTimeInterval, obtained: CFTimeInterval,
        deadline: CFTimeInterval, committed: CFTimeInterval, target: CFTimeInterval
    )
    /// The display's report of frame `id`: when it was shown, or `0`.
    case presented(id: Int, time: CFTimeInterval)
    /// The GPU work of frame `id` ended: when the kernel had scheduled it and
    /// when the GPU began and ended it.
    case completed(id: Int, kernelEnd: CFTimeInterval, gpuStart: CFTimeInterval, gpuEnd: CFTimeInterval)
    /// A wake-up of a clock that owes a frame, and when it was due; a second
    /// ask for a drawable is part of the one before it.
    case beat(at: CFTimeInterval, due: CFTimeInterval)
    /// The frame's pixels were drawn.
    case rastered(at: CFTimeInterval)
    /// The thread was done with a wake-up of its clock.
    case returned(at: CFTimeInterval)
    /// A wake-up that found no drawable free.
    case noDrawable(due: CFTimeInterval, woke: CFTimeInterval)
}

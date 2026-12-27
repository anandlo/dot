import os
import QuartzCore

/// The display's refreshes as the refresh clock reckons them: one every
/// `period` seconds, counted from `origin`.
///
/// The period comes from the screen. The phase starts as a guess, the moment
/// the clock started, and follows the times at which the display says it showed
/// the thread's frames, by small steps: a frame is drawn for a moment of this
/// grid, so a jump of the grid would be a jump of the picture.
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

    /// Moves the phase a step toward a time at which a frame was shown.
    mutating func correct(presentedAt time: CFTimeInterval) {
        let error = (time - origin).remainder(dividingBy: period)
        origin += min(max(error * 0.1, -Self.maximumStep), Self.maximumStep)
    }
}

/// How many refreshes after the one a frame is committed in the display shows
/// it, which is how far ahead of its wake-up the refresh clock draws.
///
/// It is learned from the frames shown. It changes only once many frames in a
/// row were shown at the same other distance: a change moves the drawn moments
/// by a refresh, which a single late frame must not do.
struct VisualizerPresentationLag: Equatable, Sendable {
    static let initial = 2
    static let range = 1...3
    /// How many frames in a row must agree on another distance.
    static let agreement = 30

    private(set) var refreshes = Self.initial
    private var candidate = Self.initial
    private var count = 0

    mutating func observe(_ distance: Int) {
        let distance = min(max(distance, Self.range.lowerBound), Self.range.upperBound)
        guard distance != refreshes else {
            count = 0
            return
        }
        count = distance == candidate ? count + 1 : 1
        candidate = distance
        if count >= Self.agreement {
            refreshes = distance
            count = 0
        }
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
    /// a report that never comes must not stop the clock for good.
    static let lostAfter: CFTimeInterval = 1

    struct Shown: Sendable, Equatable {
        /// The refresh the frame was committed in.
        let refresh: Int
        /// When the display showed it, on the media clock.
        let time: CFTimeInterval
    }

    private struct State {
        var committed = 0
        var reported = 0
        var shown: [Shown] = []
        var lastCommitAt: CFTimeInterval = 0
    }

    private let state: OSAllocatedUnfairLock<State>

    init() {
        var initial = State()
        initial.shown.reserveCapacity(8)
        state = OSAllocatedUnfairLock(initialState: initial)
    }

    /// Whether every drawable of the layer is committed and not yet reported,
    /// so that asking the layer for one could wait.
    func allUnreported(at now: CFTimeInterval) -> Bool {
        state.withLock { state in
            guard state.committed - state.reported >= Self.drawableCount else { return false }
            guard now - state.lastCommitAt >= Self.lostAfter else { return true }
            state.reported = state.committed
            return false
        }
    }

    func commit(at now: CFTimeInterval) {
        state.withLock { state in
            state.committed += 1
            state.lastCommitAt = now
        }
    }

    /// Records what became of a drawable committed in `refresh`: the time it
    /// was shown, or `0` when it was dropped.
    func report(refresh: Int, presentedTime: CFTimeInterval) {
        state.withLock { state in
            // A report of a drawable given up already is not counted twice.
            state.reported = min(state.reported + 1, state.committed)
            guard presentedTime > 0 else { return }
            // The thread reads them every refresh; more than a few waiting
            // means it was away, and the oldest tell nothing new.
            if state.shown.count == 8 { state.shown.removeFirst() }
            state.shown.append(Shown(refresh: refresh, time: presentedTime))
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
    /// A wake-up that found no drawable free.
    case noDrawable(due: CFTimeInterval, woke: CFTimeInterval)
}

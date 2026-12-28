import QuartzCore

/// Why the visualizer's picture was held, judged from what a take already
/// reports: the thread's wake-ups and commits, and each frame's GPU end and
/// time on screen.
///
/// The picture is held when two frames shown one after the other are more than
/// ``heldAfter`` refreshes apart. Each such time has one cause, the first of
/// ``Cause`` that happened to the frames after the one shown before, up to the
/// one that ends it.
///
/// A value with no clock of its own. It keeps the last ``capacity`` frames in
/// storage made once; its caller guards it.
struct VisualizerHeldPictures: Sendable {
    /// In the order they are tried.
    enum Cause: Sendable, Equatable {
        /// A wake-up came more than ``lateAllowance`` after it was due, or
        /// after the one before and its interval.
        case lateWake
        /// A wake-up found no drawable free.
        case noDrawable
        /// A frame was committed after its deadline.
        case lateCommit
        /// The GPU work of a frame ended too late for the display to take it.
        /// A frame drawn for one refresh has to be taken in the refresh before
        /// it, so work that ends after that one has begun is late. The moment
        /// drawn for is never before the second refresh after the frame was
        /// asked for, so a frame is not late merely for being asked for late.
        case lateGPU
        /// None of the above: the frame was finished and shown late all the
        /// same.
        case shownLate
    }

    struct Counts: Equatable, Sendable {
        var lateWake = 0
        var noDrawable = 0
        var lateCommit = 0
        var lateGPU = 0
        var shownLate = 0
        /// How many times the picture was held.
        var held: Int { lateWake + noDrawable + lateCommit + lateGPU + shownLate }
        /// Runs of frames that came back unshown after one had been shown.
        var unshownStretches = 0
        /// The longest of them, from the commit of its first frame to that of
        /// the next one shown, or of its last one when none was, in seconds.
        var unshownLongest: CFTimeInterval = 0
        /// Those of them during which the window said it was hidden.
        var unshownHidden = 0
        /// The longest time from a commit to the end of its GPU work, in
        /// seconds.
        var gpuLongest: CFTimeInterval = 0
    }

    static let lateAllowance: CFTimeInterval = 0.008
    static let heldAfter = 1.5
    /// Far more than the drawables a layer has, so a frame is still kept when
    /// its report comes.
    static let capacity = 16

    private struct Slot: Sendable {
        var epoch = -1
        var frame = -1
        var period: CFTimeInterval = 0
        var committedAt: CFTimeInterval = 0
        /// When the display has to have the frame.
        var latch: CFTimeInterval = 0
        var faults = Faults()
        var lateGPU = false
    }

    /// The faults of the take up to one commit.
    private struct Faults: Sendable {
        var lateWakes = 0
        var missedDrawables = 0
        var lateCommits = 0
    }

    private struct Shown: Sendable {
        var epoch: Int
        var frame: Int
        var time: CFTimeInterval
        var faults: Faults
    }

    private struct Stretch: Sendable {
        var from: CFTimeInterval
        var to: CFTimeInterval
        var hidden: Bool
    }

    private var slots = [Slot](repeating: Slot(), count: capacity)
    private var faults = Faults()
    private var lastWake: CFTimeInterval?
    private var lastShown: Shown?
    private var stretch: Stretch?
    /// What the window said last of being seen.
    private(set) var isHidden = false
    private var closed = Counts()

    /// The counts of the take so far.
    var counts: Counts {
        var counts = closed
        if let stretch { Self.add(stretch, to: &counts) }
        return counts
    }

    /// Records a wake-up of the thread's clock.
    ///
    /// - Parameters:
    ///   - now: when it began, on the media clock.
    ///   - due: when it was asked for, when the clock says.
    ///   - interval: the time the clock leaves between two wake-ups.
    mutating func woke(at now: CFTimeInterval, due: CFTimeInterval?, interval: CFTimeInterval) {
        let afterDue = due.map { now - $0 > Self.lateAllowance } ?? false
        let afterLast = lastWake.map { now - $0 > interval + Self.lateAllowance } ?? false
        if afterDue || afterLast { faults.lateWakes += 1 }
        lastWake = now
    }

    /// Records a wake-up that found no drawable free.
    mutating func noDrawable() {
        faults.missedDrawables += 1
    }

    /// Records a frame as it is committed.
    ///
    /// - Parameters:
    ///   - frame: its number, which its reports name.
    ///   - epoch: the clock it belongs to, whose numbers it shares.
    ///   - now: when it was committed, on the media clock.
    ///   - deadline: when it had to be, when the clock says.
    ///   - expected: when it was drawn to be on screen.
    ///   - period: the time between two refreshes.
    mutating func committed(
        frame: Int, epoch: Int, at now: CFTimeInterval, deadline: CFTimeInterval?,
        expected: CFTimeInterval, period: CFTimeInterval
    ) {
        if let deadline, now > deadline { faults.lateCommits += 1 }
        slots[Self.slot(frame)] = Slot(
            epoch: epoch, frame: frame, period: period, committedAt: now,
            latch: expected - period, faults: faults
        )
    }

    /// Records the end of a frame's GPU work; `0` when there is none to tell.
    mutating func finishedGPU(frame: Int, epoch: Int, at end: CFTimeInterval) {
        let index = Self.slot(frame)
        guard end > 0, slots[index].frame == frame, slots[index].epoch == epoch else { return }
        closed.gpuLongest = max(closed.gpuLongest, end - slots[index].committedAt)
        slots[index].lateGPU = end > slots[index].latch
    }

    /// Records the display's report of a frame.
    ///
    /// - Parameter time: when it was shown, or `0` when it was not.
    /// - Returns: the cause, when this frame ends a held picture.
    @discardableResult
    mutating func reported(frame: Int, epoch: Int, presentedAt time: CFTimeInterval) -> Cause? {
        let slot = slots[Self.slot(frame)]
        guard slot.frame == frame, slot.epoch == epoch else { return nil }
        guard time > 0 else {
            // Before the first frame shown the card may not be up yet.
            guard lastShown != nil else { return nil }
            var open = stretch ?? Stretch(from: slot.committedAt, to: slot.committedAt, hidden: isHidden)
            open.to = max(open.to, slot.committedAt)
            stretch = open
            return nil
        }
        if let last = lastShown, time <= last.time { return nil }
        if var open = stretch {
            open.to = max(open.to, slot.committedAt)
            Self.add(open, to: &closed)
            stretch = nil
        }
        defer { lastShown = Shown(epoch: epoch, frame: frame, time: time, faults: slot.faults) }
        guard let last = lastShown, time - last.time > Self.heldAfter * slot.period else { return nil }
        if slot.faults.lateWakes > last.faults.lateWakes {
            closed.lateWake += 1
            return .lateWake
        }
        if slot.faults.missedDrawables > last.faults.missedDrawables {
            closed.noDrawable += 1
            return .noDrawable
        }
        if slot.faults.lateCommits > last.faults.lateCommits {
            closed.lateCommit += 1
            return .lateCommit
        }
        if slots.contains(where: { $0.epoch == epoch && $0.frame > last.frame && $0.frame <= frame && $0.lateGPU }) {
            closed.lateGPU += 1
            return .lateGPU
        }
        closed.shownLate += 1
        return .shownLate
    }

    /// Records what the window says of being seen.
    mutating func setHidden(_ hidden: Bool) {
        isHidden = hidden
        if hidden { stretch?.hidden = true }
    }

    /// A new clock, or a resume: nothing is held across it.
    mutating func restart() {
        if let stretch { Self.add(stretch, to: &closed) }
        stretch = nil
        lastShown = nil
        lastWake = nil
        for index in slots.indices { slots[index] = Slot() }
    }

    /// A new take. What the window says stays.
    mutating func reset() {
        stretch = nil
        restart()
        faults = Faults()
        closed = Counts()
    }

    private static func slot(_ frame: Int) -> Int {
        abs(frame % capacity)
    }

    private static func add(_ stretch: Stretch, to counts: inout Counts) {
        counts.unshownStretches += 1
        counts.unshownLongest = max(counts.unshownLongest, stretch.to - stretch.from)
        if stretch.hidden { counts.unshownHidden += 1 }
    }
}

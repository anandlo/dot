import QuartzCore

/// Why the visualizer's picture was held, judged from what a take already
/// reports: the thread's wake-ups and commits, and each frame's GPU end and
/// time on screen.
///
/// The picture is held when two frames shown one after the other are more than
/// ``heldAfter`` refreshes apart. Each such time is one ``Cause``.
///
/// The display takes a frame some refreshes before it shows it. How many, the
/// frames shown on time say, those shown no more than ``heldAfter`` refreshes
/// after the one before. The depth of one is the whole refreshes between the
/// end of its GPU work and the screen; the display needs no more than the
/// smallest depth of the last ``depthAge``, since after a hold the frames that
/// waited go out on time with refreshes to spare. So a frame could follow the
/// one shown last only if its GPU work ended before that one's showing, less
/// that depth less one refresh: the latch. (The moment a frame was drawn for
/// says nothing of this.)
///
/// The causes are not to be compared with the display link's, whose frames are
/// paced otherwise.
///
/// A value with no clock of its own. It keeps the last ``capacity`` frames in
/// storage made once; its caller guards it.
struct VisualizerHeldPictures: Sendable {
    enum Cause: Sendable, Equatable {
        /// A frame on the way to the one that ends the hold came back unshown:
        /// the card was not seen, which says nothing of the frames' timing.
        case unshown
        /// No frame with a GPU time was shown on time in the last
        /// ``depthAge``, or the frame that ends the hold has none.
        case undecided
        /// The frame that ends the hold was finished before the latch, so
        /// nothing the thread did kept it from the screen.
        case shownLate
        // It was not finished in time. The first of these that happened to the
        // frames after the one shown before, up to this one:
        /// A wake-up came more than ``lateAllowance`` after it was due, or
        /// after the one before and its interval.
        case lateWake
        /// A wake-up found no drawable free.
        case noDrawable
        /// A frame was committed after its deadline.
        case lateCommit
        /// None of those: the frame's GPU work ended after the latch with no
        /// fault of a wake-up or a commit to name.
        case lateGPU
    }

    struct Counts: Equatable, Sendable {
        var lateWake = 0
        var noDrawable = 0
        var lateCommit = 0
        var lateGPU = 0
        var shownLate = 0
        var undecided = 0
        var heldUnshown = 0
        /// How many times the picture was held with every frame on the way
        /// shown or unreported: the sum of the causes above.
        var held: Int { lateWake + noDrawable + lateCommit + lateGPU + shownLate + undecided }
        /// Held pictures over frames that came back unshown, in none of them.
        /// Runs of frames that came back unshown after one had been shown.
        var unshownStretches = 0
        /// The longest of them, from the commit of its first frame to that of
        /// the next one shown, or of its last one when none was, in seconds.
        var unshownLongest: CFTimeInterval = 0
        /// Those of them during which the window said it was hidden.
        var unshownHidden = 0
        /// The longest time from a commit to the end of its GPU work, in
        /// seconds.
        var commitToGPUEndLongest: CFTimeInterval = 0
    }

    static let lateAllowance: CFTimeInterval = 0.008
    static let heldAfter = 1.5
    /// Far more than the drawables a layer has, so a frame is still kept when
    /// its report comes.
    static let capacity = 16
    /// How long a frame shown on time goes on saying how deep the display is.
    static let depthAge: CFTimeInterval = 1
    /// Depths are kept apart up to this one; no layer queues so many frames.
    private static let depths = 16

    private struct Slot: Sendable {
        var epoch = -1
        var frame = -1
        var period: CFTimeInterval = 0
        var committedAt: CFTimeInterval = 0
        /// When its GPU work ended, or `0` while unknown.
        var gpuEnd: CFTimeInterval = 0
        var faults = Faults()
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
        /// The first and last of its frames reported so far.
        var firstFrame: Int
        var lastFrame: Int
        var from: CFTimeInterval
        var to: CFTimeInterval
        var hidden: Bool
    }

    private var slots = [Slot](repeating: Slot(), count: capacity)
    private var faults = Faults()
    private var lastWake: CFTimeInterval?
    private var lastShown: Shown?
    /// For each depth, when a frame of it was last shown on time.
    private var shownOnTimeAt = [CFTimeInterval](repeating: -.infinity, count: depths)
    private var withdrawn = false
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
    ///   - period: the time between two refreshes.
    mutating func committed(
        frame: Int, epoch: Int, at now: CFTimeInterval, deadline: CFTimeInterval?,
        period: CFTimeInterval
    ) {
        if let deadline, now > deadline { faults.lateCommits += 1 }
        slots[Self.slot(frame)] = Slot(
            epoch: epoch, frame: frame, period: period, committedAt: now, faults: faults
        )
    }

    /// Records the end of a frame's GPU work; `0` when there is none to tell.
    mutating func finishedGPU(frame: Int, epoch: Int, at end: CFTimeInterval) {
        let index = Self.slot(frame)
        guard end > 0, slots[index].frame == frame, slots[index].epoch == epoch else { return }
        closed.commitToGPUEndLongest = max(closed.commitToGPUEndLongest, end - slots[index].committedAt)
        slots[index].gpuEnd = end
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
            // Before the first frame shown the card may not be up yet, and
            // after the take was withdrawn its drops are the layer's removal.
            guard !withdrawn, let last = lastShown, frame > last.frame else { return nil }
            var open = stretch ?? Stretch(
                firstFrame: frame, lastFrame: frame, from: slot.committedAt, to: slot.committedAt, hidden: isHidden)
            open.firstFrame = min(open.firstFrame, frame)
            open.lastFrame = max(open.lastFrame, frame)
            open.to = max(open.to, slot.committedAt)
            stretch = open
            return nil
        }
        if let last = lastShown, time <= last.time { return nil }
        // A drop is reported at once and a shown frame only when it is on the
        // screen, so frames after this one may be known unshown by now.
        let spansUnshown = stretch.map { $0.firstFrame < frame } ?? false
        if spansUnshown, var open = stretch {
            let later = open.lastFrame > frame
            let after = open.to
            open.to = slot.committedAt
            Self.add(open, to: &closed)
            stretch = later
                ? Stretch(
                    firstFrame: open.lastFrame, lastFrame: open.lastFrame, from: after, to: after, hidden: isHidden)
                : nil
        }
        defer { lastShown = Shown(epoch: epoch, frame: frame, time: time, faults: slot.faults) }
        guard let last = lastShown else { return nil }
        guard time - last.time > Self.heldAfter * slot.period else {
            if slot.gpuEnd > 0 {
                let depth = Int(((time - slot.gpuEnd) / slot.period + 1e-6).rounded(.down))
                shownOnTimeAt[min(max(depth, 0), Self.depths - 1)] = time
            }
            return nil
        }
        let cause = cause(of: slot, after: last, spansUnshown: spansUnshown)
        switch cause {
        case .unshown: closed.heldUnshown += 1
        case .undecided: closed.undecided += 1
        case .shownLate: closed.shownLate += 1
        case .lateWake: closed.lateWake += 1
        case .noDrawable: closed.noDrawable += 1
        case .lateCommit: closed.lateCommit += 1
        case .lateGPU: closed.lateGPU += 1
        }
        return cause
    }

    /// Why the frame of `slot` did not follow `last` at the next refresh.
    private func cause(of slot: Slot, after last: Shown, spansUnshown: Bool) -> Cause {
        if spansUnshown { return .unshown }
        guard slot.gpuEnd > 0,
              let depth = shownOnTimeAt.firstIndex(where: { last.time - $0 <= Self.depthAge })
        else { return .undecided }
        if slot.gpuEnd < last.time + Double(1 - depth) * slot.period { return .shownLate }
        if slot.faults.lateWakes > last.faults.lateWakes { return .lateWake }
        if slot.faults.missedDrawables > last.faults.missedDrawables { return .noDrawable }
        if slot.faults.lateCommits > last.faults.lateCommits { return .lateCommit }
        return .lateGPU
    }

    /// Records that the take was taken back: its layer goes, and frames on
    /// their way to it come back unshown for that.
    mutating func withdraw() {
        withdrawn = true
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
        for index in shownOnTimeAt.indices { shownOnTimeAt[index] = -.infinity }
        withdrawn = false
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

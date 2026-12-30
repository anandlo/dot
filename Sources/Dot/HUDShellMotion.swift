import AppKit
import DotCore
import QuartzCore
import SwiftUI

/// Plays the island's motion on Core Animation, outside the main thread's frames.
///
/// The HUD keeps the springs that say where the card is, because the pointer,
/// the rail and the dismissal read them. This hands the same springs to the
/// render server ahead of time: the shape is put in motion before the card's
/// new content is laid out, so a slow layout delays the words and never the
/// shape.
///
/// The card's size moves in one of two ways. When the kind of card changes the
/// shell leads: the content is laid out at its final size at once and appears
/// inside the moving shape. When a card that is being read changes size SwiftUI
/// leads, because its header and its rows travel with the size, and the shell
/// takes the size SwiftUI draws on each of its frames.
@MainActor
final class HUDShellMotion {
    /// What the shape is doing.
    private enum Shape {
        /// Out of sight, in the notch.
        case away
        /// Standing on its rest.
        case resting
        /// Played by the render server until the given time.
        case playing(until: CFTimeInterval)
        /// Drawn from the size SwiftUI reports.
        case following
    }

    /// What the content is doing.
    private enum Content {
        case resting
        /// Hidden until the layout with this number has been drawn.
        case waiting(layout: Int, since: CFTimeInterval)
        case playing(until: CFTimeInterval)
    }

    /// The springs of the card's appearance, as the HUD holds them.
    struct Appearance {
        var emerge: DotCore.Spring
        var content: DotCore.Spring
        /// The crossfade that replaces the motion, when motion is reduced.
        var fade: HUDCrossfade?
        var departure: HUDMotionScore.Departure?
    }

    /// How long the words wait for their layout before they are shown anyway.
    static let longestWait: CFTimeInterval = 0.25

    let shell = HUDShellView(frame: .zero)
    /// Holds the hosting view, whose layer is SwiftUI's to write.
    let holder = HUDContentHolder(frame: .zero)

    private var shape: Shape = .away
    private var content: Content = .resting
    /// The card's size. The curve is the one SwiftUI springs the same card with,
    /// `spring(response: 0.34, dampingFraction: 0.86)`.
    private var width = DotCore.Spring(value: 0, target: 0, duration: 0.34, bounce: 0.14)
    private var height = DotCore.Spring(value: 0, target: 0, duration: 0.34, bounce: 0.14)
    private var scene: HUDEmergence.Scene?
    /// Counts the layouts the content has been asked for.
    private(set) var layout = 0
    private var drawnLayout = 0
    /// Whether the next change of the card's size is the shell's to animate.
    private(set) var leadsSize = false
    private var needsReplay = false
    /// The springs as the HUD last handed them over.
    private var current = Appearance(
        emerge: DotCore.Spring(value: 0, target: 0),
        content: DotCore.Spring(value: 0, target: 0)
    )
    /// The size SwiftUI last drew the content at.
    private var followed = CGSize.zero

    init() {
        shell.isHidden = true
    }

    // MARK: - What the HUD asks

    /// Whether the render server has nothing left to play and nothing waits.
    var isSettled: Bool {
        guard case .resting = content else { return false }
        switch shape {
        case .away, .playing: return false
        case .resting: return true
        case .following: return width.isResting && height.isResting
        }
    }

    /// Whether the words are hidden until their layout has been drawn.
    var contentWaits: Bool {
        if case .waiting = content { return true }
        return false
    }

    /// Starts a card's motion from the state of its springs.
    ///
    /// The caller has not written the model yet, and commits this before it
    /// does: a commit that follows a model write runs the layout first.
    ///
    /// - Parameters:
    ///   - appearance: the springs, already on their new targets.
    ///   - size: the card's new size, or `nil` to keep the size it has.
    ///   - scene: the panel's geometry and its notch.
    ///   - now: the moment the springs were advanced to.
    func lead(
        _ appearance: Appearance,
        to size: CGSize?,
        in scene: HUDEmergence.Scene,
        now: CFTimeInterval,
        keepsContent: Bool = false
    ) {
        self.scene = scene
        current = appearance
        // A card that comes from out of sight has no size to spring from.
        let arrives = if case .away = shape { true } else { false }
        shell.isHidden = false
        needsReplay = false
        if let size {
            layout += 1
            leadsSize = true
            aim(at: size, snapping: arrives || appearance.fade != nil)
            let sample = input(appearance, scene).sample()
            if keepsContent {
                // The words on the card stay until the commit carrying the new
                // layout replaces them, so there is no empty frame or fade from zero.
                content = .resting
                shell.place(sample, content: holder.backing)
            } else {
                content = .waiting(layout: layout, since: now)
                shell.place(hidden(sample), content: holder.backing)
            }
        }
        let score = HUDMotionScore(input(appearance, scene))
        shell.clip(true, holder.backing)
        shell.play(score, from: now)
        shape = .playing(until: now + score.duration)
        if size == nil {
            shell.play(score, from: now, content: holder.backing)
            content = .playing(until: now + score.duration)
        }
    }

    /// Says that the size of a card that stays up is about to change.
    ///
    /// The shell leads while the words are not up yet, and while a size it leads
    /// is still on its way. A card that already follows SwiftUI goes on
    /// following, because SwiftUI turns its own spring.
    ///
    /// - Parameters:
    ///   - appearance: the springs at this moment.
    ///   - size: the new size, which the caller writes to the model next.
    func sizeWillChange(_ appearance: Appearance, to size: CGSize) {
        guard size != CGSize(width: width.target, height: height.target) else { return }
        current = appearance
        // What SwiftUI drew last, until it reports the first step of the change.
        if case .following = shape {} else { followed = CGSize(width: width.value, height: height.value) }
        if case .following = shape {
            leadsSize = false
        } else if let fade = appearance.fade {
            leadsSize = !fade.isResting
        } else {
            leadsSize = appearance.content.value < 0.5
                || abs(width.value - width.target) >= 0.5 || abs(height.value - height.target) >= 0.5
        }
        aim(at: size, snapping: appearance.fade != nil)
        if leadsSize {
            // The layout this change asks for is committed before the next
            // frame, which is when the shape can turn without a jump.
            needsReplay = true
            return
        }
        shape = .following
        shell.clip(false, holder.backing)
    }

    /// Moves the size springs.
    func advance(by dt: Double) {
        width.advance(dt)
        height.advance(dt)
        if width.isResting { width.snap(to: width.target) }
        if height.isResting { height.snap(to: height.target) }
    }

    /// Runs once per frame of the HUD, after the springs have moved.
    ///
    /// - Parameters:
    ///   - appearance: the springs at this frame.
    ///   - now: the frame's time.
    func frame(_ appearance: Appearance, now: CFTimeInterval) {
        guard scene != nil else { return }
        current = appearance
        if needsReplay { replayShape(now: now) }
        if case .waiting(let layout, let since) = content,
           drawnLayout >= layout || now - since > Self.longestWait {
            showContent(appearance, now: now)
        }
        if case .following = shape, !appearance.emerge.isResting || appearance.fade?.isResting == false {
            drawFollowing()
        }
        if case .playing(let end) = content, now >= end { content = .resting }
        if case .playing(let end) = shape, now >= end, appearance.emerge.target > 0 {
            stand(appearance)
        }
    }

    /// Fades the words in now, whether or not their layout has been seen.
    func showContent(_ appearance: Appearance, now: CFTimeInterval) {
        guard contentWaits, let scene else { return }
        var appearance = appearance
        if appearance.fade != nil {
            var fade = HUDCrossfade(value: 0)
            fade.to(1)
            appearance.fade = fade
        }
        let score = HUDMotionScore(input(appearance, scene))
        shell.play(score, from: now, content: holder.backing)
        content = .playing(until: now + score.duration)
    }

    /// Goes on with the motion from where the springs are, in a scene that may
    /// have changed.
    ///
    /// - Parameters:
    ///   - appearance: the springs, with the departure that is still due.
    ///   - scene: the panel's geometry and its notch.
    ///   - now: the moment the springs were advanced to.
    func resume(_ appearance: Appearance, in scene: HUDEmergence.Scene, now: CFTimeInterval) {
        self.scene = scene
        current = appearance
        switch shape {
        case .away: return
        case .following: drawFollowing()
        case .resting, .playing: replayShape(now: now)
        }
        guard !contentWaits else { return }
        let score = HUDMotionScore(input(appearance, scene))
        shell.play(score, from: now, content: holder.backing)
        content = .playing(until: now + score.duration)
    }

    private func replayShape(now: CFTimeInterval) {
        guard let scene else { return }
        needsReplay = false
        let score = HUDMotionScore(input(current, scene))
        shell.clip(true, holder.backing)
        shell.play(score, from: now)
        shape = .playing(until: now + score.duration)
    }

    /// Puts the card on one state and leaves nothing playing. A test holds it
    /// there.
    func pin(_ appearance: Appearance, in scene: HUDEmergence.Scene) {
        self.scene = scene
        guard case .away = shape else {
            let sample = input(appearance, scene).sample()
            shell.place(sample)
            shell.place(contentWaits ? hidden(sample) : sample, content: holder.backing)
            shape = .playing(until: 0)
            if !contentWaits { content = .playing(until: 0) }
            return
        }
    }

    /// Puts the card out of sight, ready to be ordered front again.
    func putAway(in scene: HUDEmergence.Scene?) {
        guard let scene = scene ?? self.scene else { return }
        self.scene = scene
        needsReplay = false
        shape = .away
        content = .resting
        let gone = DotCore.Spring(value: 0, target: 0)
        let sample = input(Appearance(emerge: gone, content: gone), scene).sample()
        shell.place(sample)
        shell.place(sample, content: holder.backing)
        shell.clip(false, holder.backing)
    }

    /// Hands the card back to SwiftUI, which draws every surface but Black.
    func release() {
        guard !shell.isHidden else { return }
        shell.isHidden = true
        shape = .away
        content = .resting
        needsReplay = false
        leadsSize = false
        shell.clip(false, holder.backing)
        shell.place(whole, content: holder.backing)
    }

    /// Takes a card that SwiftUI was drawing.
    func take(_ appearance: Appearance, size: CGSize, in scene: HUDEmergence.Scene, now: CFTimeInterval) {
        shell.isHidden = false
        shape = .resting
        aim(at: size, snapping: true)
        resume(appearance, in: scene, now: now)
    }

    // MARK: - What SwiftUI reports

    /// Takes the size SwiftUI drew the content at, in the transaction it drew it.
    ///
    /// - Parameters:
    ///   - size: the size, part way through a change when SwiftUI animates one.
    ///   - layout: the number of the layout the content was built for.
    fileprivate func contentWasDrawn(size: CGSize, layout: Int) {
        drawnLayout = max(drawnLayout, layout)
        guard case .following = shape else { return }
        followed = size
        drawFollowing()
    }

    private func drawFollowing() {
        guard let scene, followed != .zero else { return }
        var state = input(current, scene)
        state.width.snap(to: followed.width)
        state.height.snap(to: followed.height)
        shell.place(state.sample())
    }

    // MARK: - Building blocks

    private func aim(at size: CGSize, snapping: Bool) {
        width.to(target: size.width)
        height.to(target: size.height)
        if snapping {
            width.snap(to: size.width)
            height.snap(to: size.height)
        }
    }

    private func input(_ appearance: Appearance, _ scene: HUDEmergence.Scene) -> HUDMotionScore.Input {
        HUDMotionScore.Input(
            emerge: appearance.emerge,
            content: appearance.content,
            width: width,
            height: height,
            scene: scene,
            fade: appearance.fade,
            departure: appearance.departure
        )
    }

    /// Takes the clip and the finished animations off a card that has arrived.
    private func stand(_ appearance: Appearance) {
        guard let scene, case .resting = content else { return }
        shape = .resting
        shell.place(input(appearance, scene).sample())
        shell.clip(false, holder.backing)
        shell.place(whole, content: holder.backing)
    }

    private func hidden(_ sample: HUDMotionScore.Sample) -> HUDMotionScore.Sample {
        var sample = sample
        sample.contentOpacity = 0
        return sample
    }

    private var whole: HUDMotionScore.Sample {
        HUDMotionScore.Sample(
            time: 0,
            shape: HUDEmergence.Shape(card: .zero, cornerRadius: 0, neck: nil, mix: 1),
            shellOpacity: 1,
            contentOpacity: 1,
            contentScale: 1,
            contentOffsetY: 0,
            cardCentre: .zero
        )
    }
}

/// The view that holds the card's content, in the shell's coordinates.
final class HUDContentHolder: NSView {
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("HUDContentHolder is built in code")
    }

    /// The layer the content's fade is written to. A view that asked for a layer
    /// has one from then on.
    var backing: CALayer {
        guard let layer else { preconditionFailure("the content holder lost its layer") }
        return layer
    }
}

/// Reports the size SwiftUI draws the card's content at on each of its frames.
///
/// The size is animatable data, so a change SwiftUI springs is reported at every
/// step of the spring, inside the update that draws the content at that step.
struct HUDShellFollower: View, Animatable {
    var size: CGSize
    let layout: Int
    let motion: HUDShellMotion

    nonisolated var animatableData: CGSize.AnimatableData {
        get { size.animatableData }
        set { size.animatableData = newValue }
    }

    var body: some View {
        // Layers, not view state: this writes them in the commit that draws the
        // content at this size.
        let _ = motion.contentWasDrawn(size: size, layout: layout)
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }
}

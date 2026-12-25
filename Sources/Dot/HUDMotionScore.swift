import CoreGraphics
import DotCore
import Foundation

/// The keyframes the island's shape, size, shadow and content follow on Core
/// Animation.
///
/// The springs the HUD advances on the main thread are sampled here ahead of
/// time, so the render server can play the motion while the main thread is busy.
/// A score is a value, baked from the state of the springs at one moment: it
/// touches no layer, no clock and no AppKit.
struct HUDMotionScore: Equatable {
    /// One frame of the card, in the panel's coordinates with y down.
    struct Sample: Equatable {
        /// Seconds since the score's start.
        var time: Double
        var shape: HUDEmergence.Shape
        /// The opacity of the shape. It is `1` except in the reduced-motion fade.
        var shellOpacity: Double
        var contentOpacity: Double
        var contentScale: Double
        /// How far below its place the content is drawn, in points.
        var contentOffsetY: Double
        /// The point the content scales about, which is the centre of the card
        /// at rest.
        var cardCentre: CGPoint
    }

    /// The order to go home that a departing card's shape is given part way
    /// through the score, once its words have faded.
    struct Departure: Equatable {
        /// Seconds from the start of the score.
        var delay: Double
        var duration = 0.45
    }

    /// The state a score is baked from.
    struct Input {
        var emerge: Spring
        var content: Spring
        var width: Spring
        var height: Spring
        var scene: HUDEmergence.Scene
        /// The crossfade that replaces the motion when motion is reduced, or
        /// `nil` when it is not.
        var fade: HUDCrossfade?
        var departure: Departure?

        /// The card's size at this moment, from its springs.
        var size: CGSize {
            CGSize(width: max(0, width.value), height: max(0, height.value))
        }

        /// The card as this state draws it.
        func sample(at time: Double = 0) -> Sample {
            let size = size
            let rest = HUDEmergence.Rest(
                rect: CGRect(
                    x: (scene.panelWidth - size.width) / 2,
                    y: scene.cardTopInset,
                    width: size.width,
                    height: size.height
                ),
                cornerRadius: HUDTheme.cornerRadius
            )
            let progress = HUDEmergence.progress(emerge.value, reduceMotion: fade != nil)
            let amount = fade == nil ? min(max(content.value, 0), 1) : 1
            let shown = fade?.value ?? 1
            return Sample(
                time: time,
                shape: HUDEmergence.shape(progress: progress, source: scene.source, rest: rest),
                shellOpacity: shown,
                contentOpacity: shown * HUDEmergence.contentOpacity(content: amount, progress: progress),
                contentScale: 0.99 + 0.01 * amount,
                contentOffsetY: (1 - amount) * 6,
                cardCentre: CGPoint(x: rest.rect.midX, y: rest.rect.midY)
            )
        }

        fileprivate var isResting: Bool {
            guard departure == nil else { return false }
            let sized = width.isResting && height.isResting
            if let fade { return sized && fade.isResting }
            return sized && emerge.isResting && content.isResting
        }

        fileprivate mutating func advance(_ dt: Double) {
            if var pending = departure {
                if pending.delay > dt {
                    pending.delay -= dt
                    departure = pending
                    emerge.advance(dt)
                } else {
                    emerge.advance(pending.delay)
                    emerge.to(target: 0, duration: pending.duration, bounce: 0)
                    emerge.advance(dt - pending.delay)
                    departure = nil
                }
            } else {
                emerge.advance(dt)
            }
            content.advance(dt)
            width.advance(dt)
            height.advance(dt)
            fade?.advance(dt)
        }

        fileprivate mutating func settle() {
            if departure != nil { emerge.to(target: 0) }
            departure = nil
            emerge.snap(to: emerge.target)
            content.snap(to: content.target)
            width.snap(to: width.target)
            height.snap(to: height.target)
            if let target = fade?.target { fade?.snap(to: target) }
        }
    }

    /// The time between two samples.
    static let interval = 1.0 / 120.0
    /// The longest a score may run before it is put on its end.
    static let longest = 1.5

    let samples: [Sample]
    /// The last sample, where every spring is on its target.
    let end: Sample

    /// How long the score runs, in seconds.
    var duration: Double { end.time }

    /// The times of the samples as fractions of the duration. Every animation
    /// of the score reads them.
    let keyTimes: [NSNumber]

    /// Bakes the motion from the state of the springs to their rest.
    ///
    /// Each spring is integrated once, from sample to sample, so the cost grows
    /// with the length of the motion rather than with its square.
    ///
    /// - Parameter input: the springs and the geometry at the start.
    init(_ input: Input) {
        var state = input
        var samples = [state.sample()]
        let steps = Int((Self.longest / Self.interval).rounded())
        samples.reserveCapacity(steps + 1)
        var index = 0
        while !state.isResting, index < steps {
            index += 1
            state.advance(Self.interval)
            if state.isResting || index == steps { state.settle() }
            samples.append(state.sample(at: Double(index) * Self.interval))
        }
        if index == 0 {
            state.settle()
            samples = [state.sample()]
        }
        self.samples = samples
        end = samples[samples.count - 1]
        let total = max(end.time, 1e-9)
        keyTimes = samples.map { NSNumber(value: $0.time / total) }
    }

    /// How long a departing card's shape waits for its words to fade.
    ///
    /// - Parameter content: the content's spring, already on its way out.
    /// - Returns: the first moment the content is under `0.05`, and never more
    ///   than 0.12 s.
    static func departureDelay(content: Spring) -> Double {
        let longest = 0.12
        let step = 1.0 / 480.0
        var content = content
        var time = 0.0
        while content.value >= 0.05, time < longest {
            content.advance(step)
            time += step
        }
        return min(time, longest)
    }
}

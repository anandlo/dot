import CoreGraphics
import Foundation
import os

/// The two controls on the plate that can hold keyboard focus.
///
/// Focus works the same way a pointer at the control's centre does: the plate
/// answers where the control is, not what the control does. The two cases are
/// separate because the control and the copy button sit in different places.
enum AboutFocusTarget: String, CaseIterable, Sendable {
    case update
    case copy
}

/// Where the update check is in time.
///
/// Each case carries the milliseconds since that state began. A result that
/// arrives while the checking fronts are still alive also carries the checking
/// elapsed at the moment it arrived, so the fronts finish their own schedule
/// instead of being cut, and a failure can fade them out from where they were.
enum AboutUpdatePhase: Equatable, Sendable {
    case idle
    case checking(elapsed: Double)
    case upToDate(elapsed: Double, frontsElapsed: Double?)
    case available(elapsed: Double, frontsElapsed: Double?)
    case unreachable(elapsed: Double, frontsElapsed: Double?)

    /// The elapsed milliseconds of an active result, or `nil` for idle.
    var elapsed: Double? {
        switch self {
        case .idle: nil
        case .checking(let elapsed),
             .upToDate(let elapsed, _),
             .available(let elapsed, _),
             .unreachable(let elapsed, _):
            elapsed
        }
    }

    /// The checking elapsed at the moment the result arrived, if a check ran.
    var frontsElapsed: Double? {
        switch self {
        case .upToDate(_, let fronts),
             .available(_, let fronts),
             .unreachable(_, let fronts):
            fronts
        case .idle, .checking:
            nil
        }
    }

    /// Whether a request is in flight.
    var isChecking: Bool {
        if case .checking = self { return true }
        return false
    }
}

// MARK: - Input

/// One expanding damped acoustic ripple on the About plate.
struct AboutRipple: Equatable, Sendable {
    var origin: CGPoint
    var elapsed: Double
}

/// An event-anchored ripple on the monotonic clock.
struct AboutRippleAnchor: Equatable, Sendable {
    var origin: CGPoint
    var startedAt: Double
}

/// The corner disc's sprung centre and velocity while it keeps the pointer
/// company, in plate-local points and points per second.
struct AboutCompanionState: Equatable, Sendable {
    var centre: CGPoint
    var velocity: CGVector
}

/// Everything the plate's motion is a function of.
///
/// The struct holds no clock, no pointer and no window: a render and the live
/// page build the same value, and the live page keeps its clock and its spring
/// outside the model so the same input always draws the same frame.
struct AboutMotionInput: Equatable, Sendable {
    /// Milliseconds since the entrance began, or `nil` once it is settled.
    var entranceElapsed: Double?
    /// The already-sprung pointer in plate-local points, origin at the plate's
    /// top-left. During an exit this holds the centre the patch is leaving.
    var pointer: CGPoint?
    /// Milliseconds since the pointer left, while the patch fades. `nil` while
    /// the pointer is on the plate or once the fade is over.
    var pointerExitElapsed: Double?
    /// The patch's strength, zero through one. The live clock ramps it down on
    /// an exit and back up on a re-entry; a sampled frame leaves it at one.
    var pointerAmplitude: Double
    /// Whether the pointer's spring has finished travelling. A held patch
    /// whose spring has settled does not need a clock.
    var pointerSettled: Bool
    /// The row the pointer or the keyboard is on, 0 through 6.
    var engagedRow: Int?
    /// Milliseconds since that row was engaged. `nil` means it has been engaged
    /// long enough to be settled.
    var engagedElapsed: Double?
    /// The row that was engaged just before the current one, while it fades.
    var releasedRow: Int?
    /// Milliseconds since that row was released.
    var releasedElapsed: Double?
    /// The control that holds keyboard focus, if any.
    var focusedControl: AboutFocusTarget?
    /// The update check's phase and elapsed time.
    var update: AboutUpdatePhase
    /// Live click ripples on the plate.
    var ripples: [AboutRipple]
    /// Whether the person asked for stillness.
    var reduceMotion: Bool
    /// The corner disc's sprung state while it is away from its corner, or
    /// `nil` while it is parked.
    var companion: AboutCompanionState?
    /// Whether the companion's spring has finished travelling.
    var companionSettled: Bool

    init(
        entranceElapsed: Double? = nil,
        pointer: CGPoint? = nil,
        pointerExitElapsed: Double? = nil,
        pointerAmplitude: Double = 1,
        pointerSettled: Bool = true,
        engagedRow: Int? = nil,
        engagedElapsed: Double? = nil,
        releasedRow: Int? = nil,
        releasedElapsed: Double? = nil,
        focusedControl: AboutFocusTarget? = nil,
        update: AboutUpdatePhase = .idle,
        ripples: [AboutRipple] = [],
        reduceMotion: Bool = false,
        companion: AboutCompanionState? = nil,
        companionSettled: Bool = true
    ) {
        self.entranceElapsed = entranceElapsed
        self.pointer = pointer
        self.pointerExitElapsed = pointerExitElapsed
        self.pointerAmplitude = pointerAmplitude
        self.pointerSettled = pointerSettled
        self.engagedRow = engagedRow
        self.engagedElapsed = engagedElapsed
        self.releasedRow = releasedRow
        self.releasedElapsed = releasedElapsed
        self.focusedControl = focusedControl
        self.update = update
        self.ripples = ripples
        self.reduceMotion = reduceMotion
        self.companion = companion
        self.companionSettled = companionSettled
    }
}

// MARK: - Output

/// One group of content on its way in.
struct AboutContentMotion: Equatable, Sendable {
    var offset: CGPoint
    var opacity: Double

    static let settled = AboutContentMotion(offset: .zero, opacity: 1)
}

/// One of the seven rows, in the state its motion wants to draw.
struct AboutRowMotion: Equatable, Sendable {
    var contentOffset: CGPoint
    var contentOpacity: Double
    /// The 9 percent ink behind the row.
    var fillOpacity: Double
    /// The link arrow or action chevron's travel.
    var accentOffset: CGPoint
    /// One opacity per dot under the trailing group, left to right.
    var dotOpacities: [Double]

    static let settled = AboutRowMotion(
        contentOffset: .zero,
        contentOpacity: 1,
        fillOpacity: 0,
        accentOffset: .zero,
        dotOpacities: Array(repeating: 0, count: AboutMotion.Matrix.rowDotCount)
    )
}

/// One lit point of the matrix lattice.
struct AboutMatrixDot: Equatable, Sendable {
    /// The lattice point the dot belongs to.
    var x: Double
    var y: Double
    /// Zero through one, after every contribution and the text knockout.
    var energy: Double
    /// How far the ripples carry the dot from its lattice point, in points.
    var offsetX: Double = 0
    var offsetY: Double = 0
    /// How much the ripples grow or shrink the dot's radius, in points.
    var radiusDelta: Double = 0

    /// The radius the dot is drawn at: the energy's growth plus the ripples'.
    var radius: Double {
        (AboutMotion.Matrix.dotDiameter + AboutMotion.Matrix.dotGrowth * energy) / 2 + radiusDelta
    }
}

/// The matrix direction's dots and its update packet.
struct AboutMatrixMotion: Equatable, Sendable {
    var dots: [AboutMatrixDot]
    /// The two-column packet between the status line and the disc.
    var packetOpacity: Double

    static let resting = AboutMatrixMotion(dots: [], packetOpacity: 0)
}

/// Every value the page needs to draw one frame.
struct AboutMotionPresentation: Equatable, Sendable {
    var discOffset: CGPoint
    var title: AboutContentMotion
    var update: AboutContentMotion
    var colophon: AboutContentMotion
    var rows: [AboutRowMotion]
    var matrix: AboutMatrixMotion
    /// The corner disc, parked or keeping the pointer company.
    var companion: AboutCompanionPose

    static let rowCount = 7
}

/// The corner disc as it is drawn in one frame.
///
/// Parked, it is the 66 point porcelain disc in its corner. Away from the
/// corner it shrinks with distance, stretches along its velocity while it is
/// small, and crossfades into a white dot that is composited with a
/// difference blend over everything on the plate. The matrix cuts its hole
/// from the same pose, so the hole and the disc cannot disagree.
struct AboutCompanionPose: Equatable, Sendable {
    /// The centre, in plate-local points.
    var centre: CGPoint
    /// The diameter of the circle whose area the stretched ellipse keeps.
    var diameter: CGFloat
    /// The ellipse's major over minor axis, one or more.
    var stretch: CGFloat
    /// The direction of the major axis, in radians.
    var angle: CGFloat
    /// Zero draws the porcelain disc, one the white difference dot.
    var inversion: Double

    var majorAxis: CGFloat { diameter * stretch.squareRoot() }
    var minorAxis: CGFloat { diameter / stretch.squareRoot() }

    /// Whether a plate point lies inside the ellipse.
    func contains(_ point: CGPoint) -> Bool {
        let a = majorAxis / 2
        let b = minorAxis / 2
        guard a > 0, b > 0 else { return false }
        let dx = point.x - centre.x
        let dy = point.y - centre.y
        let u = dx * cos(angle) + dy * sin(angle)
        let v = -dx * sin(angle) + dy * cos(angle)
        return (u * u) / (a * a) + (v * v) / (b * b) < 1
    }

    /// The ellipse as a path in plate-local points.
    var cgPath: CGPath {
        let rect = CGRect(
            x: -majorAxis / 2,
            y: -minorAxis / 2,
            width: majorAxis,
            height: minorAxis
        )
        var transform = CGAffineTransform(translationX: centre.x, y: centre.y)
            .rotated(by: angle)
        return CGPath(ellipseIn: rect, transform: &transform)
    }
}

/// The part of the page outside the matrix leaf.
struct AboutContentPresentation: Equatable, Sendable {
    var discOffset: CGPoint
    var title: AboutContentMotion
    var update: AboutContentMotion
    var colophon: AboutContentMotion
    var rows: [AboutRowMotion]
}

// MARK: - Easing

/// The timing curves the model is allowed to use.
///
/// `easeOut` is the cubic `1 - (1 - t)^3`, not a bezier approximation:
/// it starts at the same slope as the usual ease-out and settles without an
/// overshoot. `easeInOut` is the smoothstep cubic `t^2 (3 - 2t)`.
enum AboutEasing {
    static func clamp(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }

    static func linear(_ t: Double) -> Double {
        clamp(t)
    }

    static func easeOut(_ t: Double) -> Double {
        let c = clamp(t)
        return 1 - pow(1 - c, 3)
    }

    static func easeInOut(_ t: Double) -> Double {
        let c = clamp(t)
        return c * c * (3 - 2 * c)
    }

    static func smoothstep(_ edge0: Double, _ edge1: Double, _ value: Double) -> Double {
        guard edge1 > edge0 else { return value < edge0 ? 0 : 1 }
        let t = clamp((value - edge0) / (edge1 - edge0))
        return t * t * (3 - 2 * t)
    }
}

// MARK: - Spring

/// A deterministic damped spring for position and velocity.
///
/// The step is the closed-form solution of the damped oscillator, not an Euler
/// integration: the same elapsed time gives the same position whether it was
/// reached in one step or four hundred, which is what lets the live view and
/// the clip renderer agree frame for frame.
struct AboutSpring: Equatable, Sendable {
    /// The undamped period in seconds, the same meaning SwiftUI gives response.
    var response: Double
    /// One is critical damping, below one overshoots.
    var dampingFraction: Double

    init(response: Double, dampingFraction: Double) {
        self.response = response
        self.dampingFraction = dampingFraction
    }

    /// One axis advanced by `dt` seconds toward `target`.
    func step(
        position: Double,
        velocity: Double,
        target: Double,
        dt: Double
    ) -> (position: Double, velocity: Double) {
        guard dt > 0, response > 0 else { return (position, velocity) }
        let x = position - target
        let v = velocity
        let omega = 2 * Double.pi / response
        let zeta = max(dampingFraction, 0)
        let decay = exp(-zeta * omega * dt)
        if zeta < 1 {
            let damped = omega * sqrt(1 - zeta * zeta)
            let cosine = cos(damped * dt)
            let sine = sin(damped * dt)
            let a = x
            let b = (v + zeta * omega * x) / damped
            let nextX = decay * (a * cosine + b * sine)
            let nextV = decay * (v * cosine - ((zeta * omega * v + omega * omega * x) / damped) * sine)
            return (nextX + target, nextV)
        }
        if zeta == 1 {
            let nextX = (x + (v + omega * x) * dt) * decay
            let nextV = (v - omega * (v + omega * x) * dt) * decay
            return (nextX + target, nextV)
        }
        let root = omega * sqrt(zeta * zeta - 1)
        let slow = -zeta * omega + root
        let fast = -zeta * omega - root
        let c1 = (v - fast * x) / (slow - fast)
        let c2 = x - c1
        let slowTerm = c1 * exp(slow * dt)
        let fastTerm = c2 * exp(fast * dt)
        return (slowTerm + fastTerm + target, slowTerm * slow + fastTerm * fast)
    }

    /// Both axes advanced by the same time toward the same target point.
    func step(
        position: CGPoint,
        velocity: CGVector,
        target: CGPoint,
        dt: Double
    ) -> (position: CGPoint, velocity: CGVector) {
        let x = step(position: position.x, velocity: velocity.dx, target: target.x, dt: dt)
        let y = step(position: position.y, velocity: velocity.dy, target: target.y, dt: dt)
        return (
            CGPoint(x: x.position, y: y.position),
            CGVector(dx: x.velocity, dy: y.velocity)
        )
    }

    /// One axis at `seconds` after an anchor, without stepping.
    func value(
        at seconds: Double,
        position: Double,
        velocity: Double,
        target: Double
    ) -> Double {
        step(position: position, velocity: velocity, target: target, dt: seconds).position
    }

    /// One axis's velocity at `seconds` after an anchor.
    func velocity(
        at seconds: Double,
        position: Double,
        velocity: Double,
        target: Double
    ) -> Double {
        step(position: position, velocity: velocity, target: target, dt: seconds).velocity
    }

    /// Both axes at `seconds` after an anchor.
    func value(
        at seconds: Double,
        position: CGPoint,
        velocity: CGVector,
        target: CGPoint
    ) -> (position: CGPoint, velocity: CGVector) {
        step(position: position, velocity: velocity, target: target, dt: seconds)
    }

    /// A conservative time after which both axes are inside the settle
    /// thresholds, in seconds from the anchor.
    ///
    /// The settle test is the same radial one `AboutPointerTimeline.isSettled`
    /// uses: 0.25 points of distance and 1 point per second of speed. The bound
    /// is the oscillator's envelope, not a frame-by-frame test:
    /// `|x| <= e^(-zeta*omega*t) * (|x0| + |v0|/omega_d)`. The larger of the
    /// position and velocity bounds is used, plus 20 ms of margin.
    func settleTime(position: Double, velocity: Double, target: Double) -> Double {
        settleTime(distance: abs(position - target), speed: abs(velocity))
    }

    /// The same deadline for a two-axis state, measured radially.
    ///
    /// Two axes each 0.20 points away are 0.28 points from the target, which is
    /// not settled, so their deadline must not be zero.
    func settleTime(distance: Double, speed: Double) -> Double {
        if distance < 0.25 && speed < 1 { return 0 }
        guard response > 0 else { return 0 }
        let omega = 2 * Double.pi / response
        let zeta = max(dampingFraction, 0.0001)
        let damped = zeta < 1 ? omega * sqrt(1 - zeta * zeta) : omega
        let decay = zeta * omega
        guard decay > 0 else { return 1 }
        let positionEnvelope = distance + speed / max(damped, 0.0001)
        let velocityEnvelope = speed + omega * positionEnvelope
        let positionTime = log(max(positionEnvelope, 0.25) / 0.25) / decay
        // The velocity envelope carries an extra factor of omega, so the
        // deadline aims at half the speed threshold to stay conservative.
        let velocityTime = log(max(velocityEnvelope, 0.5) / 0.5) / decay
        return max(positionTime, velocityTime) + 0.02
    }

    /// A time after which a two-axis state stays within `distance` points of
    /// its target and below `speed` points per second, in seconds from the
    /// anchor.
    ///
    /// The bound holds for every damping. An underdamped axis is bounded by
    /// its whole amplitude, `sqrt(a^2 + b^2) e^(-zeta omega t)`; a critically
    /// damped one by `(|a| + |b| t) e^(-omega t)`, whose polynomial factor the
    /// envelope in ``settleTime(distance:speed:)`` leaves out, so a critically
    /// damped spring would otherwise be called settled while it still moves;
    /// an overdamped one by its two terms on the slower root.
    func boundedSettleTime(
        position: CGPoint,
        velocity: CGVector,
        target: CGPoint,
        distance: Double = 0.25,
        speed: Double = 1
    ) -> Double {
        guard response > 0 else { return 0 }
        let x0 = (Double(position.x - target.x), Double(position.y - target.y))
        let v0 = (Double(velocity.dx), Double(velocity.dy))
        let omega = 2 * Double.pi / response
        let zeta = max(dampingFraction, 0.0001)
        func norm(_ a: Double, _ b: Double) -> Double { (a * a + b * b).squareRoot() }

        if zeta < 1 {
            let damped = omega * (1 - zeta * zeta).squareRoot()
            let bx = (v0.0 + zeta * omega * x0.0) / damped
            let by = (v0.1 + zeta * omega * x0.1) / damped
            let dx = -(zeta * omega * v0.0 + omega * omega * x0.0) / damped
            let dy = -(zeta * omega * v0.1 + omega * omega * x0.1) / damped
            let positionAmplitude = (x0.0 * x0.0 + bx * bx + x0.1 * x0.1 + by * by).squareRoot()
            let velocityAmplitude = (v0.0 * v0.0 + dx * dx + v0.1 * v0.1 + dy * dy).squareRoot()
            let rate = zeta * omega
            let positionTime = max(0, log(max(positionAmplitude, distance) / distance) / rate)
            let velocityTime = max(0, log(max(velocityAmplitude, speed) / speed) / rate)
            return max(positionTime, velocityTime)
        }

        if zeta == 1 {
            // x(t) = (a + b t) e^(-wt), v(t) = (c + d t) e^(-wt).
            let a = norm(x0.0, x0.1)
            let b = norm(v0.0 + omega * x0.0, v0.1 + omega * x0.1)
            let c = norm(v0.0, v0.1)
            let d = omega * b
            return max(
                Self.lastCrossing(p: a, q: b, rate: omega, threshold: distance),
                Self.lastCrossing(p: c, q: d, rate: omega, threshold: speed)
            )
        }

        let root = omega * (zeta * zeta - 1).squareRoot()
        let slow = -zeta * omega + root
        let fast = -zeta * omega - root
        func terms(_ x: Double, _ v: Double) -> (Double, Double) {
            let c1 = (v - fast * x) / (slow - fast)
            return (c1, x - c1)
        }
        let tx = terms(x0.0, v0.0)
        let ty = terms(x0.1, v0.1)
        let positionAmplitude = norm(abs(tx.0) + abs(tx.1), abs(ty.0) + abs(ty.1))
        let velocityAmplitude = norm(
            abs(tx.0 * slow) + abs(tx.1 * fast),
            abs(ty.0 * slow) + abs(ty.1 * fast)
        )
        let rate = -slow
        let positionTime = max(0, log(max(positionAmplitude, distance) / distance) / rate)
        let velocityTime = max(0, log(max(velocityAmplitude, speed) / speed) / rate)
        return max(positionTime, velocityTime)
    }

    /// The last time `(p + q t) e^(-rate t)` equals `threshold`, or zero when
    /// it never exceeds it after the start.
    ///
    /// The function rises until `1 / rate - p / q` and falls after it, so the
    /// answer is a bisection on the falling side.
    private static func lastCrossing(p: Double, q: Double, rate: Double, threshold: Double) -> Double {
        func value(_ t: Double) -> Double { (p + q * t) * exp(-rate * t) }
        let peak = q > 0 ? max(0, 1 / rate - p / q) : 0
        guard value(peak) > threshold else { return 0 }
        var low = peak
        var high = max(peak, 1 / rate) + 1 / rate
        while value(high) > threshold { high *= 2 }
        for _ in 0..<48 {
            let middle = (low + high) / 2
            if value(middle) > threshold { low = middle } else { high = middle }
        }
        return high
    }
}

// MARK: - Companion timeline

/// The corner disc leaving its corner to keep the pointer company.
///
/// The disc departs on the travel spring, critically damped so the trip from
/// the corner never swings past the pointer it is heading for. Once it has
/// reached the pointer it follows on the tighter follow spring. When the
/// pointer leaves, the window resigns key or the page goes, it returns on the
/// critically damped return spring. Every change re-anchors from the presented
/// position and velocity, so a retarget never jumps and never loses speed;
/// the one exception is the return, which limits the speed that would carry
/// the disc past its corner (see ``returnHome(at:)``).
struct AboutCompanionTimeline: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case travel
        case follow
        case returning
    }

    static let travelSpring = AboutSpring(response: 0.30, dampingFraction: 1.0)
    static let followSpring = AboutSpring(response: 0.18, dampingFraction: 0.90)
    static let returnSpring = AboutSpring(response: 0.36, dampingFraction: 1.0)
    /// The travel ends once the disc's centre is this close to the pointer:
    /// the hotspot is then inside the 14 point dot.
    static let arrivalRadius: CGFloat = 7

    /// The parked centre the disc leaves from and returns to.
    var home: CGPoint
    var position: CGPoint
    var velocity: CGVector
    var target: CGPoint
    var anchorTime: Double
    var phase: Phase
    /// The moment the current anchor is within 0.25 points and 1 point per
    /// second of its target, from ``AboutSpring/boundedSettleTime(position:velocity:target:distance:speed:)``.
    private(set) var deadline: Double

    /// Leaves the corner for `point` at `time`.
    init(home: CGPoint, toward point: CGPoint, at time: Double) {
        self.home = home
        position = home
        velocity = .zero
        target = point
        anchorTime = time
        phase = .travel
        deadline = time
        deadline = settleDeadline(from: time)
    }

    var spring: AboutSpring {
        switch phase {
        case .travel: Self.travelSpring
        case .follow: Self.followSpring
        case .returning: Self.returnSpring
        }
    }

    /// The presented centre and velocity at `time`. From the deadline on the
    /// disc sits exactly on its target.
    func sprung(at time: Double) -> (position: CGPoint, velocity: CGVector) {
        guard time < deadline else { return (target, .zero) }
        return spring.value(
            at: max(0, time - anchorTime) / 1000,
            position: position,
            velocity: velocity,
            target: target
        )
    }

    /// Whether the disc has stopped moving.
    func isSettled(at time: Double) -> Bool { time >= deadline }

    /// Whether the disc is back in its corner and still.
    func isParked(at time: Double) -> Bool {
        phase == .returning && time >= deadline
    }

    /// The deadline the pause loop sleeps to.
    func settleDeadline() -> Double { deadline }

    /// Retargets to the pointer from the presented state.
    ///
    /// A disc on its way home turns back on the travel spring; a travelling
    /// disc that has reached the pointer switches to the follow spring.
    mutating func follow(_ point: CGPoint, at time: Double) {
        let state = sprung(at: time)
        switch phase {
        case .returning:
            phase = .travel
        case .travel:
            let fromOld = hypot(state.position.x - target.x, state.position.y - target.y)
            let fromNew = hypot(state.position.x - point.x, state.position.y - point.y)
            if min(fromOld, fromNew) <= Self.arrivalRadius { phase = .follow }
        case .follow:
            break
        }
        position = state.position
        velocity = state.velocity
        target = point
        anchorTime = time
        deadline = settleDeadline(from: time)
    }

    /// Sends the disc home from the presented state.
    ///
    /// The velocity is kept, except the part of it on either axis that is
    /// heading home faster than the return spring's own rate. A critically
    /// damped spring whose velocity points at its target faster than `omega`
    /// times the remaining distance crosses the target before it settles; at
    /// exactly that speed it only decays, so the disc never passes its corner
    /// and swells back with no overshoot.
    mutating func returnHome(at time: Double) {
        let state = sprung(at: time)
        let omega = 2 * Double.pi / Self.returnSpring.response
        func limited(_ velocity: Double, offset: Double) -> Double {
            guard offset * velocity < 0, abs(velocity) > omega * abs(offset) else { return velocity }
            return -omega * offset
        }
        position = state.position
        velocity = CGVector(
            dx: limited(state.velocity.dx, offset: state.position.x - home.x),
            dy: limited(state.velocity.dy, offset: state.position.y - home.y)
        )
        target = home
        phase = .returning
        anchorTime = time
        deadline = settleDeadline(from: time)
    }

    private func settleDeadline(from time: Double) -> Double {
        time + spring.boundedSettleTime(
            position: position,
            velocity: velocity,
            target: target
        ) * 1000
    }
}

// MARK: - Pointer timeline

/// One pointer patch anchored in time.
///
/// A move captures the presented position and velocity at the event's time and
/// springs from there to the new point. An exit ramps the amplitude to zero
/// over 180 ms; a re-entry during the fade springs from the current position
/// and ramps the amplitude back up instead of jumping to full strength.
struct AboutPointerTimeline: Equatable, Sendable {
    var position: CGPoint
    var velocity: CGVector
    var target: CGPoint
    var anchorTime: Double
    var amplitudeFrom: Double
    var amplitudeTo: Double
    var amplitudeTime: Double
    var spring: AboutSpring

    static let fadeDuration: Double = 180
    static let settleDistance: Double = 0.25
    static let settleSpeed: Double = 1

    init(
        point: CGPoint,
        at time: Double,
        spring: AboutSpring = AboutSpring(response: 0.23, dampingFraction: 0.90)
    ) {
        position = point
        velocity = .zero
        target = point
        anchorTime = time
        amplitudeFrom = 1
        amplitudeTo = 1
        amplitudeTime = time
        self.spring = spring
    }

    func sprung(at time: Double) -> (position: CGPoint, velocity: CGVector) {
        spring.value(
            at: max(0, time - anchorTime) / 1000,
            position: position,
            velocity: velocity,
            target: target
        )
    }

    func amplitude(at time: Double) -> Double {
        guard amplitudeFrom != amplitudeTo else { return amplitudeTo }
        let progress = AboutEasing.clamp((time - amplitudeTime) / Self.fadeDuration)
        return amplitudeFrom + (amplitudeTo - amplitudeFrom) * progress
    }

    /// The time after which a present patch is still and a fading one is gone.
    ///
    /// The distance and speed are radial, the same two numbers `isSettled`
    /// compares, so the deadline and the predicate cannot disagree about a
    /// diagonal retarget.
    func settleDeadline() -> Double {
        let rampEnd = amplitudeFrom == amplitudeTo
            ? amplitudeTime
            : amplitudeTime + Self.fadeDuration
        guard amplitudeTo > 0 else { return rampEnd }
        let distance = hypot(position.x - target.x, position.y - target.y)
        let speed = hypot(velocity.dx, velocity.dy)
        let seconds = spring.settleTime(distance: distance, speed: speed)
        return max(rampEnd, anchorTime + seconds * 1000)
    }

    func isSettled(at time: Double) -> Bool {
        if amplitudeFrom != amplitudeTo, time < amplitudeTime + Self.fadeDuration {
            return false
        }
        guard amplitudeTo > 0 else { return true }
        let state = sprung(at: time)
        return hypot(state.position.x - target.x, state.position.y - target.y)
                < Self.settleDistance
            && hypot(state.velocity.dx, state.velocity.dy) < Self.settleSpeed
    }

    /// Retargets from the presented state at `time`.
    ///
    /// The spring starts from the position and velocity it presents. The
    /// amplitude only starts a new ramp when the patch is coming back from an
    /// exit; a move during an existing ramp keeps the ramp's original end time
    /// instead of restarting its 180 ms.
    mutating func retarget(to point: CGPoint, at time: Double) {
        let state = sprung(at: time)
        let strength = amplitude(at: time)
        position = state.position
        velocity = state.velocity
        target = point
        anchorTime = time
        if amplitudeTo == 0 {
            amplitudeFrom = strength
            amplitudeTo = 1
            amplitudeTime = time
        }
    }

    /// Fades the patch out from its presented strength at `time`.
    mutating func exit(at time: Double) {
        let strength = amplitude(at: time)
        amplitudeFrom = strength
        amplitudeTo = 0
        amplitudeTime = time
    }
}

// MARK: - Update timeline

/// The update check with absolute times, so a frame can be evaluated at any
/// clock value without writing state.
enum AboutUpdateTimeline: Equatable, Sendable {
    case idle
    case checking(startedAt: Double)
    case upToDate(at: Double, frontsElapsed: Double?)
    case available(at: Double, frontsElapsed: Double?)
    case unreachable(at: Double, frontsElapsed: Double?)

    func phase(at time: Double) -> AboutUpdatePhase {
        switch self {
        case .idle:
            return .idle
        case .checking(let startedAt):
            return .checking(elapsed: max(0, time - startedAt))
        case .upToDate(let at, let fronts):
            return .upToDate(elapsed: max(0, time - at), frontsElapsed: fronts)
        case .available(let at, let fronts):
            return .available(elapsed: max(0, time - at), frontsElapsed: fronts)
        case .unreachable(let at, let fronts):
            return .unreachable(elapsed: max(0, time - at), frontsElapsed: fronts)
        }
    }

    /// The time after which nothing this result started is still moving.
    ///
    /// A failure only fades fronts that are still alive; when the result
    /// arrives after the checking fronts have expired, or when no check ran,
    /// it changes nothing and must not extend the clock by its fade duration.
    func settleDeadline() -> Double? {
        func frontsRemaining(_ fronts: Double?) -> Double {
            guard let fronts else { return 0 }
            return max(0, AboutMotion.Matrix.checkingEnd - fronts)
        }
        switch self {
        case .idle:
            return nil
        case .checking(let startedAt):
            return startedAt + AboutMotion.Matrix.checkingEnd
        case .upToDate(let at, let fronts):
            return at + max(AboutMotion.Matrix.packetRise, frontsRemaining(fronts))
        case .available(let at, let fronts):
            return at + max(AboutMotion.Matrix.packetFadeIn, frontsRemaining(fronts))
        case .unreachable(let at, let fronts):
            guard let fronts, fronts < AboutMotion.Matrix.checkingEnd else { return at }
            // The renderer multiplies the front energy by the failure fade,
            // so the visible end is the earlier of the front's own end and the
            // fade's end.
            return at + min(
                AboutMotion.Matrix.failureFade,
                AboutMotion.Matrix.checkingEnd - fronts
            )
        }
    }
}

// MARK: - The live clock

/// Every time an event anchored, in milliseconds on one monotonic scale.
///
/// The page writes this only on events. A frame asks for the input at its own
/// time; nothing in the page changes while the clock runs.
struct AboutMotionClock: Equatable, Sendable {
    var entranceStartedAt: Double?
    var pointer: AboutPointerTimeline?
    var update: AboutUpdateTimeline
    var focus: AboutFocusTarget?
    var ripples: [AboutRippleAnchor]
    var reduceMotion: Bool
    /// The corner disc while it is away from its corner or on its way back.
    var companion: AboutCompanionTimeline?

    init(
        entranceStartedAt: Double? = nil,
        pointer: AboutPointerTimeline? = nil,
        update: AboutUpdateTimeline = .idle,
        focus: AboutFocusTarget? = nil,
        ripples: [AboutRippleAnchor] = [],
        reduceMotion: Bool = false,
        companion: AboutCompanionTimeline? = nil
    ) {
        self.entranceStartedAt = entranceStartedAt
        self.pointer = pointer
        self.update = update
        self.focus = focus
        self.ripples = ripples
        self.reduceMotion = reduceMotion
        self.companion = companion
    }

    /// The frame input at `time` in milliseconds.
    func input(at time: Double) -> AboutMotionInput {
        let elapsed = entranceStartedAt.map { max(0, time - $0) }
        var point: CGPoint?
        var amplitude: Double = 1
        var settled = true
        if let pointer {
            let strength = pointer.amplitude(at: time)
            if strength > 0.001 || pointer.amplitudeTo > 0 {
                point = pointer.sprung(at: time).position
                amplitude = strength
                settled = pointer.isSettled(at: time)
            }
        }
        let activeRipples = ripples.compactMap { anchor -> AboutRipple? in
            let delta = time - anchor.startedAt
            guard delta >= 0, delta < AboutMotion.Matrix.rippleDuration else { return nil }
            return AboutRipple(origin: anchor.origin, elapsed: delta)
        }
        var companionState: AboutCompanionState?
        var companionSettled = true
        if let companion, !reduceMotion, !companion.isParked(at: time) {
            let state = companion.sprung(at: time)
            companionState = AboutCompanionState(centre: state.position, velocity: state.velocity)
            companionSettled = companion.isSettled(at: time)
        }
        return AboutMotionInput(
            entranceElapsed: elapsed,
            pointer: point,
            pointerAmplitude: amplitude,
            pointerSettled: settled,
            focusedControl: focus,
            update: update.phase(at: time),
            ripples: activeRipples,
            reduceMotion: reduceMotion,
            companion: companionState,
            companionSettled: companionSettled
        )
    }

    /// Whether every effect is still at `time`.
    func isSettled(at time: Double) -> Bool {
        guard let deadline = settleDeadline() else { return true }
        return time >= deadline
    }

    /// The last moment any running effect can still change, or nil at rest.
    func settleDeadline() -> Double? {
        guard !reduceMotion else { return nil }
        var deadlines: [Double] = []
        if let entranceStartedAt {
            deadlines.append(entranceStartedAt + AboutMotion.Matrix.settleAfter)
        }
        if let pointer, pointer.amplitudeTo > 0 || pointer.amplitudeFrom > 0 {
            deadlines.append(pointer.settleDeadline())
        }
        if let update = update.settleDeadline() {
            deadlines.append(update)
        }
        for ripple in ripples {
            deadlines.append(ripple.startedAt + AboutMotion.Matrix.rippleDuration)
        }
        if let companion {
            deadlines.append(companion.settleDeadline())
        }
        return deadlines.max()
    }
}

// MARK: - Row input

/// Which input last drove the rows.
///
/// Keyboard intent wins until the pointer actually moves; a resting cursor
/// does not mask a later focus change. A row can be released by a hover end
/// while another row is being engaged, so releases are independent.
enum AboutRowInput: Equatable, Sendable {
    case pointer
    case keyboard
}

/// The one rule that decides which row is engaged.
enum AboutRowArbiter {
    static func activeRow(
        lastInput: AboutRowInput,
        hovered: Int?,
        focused: Int?
    ) -> Int? {
        switch lastInput {
        case .pointer: hovered
        case .keyboard: focused
        }
    }
}

// MARK: - The model

/// The plate's motion as a pure function of time, pointer and state.
///
/// Nothing here reads a clock, a window or a system setting: the live page
/// turns the clock and the pointer into ``AboutMotionInput`` and asks for the
/// frame it should draw. A render asks the same question with a supplied input,
/// which is why a strip and the running page cannot disagree.
enum AboutMotion {
    /// The heights and widths the model needs from the plate's layout.
    ///
    /// These mirror the settled frames the page reports: the upper band is 72
    /// points, the disc is a 66 point circle whose centre sits 25.5 points in
    /// from the plate's top-right corner, and the update column keeps 72 points
    /// of trailing room. The layout tests keep the page at those numbers.
    enum Plate {
        static let upperBandHeight: CGFloat = 72
        static let discDiameter: CGFloat = 66
        static let discCentreInset: CGFloat = 25.5
        static let trailingReserve: CGFloat = 72
        static let controlWidth: CGFloat = 132
        static let controlHeight: CGFloat = 28
        static let controlTrailingInset: CGFloat = 16
        static let controlTop: CGFloat = 6
        /// The plate the 820 by 600 settings window lays out, used until the
        /// tracking view has reported the real one.
        static let referenceSize = CGSize(width: 565, height: 118)

        static func discCentre(plateSize: CGSize) -> CGPoint {
            CGPoint(
                x: plateSize.width - discCentreInset,
                y: discCentreInset
            )
        }

        static func controlCentre(plateSize: CGSize) -> CGPoint {
            CGPoint(
                x: plateSize.width - controlTrailingInset - trailingReserve - controlWidth / 2,
                y: controlTop + controlHeight / 2
            )
        }

        /// The copy button in the reference colophon: the version line is
        /// "1.0 (1)", which puts the button at 59.5 from the plate's leading
        /// edge. The trailing edge of the colophon is stable, the button is not,
        /// so the value is the reference layout's rather than a fraction.
        static func copyCentre(plateSize: CGSize) -> CGPoint {
            CGPoint(x: 68.5, y: plateSize.height - 14)
        }
    }

    // MARK: Shared entrance

    static let entranceDuration: Double = 200
    static let titleEntranceStart: Double = 35
    static let updateEntranceStart: Double = 65
    static let colophonEntranceStart: Double = 90
    static let rowEntranceStart: Double = 100
    static let rowEntranceStep: Double = 16
    static let rowEntranceDuration: Double = 170
    static let entranceRise: CGFloat = 6
    static let rowEntranceRise: CGFloat = 5
    static let entranceOpacity: Double = 0.65

    static let rowFillOpacity: Double = 0.09
    static let linkAccentOffset = CGPoint(x: 3, y: -2)
    static let actionAccentOffset = CGPoint(x: 3, y: 0)

    /// The row's fill and accent spring, and how long they take to settle.
    static let rowEngageResponse: Double = 0.22
    static let rowEngageDamping: Double = 0.88
    static let rowReleaseResponse: Double = 0.28
    static let rowReleaseDamping: Double = 0.92

    /// The point a focused control answers at.
    static func focusPoint(_ target: AboutFocusTarget, plateSize: CGSize) -> CGPoint {
        switch target {
        case .update: Plate.controlCentre(plateSize: plateSize)
        case .copy: Plate.copyCentre(plateSize: plateSize)
        }
    }

    /// The pointer a direction should follow: the real pointer, or the centre
    /// of the focused control when the keyboard is driving.
    static func resolvedPointer(_ input: AboutMotionInput, plateSize: CGSize) -> CGPoint? {
        if let pointer = input.pointer { return pointer }
        if let focused = input.focusedControl {
            return focusPoint(focused, plateSize: plateSize)
        }
        return nil
    }

    /// The row index bounded to the seven rows, if one is engaged.
    static func resolvedRow(_ input: AboutMotionInput) -> Int? {
        guard let row = input.engagedRow else { return nil }
        return min(max(row, 0), AboutMotionPresentation.rowCount - 1)
    }

    /// The released row index bounded to the seven rows, if one is fading.
    static func resolvedReleasedRow(_ input: AboutMotionInput) -> Int? {
        guard let row = input.releasedRow else { return nil }
        return min(max(row, 0), AboutMotionPresentation.rowCount - 1)
    }

    // MARK: Presentation

    /// The frame the page should draw.
    ///
    /// The three-argument form is the public contract. The four-argument form
    /// adds the title, tagline, control and status frames the matrix direction
    /// needs to keep its dots out from under text; the page measures those
    /// frames from its own layout, and a render passes the ones it measured.
    static func presentation(
        input: AboutMotionInput,
        plateSize: CGSize
    ) -> AboutMotionPresentation {
        presentation(input: input, plateSize: plateSize, knockoutFrames: [:])
    }

    /// The whole frame. `knockoutFrames` is keyed by the page's reported
    /// frames so each one travels with the entrance offset of its own group.
    static func presentation(
        input: AboutMotionInput,
        plateSize: CGSize,
        knockoutFrames: [String: CGRect]
    ) -> AboutMotionPresentation {
        let content = contentPresentation(input: input)
        return AboutMotionPresentation(
            discOffset: content.discOffset,
            title: content.title,
            update: content.update,
            colophon: content.colophon,
            rows: content.rows,
            matrix: Matrix.motion(
                input: input,
                plateSize: plateSize,
                knockoutFrames: knockoutFrames
            ),
            companion: companionPose(input: input, plateSize: plateSize)
        )
    }

    // MARK: The companion

    /// The companion's geometry: how far it shrinks, when it stretches and
    /// over which distance it turns from porcelain into the inverting dot.
    enum Companion {
        /// The dot's diameter once it has left the corner.
        static let dotDiameter: CGFloat = 14
        /// The distance from the corner over which the disc shrinks to the dot.
        static let shrinkDistance: Double = 90
        /// The distance from the corner over which the porcelain disc
        /// crossfades into the white difference dot.
        static let inversionDistance: Double = 24
        /// The stretch only applies below this diameter.
        static let stretchCeiling: CGFloat = 30
        /// Below this diameter the stretch has its full strength; between it
        /// and the ceiling it fades in, so crossing the ceiling never jumps.
        static let stretchFull: CGFloat = 22
        /// The speed at which the ellipse is one quarter longer than wide.
        static let stretchSpeed: Double = 2400
        /// The largest major over minor axis.
        static let maxStretch: Double = 0.25
    }

    /// The disc in one frame: parked in its corner, or the dot the pointer
    /// carries.
    ///
    /// Size follows position both ways, so the dot shrinks as it leaves and
    /// swells back into the disc on the way home with no state of its own.
    /// A parked disc keeps the entrance offset; a dot away from the corner
    /// sheds it as it leaves, so a pointer arriving during the entrance is
    /// still the dot's centre.
    static func companionPose(input: AboutMotionInput, plateSize: CGSize) -> AboutCompanionPose {
        let home = Plate.discCentre(plateSize: plateSize)
        let entrance = Matrix.discOffset(input)
        guard !input.reduceMotion, let companion = input.companion else {
            return AboutCompanionPose(
                centre: CGPoint(x: home.x + entrance.x, y: home.y + entrance.y),
                diameter: Plate.discDiameter,
                stretch: 1,
                angle: 0,
                inversion: 0
            )
        }
        let dx = Double(companion.centre.x - home.x)
        let dy = Double(companion.centre.y - home.y)
        let distance = (dx * dx + dy * dy).squareRoot()
        let departure = AboutEasing.smoothstep(0, Companion.shrinkDistance, distance)
        let diameter = Plate.discDiameter
            + (Companion.dotDiameter - Plate.discDiameter) * CGFloat(departure)
        let speed = hypot(Double(companion.velocity.dx), Double(companion.velocity.dy))
        let small = 1 - AboutEasing.smoothstep(
            Double(Companion.stretchFull),
            Double(Companion.stretchCeiling),
            Double(diameter)
        )
        let stretch = 1 + min(Companion.maxStretch, speed / Companion.stretchSpeed) * small
        let angle = speed > 0.001
            ? atan2(Double(companion.velocity.dy), Double(companion.velocity.dx))
            : 0
        let kept = CGFloat(1 - departure)
        return AboutCompanionPose(
            centre: CGPoint(
                x: companion.centre.x + entrance.x * kept,
                y: companion.centre.y + entrance.y * kept
            ),
            diameter: diameter,
            stretch: CGFloat(stretch),
            angle: CGFloat(angle),
            inversion: AboutEasing.smoothstep(0, Companion.inversionDistance, distance)
        )
    }

    /// The page content without the matrix, so the live page does not evaluate
    /// the lattice in its body.
    static func contentPresentation(input: AboutMotionInput) -> AboutContentPresentation {
        let content = contentMotion(input)
        return AboutContentPresentation(
            discOffset: Matrix.discOffset(input),
            title: content.title,
            update: content.update,
            colophon: content.colophon,
            rows: rowMotion(input)
        )
    }

    /// Whether every time-based matrix effect has finished.
    ///
    /// Settled means no entrance front running, no pointer spring or amplitude
    /// ramp moving, no checking front, no packet animation and no exit fade.
    /// Row feedback is SwiftUI animation in the rows themselves; it does not
    /// keep the matrix clock alive.
    static func isSettled(_ input: AboutMotionInput) -> Bool {
        if input.reduceMotion { return true }
        if let elapsed = input.entranceElapsed, elapsed < Matrix.settleAfter {
            return false
        }
        if input.pointer != nil {
            if !input.pointerSettled { return false }
            if let exit = input.pointerExitElapsed, exit < Matrix.exitFade { return false }
        }
        if input.ripples.contains(where: { $0.elapsed >= 0 && $0.elapsed < Matrix.rippleDuration }) {
            return false
        }
        if input.companion != nil, !input.companionSettled {
            return false
        }
        switch input.update {
        case .idle:
            return true
        case .checking(let elapsed):
            return elapsed >= Matrix.checkingEnd
        case .upToDate(let elapsed, let fronts):
            if let fronts, fronts + elapsed < Matrix.checkingEnd { return false }
            return elapsed >= Matrix.packetRise
        case .available(let elapsed, let fronts):
            if let fronts, fronts + elapsed < Matrix.checkingEnd { return false }
            return elapsed >= Matrix.packetFadeIn
        case .unreachable(let elapsed, let fronts):
            guard let fronts, fronts < Matrix.checkingEnd else { return true }
            return elapsed >= min(Matrix.failureFade, Matrix.checkingEnd - fronts)
        }
    }

    /// The three shared entrances, or their settled values.
    static func contentMotion(_ input: AboutMotionInput) -> (
        title: AboutContentMotion,
        update: AboutContentMotion,
        colophon: AboutContentMotion
    ) {
        func group(start: Double, elapsed: Double?) -> AboutContentMotion {
            guard let elapsed, elapsed < start + entranceDuration else { return .settled }
            let progress = AboutEasing.easeOut(
                (elapsed - start) / entranceDuration
            )
            return AboutContentMotion(
                offset: CGPoint(x: 0, y: entranceRise * (1 - progress)),
                opacity: entranceOpacity + (1 - entranceOpacity) * progress
            )
        }
        guard !input.reduceMotion else {
            return (.settled, .settled, .settled)
        }
        return (
            group(start: titleEntranceStart, elapsed: input.entranceElapsed),
            group(start: updateEntranceStart, elapsed: input.entranceElapsed),
            group(start: colophonEntranceStart, elapsed: input.entranceElapsed)
        )
    }

    /// The seven rows' entrance and engagement.
    static func rowMotion(_ input: AboutMotionInput) -> [AboutRowMotion] {
        let engaged = resolvedRow(input)
        let released = resolvedReleasedRow(input)
        return (0..<AboutMotionPresentation.rowCount).map { index in
            var row = AboutRowMotion.settled
            if !input.reduceMotion, let elapsed = input.entranceElapsed,
               elapsed < rowEntranceStart + rowEntranceStep * Double(index) + rowEntranceDuration {
                let start = rowEntranceStart + rowEntranceStep * Double(index)
                let progress = AboutEasing.easeOut(
                    (elapsed - start) / rowEntranceDuration
                )
                row.contentOffset = CGPoint(x: 0, y: rowEntranceRise * (1 - progress))
                row.contentOpacity = entranceOpacity + (1 - entranceOpacity) * progress
            }

            let engagement: Double
            if engaged == index {
                engagement = engagementFactor(
                    elapsed: input.engagedElapsed,
                    engaging: true,
                    reduceMotion: input.reduceMotion
                )
                row.dotOpacities = dotOpacities(
                    elapsed: input.engagedElapsed,
                    engaging: true,
                    reduceMotion: input.reduceMotion
                )
            } else if released == index {
                engagement = engagementFactor(
                    elapsed: input.releasedElapsed,
                    engaging: false,
                    reduceMotion: input.reduceMotion
                )
                row.dotOpacities = dotOpacities(
                    elapsed: input.releasedElapsed,
                    engaging: false,
                    reduceMotion: input.reduceMotion
                )
            } else {
                engagement = 0
            }

            if engagement > 0 {
                row.fillOpacity = rowFillOpacity * engagement
                if !input.reduceMotion {
                    row.accentOffset = CGPoint(
                        x: accentOffset(forRow: index).x * engagement,
                        y: accentOffset(forRow: index).y * engagement
                    )
                }
            }
            return row
        }
    }

    /// The link rows carry the arrow; the two action rows carry a chevron.
    static func accentOffset(forRow row: Int) -> CGPoint {
        row < 5 ? linkAccentOffset : actionAccentOffset
    }

    /// The row fill and accent spring, expressed as a zero through one factor.
    static func engagementFactor(
        elapsed: Double?,
        engaging: Bool,
        reduceMotion: Bool
    ) -> Double {
        // Reduce Motion has no per-frame row state: a row is either engaged
        // or not. The live leaf animates only the fill's opacity over 120 ms.
        guard !reduceMotion else { return engaging ? 1 : 0 }
        let spring = engaging
            ? AboutSpring(response: rowEngageResponse, dampingFraction: rowEngageDamping)
            : AboutSpring(response: rowReleaseResponse, dampingFraction: rowReleaseDamping)
        guard let elapsed else { return engaging ? 1 : 0 }
        let seconds = elapsed / 1000
        let position: Double
        if engaging {
            position = spring.step(position: 0, velocity: 0, target: 1, dt: seconds).position
        } else {
            position = spring.step(position: 1, velocity: 0, target: 0, dt: seconds).position
        }
        return AboutEasing.clamp(position)
    }

    /// One opacity per dot: a 100 ms fade staggered 24 ms left to right in, a
    /// flat 120 ms fade out.
    static func dotOpacities(
        elapsed: Double?,
        engaging: Bool,
        reduceMotion: Bool
    ) -> [Double] {
        guard !reduceMotion else {
            return Array(repeating: 0, count: Matrix.rowDotCount)
        }
        return (0..<Matrix.rowDotCount).map { index in
            let progress: Double
            if engaging {
                guard let elapsed else { return Matrix.rowDotOpacity }
                let start = Matrix.rowDotStagger * Double(index)
                progress = AboutEasing.easeOut((elapsed - start) / Matrix.rowDotFadeIn)
            } else {
                guard let elapsed else { return 0 }
                progress = 1 - AboutEasing.clamp(elapsed / Matrix.rowDotFadeOut)
            }
            return Matrix.rowDotOpacity * progress
        }
    }

    // MARK: The matrix

    enum Matrix {
        static let pitch: CGFloat = 8
        static let dotDiameter: Double = 1.5
        static let dotGrowth: Double = 2
        static let dotOpacity: Double = 0.42
        static let minimumEnergy: Double = 0.02
        static let discRadius: CGFloat = Plate.discDiameter / 2
        static let entranceOffset = CGPoint(x: 18, y: -14)
        static let entranceDuration: Double = 280
        static let frontStart: Double = 65
        static let frontTravel: Double = 550
        static let frontReach: Double = 590
        static let frontSigma: Double = 18
        static let frontFade: Double = 90
        static let settleAfter: Double = 615
        static let pointerSigma: Double = 44
        static let exitFade: Double = 180
        static let checkingReach: Double = 220
        static let checkingTravel: Double = 420
        static let checkingDelay: Double = 120
        static let checkingSigma: Double = 16
        static let checkingFade: Double = 90
        /// The two checking fronts are over after this many milliseconds.
        static let checkingEnd: Double = checkingDelay + checkingTravel
        static let rowDotOpacity: Double = 0.42
        static let rowDotCount = 5
        static let rowDotFadeIn: Double = 100
        static let rowDotStagger: Double = 24
        static let rowDotFadeOut: Double = 120
        static let packetColumns = 2
        static let packetRows = 4
        static let packetDotDiameter: CGFloat = 3
        static let packetPitch: CGFloat = 6
        static let packetPeakOpacity: Double = 0.42
        static let packetHoldOpacity: Double = 0.30
        static let packetRise: Double = 200
        static let packetFadeIn: Double = 160
        static let failureFade: Double = 120

        // The click ripple: a capillary wave with a sharp leading edge and
        // wavelets trailing behind it. At age t and distance r from the
        // click, with xi = r - c t, the surface is
        // exp(-(max(xi, 0) / lead)^2 - (min(xi, 0) / trail)^2)
        //   * cos(2 pi xi / wavelength) * exp(-t / decay) / sqrt(1 + r / spread).
        /// The front's speed, in points per millisecond.
        static let rippleSpeed: Double = 0.36
        /// The distance between crests, in points.
        static let rippleWavelength: Double = 22
        /// The width of the leading edge ahead of the front.
        static let rippleLead: Double = 10
        /// The width of the wavelets behind the front.
        static let rippleTrail: Double = 42
        /// The time constant of the ripple's decay, in milliseconds.
        static let rippleDecay: Double = 260
        /// The distance over which the ring thins as it spreads.
        static let rippleSpread: Double = 40
        /// A ripple is over once its decay falls below this fraction.
        static let rippleFloor: Double = 0.02
        /// The ripple's lifetime: `decay * ln(1 / floor)`, about 1017 ms.
        static let rippleDuration: Double = rippleDecay * log(1 / rippleFloor)
        /// Energy a crest adds to a dot, per unit of surface height.
        static let rippleEnergyGain: Double = 1.1
        /// Radius a crest adds to a dot, in points per unit of height.
        static let rippleRadiusGain: Double = 0.9
        /// The most a trough may shrink a dot, in points.
        static let rippleShrinkLimit: Double = 0.6
        /// Radial travel per unit of the sine wave, in points.
        static let rippleDisplacementGain: Double = 1.4
        /// The most the ripples may move a dot from its lattice point.
        static let rippleDisplacementLimit: Double = 1.6
        /// How many ripples can be alive at once.
        static let maxRipples = 5

        private struct LatticeKey: Hashable {
            let cols: Int
            let rows: Int
        }

        private static let latticeCache = OSAllocatedUnfairLock<[LatticeKey: [CGPoint]]>(initialState: [:])

        /// The lattice points over the whole plate, before the disc is removed.
        ///
        /// The points are inset half a pitch from every edge so a dot is never
        /// cut in half by the plate's border. The colophon band is covered
        /// too; its text is kept clear by the knockouts.
        static func lattice(plateSize: CGSize) -> [CGPoint] {
            guard
                plateSize.width.isFinite,
                plateSize.height.isFinite,
                plateSize.width > pitch,
                plateSize.height > pitch
            else { return [] }
            let cols = Int(((plateSize.width - pitch) / pitch).rounded(.down)) + 1
            let rows = Int(((plateSize.height - pitch) / pitch).rounded(.down)) + 1
            guard cols > 0, rows > 0 else { return [] }
            let key = LatticeKey(cols: cols, rows: rows)
            if let cached = latticeCache.withLock({ $0[key] }) {
                return cached
            }
            var points: [CGPoint] = []
            points.reserveCapacity(cols * rows)
            for row in 0..<rows {
                let y = pitch / 2 + CGFloat(row) * pitch
                for col in 0..<cols {
                    let x = pitch / 2 + CGFloat(col) * pitch
                    points.append(CGPoint(x: x, y: y))
                }
            }
            let built = points
            return latticeCache.withLock { cache in
                if let existing = cache[key] { return existing }
                if cache.count >= 16 { cache.removeAll(keepingCapacity: true) }
                cache[key] = built
                return built
            }
        }

        /// The entrance front's radius at an elapsed time.
        static func frontRadius(entranceElapsed: Double) -> Double {
            frontReach * AboutEasing.linear(
                (entranceElapsed - frontStart) / frontTravel
            )
        }

        /// The entrance front's amplitude at an elapsed time.
        static func frontAmplitude(entranceElapsed: Double) -> Double {
            guard entranceElapsed >= frontStart else { return 0 }
            let fadeStart = frontStart + frontTravel - frontFade
            guard entranceElapsed > fadeStart else { return 1 }
            return 1 - AboutEasing.linear((entranceElapsed - fadeStart) / frontFade)
        }

        static func discOffset(_ input: AboutMotionInput) -> CGPoint {
            guard !input.reduceMotion, let elapsed = input.entranceElapsed else { return .zero }
            let progress = AboutEasing.easeOut(elapsed / entranceDuration)
            return CGPoint(
                x: entranceOffset.x * (1 - progress),
                y: entranceOffset.y * (1 - progress)
            )
        }

        /// The energy at one point, after the text knockout.
        ///
        /// Every source is summed and capped at one before the knockout: the
        /// entrance front, the held pointer patch (fading after an exit), the
        /// checking fronts, which continue from the elapsed time they had when
        /// a result arrived, and the crests of the click ripples.
        /// `knockoutFrames` are plate-local. The disc's hole is not applied
        /// here; ``motion(input:plateSize:knockoutFrames:)`` cuts it.
        static func energy(
            at point: CGPoint,
            input: AboutMotionInput,
            plateSize: CGSize,
            knockoutFrames: [CGRect] = []
        ) -> Double {
            guard !input.reduceMotion else { return 0 }
            let field = Field(input: input, plateSize: plateSize, frames: knockoutFrames, weights: nil)
            return field.sample(at: point, index: nil)?.energy ?? 0
        }

        /// One point's share of a frame: its energy after the knockout and
        /// what the ripples do to its radius and its place.
        static func sample(
            at point: CGPoint,
            input: AboutMotionInput,
            plateSize: CGSize,
            knockoutFrames: [CGRect] = []
        ) -> AboutMatrixDot? {
            guard !input.reduceMotion else { return nil }
            let field = Field(input: input, plateSize: plateSize, frames: knockoutFrames, weights: nil)
            return field.sample(at: point, index: nil)
        }

        /// One ripple's surface at a distance from its click and an age.
        ///
        /// `height` is the cosine wave that lifts and grows a dot, `shear` the
        /// sine wave that carries it along the radius. Both share the sharp
        /// leading edge, the trailing wavelets, the decay and the thinning of
        /// the ring as it spreads.
        static func rippleWave(distance: Double, elapsed: Double) -> (height: Double, shear: Double) {
            let xi = distance - rippleSpeed * elapsed
            let lead = max(xi, 0) / rippleLead
            let trail = min(xi, 0) / rippleTrail
            let amplitude = exp(-(lead * lead) - (trail * trail))
                * exp(-elapsed / rippleDecay)
                / (1 + distance / rippleSpread).squareRoot()
            let phase = 2 * Double.pi * xi / rippleWavelength
            return (amplitude * cos(phase), amplitude * sin(phase))
        }

        /// Beyond two and a half widths ahead of the front or behind its
        /// wavelets the envelope is below 0.002: under a tenth of the minimum
        /// dot energy and a five-hundredth of a point of radius or travel, so
        /// points there are not evaluated.
        private static let rippleLeadCut: Double = 2.5 * rippleLead
        private static let rippleTrailCut: Double = 2.5 * rippleTrail

        /// The front's profile depends only on `xi`, so its envelope times the
        /// cosine and the sine is tabulated once at an eighth of a point and
        /// interpolated; the error is under 0.001 of a crest. The table is
        /// built once and never freed, so the lattice loop reads it without
        /// copies or bounds checks.
        private static let profileStep: Double = 0.125
        private static let profileCount = Int(((rippleLeadCut + rippleTrailCut) / profileStep).rounded(.up)) + 2
        nonisolated(unsafe) private static let rippleProfile: UnsafeMutablePointer<Double> = {
            let table = UnsafeMutablePointer<Double>.allocate(capacity: profileCount * 2)
            for index in 0..<profileCount {
                let xi = -rippleTrailCut + Double(index) * profileStep
                let lead = max(xi, 0) / rippleLead
                let trail = min(xi, 0) / rippleTrail
                let envelope = exp(-(lead * lead) - (trail * trail))
                let phase = 2 * Double.pi * xi / rippleWavelength
                table[2 * index] = envelope * cos(phase)
                table[2 * index + 1] = envelope * sin(phase)
            }
            return table
        }()

        /// Everything in a frame that does not depend on the point.
        ///
        /// Built once per frame, so the lattice loop is arithmetic: no
        /// dictionary, no clock read and no allocation per point.
        private struct Field {
            struct Wave {
                let x: Double
                let y: Double
                let elapsed: Double
                let front: Double
                let decay: Double
                let nearSquared: Double
                let farSquared: Double
            }

            let frontX: Double
            let frontY: Double
            let entrance: (radius: Double, amplitude: Double)?
            let pointer: (x: Double, y: Double, life: Double)?
            let checking: [(radius: Double, amplitude: Double)]
            let waves: [Wave]
            let frames: [CGRect]
            /// The knockout weight of every lattice point, when the frames are
            /// still and the weights could be cached.
            let weights: [Double]?

            init(input: AboutMotionInput, plateSize: CGSize, frames: [CGRect], weights: [Double]?) {
                let centre = Plate.discCentre(plateSize: plateSize)
                let disc = Matrix.discOffset(input)
                frontX = Double(centre.x + disc.x)
                frontY = Double(centre.y + disc.y)

                if let elapsed = input.entranceElapsed {
                    let amplitude = frontAmplitude(entranceElapsed: elapsed)
                    entrance = amplitude > 0
                        ? (frontRadius(entranceElapsed: elapsed), amplitude)
                        : nil
                } else {
                    entrance = nil
                }

                var pointerSource: (x: Double, y: Double, life: Double)?
                if let point = resolvedPointer(input, plateSize: plateSize) {
                    let exit = input.pointerExitElapsed
                    if exit.map({ $0 < exitFade }) ?? true {
                        let fade = exit.map { 1 - $0 / exitFade } ?? 1
                        let life = input.pointerAmplitude * fade
                        if life > 0 {
                            pointerSource = (Double(point.x), Double(point.y), life)
                        }
                    }
                }
                pointer = pointerSource
                checking = Matrix.checkingFronts(input.update)

                waves = input.ripples.compactMap { ripple in
                    guard ripple.elapsed >= 0, ripple.elapsed < rippleDuration else { return nil }
                    let front = rippleSpeed * ripple.elapsed
                    let near = max(0, front - rippleTrailCut)
                    let far = front + rippleLeadCut
                    return Wave(
                        x: Double(ripple.origin.x),
                        y: Double(ripple.origin.y),
                        elapsed: ripple.elapsed,
                        front: front,
                        decay: exp(-ripple.elapsed / rippleDecay),
                        nearSquared: near * near,
                        farSquared: far * far
                    )
                }
                self.frames = frames
                self.weights = weights
            }

            func sample(at point: CGPoint, index: Int?) -> AboutMatrixDot? {
                let px = Double(point.x)
                let py = Double(point.y)
                var total = 0.0

                if entrance != nil || !checking.isEmpty {
                    let dx = px - frontX
                    let dy = py - frontY
                    let centreDistance = (dx * dx + dy * dy).squareRoot()
                    if let entrance {
                        total += entrance.amplitude * gaussian(
                            distance: centreDistance,
                            radius: entrance.radius,
                            sigma: frontSigma
                        )
                    }
                    for front in checking {
                        total += front.amplitude * gaussian(
                            distance: centreDistance,
                            radius: front.radius,
                            sigma: checkingSigma
                        )
                    }
                }

                if let pointer {
                    let dx = px - pointer.x
                    let dy = py - pointer.y
                    let squared = dx * dx + dy * dy
                    let reach = 4 * pointerSigma
                    if squared < reach * reach {
                        total += pointer.life * exp(-squared / (2 * pointerSigma * pointerSigma))
                    }
                }

                var height = 0.0
                var shearX = 0.0
                var shearY = 0.0
                for wave in waves {
                    let dx = px - wave.x
                    let dy = py - wave.y
                    let squared = dx * dx + dy * dy
                    guard squared >= wave.nearSquared, squared <= wave.farSquared else { continue }
                    let distance = squared.squareRoot()
                    let position = (distance - wave.front + rippleTrailCut) / profileStep
                    let slot = min(max(Int(position), 0), profileCount - 2)
                    let fraction = position - Double(slot)
                    let table = rippleProfile + 2 * slot
                    let cosine = table[0] + (table[2] - table[0]) * fraction
                    let sine = table[1] + (table[3] - table[1]) * fraction
                    let amplitude = wave.decay / (1 + distance / rippleSpread).squareRoot()
                    height += amplitude * cosine
                    if distance > 1e-9 {
                        let shear = amplitude * sine / distance
                        shearX += shear * dx
                        shearY += shear * dy
                    }
                }
                let lift = min(max(height, -1), 1)
                total += rippleEnergyGain * max(lift, 0)

                guard total > 0 else { return nil }
                let weight: Double
                if let weights, let index {
                    weight = weights[index]
                } else {
                    weight = knockoutWeight(at: point, frames: frames)
                }
                let energy = min(1, total) * weight
                guard energy > 0 else { return nil }

                let radiusDelta = min(
                    max(rippleRadiusGain * lift, -rippleShrinkLimit),
                    rippleRadiusGain
                ) * weight
                var offsetX = rippleDisplacementGain * shearX
                var offsetY = rippleDisplacementGain * shearY
                let travel = (offsetX * offsetX + offsetY * offsetY).squareRoot()
                if travel > rippleDisplacementLimit {
                    offsetX *= rippleDisplacementLimit / travel
                    offsetY *= rippleDisplacementLimit / travel
                }
                return AboutMatrixDot(
                    x: px,
                    y: py,
                    energy: energy,
                    offsetX: offsetX * weight,
                    offsetY: offsetY * weight,
                    radiusDelta: radiusDelta
                )
            }
        }

        /// The two checking fronts' radius and amplitude at the update's
        /// elapsed time, already faded when the check failed.
        private static func checkingFronts(
            _ update: AboutUpdatePhase
        ) -> [(radius: Double, amplitude: Double)] {
            let elapsed: Double
            switch update {
            case .checking(let value):
                elapsed = value
            case .upToDate(let value, let fronts),
                 .available(let value, let fronts),
                 .unreachable(let value, let fronts):
                guard let fronts else { return [] }
                elapsed = fronts + value
            case .idle:
                return []
            }
            // A failure fades the checking fronts out; it must not take the
            // held pointer patch or a still-running entrance with it.
            var failure = 1.0
            if case .unreachable(let failed, _) = update {
                failure = 1 - AboutEasing.linear(failed / failureFade)
            }
            var fronts: [(radius: Double, amplitude: Double)] = []
            for index in 0..<2 {
                let local = elapsed - checkingDelay * Double(index)
                guard local > 0 else { continue }
                let radius = checkingReach * AboutEasing.linear(local / checkingTravel)
                let fadeStart = checkingTravel - checkingFade
                let amplitude: Double
                if local <= fadeStart {
                    amplitude = 1
                } else {
                    amplitude = 1 - AboutEasing.linear((local - fadeStart) / checkingFade)
                }
                let faded = amplitude * failure
                guard faded > 0 else { continue }
                fronts.append((radius, faded))
            }
            return fronts
        }

        /// Zero through one point clear of the text, then the feather reaches
        /// full strength at six points.
        private static func knockoutWeight(at point: CGPoint, frames: [CGRect]) -> Double {
            guard !frames.isEmpty else { return 1 }
            var nearest = CGFloat.greatestFiniteMagnitude
            for frame in frames {
                nearest = min(nearest, distance(from: point, to: frame))
            }
            return AboutEasing.smoothstep(1, 6, Double(nearest))
        }

        private struct KnockoutKey: Equatable, Sendable {
            let cols: Int
            let rows: Int
            let frames: [CGRect]
        }

        private static let knockoutCache = OSAllocatedUnfairLock<[(key: KnockoutKey, weights: [Double])]>(
            initialState: []
        )

        /// The knockout weight of every lattice point for frames that are not
        /// moving, computed once per set of frames.
        ///
        /// The frames only move during the entrance and when the status line
        /// changes; on every other frame the lattice reads its weights from
        /// here instead of measuring each point against each rectangle.
        static func knockoutWeights(plateSize: CGSize, frames: [CGRect]) -> [Double] {
            let points = lattice(plateSize: plateSize)
            let sorted = frames.sorted {
                ($0.minX, $0.minY, $0.width, $0.height) < ($1.minX, $1.minY, $1.width, $1.height)
            }
            let cols = Int(((plateSize.width - pitch) / pitch).rounded(.down)) + 1
            let key = KnockoutKey(cols: cols, rows: points.count / max(cols, 1), frames: sorted)
            if let cached = knockoutCache.withLock({ cache in
                cache.first(where: { $0.key == key })?.weights
            }) {
                return cached
            }
            let weights = points.map { knockoutWeight(at: $0, frames: sorted) }
            knockoutCache.withLock { cache in
                if cache.count >= 8 { cache.removeFirst() }
                cache.append((key, weights))
            }
            return weights
        }

        private static func gaussian(distance: Double, radius: Double, sigma: Double) -> Double {
            let delta = distance - radius
            // Four sigma is far below the minimum dot energy; skipping it
            // keeps the whole-plate lattice inside the frame budget.
            guard abs(delta) < 4 * sigma else { return 0 }
            return exp(-(delta * delta) / (2 * sigma * sigma))
        }

        private static func distance(from point: CGPoint, to frame: CGRect) -> CGFloat {
            let dx = max(frame.minX - point.x, max(0, point.x - frame.maxX))
            let dy = max(frame.minY - point.y, max(0, point.y - frame.maxY))
            return hypot(dx, dy)
        }

        /// The knockout rectangles in their presented positions.
        ///
        /// A group's frame is measured in its settled place; during the
        /// entrance the pixels travel, so each frame moves by its group's
        /// entrance offset before the lattice is knocked out.
        static func presentedKnockoutFrames(
            _ frames: [String: CGRect],
            input: AboutMotionInput
        ) -> [CGRect] {
            let content = AboutMotion.contentMotion(input)
            return frames.map { name, frame in
                let offset: CGPoint
                switch name {
                case "title", "tagline":
                    offset = content.title.offset
                case "control", "status":
                    offset = content.update.offset
                default:
                    offset = content.colophon.offset
                }
                return frame.offsetBy(dx: offset.x, dy: offset.y)
            }
        }

        /// The disc's hole as an ellipse test with its trigonometry done once.
        private struct Hole {
            let x: Double
            let y: Double
            let cosine: Double
            let sine: Double
            let inverseMajor: Double
            let inverseMinor: Double
            let reachSquared: Double

            init(_ pose: AboutCompanionPose) {
                x = Double(pose.centre.x)
                y = Double(pose.centre.y)
                cosine = cos(Double(pose.angle))
                sine = sin(Double(pose.angle))
                let a = Double(pose.majorAxis) / 2
                let b = Double(pose.minorAxis) / 2
                inverseMajor = a > 0 ? 1 / (a * a) : 0
                inverseMinor = b > 0 ? 1 / (b * b) : 0
                reachSquared = a * a
            }

            func contains(_ point: CGPoint) -> Bool {
                let dx = Double(point.x) - x
                let dy = Double(point.y) - y
                let squared = dx * dx + dy * dy
                guard squared < reachSquared else { return false }
                let u = dx * cosine + dy * sine
                let v = -dx * sine + dy * cosine
                return u * u * inverseMajor + v * v * inverseMinor < 1
            }
        }

        static func motion(
            input: AboutMotionInput,
            plateSize: CGSize,
            knockoutFrames: [String: CGRect]
        ) -> AboutMatrixMotion {
            guard !input.reduceMotion else { return .resting }
            var dots: [AboutMatrixDot] = []
            dots.reserveCapacity(lattice(plateSize: plateSize).count / 2)
            forEachDot(input: input, plateSize: plateSize, knockoutFrames: knockoutFrames) { dots.append($0) }
            return AboutMatrixMotion(
                dots: dots,
                packetOpacity: packetOpacity(input)
            )
        }

        /// Hands every lit dot of the frame to `body`, in lattice order, without
        /// collecting them: the canvas draws straight from here, so a frame
        /// builds no array of dots.
        static func forEachDot(
            input: AboutMotionInput,
            plateSize: CGSize,
            knockoutFrames: [String: CGRect],
            _ body: (AboutMatrixDot) -> Void
        ) {
            guard !input.reduceMotion else { return }
            let frames = presentedKnockoutFrames(knockoutFrames, input: input)
            // During the entrance the frames move every frame, so their
            // weights are measured point by point instead of cached.
            let weights = input.entranceElapsed == nil
                ? knockoutWeights(plateSize: plateSize, frames: frames)
                : nil
            let field = Field(input: input, plateSize: plateSize, frames: frames, weights: weights)
            let hole = Hole(AboutMotion.companionPose(input: input, plateSize: plateSize))
            let points = lattice(plateSize: plateSize)
            for index in points.indices {
                let point = points[index]
                if hole.contains(point) { continue }
                guard let dot = field.sample(at: point, index: index),
                      dot.energy >= minimumEnergy
                else { continue }
                body(dot)
            }
        }

        /// The two-column packet between the status line and the disc.
        static func packetOpacity(_ input: AboutMotionInput) -> Double {
            guard !input.reduceMotion else { return 0 }
            switch input.update {
            case .upToDate(let elapsed, _):
                let half = packetRise / 2
                let progress = min(elapsed / half, (packetRise - elapsed) / half)
                return packetPeakOpacity * AboutEasing.clamp(progress)
            case .available(let elapsed, _):
                return packetHoldOpacity * AboutEasing.easeOut(elapsed / packetFadeIn)
            case .idle, .checking, .unreachable:
                return 0
            }
        }
    }
}

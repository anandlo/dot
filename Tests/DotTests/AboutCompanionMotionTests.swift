import CoreGraphics
import XCTest
@testable import Dot

/// The corner disc that keeps the pointer company, and the click ripple's
/// bounds, sampled with injected time.
@MainActor
final class AboutCompanionMotionTests: XCTestCase {
    private let plate = AboutMotion.Plate.referenceSize
    private var home: CGPoint { AboutMotion.Plate.discCentre(plateSize: plate) }

    private func pose(_ timeline: AboutCompanionTimeline, at time: Double) -> AboutCompanionPose {
        let state = timeline.sprung(at: time)
        let input = AboutMotionInput(
            companion: AboutCompanionState(centre: state.position, velocity: state.velocity),
            companionSettled: timeline.isSettled(at: time)
        )
        return AboutMotion.companionPose(input: input, plateSize: plate)
    }

    /// A pointer that enters at the left, sweeps across the plate with a
    /// retarget every 120 Hz frame and leaves at 900 ms.
    private func sweep() -> (timeline: AboutCompanionTimeline, retargets: [Double], exit: Double) {
        let start = 1_000.0
        var timeline = AboutCompanionTimeline(home: home, toward: CGPoint(x: 60, y: 60), at: start)
        var retargets: [Double] = []
        var time = start
        while time < start + 900 {
            time += 1000.0 / 120
            let phase = (time - start) / 900
            timeline.follow(CGPoint(x: 60 + 380 * phase, y: 59 + 30 * sin(phase * 7)), at: time)
            retargets.append(time)
        }
        return (timeline, retargets, time)
    }

    func testTheDiscNeverJumpsAtARetarget() {
        let start = 1_000.0
        var timeline = AboutCompanionTimeline(home: home, toward: CGPoint(x: 60, y: 60), at: start)
        var time = start
        var worst = 0.0
        var worstSpeed = 0.0
        for frame in 1...240 {
            time = start + Double(frame) * 1000 / 120
            let before = timeline.sprung(at: time)
            let point = CGPoint(x: 60 + Double(frame % 97) * 3.7, y: 20 + Double(frame % 13) * 6)
            if frame == 180 {
                timeline.returnHome(at: time)
            } else if frame < 180 || frame > 200 {
                timeline.follow(point, at: time)
            }
            let after = timeline.sprung(at: time)
            worst = max(worst, hypot(after.position.x - before.position.x, after.position.y - before.position.y))
            if frame != 180 {
                worstSpeed = max(
                    worstSpeed,
                    hypot(after.velocity.dx - before.velocity.dx, after.velocity.dy - before.velocity.dy)
                )
            }
        }
        print(String(format: "COMPANION-RETARGET max jump %.6f pt, max velocity change %.6f pt/s", worst, worstSpeed))
        XCTAssertLessThanOrEqual(worst, 0.01, "a retarget moved the disc")
        XCTAssertLessThanOrEqual(worstSpeed, 1e-6, "a retarget dropped the disc's velocity")
    }

    func testThePresentedPoseIsContinuousFrameToFrame() {
        let run = sweep()
        var timeline = run.timeline
        timeline.returnHome(at: run.exit)
        // Between 120 Hz frames the centre may only move as far as its own
        // speed carries it: the residual against the trapezoid of the two
        // velocities is the discontinuity.
        var worstResidual = 0.0
        var worstStep = 0.0
        var worstDiameter = 0.0
        let step = 1000.0 / 120
        var time = run.exit
        var previous = timeline.sprung(at: time)
        var previousPose = pose(timeline, at: time)
        while time < timeline.settleDeadline() + 50 {
            time += step
            let current = timeline.sprung(at: time)
            let currentPose = pose(timeline, at: time)
            let dt = step / 1000
            let expectedX = (previous.velocity.dx + current.velocity.dx) / 2 * dt
            let expectedY = (previous.velocity.dy + current.velocity.dy) / 2 * dt
            let moved = CGVector(
                dx: current.position.x - previous.position.x,
                dy: current.position.y - previous.position.y
            )
            worstResidual = max(worstResidual, hypot(moved.dx - expectedX, moved.dy - expectedY))
            worstStep = max(worstStep, hypot(moved.dx, moved.dy))
            worstDiameter = max(worstDiameter, abs(Double(currentPose.diameter - previousPose.diameter)))
            previous = current
            previousPose = currentPose
        }
        print(String(
            format: "COMPANION-RETURN-FRAMES max step %.3f pt, trapezoid residual %.4f pt, diameter step %.3f pt",
            worstStep, worstResidual, worstDiameter
        ))
        XCTAssertLessThanOrEqual(worstResidual, 2, "the return is not continuous at 120 Hz")
        XCTAssertEqual(timeline.sprung(at: time).position, home)
    }

    func testTheReturnNeverPassesTheCorner() {
        // Leaves at several places and speeds, including a disc already
        // flying toward its corner faster than the return spring would.
        let cases: [(CGPoint, CGVector)] = [
            (CGPoint(x: 100, y: 20), .zero),
            (CGPoint(x: 300, y: 90), CGVector(dx: 2_400, dy: -600)),
            (CGPoint(x: 500, y: 100), CGVector(dx: 3_000, dy: -3_000)),
            (CGPoint(x: 520, y: 30), CGVector(dx: -1_500, dy: 800)),
            (CGPoint(x: 40, y: 100), CGVector(dx: -900, dy: 900)),
        ]
        for (start, velocity) in cases {
            var timeline = AboutCompanionTimeline(home: home, toward: start, at: 0)
            timeline.position = start
            timeline.velocity = velocity
            timeline.anchorTime = 0
            timeline.returnHome(at: 0)
            let signX = (start.x - home.x).sign
            let signY = (start.y - home.y).sign
            var time = 0.0
            while time <= timeline.settleDeadline() {
                let position = timeline.sprung(at: time).position
                let dx = position.x - home.x
                let dy = position.y - home.y
                XCTAssertFalse(abs(dx) > 1e-6 && dx.sign != signX, "the return passed the corner in x from \(start) at \(time)")
                XCTAssertFalse(abs(dy) > 1e-6 && dy.sign != signY, "the return passed the corner in y from \(start) at \(time)")
                time += 1
            }
            XCTAssertTrue(timeline.isParked(at: timeline.settleDeadline()))
        }
    }

    /// The deadline the pause loop sleeps to is never early and at most 50 ms
    /// after the disc is truly still: within 0.25 pt of its target and under
    /// 1 pt/s.
    func testTheDeadlineFollowsTheTrueSettle() {
        func trueSettle(_ timeline: AboutCompanionTimeline, from start: Double) -> Double {
            var last = start
            var time = start
            while time < timeline.settleDeadline() {
                let state = timeline.sprung(at: time)
                let offset = hypot(state.position.x - timeline.target.x, state.position.y - timeline.target.y)
                if offset > 0.25 || hypot(state.velocity.dx, state.velocity.dy) > 1 { last = time }
                time += 0.5
            }
            return last
        }
        var travel = AboutCompanionTimeline(home: home, toward: CGPoint(x: 80, y: 40), at: 0)
        let travelSlack = travel.settleDeadline() - trueSettle(travel, from: 0)
        travel.returnHome(at: 150)
        let returnSlack = travel.settleDeadline() - trueSettle(travel, from: 150)
        var follow = AboutCompanionTimeline(home: home, toward: CGPoint(x: 80, y: 40), at: 0)
        follow.follow(CGPoint(x: 80, y: 40), at: 400)
        follow.follow(CGPoint(x: 120, y: 60), at: 600)
        let followSlack = follow.settleDeadline() - trueSettle(follow, from: 600)
        print(String(
            format: "COMPANION-DEADLINE slack travel %.1f ms, return %.1f ms, follow %.1f ms",
            travelSlack, returnSlack, followSlack
        ))
        for slack in [travelSlack, returnSlack, followSlack] {
            XCTAssertGreaterThanOrEqual(slack, 0, "the deadline came before the disc was still")
        }
        XCTAssertLessThanOrEqual(travelSlack, 50, "the travel's pause is late")
        XCTAssertLessThanOrEqual(returnSlack, 50, "the return's pause is late")
    }

    func testTheDiscShrinksStretchesAndInvertsByDistance() {
        let parked = AboutMotion.companionPose(input: AboutMotionInput(), plateSize: plate)
        XCTAssertEqual(parked.diameter, AboutMotion.Plate.discDiameter)
        XCTAssertEqual(parked.inversion, 0)
        var previous = AboutMotion.Plate.discDiameter
        for distance in stride(from: 0.0, through: 120, by: 2) {
            for speed in [0.0, 600, 2_400, 9_000] {
                let input = AboutMotionInput(
                    companion: AboutCompanionState(
                        centre: CGPoint(x: home.x - distance, y: home.y),
                        velocity: CGVector(dx: -speed, dy: 0)
                    ),
                    companionSettled: false
                )
                let pose = AboutMotion.companionPose(input: input, plateSize: plate)
                XCTAssertEqual(pose.majorAxis * pose.minorAxis, pose.diameter * pose.diameter, accuracy: 1e-6, "the stretch changed the area")
                XCTAssertLessThanOrEqual(pose.stretch, 1.25 + 1e-9)
                if pose.diameter >= AboutMotion.Companion.stretchCeiling {
                    XCTAssertEqual(pose.stretch, 1, "a large disc stretched at \(distance) pt")
                }
                if pose.diameter <= AboutMotion.Companion.stretchFull {
                    XCTAssertEqual(pose.stretch, 1 + min(0.25, speed / 2_400), accuracy: 1e-9)
                }
                if distance >= 24 { XCTAssertEqual(pose.inversion, 1, accuracy: 1e-12) }
                if distance >= 90 { XCTAssertEqual(pose.diameter, 14, accuracy: 1e-9) }
                if speed == 0 {
                    XCTAssertLessThanOrEqual(pose.diameter, previous + 1e-9, "the disc grew as it left")
                    previous = pose.diameter
                }
            }
        }
    }

    func testReduceMotionAndIncreaseContrastKeepTheDiscParked() {
        for (reduce, contrast) in [(true, false), (false, true)] {
            let store = AboutMotionStore(now: { 0 }, scheduler: AboutTimerWakeScheduler())
            store.setReduceMotion(reduce)
            store.setIncreaseContrast(contrast)
            store.movePointer(CGPoint(x: 100, y: 40), at: 10)
            XCTAssertNil(store.companion, "the disc left with reduce \(reduce) contrast \(contrast)")
            let pose = AboutMotion.companionPose(input: store.input(at: 200), plateSize: plate)
            XCTAssertEqual(pose.diameter, AboutMotion.Plate.discDiameter)
            XCTAssertEqual(pose.centre, home)
        }
        // Turning contrast up while the disc is out sends it straight home.
        let store = AboutMotionStore(now: { 0 }, scheduler: AboutTimerWakeScheduler())
        store.movePointer(CGPoint(x: 100, y: 40), at: 10)
        XCTAssertNotNil(store.companion)
        store.setIncreaseContrast(true)
        let pose = AboutMotion.companionPose(input: store.input(at: 2_000), plateSize: plate)
        XCTAssertEqual(pose.centre, home)
        XCTAssertEqual(pose.diameter, AboutMotion.Plate.discDiameter)
    }

    /// A resize while the disc is on its way home moves its corner: the
    /// return bends toward the new corner from its presented state, with no
    /// jump at the resize or when the disc parks, and rests on the new corner.
    func testAResizeMidReturnRetargetsTheReturnWithoutAJump() {
        let scheduler = AboutDueScheduler()
        let store = AboutMotionStore(now: { MainActor.assumeIsolated { scheduler.time } }, scheduler: scheduler)
        store.plateSize = plate
        let frame = 1000.0 / 120
        /// The presented centre and velocity in points per millisecond. A
        /// parked disc is still, at the corner of the current plate.
        func state(at time: Double) -> (centre: CGPoint, velocity: CGVector) {
            let input = store.input(at: time)
            let centre = AboutMotion.companionPose(input: input, plateSize: store.plateSize).centre
            let velocity = input.companion?.velocity ?? .zero
            return (centre, CGVector(dx: velocity.dx / 1000, dy: velocity.dy / 1000))
        }
        func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

        let begin = scheduler.time
        store.movePointer(CGPoint(x: 80, y: 60), at: begin)
        scheduler.time += 800
        scheduler.fireAll()
        store.exitPointer(at: scheduler.time)
        // Between two frames a continuous spring moves by the trapezoid of
        // its two velocities, to within a tenth of a point at 120 Hz; a jump,
        // at the resize or when the disc parks, leaves its whole size here.
        let wider = CGSize(width: plate.width + 140, height: plate.height + 30)
        let resizeAt = scheduler.time + 120
        var resized = false
        var largestJump: CGFloat = 0
        var last = state(at: scheduler.time)
        while scheduler.time < begin + 3_000 {
            scheduler.time += frame
            if !resized, scheduler.time >= resizeAt {
                XCTAssertNotNil(store.companion, "the disc parked before the resize")
                store.plateSize = wider
                resized = true
            }
            scheduler.fireAll()
            let next = state(at: scheduler.time)
            let predicted = CGPoint(
                x: last.centre.x + (last.velocity.dx + next.velocity.dx) / 2 * frame,
                y: last.centre.y + (last.velocity.dy + next.velocity.dy) / 2 * frame
            )
            largestJump = max(largestJump, distance(predicted, next.centre))
            last = next
        }
        XCTAssertLessThanOrEqual(largestJump, 1, "the disc jumped between frames")
        XCTAssertNil(store.companion, "the disc did not park")
        let home = AboutMotion.Plate.discCentre(plateSize: wider)
        XCTAssertLessThanOrEqual(distance(last.centre, home), 0.001, "the disc did not rest on the new corner")
        print(String(format: "COMPANION-RESIZE largest jump %.4f pt", largestJump))
    }

    /// Leaving the corner, the disc never passes through a grey: its mean
    /// luminance stays within 3 percent of the darker of the porcelain face
    /// and the inverted plate at every distance of the crossfade.
    func testTheDiscNeverGreysAsItLeavesTheCorner() throws {
        FontFixture.register()
        let measured = try UIPreview.measureCompanionLuminance(distances: [0, 6, 12, 18, 24])
        let floor = min(measured.porcelain, measured.invertedPlate) - 0.03
        print(String(format: "COMPANION-LUMA porcelain %.4f inverted plate %.4f floor %.4f",
                     measured.porcelain, measured.invertedPlate, floor))
        for row in measured.rows {
            print(String(format: "COMPANION-LUMA %2.0f pt mean %.4f lowest %.4f", row.distance, row.mean, row.lowest))
            XCTAssertGreaterThanOrEqual(row.mean, floor, "the disc greyed at \(row.distance) pt")
        }
    }

    // MARK: Ripple

    func testTheRippleStaysInsideItsBoundsAndEnds() {
        let size = plate
        let origins = [CGPoint(x: 120, y: 40), CGPoint(x: 140, y: 60), CGPoint(x: 160, y: 50),
                       CGPoint(x: 300, y: 70), CGPoint(x: 310, y: 30)]
        var maxEnergy = 0.0
        var minRadius = Double.infinity
        var maxOffset = 0.0
        for elapsed in stride(from: 0.0, through: 900, by: 20) {
            let ripples = origins.enumerated().map { index, origin in
                AboutRipple(origin: origin, elapsed: elapsed + Double(index) * 15)
            }
            let input = AboutMotionInput(ripples: ripples)
            let motion = AboutMotion.Matrix.motion(input: input, plateSize: size, knockoutFrames: [:])
            for dot in motion.dots {
                maxEnergy = max(maxEnergy, dot.energy)
                minRadius = min(minRadius, Double(dot.radiusDelta))
                maxOffset = max(maxOffset, hypot(dot.offsetX, dot.offsetY))
            }
        }
        print(String(format: "RIPPLE-BOUNDS energy %.4f radius delta %.4f offset %.4f", maxEnergy, minRadius, maxOffset))
        XCTAssertLessThanOrEqual(maxEnergy, 1)
        XCTAssertGreaterThanOrEqual(minRadius, -AboutMotion.Matrix.rippleShrinkLimit - 1e-9)
        XCTAssertLessThanOrEqual(maxOffset, AboutMotion.Matrix.rippleDisplacementLimit + 1e-9)
        XCTAssertEqual(AboutMotion.Matrix.rippleDuration, AboutMotion.Matrix.rippleDecay * log(1 / AboutMotion.Matrix.rippleFloor), accuracy: 1e-9)
        let spent = AboutMotionInput(ripples: [AboutRipple(origin: origins[0], elapsed: AboutMotion.Matrix.rippleDuration)])
        XCTAssertTrue(AboutMotion.Matrix.motion(input: spent, plateSize: size, knockoutFrames: [:]).dots.isEmpty,
                      "a ripple past its lifetime still lit the lattice")
    }

    func testTheRippleTravelsAtItsSpeedAndCrestsBehindItsFront() {
        let elapsed = 300.0
        let front = AboutMotion.Matrix.rippleSpeed * elapsed
        let ahead = AboutMotion.Matrix.rippleWave(distance: front + 30, elapsed: elapsed)
        let atFront = AboutMotion.Matrix.rippleWave(distance: front, elapsed: elapsed)
        XCTAssertGreaterThan(atFront.height, 20 * abs(ahead.height), "the leading edge is not sharp")
        let wavelet = AboutMotion.Matrix.rippleWave(distance: front - AboutMotion.Matrix.rippleWavelength, elapsed: elapsed)
        XCTAssertGreaterThan(wavelet.height, 0, "no wavelet trails the front a wavelength behind")
        XCTAssertLessThan(wavelet.height, atFront.height)
    }
}

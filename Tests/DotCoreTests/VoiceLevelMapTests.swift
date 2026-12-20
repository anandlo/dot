import DotCore
import XCTest

/// The voice-anchored level map: a level in dBFS above a take's gate becomes a
/// share of the range a style can draw, anchored on the speaker's learned loud
/// speech.
final class VoiceLevelMapTests: XCTestCase {
    /// The bottom of the built-in microphone's window and the speech level
    /// learned on it, in dBFS.
    private static let builtInGate = LevelScale.gate(floor: -48.814186182490346)
    private static let builtInSpeech = -29.643103928823365

    // MARK: - The map's shape

    /// Nothing draws at or below the gate: the room is the zero of the map.
    func testZeroAtAndBelowTheGate() {
        let map = VoiceLevelMap(gateDBFS: -50, anchorDBFS: -30)!
        XCTAssertEqual(map.share(level: -50), 0)
        XCTAssertEqual(map.share(level: -60), 0)
        XCTAssertEqual(map.share(level: -.infinity), 0)
        XCTAssertGreaterThan(map.share(level: -50 + 1e-9), 0)
    }

    /// Loud speech draws at the anchor share, the top of the map at one, and a
    /// level above the top keeps drawing taller instead of sticking to one.
    func testTheAnchorShareTheTopAndTheHeadroom() {
        let map = VoiceLevelMap(gateDBFS: -50, anchorDBFS: -30)!
        XCTAssertEqual(map.share(level: -30), VoiceLevelMap.anchorShare, accuracy: 1e-12)
        XCTAssertEqual(map.share(level: -30), 0.68, accuracy: 1e-12)
        XCTAssertEqual(map.topDBFS, -18)
        XCTAssertEqual(map.share(level: -18), 1, accuracy: 1e-12)
        // Beyond the top the share rises without a clamp.
        XCTAssertGreaterThan(map.share(level: -17), 1)
        XCTAssertEqual(map.share(level: -17), 1 + 0.32 / 12, accuracy: 1e-12)
        XCTAssertGreaterThan(map.share(level: 0), map.share(level: -17))
    }

    /// Below the anchor the share is the lifted curve, `a ((L - G) / (A - G))^0.75`.
    func testTheLiftedCurveBelowTheAnchor() {
        let map = VoiceLevelMap(gateDBFS: -50, anchorDBFS: -30)!
        for level in stride(from: -49.0, through: -31.0, by: 1.0) {
            let expected = 0.68 * pow((level + 50) / 20, 0.75)
            XCTAssertEqual(map.share(level: level), expected, accuracy: 1e-12, "at \(level) dBFS")
        }
        // The lift spends more of the range on quiet speech than a straight line
        // from the gate to the anchor does: halfway up in decibels draws more
        // than half the anchor share.
        let halfway = map.share(level: -40)
        XCTAssertGreaterThan(halfway, 0.68 / 2)
        XCTAssertEqual(halfway, 0.68 * pow(0.5, 0.75), accuracy: 1e-12)
    }

    /// A room that sits almost at the speaker's own level still gets a curve:
    /// the anchor is lifted to at least ten decibels above the gate.
    func testTheAnchorGuardLiftsACloseAnchor() {
        let map = VoiceLevelMap(gateDBFS: -50, anchorDBFS: -48)!
        XCTAssertEqual(map.effectiveAnchorDBFS, -40)
        XCTAssertEqual(map.topDBFS, -28)
        XCTAssertEqual(map.share(level: -40), 0.68, accuracy: 1e-12)
        XCTAssertEqual(map.share(level: -28), 1, accuracy: 1e-12)
        // The curve below the anchor has room to bend: one decibel above the
        // gate is not already most of the anchor share.
        XCTAssertLessThan(map.share(level: -49), 0.2)
    }

    /// A level that is not a number draws nothing, and the map is continuous at
    /// the gate and at the anchor to the last bit.
    func testNonFiniteLevelsDrawNothing() {
        let map = VoiceLevelMap(gateDBFS: -50, anchorDBFS: -30)!
        XCTAssertEqual(map.share(level: .nan), 0)
        XCTAssertEqual(map.share(level: .infinity), 0)
        XCTAssertEqual(map.share(level: -.infinity), 0)

        let atGate = map.share(level: -50 + 1e-9)
        XCTAssertEqual(atGate, 0.68 * pow(1e-9 / 20, 0.75), accuracy: 1e-12)
        XCTAssertLessThan(atGate, 1e-5)
        let below = map.share(level: -30 - 1e-9)
        let above = map.share(level: -30 + 1e-9)
        XCTAssertEqual(below, above, accuracy: 1e-9)
    }

    /// A gate or an anchor that is not a number builds no map, so no function of
    /// the map can return a non-number.
    func testANonFiniteGateOrAnchorBuildsNoMap() {
        XCTAssertNil(VoiceLevelMap(gateDBFS: .nan, anchorDBFS: -30))
        XCTAssertNil(VoiceLevelMap(gateDBFS: .infinity, anchorDBFS: -30))
        XCTAssertNil(VoiceLevelMap(gateDBFS: -.infinity, anchorDBFS: -30))
        XCTAssertNil(VoiceLevelMap(gateDBFS: -50, anchorDBFS: .nan))
        XCTAssertNil(VoiceLevelMap(gateDBFS: -50, anchorDBFS: .infinity))
        XCTAssertNil(VoiceLevelMap(gateDBFS: -50, anchorDBFS: -.infinity))
        XCTAssertNotNil(VoiceLevelMap(gateDBFS: -50, anchorDBFS: -30))
    }

    /// The map is monotone: six decibels at the input never draws less, on every
    /// calibration the book can store.
    func testTheMapIsMonotoneNonDecreasing() {
        var pairs: [(Double, Double)] = []
        for floor in stride(from: -90.0, through: -30.0, by: 4.0) {
            let gate = LevelScale.gate(floor: floor)
            for speech in stride(from: -90.0, through: 6.0, by: 8.0) {
                pairs.append((gate, speech))
            }
        }
        // The calibration the app was measured on, and a room whose speech sits
        // on its own gate.
        pairs.append((Self.builtInGate, Self.builtInSpeech))
        pairs.append((-50, -50))
        pairs.append((-50, -70))
        let check = Self.propertyCheck { level, gate, anchor in
            VoiceLevelMap(gateDBFS: gate, anchorDBFS: anchor)!.share(level: level)
        }
        let result = check(pairs)
        XCTAssertTrue(result.pass, "the map failed: \(result.firstFailure ?? "")")
        XCTAssertGreaterThan(result.checks, 40_000, "the property check proved nothing")
    }

    /// The property check rejects a map that steps backwards above the anchor,
    /// so a passing result means something.
    func testThePropertyCheckRejectsAKnownBadMap() {
        let check = Self.propertyCheck { level, gate, anchor in
            let map = VoiceLevelMap(gateDBFS: gate, anchorDBFS: anchor)!
            let aEff = map.effectiveAnchorDBFS
            guard level > gate else { return 0 }
            if level < aEff { return map.share(level: level) }
            // Known bad: the share falls above the anchor.
            return 0.68 - 0.32 * (level - aEff) / 12
        }
        let result = check([(-50, -30)])
        XCTAssertFalse(result.pass, "the property check passed a map that falls")
        XCTAssertNotNil(result.firstFailure)
    }

    /// The two halves of a claim about a map: the gate, the anchor, the top and
    /// the slope over a dense grid, for many pairs of gate and anchor.
    struct PropertyResult {
        let pass: Bool
        let checks: Int
        let firstFailure: String?
    }

    static func propertyCheck(
        share: @escaping (_ level: Double, _ gate: Double, _ anchor: Double) -> Double
    ) -> ([ (Double, Double) ]) -> PropertyResult {
        { pairs in
            var checks = 0
            for (gate, anchor) in pairs {
                let aEff = max(anchor, gate + VoiceLevelMap.anchorGuardDB)
                let top = aEff + VoiceLevelMap.headroomDB
                let span = max(20, top - gate)
                let steps = 240
                var previous = share(gate - 30, gate, anchor)
                if previous > 0 {
                    return PropertyResult(pass: false, checks: checks, firstFailure: "drew \(previous) below the gate \(gate) at anchor \(anchor)")
                }
                for step in 1...steps {
                    let level = gate + span * Double(step) / Double(steps)
                    let value = share(level, gate, anchor)
                    checks += 1
                    if value.isNaN {
                        return PropertyResult(pass: false, checks: checks, firstFailure: "NaN share at \(level) dBFS, gate \(gate), anchor \(anchor)")
                    }
                    if value < 0 {
                        return PropertyResult(pass: false, checks: checks, firstFailure: "negative share at \(level) dBFS, gate \(gate), anchor \(anchor)")
                    }
                    if value < previous - 1e-12 {
                        return PropertyResult(pass: false, checks: checks, firstFailure: "fell from \(previous) to \(value) at \(level) dBFS, gate \(gate), anchor \(anchor)")
                    }
                    previous = value
                }
                let atAnchor = share(aEff, gate, anchor)
                checks += 1
                if abs(atAnchor - VoiceLevelMap.anchorShare) > 1e-9 {
                    return PropertyResult(pass: false, checks: checks, firstFailure: "drew \(atAnchor) at the effective anchor \(aEff), gate \(gate)")
                }
                let atTop = share(top, gate, anchor)
                checks += 1
                if abs(atTop - 1) > 1e-9 {
                    return PropertyResult(pass: false, checks: checks, firstFailure: "drew \(atTop) at the top \(top), gate \(gate)")
                }
                let belowAnchor = share(aEff - 1e-7, gate, anchor)
                let aboveAnchor = share(aEff + 1e-7, gate, anchor)
                checks += 1
                if abs(belowAnchor - aboveAnchor) > 1e-6 {
                    return PropertyResult(pass: false, checks: checks, firstFailure: "stepped from \(belowAnchor) to \(aboveAnchor) at the anchor \(aEff), gate \(gate)")
                }
            }
            return PropertyResult(pass: true, checks: checks, firstFailure: nil)
        }
    }

    // MARK: - The inverse

    /// The closed-form inverse of the lifted curve recovers the level from the
    /// share below the anchor.
    func testTheInverseRoundTripsBelowTheAnchor() {
        let maps = [
            VoiceLevelMap(gateDBFS: -50, anchorDBFS: -30)!,
            VoiceLevelMap(gateDBFS: Self.builtInGate, anchorDBFS: Self.builtInSpeech)!,
            VoiceLevelMap(gateDBFS: -52, anchorDBFS: -40)!
        ]
        for map in maps {
            for fraction in [0.02, 0.1, 0.25, 0.5, 0.67, 0.68] {
                let share = fraction * VoiceLevelMap.anchorShare / 0.68
                let level = map.level(atShare: share)
                XCTAssertEqual(map.share(level: level), share, accuracy: 1e-12, "share \(share)")
                XCTAssertEqual(
                    level,
                    map.gateDBFS + (map.effectiveAnchorDBFS - map.gateDBFS) * pow(share / 0.68, 4.0 / 3.0),
                    accuracy: 1e-12
                )
            }
        }
    }

    /// The inverse holds a share outside the anchor inside it.
    func testTheInverseHoldsItsShareInsideTheCurve() {
        let map = VoiceLevelMap(gateDBFS: -50, anchorDBFS: -30)!
        XCTAssertEqual(map.level(atShare: -1), map.gateDBFS, accuracy: 1e-12)
        XCTAssertEqual(map.level(atShare: 0), map.gateDBFS, accuracy: 1e-12)
        XCTAssertEqual(map.level(atShare: 1), map.effectiveAnchorDBFS, accuracy: 1e-12)
    }

    // MARK: - The fall limit

    /// The fall limit is the map's own: the reference headroom over the
    /// distance from the anchor to the hairline, floored by what a fall from
    /// the top to the hairline asks for in twelve bins.
    func testTheFallLimitFollowsTheMapsOwnReach() {
        let map = VoiceLevelMap(gateDBFS: -50, anchorDBFS: -30)!
        let headroom = map.effectiveAnchorDBFS - map.level(atShare: VoiceLevelMap.fallLimitShare)
        XCTAssertEqual(headroom, 20 - 20 * pow(0.1 / 0.68, 4.0 / 3.0), accuracy: 1e-12)
        XCTAssertEqual(
            map.fallLimitDBPerBin,
            max(
                WaveDynamicsMap.referenceFallLimitDBPerBin * headroom / WaveDynamicsMap.referenceSpeechHeadroomDB,
                0.9 * (map.topDBFS - map.gateDBFS) / WaveDynamicsMap.longestFallBins
            ),
            accuracy: 1e-12
        )
        // The built-in microphone's calibration:
        XCTAssertEqual(
            VoiceLevelMap(gateDBFS: Self.builtInGate, anchorDBFS: Self.builtInSpeech)!.fallLimitDBPerBin,
            4.302088152,
            accuracy: 1e-8
        )
    }

    /// The closed-form fall limit equals the level found by bisection, so the
    /// two agree on every calibration the book can store.
    func testTheFallLimitAgreesWithBisection() {
        for floor in stride(from: -90.0, through: -30.0, by: 5.0) {
            let gate = LevelScale.gate(floor: floor)
            for speech in stride(from: -90.0, through: 6.0, by: 6.0) {
                let map = VoiceLevelMap(gateDBFS: gate, anchorDBFS: speech)!
                let bisected = Self.bisectionLevel(atShare: VoiceLevelMap.fallLimitShare, gate: gate, anchor: speech)
                XCTAssertEqual(map.level(atShare: VoiceLevelMap.fallLimitShare), bisected, accuracy: 1e-6,
                               "gate \(gate), anchor \(speech)")
                let aEff = max(speech, gate + VoiceLevelMap.anchorGuardDB)
                let headroom = aEff - bisected
                let expected = max(7 * headroom / 22.769, 0.9 * (aEff + 12 - gate) / 12)
                XCTAssertEqual(map.fallLimitDBPerBin, expected, accuracy: 1e-6,
                               "gate \(gate), anchor \(speech)")
            }
        }
    }

    private static func bisectionLevel(atShare share: Double, gate: Double, anchor: Double) -> Double {
        let aEff = max(anchor, gate + VoiceLevelMap.anchorGuardDB)
        var low = gate
        var high = aEff
        for _ in 0..<80 {
            let mid = (low + high) / 2
            if VoiceLevelMap(gateDBFS: gate, anchorDBFS: anchor)!.share(level: mid) < share {
                low = mid
            } else {
                high = mid
            }
        }
        return (low + high) / 2
    }

    /// The fall limit is always finite and positive for every calibration the
    /// book can store.
    func testTheFallLimitIsAlwaysFiniteAndPositive() {
        for floor in stride(from: -90.0, through: -30.0, by: 3.0) {
            let gate = LevelScale.gate(floor: floor)
            for speech in stride(from: -90.0, through: 6.0, by: 3.0) {
                let map = VoiceLevelMap(gateDBFS: gate, anchorDBFS: speech)!
                let limit = map.fallLimitDBPerBin
                XCTAssertTrue(limit.isFinite && limit > 0, "gate \(gate), anchor \(speech): \(limit)")
            }
        }
    }

    // MARK: - The soft top

    /// The soft top is the share itself to 0.8 and eases toward one above it,
    /// so a level past the top still draws more and never reaches one.
    func testTheSoftTopBendsRatherThanClamps() {
        for share in stride(from: 0.0, through: 0.8, by: 0.05) {
            XCTAssertEqual(VoiceLevelMap.softTop(share), share, accuracy: 1e-12)
        }
        XCTAssertEqual(VoiceLevelMap.softTop(0.8), 0.8, accuracy: 1e-12)
        XCTAssertEqual(VoiceLevelMap.softTop(1.0), 0.8 + 0.2 * tanh(1), accuracy: 1e-12)
        var previous = 0.8
        for share in stride(from: 0.9, through: 4.0, by: 0.1) {
            let level = VoiceLevelMap.softTop(share)
            XCTAssertGreaterThan(level, previous, "the soft top stopped rising at \(share)")
            XCTAssertLessThan(level, 1, "the soft top clamped at \(share)")
            previous = level
        }
        XCTAssertEqual(VoiceLevelMap.softTop(.nan), 0)
        XCTAssertEqual(VoiceLevelMap.softTop(.infinity), 0)
        XCTAssertEqual(VoiceLevelMap.softTop(-1), -1, accuracy: 1e-12)
    }

    // MARK: - The anchor

    /// The anchor is the learned speech level, the peak less the crest for an
    /// entry learned before Dot measured speech, and nothing at all for a
    /// device with no usable calibration.
    func testTheAnchorComesFromTheCalibration() {
        var measured = MicrophoneCalibration(
            noiseFloorDBFS: -47.4,
            peakDBFS: -8.6,
            observedSamples: 2,
            updatedAt: Date(timeIntervalSince1970: 0),
            speechDBFS: -24
        )
        XCTAssertEqual(VoiceLevelMap.anchor(for: measured) ?? .nan, -24, accuracy: 1e-12)
        measured.speechDBFS = nil
        XCTAssertEqual(
            VoiceLevelMap.anchor(for: measured) ?? .nan,
            -8.6 - VoiceMeter.speechCrestDB,
            accuracy: 1e-12
        )
        XCTAssertNil(VoiceLevelMap.anchor(for: nil))
    }
}

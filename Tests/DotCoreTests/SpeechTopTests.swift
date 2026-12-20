import DotCore
import XCTest

@MainActor
final class SpeechTopTests: XCTestCase {
    private func calibration(floor: Double, peak: Double) -> MicrophoneCalibration {
        MicrophoneCalibration(
            noiseFloorDBFS: floor,
            peakDBFS: peak,
            observedSamples: 2,
            updatedAt: Date(timeIntervalSince1970: 0)
        )
    }

    func testAnUnheardMicrophoneUsesTheDefault() {
        let meter = VoiceMeter()
        XCTAssertEqual(meter.speechTop, VoiceMeter.defaultSpeechTop)
        meter.setCalibration(nil)
        XCTAssertEqual(meter.speechTop, VoiceMeter.defaultSpeechTop)
    }

    /// The anchor of a take is the learned peak less the crest allowance when
    /// the book has not measured speech, and a calibrated meter's speech
    /// reference is the anchor share of the map on the perceptual scale.
    func testTheReferenceIsTheLearnedPeakLessTheCrest() {
        let entry = calibration(floor: -47.4, peak: -8.6)
        XCTAssertEqual(
            VoiceLevelMap.anchor(for: entry) ?? .nan,
            -8.6 - VoiceMeter.speechCrestDB,
            accuracy: 1e-12
        )
        let meter = VoiceMeter()
        XCTAssertNil(meter.voiceAnchorDBFS, "an unheard meter has no anchor")
        meter.setCalibration(entry)
        XCTAssertEqual(meter.voiceAnchorDBFS ?? .nan, -8.6 - VoiceMeter.speechCrestDB, accuracy: 1e-12)
        XCTAssertEqual(meter.speechTop, VoiceMeter.anchorSpeechTop, accuracy: 1e-12)
        XCTAssertEqual(meter.speechTop, 0.543543, accuracy: 1e-6)
    }

    /// A measured speech level is the anchor as it is; the peak, which one
    /// cough can set, no longer enters.
    func testAMeasuredSpeechLevelIsUsedAndThePeakIsIgnored() throws {
        var entry = calibration(floor: -47.4, peak: -8.6)
        entry.speechDBFS = -24
        let meter = VoiceMeter()
        meter.setCalibration(entry)
        XCTAssertEqual(try XCTUnwrap(meter.voiceAnchorDBFS), -24, accuracy: 1e-12)
        XCTAssertEqual(meter.speechTop, VoiceMeter.anchorSpeechTop, accuracy: 1e-12)

        var coughed = entry
        coughed.peakDBFS = 0
        XCTAssertEqual(VoiceLevelMap.anchor(for: coughed) ?? .nan, -24, accuracy: 1e-12, "a cough's peak does not move the anchor")
        let after = VoiceMeter()
        after.setCalibration(coughed)
        XCTAssertEqual(after.voiceAnchorDBFS ?? .nan, -24, accuracy: 1e-12, "a cough's peak does not move the reference")
    }

    /// A device Dot has no usable calibration for anchors no map, so the
    /// styles keep the fixed scale.
    func testADeviceWithoutAUsableCalibrationHasNoAnchor() {
        XCTAssertNil(VoiceLevelMap.anchor(for: nil))
        let unobserved = MicrophoneCalibration(
            noiseFloorDBFS: -47.4,
            peakDBFS: -8.6,
            observedSamples: 0,
            updatedAt: Date(timeIntervalSince1970: 0)
        )
        XCTAssertNil(VoiceLevelMap.anchor(for: unobserved))
        let meter = VoiceMeter()
        meter.setCalibration(unobserved)
        XCTAssertNil(meter.voiceAnchorDBFS)
        XCTAssertEqual(meter.speechTop, VoiceMeter.defaultSpeechTop, accuracy: 1e-12)
    }

    /// A fan that lifts the room during a take lifts the bottom of the window.
    /// The take's reference does not move with it: a calibrated take is
    /// anchored on the speaker's learned loud speech, which is frozen for the
    /// take, while the map's gate follows the room. Every sample keeps the
    /// reference it was written with, so what is already drawn is never
    /// rescaled.
    func testARisingRoomKeepsSpeechAtTheReferenceAndLeavesOldSamplesAlone() throws {
        var entry = calibration(floor: -47.4, peak: -8.6)
        entry.speechDBFS = -24
        let meter = VoiceMeter()
        meter.setCalibration(entry)
        meter.seed(floor: entry.noiseFloorDBFS)
        let rate = 60.0
        var tick = 0
        func push(_ decibels: Double, seconds: Double) {
            for _ in 0..<Int(seconds * rate) {
                meter.push(decibels: decibels, now: Double(tick) / rate)
                tick += 1
            }
        }
        push(-47, seconds: 1)
        var tops: [Double] = []
        meter.copyOrderedSpeechTops(into: &tops)
        let writtenBefore = meter.writtenSamples
        let before = try XCTUnwrap(tops.last)
        XCTAssertEqual(meter.speechTop, before, accuracy: 1e-12)

        // The history holds five seconds, so the rise has to fit beside the
        // samples it is compared with. The tracked floor stops at -40 dBFS.
        push(-36, seconds: 4)
        let floor = try XCTUnwrap(meter.floorDBFS)
        XCTAssertGreaterThan(floor, -41, "the room did not rise, so the test proves nothing")
        let after = meter.speechTop
        XCTAssertEqual(after, before, accuracy: 1e-12, "the reference moved with the room")
        XCTAssertEqual(after, VoiceMeter.anchorSpeechTop, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(meter.voiceAnchorDBFS), -24, accuracy: 1e-12, "the anchor moved during the take")

        // The samples from before the room rose keep the reference each was
        // written with.
        let snapshot = tops
        meter.copyOrderedSpeechTops(into: &tops)
        let elapsed = meter.writtenSamples - writtenBefore
        let kept = tops.count - elapsed
        XCTAssertGreaterThanOrEqual(kept, 30, "too few old samples remain to compare")
        for offset in 0..<kept {
            XCTAssertEqual(tops[offset], snapshot[offset + elapsed], accuracy: 1e-12)
        }
        XCTAssertEqual(try XCTUnwrap(tops.last), after, accuracy: 1e-12)
    }

    /// Each stored reference stays paired with its sample across the ring's
    /// seam and after a reset.
    func testReferencesStayPairedWithTheirSamplesAcrossTheSeamAndAReset() {
        var quiet = calibration(floor: -47.4, peak: -8.6)
        quiet.speechDBFS = -24
        let meter = VoiceMeter()
        meter.setCalibration(quiet)
        meter.seed(floor: quiet.noiseFloorDBFS)
        var tick = 0
        func push(_ decibels: Double, count: Int) {
            for _ in 0..<count {
                meter.push(decibels: decibels, now: Double(tick) / VoiceMeter.sampleRate)
                tick += 1
            }
        }
        let length = VoiceMeter.historyLength
        push(-47, count: length + 10)
        let quietTop = meter.speechTop
        // A calibrated take reads the anchor share whatever its device, so the
        // reference only moves when the take loses its calibration.
        meter.setCalibration(nil)
        let loudTop = meter.speechTop
        XCTAssertGreaterThan(abs(loudTop - quietTop), 0.05, "the two references match, so the test proves nothing")
        push(-47, count: 7)
        XCTAssertEqual(meter.writtenSamples, length + 17, "a push wrote other than one sample")

        var tops: [Double] = []
        meter.copyOrderedSpeechTops(into: &tops)
        XCTAssertEqual(tops.count, length)
        for top in tops.suffix(7) { XCTAssertEqual(top, loudTop, accuracy: 1e-12) }
        XCTAssertEqual(tops[length - 8], quietTop, accuracy: 1e-12)

        meter.reset()
        meter.setCalibration(quiet)
        meter.seed(floor: quiet.noiseFloorDBFS)
        tick = 0
        push(-20, count: 1)
        XCTAssertEqual(meter.writtenSamples, 1)
        var history: [Double] = []
        meter.copyOrderedHistory(into: &history)
        meter.copyOrderedSpeechTops(into: &tops)
        XCTAssertGreaterThan(history[length - 1], 0, "the first sample after the reset is not the newest")
        XCTAssertTrue(history.dropLast().allSatisfy { $0 == 0 }, "samples from before the reset survived")
        XCTAssertEqual(tops[length - 1], meter.speechTop, accuracy: 1e-12)
        XCTAssertNotEqual(meter.speechTop, VoiceMeter.defaultSpeechTop, accuracy: 1e-3, "the new reference matches the reset value, so the test proves nothing")
        XCTAssertTrue(tops.dropLast().allSatisfy { $0 == VoiceMeter.defaultSpeechTop }, "references from before the reset survived")
    }

    /// A meter with no calibration keeps the reference of the window it draws
    /// on, and a room that lifts the bottom of that window pushes the reference
    /// down to the bottom of ``VoiceMeter/speechTopRange``: at the tracked
    /// floor's ceiling the position would be 0.2405 without the clamp.
    func testAnUncalibratedReferenceIsHeldAtTheBottomOfItsRange() throws {
        let meter = VoiceMeter()
        meter.setCalibration(nil)
        let rate = 60.0
        var tick = 0
        for _ in 0..<Int(8 * rate) {
            meter.push(decibels: -40, now: Double(tick) / rate)
            tick += 1
        }
        let floor = try XCTUnwrap(meter.floorDBFS)
        XCTAssertEqual(floor, -40, accuracy: 1e-9, "the tracked room did not reach its ceiling")
        XCTAssertNil(meter.voiceAnchorDBFS, "an uncalibrated meter took an anchor")
        let bottom = max(LevelScale.window(for: nil).bottomDBFS, LevelScale.gate(floor: floor))
        let span = LevelScale.ceilingDBFS - bottom
        let position = (meter.speechReferenceDBFS - bottom) / span
        XCTAssertLessThan(
            position, VoiceMeter.speechTopRange.lowerBound,
            "the clamp does not bind, so the test proves nothing"
        )
        XCTAssertEqual(position, 0.2405, accuracy: 1e-3)
        XCTAssertEqual(meter.speechTop, VoiceMeter.speechTopRange.lowerBound, accuracy: 1e-12)
    }

    /// A calibrated meter's reference is the anchor share of its map whatever
    /// the device, and it sits inside the range the styles hold a reference to.
    /// A meter with no calibration keeps the shipped position, inside the same
    /// range.
    func testTheReferenceIsHeldInsideItsRange() {
        let quiet = VoiceMeter()
        quiet.setCalibration(calibration(floor: -47, peak: -40))
        XCTAssertEqual(quiet.speechTop, VoiceMeter.anchorSpeechTop, accuracy: 1e-12)
        let hot = VoiceMeter()
        hot.setCalibration(calibration(floor: -50, peak: 6))
        XCTAssertEqual(hot.speechTop, VoiceMeter.anchorSpeechTop, accuracy: 1e-12)
        XCTAssertTrue(VoiceMeter.speechTopRange.contains(VoiceMeter.anchorSpeechTop))

        let shipped = VoiceMeter()
        XCTAssertEqual(shipped.speechTop, VoiceMeter.defaultSpeechTop, accuracy: 1e-12)
        XCTAssertTrue(VoiceMeter.speechTopRange.contains(shipped.speechTop))
    }
}

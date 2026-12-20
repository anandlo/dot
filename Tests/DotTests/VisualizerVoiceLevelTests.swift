import DotCore
@testable import Dot
import XCTest

/// The voice-anchored level map as the styles read it: the Wave row's share, the
/// Halo ring's reach, the Matrix dot's exponent, the Stardust grain count, and
/// the anchor a take carries across threads.
@MainActor
final class VisualizerVoiceLevelTests: XCTestCase {
    /// The built-in microphone calibration, as stored.
    private static let builtInFloor = -48.814186182490346
    private static let builtInSpeech = -29.643103928823365
    private var builtInGate: Double { LevelScale.gate(floor: Self.builtInFloor) }

    private func calibration(floor: Double, speech: Double?) -> MicrophoneCalibration {
        MicrophoneCalibration(
            noiseFloorDBFS: floor,
            peakDBFS: -13.5,
            observedSamples: 42,
            updatedAt: Date(timeIntervalSince1970: 0),
            speechDBFS: speech
        )
    }

    // MARK: - The Wave row

    private func bin(_ index: Int, decibels: Double, rate: Double = 48_000) -> WaveRmsBin {
        let frames = WaveBinAccumulator.frames(for: rate)
        return WaveRmsBin(
            index: index,
            decibels: decibels,
            endFrame: (index + 1) * frames,
            frames: frames,
            sampleRate: rate
        )
    }

    /// One bin's drawn share from a tracker begun on `bottom` and `anchor`.
    private func firstShare(decibels: Double, bottom: Double, anchor: Double?) -> Double {
        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: bottom, anchorDBFS: anchor)
        var buffer = [Double](repeating: 0, count: WaveDynamicsTracker.historyLength)
        var share = Double.nan
        for tick in 0...3 {
            let delivers = tick == 0
            let reading = WaveBinReading(
                stream: 1,
                bins: delivers ? [bin(0, decibels: decibels)] : [],
                completedCount: 1
            )
            tracker.advance(writtenSamples: tick + 1, reading: reading, now: Double(tick + 1) / 60)
            if delivers {
                tracker.copyOrderedShares(into: &buffer)
                share = buffer[WaveDynamicsTracker.historyLength - 1]
            }
        }
        return share
    }

    /// On the built-in calibration the speaker's own loud speech fills the row:
    /// the share is the anchor share of the map through the row's toe and soft
    /// top, 0.63. The map the app shipped put the same level at 0.24.
    func testBuiltInSpeechDrawsTheAnchorShare() {
        let speech = Self.builtInSpeech
        let share = firstShare(decibels: speech, bottom: builtInGate, anchor: speech)
        let map = VoiceLevelMap(gateDBFS: builtInGate, anchorDBFS: speech)!
        XCTAssertEqual(share, WaveDynamicsMap.share(u: map.share(level: speech)), accuracy: 0)
        XCTAssertEqual(share, 0.63, accuracy: 1e-12)
        XCTAssertGreaterThanOrEqual(share, 0.45, "loud speech on the built-in microphone draws \(share) of the row")

        // The linear map the app shipped for the same level and window, which
        // drew speech at a quarter of the row.
        let span = WaveDynamicsMap.spanDB(learnedSpeechDBFS: speech, windowBottomDBFS: builtInGate)
        let shipped = WaveDynamicsMap.share(decibels: speech, windowBottomDBFS: builtInGate, spanDB: span)
        XCTAssertEqual(shipped, 0.2557, accuracy: 0.001)
        XCTAssertGreaterThan(share, shipped + 0.3)
    }

    /// A take with no anchor keeps the map the app shipped for it: the linear
    /// map of the fixed span, whose share at a level and window is the old
    /// formula to the last bit.
    func testAnUncalibratedTakeKeepsTheShippedMap() {
        let bottom = LevelScale.fixedWindow.bottomDBFS
        for level in [-44.0, -30.0, -18.0, -6.0] {
            let share = firstShare(decibels: level, bottom: bottom, anchor: nil)
            let expected = WaveDynamicsMap.share(decibels: level, windowBottomDBFS: bottom, spanDB: WaveDynamicsMap.spanDB)
            XCTAssertEqual(share.bitPattern, expected.bitPattern, "at \(level) dBFS")
        }
        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: bottom, anchorDBFS: nil)
        XCTAssertNil(tracker.voiceMap)
        XCTAssertEqual(tracker.mapSpanDB, 36)
        XCTAssertEqual(
            tracker.fallLimitDBPerBin,
            WaveDynamicsMap.fallLimitDBPerBin(
                learnedSpeechDBFS: nil,
                windowBottomDBFS: bottom,
                spanDB: WaveDynamicsMap.spanDB
            )
        )
    }

    /// A calibration with no measured speech anchors on the peak less the
    /// crest, so the take still draws on the voice's map.
    func testACalibrationWithoutSpeechAnchorsOnThePeak() {
        let entry = calibration(floor: Self.builtInFloor, speech: nil)
        let anchor = VoiceLevelMap.anchor(for: entry)
        XCTAssertEqual(anchor ?? .nan, -13.5 - VoiceMeter.speechCrestDB, accuracy: 1e-12)
        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: builtInGate, anchorDBFS: anchor)
        let map = VoiceLevelMap(gateDBFS: builtInGate, anchorDBFS: -13.5 - VoiceMeter.speechCrestDB)!
        XCTAssertEqual(tracker.voiceMap, map)
        XCTAssertEqual(tracker.fallLimitDBPerBin, map.fallLimitDBPerBin, accuracy: 0)
    }

    // MARK: - Halo

    /// Halo's ring radius reads the voice to the 1.25 power rather than 1.50,
    /// so an ordinary syllable moves a ring further out while rest stays where
    /// it was.
    func testHaloRingsReadTheVoiceAtTheChosenExponent() {
        XCTAssertEqual(HUDWaveform.Halo.ringRadiusExponent, 1.25)
        for energy in [0.0, 0.25, 0.5, 0.75, 1.0] {
            let radius = Double(HUDWaveform.Halo.radius(ring: 0, width: 323.5, energy: energy))
            let rest = Double(HUDWaveform.Halo.radius(ring: 0, width: 323.5, energy: 0))
            let full = Double(HUDWaveform.Halo.radius(ring: 0, width: 323.5, energy: 1))
            let share = (radius - rest) / (full - rest)
            XCTAssertEqual(share, pow(energy, 1.25), accuracy: 1e-12, "at energy \(energy)")
        }
    }

    // MARK: - Matrix

    /// A dot in a quiet column draws at the exponent the grid shipped with;
    /// once the voice reaches a quarter of the meter's range it draws at the
    /// brighter one, eased in between.
    func testMatrixDotsBrightenWithTheVoiceOfTheirOwnMoment() {
        XCTAssertEqual(HUDWaveform.MatrixLattice.displayExponent, 1.60)
        XCTAssertEqual(HUDWaveform.MatrixLattice.displayExponent(forVoice: 0), 1.60, accuracy: 1e-12)
        XCTAssertEqual(HUDWaveform.MatrixLattice.displayExponent(forVoice: 0.1), 1.60 - 0.4 * (0.4 * 0.4 * (3 - 2 * 0.4)), accuracy: 1e-12)
        XCTAssertEqual(HUDWaveform.MatrixLattice.displayExponent(forVoice: 0.25), 1.20, accuracy: 1e-12)
        XCTAssertEqual(HUDWaveform.MatrixLattice.displayExponent(forVoice: 0.5), 1.20, accuracy: 1e-12)
        XCTAssertEqual(HUDWaveform.MatrixLattice.displayExponent(forVoice: 1), 1.20, accuracy: 1e-12)

        // The dots of a frame take their level from the meter's sample at their
        // own tick, and a tick the history does not hold reads quiet.
        let history: [Double] = [0.0, 0.1, 0.3, 0.5, 0.9]
        XCTAssertEqual(
            HUDWaveform.MatrixLattice.voiceLevel(sampleTick: 4, history: history, writtenSamples: 5),
            0.9,
            accuracy: 1e-12
        )
        XCTAssertEqual(
            HUDWaveform.MatrixLattice.voiceLevel(sampleTick: 0, history: history, writtenSamples: 5),
            0.0,
            accuracy: 1e-12
        )
        XCTAssertEqual(
            HUDWaveform.MatrixLattice.voiceLevel(sampleTick: -2, history: history, writtenSamples: 5),
            0,
            accuracy: 1e-12
        )
        XCTAssertEqual(
            HUDWaveform.MatrixLattice.voiceLevel(sampleTick: 4, history: history, writtenSamples: nil),
            0,
            accuracy: 1e-12
        )
    }

    /// The still lattice (Reduce Motion) draws its bands by offset from the
    /// newest sample, so it must read the voice of that same offset: the newest
    /// column is the newest sample and a column whose own sample was quiet stays
    /// at the rest exponent.
    func testTheStillLatticeReadsTheVoiceOfItsOwnColumn() throws {
        let size = CGSize(width: 323.5, height: 26)
        let length = VoiceMeter.historyLength
        var history = [Double](repeating: 0, count: length)
        // The newest three samples are loud: offsets 0, 1 and 2.
        for offset in 0..<3 { history[length - 1 - offset] = 0.9 }
        // The bands of the grid come from the spectrum, so every column has a
        // band energy to draw and the exponent alone decides its light.
        let spectrum = [AudioSpectrumFrame](
            repeating: AudioSpectrumFrame(bands: (0.6, 0.6, 0.6, 0.6, 0.6)),
            count: 12
        )
        let dots = HUDWaveform.matrixDots(
            in: size,
            history: history,
            spectrumHistory: spectrum,
            phase: 0,
            time: 0,
            reduceMotion: true,
            writtenSamples: 50
        )
        let columns = Dictionary(grouping: dots, by: \.column)
        XCTAssertGreaterThanOrEqual(columns.keys.max() ?? 0, 2, "the still grid drew too few columns")

        let newest = try XCTUnwrap(columns[0], "the still grid drew no column 0")
        XCTAssertEqual(newest.count, HUDWaveform.MatrixLattice.rows)
        for dot in newest {
            XCTAssertEqual(dot.energy, 0.6, accuracy: 1e-12, "column 0 row \(dot.row) band")
            XCTAssertGreaterThan(
                abs(pow(dot.energy, 1.20) - pow(dot.energy, 1.60)), 0.01,
                "the two exponents draw the same, so the test proves nothing"
            )
            XCTAssertEqual(dot.display, pow(dot.energy, 1.20), accuracy: 1e-12, "column 0 row \(dot.row)")
        }

        // Column 2 reads offset 4, a sample the meter held at zero.
        let quiet = try XCTUnwrap(columns[2], "the still grid drew no column 2")
        XCTAssertEqual(quiet.count, HUDWaveform.MatrixLattice.rows)
        for dot in quiet {
            XCTAssertEqual(dot.energy, 0.6, accuracy: 1e-12, "column 2 row \(dot.row) band")
            XCTAssertEqual(dot.display, pow(dot.energy, 1.60), accuracy: 1e-12, "column 2 row \(dot.row)")
        }

        // A still with no meter behind its history keeps the rest exponent on
        // every column, as it always drew.
        let still = HUDWaveform.matrixDots(
            in: size,
            history: history,
            spectrumHistory: spectrum,
            phase: 0,
            time: 0,
            reduceMotion: true,
            writtenSamples: nil
        )
        XCTAssertEqual(still.count, dots.count)
        for dot in still {
            XCTAssertEqual(
                dot.display, pow(dot.energy, 1.60), accuracy: 1e-12,
                "a still with no meter, column \(dot.column)"
            )
        }
    }

    // MARK: - Stardust

    /// Stardust births two grains at rest and twenty-four at full open, and a
    /// full-open tick is louder and glints more often than the style shipped.
    func testStardustGrainsFollowTheVoice() {
        let dust = HUDWaveform.Stardust.self
        XCTAssertEqual(dust.grainCount(open: 0), 2)
        XCTAssertEqual(dust.grainCount(open: 1), 24)
        XCTAssertEqual(dust.grainCount(open: 0.5), 2 + Int(22 * pow(0.5, 1.5)))
        XCTAssertEqual(dust.Seeds.perTick, 24)
        for a in [0.0, 0.25, 0.5, 0.75, 1.0] {
            XCTAssertLessThanOrEqual(dust.grainCount(open: a), dust.Seeds.perTick, "at \(a)")
            XCTAssertGreaterThanOrEqual(dust.grainCount(open: a), 2, "at \(a)")
        }
        // 2 at rest and 24 at full open bound the count over the whole range.
        XCTAssertLessThan(dust.grainCount(open: 0.2), dust.grainCount(open: 0.8))
        XCTAssertEqual(dust.loudCoefficient(open: 0), 0.45, accuracy: 1e-12)
        XCTAssertEqual(dust.loudCoefficient(open: 1), 1.50, accuracy: 1e-12)
        XCTAssertEqual(dust.glintThreshold(), 0.88, accuracy: 1e-12)
        XCTAssertEqual(dust.glintGain(0), 1, accuracy: 1e-12)
        XCTAssertEqual(dust.glintGain(1), 7, accuracy: 1e-12)
    }

    // MARK: - The anchor across threads

    /// The anchor a take is drawn on is a scalar of the meter's state, so the
    /// main thread's meter and the visualizer thread's meter stay the same
    /// meter across a handoff, and a restore reads the same map.
    func testTheMeterStateCarriesTheAnchor() throws {
        let entry = calibration(floor: Self.builtInFloor, speech: Self.builtInSpeech)
        let meter = VoiceMeter()
        meter.setCalibration(entry)
        meter.seed(floor: entry.noiseFloorDBFS)
        for step in 0..<40 {
            meter.push(decibels: Self.builtInSpeech, now: Double(step) / VoiceMeter.sampleRate)
        }
        let state = meter.state
        XCTAssertEqual(state.voiceAnchorDBFS ?? .nan, Self.builtInSpeech, accuracy: 1e-12)
        XCTAssertEqual(meter.speechTop, VoiceMeter.anchorSpeechTop, accuracy: 1e-12)

        var history: [Double] = []
        var tops: [Double] = []
        meter.copyOrderedHistory(into: &history)
        meter.copyOrderedSpeechTops(into: &tops)
        let scalars = meter.scalars
        XCTAssertEqual(scalars.voiceAnchorDBFS ?? .nan, Self.builtInSpeech, accuracy: 1e-12)
        let rebuilt = try XCTUnwrap(VoiceMeter.State(scalars: scalars, orderedHistory: history, orderedSpeechTops: tops))

        let other = VoiceMeter()
        other.restore(rebuilt)
        XCTAssertEqual(other.voiceAnchorDBFS, meter.voiceAnchorDBFS)
        XCTAssertEqual(other.speechTop, meter.speechTop, accuracy: 1e-12)
        XCTAssertEqual(other.level, meter.level, accuracy: 1e-12)

        // Both meters are the same map afterwards: the same next frame draws the
        // same level on each.
        let now = Double(meter.writtenSamples) / VoiceMeter.sampleRate
        meter.push(decibels: Self.builtInSpeech - 12, now: now)
        other.push(decibels: Self.builtInSpeech - 12, now: now)
        XCTAssertEqual(other.level, meter.level, accuracy: 1e-12)
        XCTAssertEqual(other.windowSpanDB, meter.windowSpanDB, accuracy: 1e-12)
    }

    /// A take on a device with no calibration carries no anchor, so its state
    /// restores the fixed scale.
    func testAnUncalibratedMeterStateHasNoAnchor() {
        let meter = VoiceMeter()
        meter.setCalibration(nil)
        meter.push(decibels: -30, now: 0)
        XCTAssertNil(meter.state.voiceAnchorDBFS)
        XCTAssertNil(meter.scalars.voiceAnchorDBFS)
        let other = VoiceMeter()
        other.restore(meter.state)
        XCTAssertNil(other.voiceAnchorDBFS)
        XCTAssertEqual(other.speechTop, VoiceMeter.defaultSpeechTop, accuracy: 1e-12)
    }

    /// A window bottom that is not a number builds no map: the tracker has no
    /// voice map, keeps the fixed span and starts with a finite positive fall
    /// limit.
    func testATakeOnANonFiniteWindowBottomBuildsNoMapAndKeepsTheFixedSpanAndLimit() {
        var tracker = WaveDynamicsTracker()
        tracker.begin(windowBottomDBFS: .nan, anchorDBFS: -30)
        XCTAssertNil(tracker.voiceMap)
        XCTAssertEqual(tracker.mapSpanDB, 36)
        XCTAssertTrue(tracker.fallLimitDBPerBin.isFinite && tracker.fallLimitDBPerBin > 0)
    }

    /// A calibration change mid-take moves the meter to the new device's anchor,
    /// as it moves its window today.
    func testACalibrationChangeMidTakeMovesTheAnchor() {
        let meter = VoiceMeter()
        meter.setCalibration(calibration(floor: Self.builtInFloor, speech: Self.builtInSpeech))
        XCTAssertEqual(meter.voiceAnchorDBFS ?? .nan, Self.builtInSpeech, accuracy: 1e-12)
        meter.setCalibration(calibration(floor: -55.55, speech: -17.05))
        XCTAssertEqual(meter.voiceAnchorDBFS ?? .nan, -17.05, accuracy: 1e-12)
        meter.setCalibration(nil)
        XCTAssertNil(meter.voiceAnchorDBFS)
        XCTAssertEqual(meter.speechTop, VoiceMeter.defaultSpeechTop, accuracy: 1e-12)
    }
}

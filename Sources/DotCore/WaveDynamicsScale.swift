import Foundation

/// The map the Wave row draws a level in dBFS through.
///
/// A bar's height is a share of the row's reach on this map of a level in
/// dBFS above the bottom of the meter's own window. The map is absolute: it
/// reads dBFS, so the same voice on the same window draws the same height on
/// every take, and the window's bottom is the meter's, so a quiet headset's
/// room is still the floor the voice is drawn above.
public enum WaveDynamicsMap {
    /// How far above the window's bottom the map's zero sits, in decibels.
    ///
    /// The bottom of the scale is the room, and a room is not a voice: the six
    /// decibels above it are the hairline, so a fan the floor tracker has not
    /// learned yet is drawn at rest instead of as a voice.
    public static let offsetDB: Double = 6
    /// How many decibels the map's body spans when no speech level is known.
    public static let spanDB: Double = 36
    /// How far above the learned speech level the map's top sits, in decibels.
    public static let speechHeadroomDB: Double = 10
    /// The narrowest span a learned speech level may ask for, in decibels.
    public static let minimumSpanDB: Double = 30
    /// The widest span a learned speech level may ask for, in decibels.
    public static let maximumSpanDB: Double = 50
    /// Where the squared toe ends, as a share of the span.
    public static let toeEnd: Double = 0.1
    /// The decibels a silent bin is given before it reaches the map.
    public static let silenceDBFS: Double = LevelScale.silenceDBFS
    /// Where the soft top starts bending, in share.
    public static let softTopStart: Double = 0.8
    /// How far the soft top may rise above that, in share.
    public static let softTopRange: Double = 0.2

    /// A level in dBFS that is safe to put through the map or a follower.
    public static func finite(_ decibels: Double) -> Double {
        decibels.isFinite ? decibels : silenceDBFS
    }

    /// The span a take is drawn over, from the input's learned speech level.
    ///
    /// With `L_s` the speech level the calibration book learned for the input,
    /// `B` the bottom of the meter's window for the take, and `T = L_s + 10`
    /// the map's top: `S = clamp(T - (B + 6), 30, 50)`. An input with no
    /// learned speech level keeps the fixed span, ``spanDB``.
    public static func spanDB(learnedSpeechDBFS: Double?, windowBottomDBFS: Double) -> Double {
        guard let speech = learnedSpeechDBFS, speech.isFinite, windowBottomDBFS.isFinite else {
            return spanDB
        }
        let top = speech + speechHeadroomDB
        return min(max(top - (windowBottomDBFS + offsetDB), minimumSpanDB), maximumSpanDB)
    }

    /// The share of the row's reach a level draws, from `0` to nearly `1`.
    ///
    /// With `B` the bottom of the meter's window, `S` the map's span and `L`
    /// the level in dBFS:
    ///
    ///     u = (L - (B + 6)) / S
    ///
    /// `u <= 0` is the hairline and the share is zero. Below `u = 0.1` the
    /// toe squares in, `s = u^2 / 0.2`, so a whisper just above the room rises
    /// out of the hairline without a step. Above it the body is straight in
    /// decibels, `s = u - 0.05`, which is `0.64 pt/dB` on the 24 pt row with
    /// the fixed 36 dB span. Above `s = 0.8` the soft top bends as
    /// `0.8 + 0.2 tanh((s - 0.8) / 0.2)`, which approaches one and never
    /// clamps: a louder level is always drawn taller, and no level is
    /// flattened against a ceiling.
    ///
    /// - Parameters:
    ///   - decibels: the level in dBFS.
    ///   - windowBottomDBFS: the bottom of the meter's window for the take.
    ///   - spanDB: the map's span in decibels; ``spanDB`` when no learned
    ///     speech level sets it.
    public static func share(
        decibels: Double,
        windowBottomDBFS: Double,
        spanDB: Double = WaveDynamicsMap.spanDB
    ) -> Double {
        let level = finite(decibels)
        let span = spanDB.isFinite && spanDB > 0 ? spanDB : WaveDynamicsMap.spanDB
        return share(u: (level - (windowBottomDBFS + offsetDB)) / span)
    }

    /// The share of the row's reach a position `u` along the map draws, from
    /// `0` to nearly `1`.
    ///
    /// `u` is a share of the map before its shape: `0` is the hairline and `1`
    /// is the top of the map's body. The toe squares in below ``toeEnd``, the
    /// body is straight above it, and the soft top eases the top toward one.
    /// A decibel level becomes this `u` in
    /// ``share(decibels:windowBottomDBFS:spanDB:)``; a style that has its own
    /// map of a level onto a share, such as ``VoiceLevelMap``, hands the share
    /// it computed straight to this function so the row's toe and soft top are
    /// the same whatever the map below them is.
    ///
    /// - Parameter u: the position along the map's body.
    /// - Returns: the share of the row's reach.
    public static func share(u: Double) -> Double {
        guard u > 0 else { return 0 }
        var s: Double
        if u < toeEnd {
            s = u * u / (2 * toeEnd)
        } else {
            s = u - toeEnd / 2
        }
        if s > softTopStart {
            s = softTopStart + softTopRange * tanh((s - softTopStart) / softTopRange)
        }
        return s
    }

    /// How fast the contrast follower follows a rise, in seconds.
    public static let contrastAttackTau: TimeInterval = 0.120
    /// How fast the contrast follower lets go, in seconds.
    public static let contrastReleaseTau: TimeInterval = 0.500
    /// How much of the distance a level stands above the slow follower is
    /// added back to it, in dB.
    public static let contrastGain: Double = 0.5
    /// The fall limit the scaling was fitted to, in decibels per 50 ms bin.
    ///
    /// Seven is the limit chosen on the owner's AirPods trial calibration,
    /// floor -54.29 dBFS and speech -17.88 dBFS, whose map bottom is -50.29
    /// dBFS and whose span is 36.41 dB. On that map the speech level stands
    /// ``referenceSpeechHeadroomDB``, 22.769 dB, above the level drawn at
    /// share 0.05, `u = 0.1`, which is `B + 6 + 0.1 S` dBFS, so seven draws a
    /// fall from the speech level to share 0.05 in 22.769 / 7 = 3.25 bins, and
    /// ``fallLimitDBPerBin(learnedSpeechDBFS:windowBottomDBFS:spanDB:)`` keeps
    /// that time on every map where its lower bound does not bind.
    ///
    /// Two bounds on that reference span, with the bar before a fall drawn at
    /// the speech level, are what seven satisfies:
    ///
    /// - A pause reaches share 0.05 within 200 ms, four bins, only if four
    ///   bins of fall cover the 22.769 dB, which needs r above about 5.7 dB
    ///   per bin. Seven covers it at the fourth bin, 200 ms.
    /// - A dip of three bins (150 ms) stays above share 0.05 only if three
    ///   bins of fall stay short of it, which needs r below 22.769 / 3, about
    ///   7.59 dB per bin.
    ///   Seven keeps a 150 ms dip above share 0.05 at every depth.
    public static let referenceFallLimitDBPerBin: Double = 7
    /// How far above the level drawn at share 0.05 the speech level sits on
    /// the calibration ``referenceFallLimitDBPerBin`` was chosen on, in dB.
    ///
    /// That level is `B + 6 + 0.1 S` dBFS, with `B` the window bottom and `S`
    /// the span. On the reference calibration `B` is -50.29 dBFS and `S`
    /// 36.41 dB, so the speech level -17.88 dBFS stands 22.769 dB above it.
    public static let referenceSpeechHeadroomDB: Double = 22.769
    /// How many 50 ms bins the slowest allowed fall may take from the top of
    /// the map to share 0.05: twelve, 600 ms.
    ///
    /// A fall from the map's top, `u = 1`, to share 0.05, `u = 0.1`, covers
    /// `0.9 S` dB, so `0.9 S / longestFallBins` dB per bin is the least the
    /// fall limit may be.
    public static let longestFallBins: Double = 12
    /// The bin length the fall limit is stated over, in seconds.
    public static let fallLimitBinSeconds: TimeInterval = 0.05

    /// How fast the drawn level may fall on one take's map, in decibels per
    /// 50 ms bin.
    ///
    /// The contrast only lifts: a level below the follower is drawn at its own
    /// level, so a dip is no longer deepened, and this limit is what eases a
    /// fall. It scales with the distance `H` the speech level stands above the
    /// level drawn at share 0.05, `B + 6 + 0.1 S` dBFS, so that a fall from
    /// the speech level to share 0.05 always takes the time it takes on the
    /// reference calibration, 22.769 / 7 = 3.25 bins, while the scaled limit
    /// is above the lower bound. With no learned speech level the speech level
    /// is the one the map's top implies, `B + 6 + S - 10` dBFS, which gives
    /// `H = 0.9 S - 10` and, on the fixed 36 dB span, 6.89 dB per bin.
    ///
    /// The limit is never below `0.9 S / longestFallBins` dB per bin, so a
    /// fall from the top of the map to share 0.05 takes at most twelve bins,
    /// 600 ms. That lower bound is what the map's own reach asks for, and it
    /// keeps the limit positive where the speech level sits at or below the
    /// level drawn at share 0.05: there `H` is zero or negative, so the scaled
    /// limit would be zero or less and the drawn level could never fall. On a
    /// map whose span is not clamped `H` is `0.9 S - 10`, at least 17 dB, so
    /// the lower bound only binds on a span clamped up to 30 dB, where `H` is
    /// under 7.32 dB.
    ///
    /// Neither bound keeps every dip off the hairline. The time the limit
    /// fixes is measured from the speech level: a dip that starts from a bar
    /// already below it, such as the bar just after a pause or the first bar
    /// of a quiet syllable, falls from that lower level and can reach share
    /// 0.05 sooner. On the owner's built-in microphone calibration, where the
    /// span clamps to 30 dB, `H` is 10.09 dB and the limit 3.10 dB per bin,
    /// even a dip from the speech level reaches the hairline once it is deep
    /// and long enough: a 15 dB dip of 200 ms or more draws a bar under share
    /// 0.05 at its fourth bin, and a 100 ms dip that goes more than 10.09 dB
    /// below the speech level, from a bar more than 3.89 dB below it, crosses
    /// it in the second.
    ///
    /// - Parameters:
    ///   - learnedSpeechDBFS: the speech level the calibration book learned
    ///     for the input, or `nil` when it has none.
    ///   - windowBottomDBFS: the bottom `B` of the meter's window, in dBFS.
    ///   - spanDB: the span `S` of the map in decibels; ``spanDB`` when it is
    ///     not finite or not positive.
    /// - Returns: the fall limit in decibels per 50 ms bin, positive and
    ///   finite for every calibration the book can store (floor -90 to -30
    ///   dBFS and speech -90 to 6 dBFS, `noiseFloorRange` and `peakRange` in
    ///   Sources/DotCore/MicrophoneCalibration.swift:34,39, held by `.clamped`
    ///   at :67-75) and every span the map builds.
    public static func fallLimitDBPerBin(
        learnedSpeechDBFS: Double?,
        windowBottomDBFS: Double,
        spanDB: Double
    ) -> Double {
        let span = spanDB.isFinite && spanDB > 0 ? spanDB : WaveDynamicsMap.spanDB
        let headroom: Double
        if let speech = learnedSpeechDBFS, speech.isFinite, windowBottomDBFS.isFinite {
            headroom = speech - (windowBottomDBFS + offsetDB + toeEnd * span)
        } else {
            headroom = (1 - toeEnd) * span - speechHeadroomDB
        }
        return max(
            referenceFallLimitDBPerBin * headroom / referenceSpeechHeadroomDB,
            (1 - toeEnd) * span / longestFallBins
        )
    }

    /// One pole over a level series in decibels.
    ///
    /// It is the row's contrast: a level is lifted by half the distance it
    /// stands above the slow follower, `L + 0.5 max(0, L - slow)`, so a
    /// syllable stands above the voice it sits on and a sustained vowel
    /// settles back into the map instead of riding its top. A level below the
    /// follower is left at its own level, never pushed further down, and the
    /// take's fall limit,
    /// ``fallLimitDBPerBin(learnedSpeechDBFS:windowBottomDBFS:spanDB:)``, eases
    /// the way down.
    ///
    /// - Parameters:
    ///   - value: the follower's state, in dBFS.
    ///   - target: the new level, in dBFS.
    ///   - dt: how much of the series one step covers, in seconds.
    ///   - attackTau: the time constant when the level is rising, in seconds.
    ///   - releaseTau: the time constant when the level is falling, in seconds.
    /// - Returns: the follower after the step.
    public static func follower(
        _ value: Double,
        toward target: Double,
        dt: Double,
        attackTau: Double,
        releaseTau: Double
    ) -> Double {
        guard dt > 0 else { return value }
        let tau = target > value ? attackTau : releaseTau
        let coefficient = 1 - exp(-dt / tau)
        return value + (target - value) * coefficient
    }
}

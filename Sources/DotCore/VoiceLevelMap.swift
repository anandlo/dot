import Foundation

/// The map the visualizers draw the voice on: a level in dBFS above the gate
/// becomes a share of the range the style can draw.
///
/// The map is anchored on the speaker rather than on the device. Two numbers
/// describe a take: `G`, the bottom of the meter's window, which is the room
/// the device sits in, and `A`, the level the calibration book learned for this
/// speaker's loud speech. The room draws nothing, loud speech draws at
/// ``anchorShare`` of the range, and twelve decibels above it fill the range
/// and beyond keep rising.
///
/// Below the anchor the share is lifted: `a ((L - G) / (A - G))^exponent`.
/// Decibels are a poor unit for how loud a sound is, so a straight line from
/// the room to the voice spends most of the range on the last few decibels and
/// draws ordinary speech a small fraction of the height. The exponent 0.75
/// spends more of the range on the half of speech that sits just above the
/// room, which is where a voice lives most of the time, and still leaves the
/// curve steep enough that a quieter syllable is plainly shorter than a louder
/// one. Above the anchor the share is linear in decibels for the same reason
/// the value is worth stating: a shout that stands twelve decibels above
/// ordinary loud speech should reach the top, and one more decibel should draw
/// the thirty-eighth of the range that the remaining `1 - anchorShare` spread
/// over the twelve decibels gives it.
///
/// The map is a value, so a take freezes its two numbers once and every style
/// that reads it reads the same map. Both numbers must be finite: a gate or an
/// anchor that is not a number describes no range, so the map refuses to be
/// built from one and no map exists for that take. The callers then fall back
/// to the fixed scale the app shipped: the meter draws a frame on the window of
/// the fixed scale and the Wave tracker draws the take on the fixed linear map,
/// exactly as a device with no calibration is drawn.
public struct VoiceLevelMap: Sendable, Equatable {
    /// The share of the drawn range a speaker's loud speech sits at.
    public static let anchorShare: Double = 0.68
    /// The exponent of the lifted curve below the anchor.
    public static let exponent: Double = 0.75
    /// How many decibels above the anchor fill the drawn range, in dB.
    public static let headroomDB: Double = 12
    /// How far above the gate the anchor is lifted when a room sits almost at
    /// the speaker's own level, in dB.
    ///
    /// A device whose learned floor and learned speech were learned from the
    /// same quiet room would otherwise give a map whose whole below-anchor
    /// curve spans a decibel or two: every syllable of a word would flick
    /// between nothing and the anchor. The guard holds the anchor at least this
    /// far above the gate, so the curve below it always has room to bend.
    public static let anchorGuardDB: Double = 10
    /// The share at which the fall limit's headroom is measured.
    ///
    /// The level drawn at a tenth of the range is the bar a fall is allowed to
    /// leave behind: the limit is scaled so that a fall from the anchor to this
    /// level always takes the same time, however wide the map is.
    public static let fallLimitShare: Double = 0.1
    /// Where the soft top starts bending, in share.
    ///
    /// It is ``WaveDynamicsMap/softTopStart``: the level the meter draws is the
    /// share itself up to there, and eases toward one above it.
    public static let softTopStart: Double = WaveDynamicsMap.softTopStart
    /// How far the soft top may rise above it, in share.
    public static let softTopRange: Double = WaveDynamicsMap.softTopRange

    /// The bottom of the map, in dBFS: a level at or below it draws nothing.
    public let gateDBFS: Double
    /// The level of the speaker's loud speech, in dBFS, as the take froze it.
    public let anchorDBFS: Double

    /// Creates a map from the bottom of a take's window and the speaker's
    /// anchor.
    ///
    /// Both numbers are read from a calibration, a window and a floor tracker,
    /// any of which can carry a non-number when a device reports nonsense. A
    /// map of one cannot draw anything, and every function of it would return
    /// a non-number, so the map is refused instead: `nil` tells the caller to
    /// keep the fixed map of a device with no calibration.
    ///
    /// - Parameters:
    ///   - gateDBFS: the bottom `G` of the meter's window for the take, in
    ///     dBFS.
    ///   - anchorDBFS: the speaker's loud speech `A`, in dBFS.
    /// - Returns: `nil` when either number is not finite.
    public init?(gateDBFS: Double, anchorDBFS: Double) {
        guard gateDBFS.isFinite, anchorDBFS.isFinite else { return nil }
        self.gateDBFS = gateDBFS
        self.anchorDBFS = anchorDBFS
    }

    /// The speaker's loud speech as the map draws it, in dBFS: the anchor
    /// lifted to at least ``anchorGuardDB`` above the gate.
    public var effectiveAnchorDBFS: Double {
        max(anchorDBFS, gateDBFS + Self.anchorGuardDB)
    }

    /// The top of the map, in dBFS: the effective anchor plus
    /// ``headroomDB``.
    public var topDBFS: Double { effectiveAnchorDBFS + Self.headroomDB }

    /// The share of the drawn range a level draws.
    ///
    /// Zero at and below the gate, ``anchorShare`` at the effective anchor, one
    /// at the top, and above the top it keeps rising without a clamp, so a
    /// level louder than anything the map expected still draws taller. A
    /// non-finite level draws nothing.
    ///
    /// - Parameter level: the level in dBFS.
    /// - Returns: the share of the drawn range.
    public func share(level: Double) -> Double {
        guard level.isFinite else { return 0 }
        guard level > gateDBFS else { return 0 }
        let anchor = effectiveAnchorDBFS
        if level < anchor {
            return Self.anchorShare * pow((level - gateDBFS) / (anchor - gateDBFS), Self.exponent)
        }
        return Self.anchorShare + (1 - Self.anchorShare) * (level - anchor) / Self.headroomDB
    }

    /// The level the map draws a share at, below the anchor.
    ///
    /// It is the closed form of the inverse of the lifted curve:
    /// `L(x) = G + (A_eff - G) (x / a)^(1 / exponent)`. Above the anchor the
    /// inverse is `A_eff + (x - a) headroomDB / (1 - a)`, which no caller
    /// needs: the share a style asks about is the hairline's, well below the
    /// anchor.
    ///
    /// - Parameter share: a share of the drawn range from `0` to
    ///   ``anchorShare``; a share outside that is held inside it.
    /// - Returns: the level in dBFS.
    public func level(atShare share: Double) -> Double {
        let anchor = effectiveAnchorDBFS
        let clamped = min(max(share, 0), Self.anchorShare)
        return gateDBFS + (anchor - gateDBFS) * pow(clamped / Self.anchorShare, 1 / Self.exponent)
    }

    /// How fast the Wave row's drawn level may fall on this map, in decibels
    /// per 50 ms bin.
    ///
    /// The limit is the one the row was scaled to: a fall from the anchor to
    /// the level drawn at ``fallLimitShare`` takes the same time it takes on
    /// the calibration the row's fall was chosen on,
    /// `referenceSpeechHeadroomDB / referenceFallLimitDBPerBin`, and the limit
    /// is never below what a fall from the top of the map to that level asks
    /// for in twelve bins. See
    /// ``WaveDynamicsMap/fallLimitDBPerBin(learnedSpeechDBFS:windowBottomDBFS:spanDB:)``
    /// for the two bounds it satisfies.
    public var fallLimitDBPerBin: Double {
        let headroom = effectiveAnchorDBFS - level(atShare: Self.fallLimitShare)
        return max(
            WaveDynamicsMap.referenceFallLimitDBPerBin * headroom / WaveDynamicsMap.referenceSpeechHeadroomDB,
            (1 - WaveDynamicsMap.toeEnd) * (topDBFS - gateDBFS) / WaveDynamicsMap.longestFallBins
        )
    }

    /// The share a style draws a meter level at: the share itself up to
    /// ``softTopStart``, and above it `0.8 + 0.2 tanh((s - 0.8) / 0.2)`.
    ///
    /// The soft top is why the map is not clamped: a level past the top of the
    /// range still draws more, easing toward one, so a loud syllable is never
    /// flattened against a ceiling that every louder one also reaches. A
    /// non-finite share draws nothing.
    ///
    /// - Parameter share: the share the map gives a level.
    /// - Returns: the level, from `0` to `1`.
    public static func softTop(_ share: Double) -> Double {
        guard share.isFinite else { return 0 }
        return share <= softTopStart
            ? share
            : softTopStart + softTopRange * tanh((share - softTopStart) / softTopRange)
    }

    /// The level the speaker's loud speech anchors a take at, in dBFS.
    ///
    /// The calibration book learns loud speech directly from every take, so it
    /// has the number. An entry learned before Dot measured speech carries only
    /// the loudest sample, and speech sits a crest factor below the loudest
    /// sample, ``VoiceMeter/speechCrestDB``. A device with no usable entry has
    /// no anchor at all, and a style reading `nil` keeps the fixed scale it
    /// has always drawn.
    ///
    /// - Parameter calibration: what Dot learned about the recording device,
    ///   or `nil`.
    /// - Returns: the anchor in dBFS, or `nil` when there is none.
    public static func anchor(for calibration: MicrophoneCalibration?) -> Double? {
        guard let calibration = calibration?.clamped, calibration.isUsable else { return nil }
        let reference = calibration.speechDBFS ?? (calibration.peakDBFS - VoiceMeter.speechCrestDB)
        return reference.isFinite ? reference : nil
    }
}

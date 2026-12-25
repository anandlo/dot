import CoreGraphics
import Foundation

/// The scrolling waveform of the HUD.
///
/// The waveform is the hero of the recording card. It is drawn as a symmetric
/// filled shape around the card's centre line, so every piece of this file
/// exists to make one promise: **the shape is smooth and symmetric**. No
/// spikes, no diamonds, no seams.
///
/// The model is deliberately simple. The meter keeps five seconds of the
/// envelope in a ring buffer, written at a fixed rate; the phase says where
/// inside the current sample the display is; and a column of the shape is
/// the linear interpolation of the buffer at the position that column shows.
public enum Waveform {
    /// How many samples of history the waveform keeps.
    public static let historyLength = 300
    /// How many samples a second the history is written at.
    ///
    /// 300 samples at 60 Hz is five seconds of audio, covering the expanded live HUD card.
    public static let sampleRate: Double = 60.0
    /// How many columns the shape is drawn with.
    public static let columnCount = 96
    /// The smallest half height a column may have, in points.
    ///
    /// A flat line is silence; the card shows it as a hairline that still
    /// breathes, never as nothing at all.
    public static let minimumHalfHeight: CGFloat = 1.5
    /// How much the shape breathes at silence, in points.
    public static let breathAmplitude: CGFloat = 1.6
    /// How much the breath moves from one column to the next, in radians.
    ///
    /// The breath travels along the shape instead of pumping it as one.
    public static let breathPhaseStep: Double = 0.16

    /// The amplitude of a sample.
    ///
    /// The envelope is already the honest, perceptually scaled level of the
    /// voice (``LevelScale`` maps dBFS onto it), so the shape draws it as it
    /// is: a sample of `1` is a full column, and a sample of `0.5` is half a
    /// column. There is deliberately no exaggeration here. A curve that
    /// multiplied the level by 1.6 and clamped it turned every level above
    /// `0.62` into a full column, which is what made normal speech look stuck
    /// at the top of the card.
    ///
    /// - Parameter sample: the envelope value, from `0` to `1`.
    /// - Returns: the amplitude of the column, from `0` to `1`.
    public static func amplitude(for sample: Double) -> Double {
        min(max(sample, 0), 1)
    }

    /// The columns of the waveform, from the left of the shape to the right.
    ///
    /// - Parameters:
    ///   - history: the envelope history, oldest first.
    ///   - phase: where inside the current sample the display is, from `0` to
    ///     `1`.
    ///   - count: how many columns the shape has.
    /// - Returns: the shaped amplitude of every column, from `0` to `1`.
    public static func columns(history: [Double], phase: Double, count: Int) -> [Double] {
        guard count > 0 else { return [] }
        guard !history.isEmpty else { return Array(repeating: 0, count: count) }
        let last = history.count - 1
        let wrap = phase - phase.rounded(.down)
        var columns: [Double] = []
        columns.reserveCapacity(count)
        for index in 0..<count {
            let position = Double(index) / Double(max(count - 1, 1))
            // The newest sample sits at the right edge; the history moves to
            // the left at a constant rate, one sample per sample period.
            let read = position * Double(last) + wrap - 1
            columns.append(amplitude(for: sample(in: history, at: read)))
        }
        return columns
    }

    /// The half height of every column of the shape, in points.
    ///
    /// The shape breathes: even in silence the columns move, so the card
    /// never shows a dead straight line.
    ///
    /// - Parameters:
    ///   - history: the envelope history, oldest first.
    ///   - phase: where inside the current sample the display is.
    ///   - count: how many columns the shape has.
    ///   - maximum: the half height of the tallest column, in points.
    ///   - breath: the phase of the breath, in turns.
    /// - Returns: the half height of every column, in points.
    public static func halfHeights(
        history: [Double],
        phase: Double,
        count: Int,
        maximum: CGFloat,
        breath: Double
    ) -> [CGFloat] {
        let columns = columns(history: history, phase: phase, count: count)
        return columns.enumerated().map { index, value in
            let height = CGFloat(value) * maximum
            let wave = CGFloat(sin(breath * 2 * .pi + Double(index) * breathPhaseStep))
            return max(minimumHalfHeight, height + wave * breathAmplitude)
        }
    }

    /// The value of the history at a fractional position, interpolated.
    ///
    /// - Parameters:
    ///   - history: the envelope history, oldest first.
    ///   - position: the position to read, in samples.
    /// - Returns: the interpolated value.
    public static func sample(in history: [Double], at position: Double) -> Double {
        guard let first = history.first else { return 0 }
        guard history.count > 1 else { return first }
        let lower = Int(position.rounded(.down))
        let fraction = position - Double(lower)
        let a = history[min(max(lower, 0), history.count - 1)]
        let b = history[min(max(lower + 1, 0), history.count - 1)]
        return a + (b - a) * fraction
    }
}

import DotCore
import Foundation
import QuartzCore

/// Which scripted performance a presenter's take is, when nobody is speaking.
///
/// It is part of the take: it is set when the take begins and never changes
/// inside it. The visualizer's thread then reads ``DictationScript`` where a
/// recording reads the microphone, so a demonstration keeps moving while the
/// main thread is busy, as a recording does.
enum VisualizerDemonstration: Sendable, Equatable {
    /// The island's demonstration, whose voice began at `startedAt` on the
    /// media clock and whose shape had already arrived by `reveal`.
    case card(startedAt: CFTimeInterval, reveal: Double)
    /// The Settings tile, `elapsed` seconds into its performance at `asOf` on
    /// the media clock.
    case tile(elapsed: Double, asOf: CFTimeInterval)
}

/// The voice of the island's demonstration.
///
/// The island's main thread and the visualizer's thread both take it from
/// here, so for the same moment they draw the same voice.
enum VisualizerCardDemonstration {
    /// Where inside the loop the demonstration starts.
    ///
    /// The script opens with a second of room before the first syllable, and the
    /// card is at its most legible when the voice begins a moment after the card
    /// has arrived, so the clock starts four tenths of a second in: on the breath
    /// before the first word, with the seeded history behind it already speaking.
    static let offset: Double = 0.4

    /// The moment of the script a clock reading sits at.
    ///
    /// - Parameters:
    ///   - now: the clock's reading, in seconds.
    ///   - startedAt: the moment the demonstration started.
    /// - Returns: the position in the loop, in seconds.
    static func phase(now: TimeInterval, startedAt: TimeInterval) -> Double {
        let elapsed = max(0, now - startedAt) + offset
        return elapsed.truncatingRemainder(dividingBy: DictationScript.loop)
    }

    /// Fills a meter with the voice before `startedAt` and returns its spectrum.
    ///
    /// One whole history is walked, so a scrolling style opens on a full trace
    /// of the take its live frames go on to draw.
    static func seed(_ meter: VoiceMeter, startedAt: CFTimeInterval) -> VisualizerSpectrum {
        let feed = VisualizerFeed(
            meter: meter,
            from: startedAt - Double(Waveform.historyLength) / Waveform.sampleRate,
            level: { VisualizerFeed.scriptLevel(at: $0 - startedAt + offset) },
            bands: { VisualizerFeed.scriptBands(at: $0 - startedAt + offset) }
        )
        feed.seed(to: startedAt)
        return feed.spectrum
    }
}

/// The performance the selected Settings tile shows, one frame at a time.
///
/// The main thread and the visualizer's thread each make one from the same
/// ``VisualizerDemonstration/tile(elapsed:asOf:)`` and advance it on their own
/// clock. An instance is confined to the thread that made it.
final class VisualizerTilePerformance {
    /// Where inside the script the tile opens.
    static let startOffset: Double = DictationScript.stillTime
    /// The most one frame advances the performance, so a wake or a window move
    /// never makes it jump ahead.
    static let maxFrameDelta: Double = 1.0 / 15.0
    /// History seeded ahead of the opening frame, so wide tiles open full.
    static let seedLeadSeconds: Double = 3.0
    /// The most the first frame after a performance is taken up advances it.
    static let maxTakeUpDelta: Double = 1.0
    /// The height of the tile's visualizer, in points.
    static let height: CGFloat = 22
    /// The largest visualizer the thread draws for a tile, in points. Settings
    /// is 820 points wide and shows at least two tiles in a row.
    static let maximumSize = CGSize(width: 320, height: height)

    let feed: VisualizerFeed
    /// How far into the performance the tile is, in seconds.
    private(set) var elapsed: Double
    private(set) var lastTick: CFTimeInterval?
    private var isTakingUp: Bool

    /// Stands a performance at a moment, with the history before it.
    ///
    /// The samples keep the grid of a performance that ran from its opening, so
    /// one taken up half way shows the voice where it was. With an `asOf` the
    /// first frame covers all the time since then, so two threads that take the
    /// same performance up agree however long either of them took to start.
    init(elapsed: Double = 0, asOf now: CFTimeInterval? = nil) {
        let whole = (elapsed / VisualizerFeed.step).rounded(.down) * VisualizerFeed.step
        feed = VisualizerFeed(from: Self.startOffset + whole - Self.seedLeadSeconds)
        feed.seed(to: Self.startOffset + elapsed)
        self.elapsed = elapsed
        lastTick = now
        isTakingUp = now != nil
    }

    /// Forgets when the last frame was, so the next frame moves nothing.
    func resetTimebase() {
        lastTick = nil
    }

    /// Lets the next frame cover the time a restarted clock drew nothing.
    ///
    /// The main thread draws the tile through the restart, so a performance
    /// that skipped that time would step back when it is shown again.
    func takeUpAfterRestart() {
        isTakingUp = true
    }

    func advance(to now: CFTimeInterval) {
        let limit = isTakingUp ? Self.maxTakeUpDelta : Self.maxFrameDelta
        let dt = lastTick.map { min(max(now - $0, 0), limit) } ?? 0
        isTakingUp = false
        lastTick = now
        elapsed += dt
        feed.advance(to: Self.startOffset + elapsed)
    }

    func frame(visualizer: HUDVisualizer, material: HUDMaterial) -> VisualizerFrame {
        VisualizerFrame(
            visualizer: visualizer,
            material: material,
            history: feed.history,
            spectrumHistory: feed.ring,
            time: feed.time,
            level: 0.68,
            phase: feed.phase,
            pulse: 0.25,
            ceiling: 1,
            writtenSamples: feed.meter.writtenSamples,
            windowSpanDB: feed.meter.windowSpanDB,
            reveal: 1,
            reduceMotion: false,
            highlight: true
        )
    }
}

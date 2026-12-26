import DotCore
import Foundation

/// What a running take publishes for the card and the live loop.
///
/// The take's audio is owned by ``CaptureSession`` on the audio control queue,
/// while the card samples the meter on every frame and the live loop asks how
/// much audio has arrived, both from the main thread. This box is the hand-over:
/// the session installs the processor and the store once, and the reads below
/// take a lock. The processor's own level and spectrum are already lock
/// protected snapshots of the audio thread's work, so no audio state is shared.
final class CapturePublication: @unchecked Sendable {
    private let lock = NSLock()
    private var processor: AudioTapProcessor?
    private var store: AudioSampleStore?
    /// The samples of a session that has stopped.
    private var stopped: [Int16] = []

    /// Installs or drops the take's audio. Called on the audio queue.
    func publish(processor: AudioTapProcessor?, store: AudioSampleStore?) {
        lock.lock()
        self.processor = processor
        self.store = store
        stopped = []
        lock.unlock()
    }

    /// Leaves the samples of a stopped session readable: a live transcription
    /// still reads up to the last one after the stop.
    func finish(with samples: [Int16]) {
        lock.lock()
        processor = nil
        store = nil
        stopped = samples
        lock.unlock()
    }

    /// The level of the last block of audio.
    var level: Double {
        lock.lock()
        defer { lock.unlock() }
        return processor?.level ?? 0
    }

    /// The 5-band acoustic spectrum of the last block of audio.
    var spectrum: AudioSpectrumFrame {
        lock.lock()
        defer { lock.unlock() }
        return processor?.spectrum ?? .zero
    }

    /// The level and the bands of the last block of audio, read together so
    /// the visualizer's thread never pairs the level of one block with the
    /// bands of the next.
    var latest: (level: Double, spectrum: AudioSpectrumFrame) {
        lock.lock()
        let processor = self.processor
        lock.unlock()
        return processor?.latest ?? (0, .zero)
    }

    /// The tap's completed 50 ms RMS bins the Wave row's tracker has not
    /// paired yet, from the stream and index it asks after.
    func takeWaveBins(stream: Int?, after index: Int?) -> WaveBinReading {
        lock.lock()
        let processor = self.processor
        lock.unlock()
        return processor?.takeWaveBins(stream: stream, after: index) ?? .empty
    }

    /// How many samples the take holds.
    var sampleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return store?.count ?? stopped.count
    }

    /// A copy of the samples in `range` of the take.
    func samples(in range: Range<Int>) -> [Int16] {
        lock.lock()
        let store = self.store
        let stopped = self.stopped
        lock.unlock()
        return store?.samples(in: range) ?? Array(stopped[range.clamped(to: stopped.indices)])
    }
}

/// Where a take's published audio comes from right now; a handover swaps the
/// pointer in one step, so the card and the live loop never see a gap.
///
/// The take's source is this object, not one session's store: it is created
/// with the take, follows the take across a move and a borrow, and keeps
/// every sample index valid because the new store carries the whole take.
final class ActivePublication: @unchecked Sendable {
    private let lock = NSLock()
    private var active: CapturePublication?
    func publish(_ publication: CapturePublication?) { lock.withLock { active = publication } }
    private var current: CapturePublication? { lock.withLock { active } }
    var level: Double { current?.level ?? 0 }
    var spectrum: AudioSpectrumFrame { current?.spectrum ?? .zero }
    var latest: (level: Double, spectrum: AudioSpectrumFrame) { current?.latest ?? (0, .zero) }
    var sampleCount: Int { current?.sampleCount ?? 0 }
    func takeWaveBins(stream: Int?, after index: Int?) -> WaveBinReading {
        current?.takeWaveBins(stream: stream, after: index) ?? .empty
    }
    func samples(in range: Range<Int>) -> [Int16] { current?.samples(in: range) ?? [] }
}

extension ActivePublication: AppleLiveSampleSource {}

/// A reader that outlives a take looks up the recorder's current take on each
/// read instead of holding the publication of the take it first saw.
final class PublicationSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var active: ActivePublication?
    func set(_ publication: ActivePublication?) { lock.withLock { active = publication } }
    var current: ActivePublication? { lock.withLock { active } }
}

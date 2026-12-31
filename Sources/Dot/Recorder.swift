import AVFoundation
import AppKit
import CoreAudio
import Foundation
import os
import DotAudioGuard
import DotCore

/// Why a recording could not be made.
enum RecorderError: Error, LocalizedError, Equatable {
    /// The microphone permission was refused.
    case permissionDenied
    /// There is no input device, or it went away.
    case noInputDevice
    /// The engine refused to start.
    case engineFailed(String)
    /// The microphone's format could not be converted.
    case unsupportedFormat(String)
    /// Every engine was refused while the microphone's format moved. The
    /// reason of each refusal is in the log.
    case microphoneUnsettled
    /// The take was taken back before the microphone opened.
    ///
    /// A stop or a cancel that arrives while the engine is starting reports
    /// this: the person already knows why the take is gone, so the message is
    /// never shown.
    case cancelled

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Dot is not allowed to use the microphone."
        case .noInputDevice:
            "No microphone is available."
        case .engineFailed(let detail):
            "The microphone could not be started: \(detail)"
        case .unsupportedFormat(let detail):
            "The microphone's format is not supported: \(detail)"
        case .microphoneUnsettled:
            "The microphone kept changing its format. Try again, or choose another microphone."
        case .cancelled:
            "The recording was stopped before the microphone started."
        }
    }
}

/// Turns one buffer of the microphone's audio into a spectrum frame.
///
/// The frame is a plain value type and lives in `DotCore`, because the per-voice
/// scaling that reads it lives there too; the measurement that fills it stays
/// next to the audio tap that calls it.
extension AudioSpectrumFrame {
    /// Computes 5 genuine frequency bands from a mono float audio buffer (`sampleRate` Hz).
    public static func analyze(mono: [Float], sampleRate: Double) -> AudioSpectrumFrame {
        measure(mono: mono, sampleRate: sampleRate).frame
    }

    /// Measure the level and the bands of one buffer in a single pass.
    ///
    /// The tap used to walk the buffer three times per callback, once for the
    /// level, once for the bands and once more inside the resampler. The two
    /// walks here share their accumulators, so the audio thread does less work
    /// for the same meter.
    ///
    /// - Parameters:
    ///   - mono: the down-mixed samples of one buffer.
    ///   - sampleRate: the rate the samples were recorded at.
    /// - Returns: the level and the bands, both computed from the same pass.
    public static func measure(mono: [Float], sampleRate: Double) -> Measure {
        let n = mono.count
        guard n >= 16 else { return Measure(level: 0, frame: .zero) }

        var sumSq: Double = 0
        var lowState: Double = 0
        var midLowState: Double = 0
        var lowSq: Double = 0
        var midLowSq: Double = 0
        var midHighSq: Double = 0
        var highSq: Double = 0
        var zeroCrossings = 0
        var prevSample = Double(mono[0])

        // One-pole IIR cutoff coefficients normalized to sampleRate:
        // - sub/chest cutoff ~280 Hz
        // - vowel first formant cutoff ~850 Hz
        let dt = 1.0 / max(8000.0, sampleRate)
        let alphaLow = min(0.85, max(0.02, (2.0 * .pi * 280.0 * dt) / (1.0 + 2.0 * .pi * 280.0 * dt)))
        let alphaMid = min(0.92, max(0.05, (2.0 * .pi * 850.0 * dt) / (1.0 + 2.0 * .pi * 850.0 * dt)))

        for i in 0..<n {
            let x = Double(mono[i])
            sumSq += x * x

            lowState += alphaLow * (x - lowState)
            midLowState += alphaMid * (x - midLowState)

            let bandChest = lowState
            let bandVowel = midLowState - lowState
            let bandFormant = x - midLowState
            let diff1 = x - prevSample

            lowSq += bandChest * bandChest
            midLowSq += bandVowel * bandVowel
            midHighSq += bandFormant * bandFormant
            highSq += diff1 * diff1

            if (x >= 0 && prevSample < 0) || (x < 0 && prevSample >= 0) {
                zeroCrossings += 1
            }
            prevSample = x
        }

        let invN = 1.0 / Double(n)
        let totalRMS = sqrt(sumSq * invN)
        guard totalRMS > 0.0008 else { return Measure(level: totalRMS, frame: .zero) }

        // Each band's RMS is mapped to 0...1 on a dBFS scale with a -60 dBFS
        // floor. A linear map sits at 100% for all normal speech, which would
        // make the bands indistinguishable.
        func mapBand(_ rms: Double, gain: Double) -> Double {
            let boosted = rms * gain
            guard boosted > 0.00005 else { return 0 }
            let db = 20.0 * log10(boosted)
            let norm = (db - (-60.0)) / (0.0 - (-60.0))
            return min(1.0, max(0.0, norm))
        }

        let zcr = Double(zeroCrossings) * invN * (sampleRate / 16000.0)
        let sibilanceBoost = min(1.6, max(0.8, zcr * 2.2))

        // Row 0 (top): sibilants and fricatives.
        let b0 = mapBand(sqrt(highSq * invN), gain: 1.5 * sibilanceBoost)
        // Row 1: upper vocal formants, 1.2-3.5 kHz.
        let b1 = mapBand(sqrt(midHighSq * invN), gain: 1.25)
        // Row 2: core speech presence, 350 Hz-1.8 kHz.
        let b2 = mapBand(sqrt((midLowSq + midHighSq) * 0.6 * invN), gain: 1.05)
        // Row 3: lower-mid vowel body, 250-850 Hz.
        let b3 = mapBand(sqrt(midLowSq * invN), gain: 1.15)
        // Row 4 (bottom): fundamental pitch and chest resonance, 80-300 Hz.
        let b4 = mapBand(sqrt(lowSq * invN), gain: 1.0)

        return Measure(
            level: totalRMS,
            frame: AudioSpectrumFrame(bands: (b0, b1, b2, b3, b4))
        )
    }
}

/// Whether a take's tap format has been logged.
///
/// A take builds more than one converter: a start stages its first blocks in a
/// pending converter while the device is read back, and a route change rebuilds
/// the pair. One instance belongs to the take, so the pending and candidate
/// converters of a start and the pair a rebuild builds write one `audio.tap`
/// line between them.
final class TapFormatLog: @unchecked Sendable {
    private let claimed = OSAllocatedUnfairLock(initialState: false)

    /// - Returns: `true` for the first converter of the take that asks.
    func claim() -> Bool {
        claimed.withLock { done in
            guard !done else { return false }
            done = true
            return true
        }
    }
}

/// Collects the microphone's audio on the real-time thread.
///
/// The class is deliberately free of AppKit: it is called from the audio
/// callback, which must never touch the user interface.
///
/// The samples themselves are not kept here. They go into the take's
/// ``AudioSampleStore``, which is handed to the processor that replaces this
/// one when the microphone changes format; keeping them in the processor is
/// what used to lose every sample collected before a rebuild. The generation
/// this processor was built with is what keeps a late buffer from landing
/// after the audio of its replacement.
final class AudioTapProcessor: @unchecked Sendable {
    private struct MetricsState: Sendable {
        var latestLevel: Double = 0
        var latestSpectrum: AudioSpectrumFrame = .zero
        var failure: String?
        /// Whether this converter has asked the take's log gate for its line.
        var tapFormatChecked = false
        /// The tap's completed 50 ms RMS bins, in a ring guarded by this same
        /// lock so a reader never pairs the bins of one block with the level of
        /// the next. The arrays are sized once when the processor is built.
        var waveIndices: [Int] = []
        var waveDecibels: [Double] = []
        var waveEndFrames: [Int] = []
        var waveFrames: [Int] = []
        var waveRates: [Double] = []
        /// Which tap stream the ring holds bins of.
        var waveStream = 0
        /// How many bins the stream has completed.
        var waveCompleted = 0
        /// How many of them have been published into the ring.
        var wavePublished = 0

        /// Copies the bins the audio thread completed since the last publish
        /// into the ring. Called under the lock, on the audio thread.
        mutating func publishWave(_ accumulator: WaveBinAccumulator) {
            let completed = accumulator.completedCount
            let oldest = max(wavePublished, completed - WaveBinAccumulator.capacity)
            if oldest < completed {
                for index in oldest..<completed {
                    let bin = accumulator.bin(at: index)
                    let slot = index % WaveBinAccumulator.capacity
                    waveIndices[slot] = bin.index
                    waveDecibels[slot] = bin.decibels
                    waveEndFrames[slot] = bin.endFrame
                    waveFrames[slot] = bin.frames
                    waveRates[slot] = bin.sampleRate
                }
            }
            waveStream = accumulator.stream
            waveCompleted = completed
            wavePublished = max(wavePublished, completed)
        }

        /// The bins the Wave row's tracker has not paired yet. Called under
        /// the lock, on the visualizer's thread.
        ///
        /// - Parameters:
        ///   - expectedStream: the tap stream the tracker is pairing from, or
        ///     `nil` before it has seen one.
        ///   - expectedIndex: the first bin index the tracker has not paired,
        ///     or `nil` before it has seen a bin.
        /// - Returns: the completed bins from that index on, with the stream
        ///   they belong to, so a tracker can tell a rebuilt tap from the one
        ///   it has already paired.
        func takeWaveBins(stream expectedStream: Int?, after expectedIndex: Int?) -> WaveBinReading {
            let completed = waveCompleted
            let oldest = max(0, completed - WaveBinAccumulator.capacity)
            let first: Int
            if expectedStream == waveStream, let expectedIndex {
                first = max(expectedIndex, oldest)
            } else {
                first = oldest
            }
            guard first < completed else {
                return WaveBinReading(stream: waveStream, bins: [], completedCount: completed)
            }
            var bins: [WaveRmsBin] = []
            bins.reserveCapacity(completed - first)
            for index in first..<completed {
                let slot = index % WaveBinAccumulator.capacity
                bins.append(WaveRmsBin(
                    index: waveIndices[slot],
                    decibels: waveDecibels[slot],
                    endFrame: waveEndFrames[slot],
                    frames: waveFrames[slot],
                    sampleRate: waveRates[slot]
                ))
            }
            return WaveBinReading(stream: waveStream, bins: bins, completedCount: completed)
        }
    }

    private struct StreamState {
        var closed = false
        var monoScratch: [Float] = []
    }

    private let lock: OSAllocatedUnfairLock<MetricsState>
    /// The audio-thread accumulator of the Wave row's 50 ms RMS bins.
    private let waveAccumulator: WaveBinAccumulator
    /// Serialises one converter stream.
    ///
    /// A buffer conversion and the flush that ends the stream never run at the
    /// same time, so the samples of the take keep the order the microphone
    /// produced them in even when a rebuild arrives while a callback is still
    /// running.
    private let streamLock = OSAllocatedUnfairLock(initialState: StreamState())
    private let resampler: Resampler
    /// The samples of the take, shared with the processors that follow this one.
    private let store: AudioSampleStore
    /// The generation of the store this processor is allowed to append with.
    private let generation: Int
    /// The take's gate for the one `audio.tap` line.
    private let formatLog: TapFormatLog
    /// Called with the samples this converter added to the accepted take; a
    /// staged converter appends to its own store and passes `nil`.
    private let onAccepted: (@Sendable ([Int16]) -> Void)?

    init(
        resampler: Resampler,
        store: AudioSampleStore,
        generation: Int,
        formatLog: TapFormatLog,
        onAccepted: (@Sendable ([Int16]) -> Void)? = nil
    ) {
        self.resampler = resampler
        self.store = store
        self.generation = generation
        self.formatLog = formatLog
        self.onAccepted = onAccepted
        let accumulator = WaveBinAccumulator(sampleRate: resampler.inputFormat.sampleRate)
        waveAccumulator = accumulator
        var initial = MetricsState()
        let capacity = WaveBinAccumulator.capacity
        initial.waveIndices = [Int](repeating: 0, count: capacity)
        initial.waveDecibels = [Double](repeating: 0, count: capacity)
        initial.waveEndFrames = [Int](repeating: 0, count: capacity)
        initial.waveFrames = [Int](repeating: 0, count: capacity)
        initial.waveRates = [Double](repeating: 0, count: capacity)
        initial.waveStream = accumulator.stream
        lock = OSAllocatedUnfairLock(initialState: initial)
    }

    /// The format the converter expects.
    var inputFormat: AVAudioFormat { resampler.inputFormat }

    /// Handles one buffer from the input tap.
    func handle(_ buffer: AVAudioPCMBuffer) {
        streamLock.withLockUnchecked { state in
            Resampler.copyMonoSamples(from: buffer, into: &state.monoScratch)
            let sampleRate = buffer.format.sampleRate
            let measure = AudioSpectrumFrame.measureAndBins(
                mono: state.monoScratch,
                sampleRate: sampleRate,
                accumulator: waveAccumulator
            )
            let deliveredFrames = Int(buffer.frameLength)
            let firstBlock: (rate: Double, frames: Int)? = lock.withLock { metrics in
                metrics.latestLevel = measure.level
                metrics.latestSpectrum = measure.frame
                // The first block of a converter says how the system really
                // sized its tap: the requested 1024 frames is a hint and the
                // microphone decides. The take logs one line across its
                // converters, so the claim goes through the take's gate.
                var first: (rate: Double, frames: Int)?
                if !metrics.tapFormatChecked {
                    metrics.tapFormatChecked = true
                    if formatLog.claim() {
                        first = (sampleRate, deliveredFrames)
                    }
                }
                metrics.publishWave(waveAccumulator)
                return first
            }
            if let firstBlock {
                Log.shared.info("audio.tap", [
                    "rate": .double(firstBlock.rate),
                    "frames": .int(firstBlock.frames)
                ])
            }

            // A buffer that arrives after the stream was flushed belongs to a
            // converter that is no longer part of the take.
            guard !state.closed else { return }
            do {
                // The downmix above is the one conversion this buffer needs: the
                // resampler is handed the samples it already has instead of mixing
                // them again.
                let converted = try resampler.convert(
                    monoSamples: state.monoScratch,
                    sampleRate: sampleRate
                )
                guard !converted.isEmpty else { return }
                // The store belongs to the take, not to this processor: the next
                // processor gets the same one, so the offsets keep counting from
                // the first sample of the recording. The generation is what keeps
                // this processor's late buffers out of the new one's audio.
                if store.append(converted, from: generation) {
                    onAccepted?(converted)
                }
            } catch {
                record(error)
            }
        }
    }

    /// Ends the converter's stream and adds the samples it was still holding.
    ///
    /// `AVAudioConverter` keeps part of its last frame in the filter until the
    /// stream ends. A rebuild is the last moment that audio can be added to the
    /// take: the stream is flushed under the same lock a buffer takes, so the
    /// tail lands after every sample this processor accepted and before the
    /// next generation starts.
    ///
    /// - Returns: `true` when the tail was accepted by the store.
    @discardableResult
    func finish() -> Bool {
        let tail = flushTail()
        guard !tail.isEmpty else { return false }
        let accepted = store.append(tail, from: generation)
        if accepted { onAccepted?(tail) }
        return accepted
    }

    /// Ends the converter stream and hands its tail to the caller.
    ///
    /// A gated candidate keeps its predecessor open until it is verified. At
    /// commit the predecessor's tail is appended to the accepted store first;
    /// at rejection the converter stays open for a later recovery instead of
    /// adding samples the take has not accepted.
    func flushTail() -> [Int16] {
        streamLock.withLockUnchecked { state in
            guard !state.closed else { return [] }
            state.closed = true
            do {
                return try resampler.flush()
            } catch {
                record(error)
                return []
            }
        }
    }

    /// Remembers the last error the converter ran into.
    private func record(_ error: Error) {
        let message = error.localizedDescription
        lock.withLock { $0.failure = message }
    }

    /// The level of the last buffer.
    var level: Double {
        lock.withLock { $0.latestLevel }
    }

    /// The 5-band acoustic spectrum of the last buffer.
    var spectrum: AudioSpectrumFrame {
        lock.withLock { $0.latestSpectrum }
    }

    /// The level and the bands of the last buffer, from the same buffer.
    var latest: (level: Double, spectrum: AudioSpectrumFrame) {
        lock.withLock { ($0.latestLevel, $0.latestSpectrum) }
    }

    /// The error the converter ran into, if any.
    var error: String? {
        lock.withLock { $0.failure }
    }

    /// The tap's completed 50 ms RMS bins the Wave row's tracker has not
    /// paired yet, from the stream and index it asks after.
    func takeWaveBins(stream: Int?, after index: Int?) -> WaveBinReading {
        lock.withLock { $0.takeWaveBins(stream: stream, after: index) }
    }
}

/// An exception AVFAudio raised, caught in Objective-C.
///
/// The engine that raised is in an unknown state and is never used again.
struct AudioEngineException: LocalizedError, Equatable {
    let name: String
    let reason: String

    var errorDescription: String? { reason }
}

/// Runs one guarded AVFAudio call and names what it raised.
private func engineCall<T>(_ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let error as NSError where error.domain == DotAudioGuardErrorDomain {
        throw AudioEngineException(
            name: error.userInfo[DotAudioGuardExceptionNameKey] as? String ?? "unknown",
            reason: error.localizedDescription
        )
    }
}

/// The engine calls one take makes.
///
/// The recorder owns a small protocol rather than `AVAudioEngine` itself for two
/// reasons: the framework's class is not `Sendable`, and a take that has to be
/// measured must be runnable without a microphone. The real engine is a thin
/// wrapper around `AVAudioEngine`; a test supplies its own.
protocol CaptureEngine: AnyObject {
    /// Points the input at the device with this UID.
    ///
    /// Must be called before `inputFormat(forBus:)`, because changing the device
    /// changes the format the input node reports.
    func selectInputDevice(uid: String) throws
    /// The object a real configuration notification names for this engine.
    ///
    /// A fixture supplies its own identity so route events can be addressed to
    /// one engine without waking another take's observer.
    var configurationIdentity: AnyObject? { get }
    /// The format the input node of bus 0 is running at.
    func inputFormat(forBus bus: AVAudioNodeBus) throws -> AVAudioFormat
    /// Installs the recording callback on bus 0.
    ///
    /// - Throws: ``AudioEngineException`` when the route changed under the call.
    func installTap(
        onBus bus: AVAudioNodeBus,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        block: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws
    /// Removes the callback from bus 0.
    func removeTap(onBus bus: AVAudioNodeBus)
    /// Allocates and primes the render graph.
    func prepare() throws
    /// Opens the device and starts the input.
    func start() throws
    /// Stops the input.
    func stop()
    /// Clears the render graph.
    func reset()
    /// Whether the input is running.
    var isRunning: Bool { get }
    /// The UID of the device the input is running on, read from the audio unit.
    ///
    /// The engine is the only witness of what it opened. This is the raw answer
    /// an explicit route is verified against.
    func currentDeviceUID() -> String?
    /// The microphone a take on the default route is filed under.
    ///
    /// It is ``currentDeviceUID()`` unless the engine runs on the system's
    /// default-route aggregate, whose UID changes with every launch and every
    /// rebuild; then it is the microphone inside it, or `nil` when the
    /// aggregate names no single one. See ``RecordingInputIdentity``.
    func recordingDeviceUID() -> String?
    /// Stops the input and delivers every frame it still holds.
    ///
    /// Called by the recorder before the gate is suspended, so the tail of the
    /// take reaches the converter. An engine with no separate input, such as
    /// `AVAudioEngine`'s tap, has nothing to do here.
    func finishInput()
}

extension CaptureEngine {
    func recordingDeviceUID() -> String? { currentDeviceUID() }
    func finishInput() {}
}

/// The microphone, through `AVAudioEngine`.
///
/// The class is `@unchecked Sendable` because the engine it holds is only called
/// from ``CaptureSession``, which is confined to the recorder's audio control
/// queue: one take has one thread on its engine.
final class LiveCaptureEngine: CaptureEngine, @unchecked Sendable {
    private let engine = AVAudioEngine()

    var configurationIdentity: AnyObject? { engine }

    private func input() throws -> AVAudioInputNode {
        try engineCall { try DotGuardedAudio.inputNode(of: engine) }
    }

    /// For the calls that have nobody to tell: the engine is being let go.
    private func quietly(_ call: () throws -> Void) {
        do {
            try engineCall(call)
        } catch {
            Log.shared.warn("capture.engine.raised", ["reason": .string(error.localizedDescription)])
        }
    }

    func selectInputDevice(uid: String) throws {
        guard let desired = CoreAudioInput.deviceID(forUID: uid),
              let unit = try input().audioUnit else {
            throw RecorderError.noInputDevice
        }
        // A unit already on the requested device needs no write. The UID readback
        // still has to agree: an unreadable unit is not a known selection.
        if let current = CoreAudioInput.currentDeviceID(of: unit), current == desired {
            guard CoreAudioInput.deviceUID(of: unit) == uid else {
                throw RecorderError.noInputDevice
            }
            return
        }
        // Changing CurrentDevice on a running unit is not a supported operation.
        // The caller stops the engine and preserves the accepted converter tail
        // before it asks for a different device.
        guard !engine.isRunning else { throw RecorderError.noInputDevice }
        var deviceID = desired
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            size
        ) == noErr else { throw RecorderError.noInputDevice }
        guard CoreAudioInput.currentDeviceID(of: unit) == desired,
              CoreAudioInput.deviceUID(of: unit) == uid else {
            throw RecorderError.noInputDevice
        }
    }

    func inputFormat(forBus bus: AVAudioNodeBus) throws -> AVAudioFormat {
        let node = try input()
        return try engineCall { try DotGuardedAudio.inputFormat(of: node, bus: UInt(bus)) }
    }

    func installTap(
        onBus bus: AVAudioNodeBus,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        block: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws {
        let node = try input()
        try engineCall {
            try DotGuardedAudio.installTap(
                on: node, bus: UInt(bus), bufferSize: bufferSize, format: format, block: block
            )
        }
    }

    func removeTap(onBus bus: AVAudioNodeBus) {
        guard let node = try? input() else { return }
        quietly { try DotGuardedAudio.removeTap(on: node, bus: UInt(bus)) }
    }

    func prepare() throws {
        try engineCall { try DotGuardedAudio.prepare(engine) }
    }

    func start() throws {
        try engineCall { try DotGuardedAudio.start(engine) }
    }

    func stop() {
        quietly { try DotGuardedAudio.stop(engine) }
    }

    func reset() {
        quietly { try DotGuardedAudio.reset(engine) }
    }

    var isRunning: Bool { engine.isRunning }

    func currentDeviceUID() -> String? {
        guard let unit = (try? input())?.audioUnit else { return nil }
        return CoreAudioInput.deviceUID(of: unit)
    }

    func recordingDeviceUID() -> String? {
        guard let unit = (try? input())?.audioUnit,
              let readback = CoreAudioInput.readback(of: unit)
        else { return nil }
        let microphone = RecordingInputIdentity.microphoneUID(for: readback)
        if RecordingInputIdentity.isDefaultWrapper(uid: readback.uid, isAggregate: readback.isAggregate) {
            Log.shared.info("microphone.identity", [
                "opened": .string(readback.uid),
                "microphone": microphone.map { .string($0) } ?? .null,
                "input_members": .int(readback.inputMemberUIDs.count),
            ])
        }
        return microphone
    }
}

/// One input of one take, confined to its own serial queue: its engine,
/// converter, store, gate, route handling and notification identity.
final class CaptureSession: @unchecked Sendable {
    /// The candidate converter of a start whose identity is still unverified.
    private struct Admission {
        let gate: FrameGate
        let candidate: AudioTapProcessor
        let pending: AudioTapProcessor?
        let pendingStore: AudioSampleStore?
    }

    /// What a route change found, so the recorder can report it on the main
    /// actor.
    enum RouteOutcome: Equatable {
        /// The engine is running and nothing the take uses has changed.
        case unchanged
        /// The engine was stopped and is running again on the same converter.
        case restarted(rate: Double)
        /// The tap was installed again for the same format.
        case reinstalled(rate: Double)
        /// The microphone changed rate and a new converter took over the take.
        case formatChanged(from: Double, to: Double)
        /// A candidate input was stopped and rejected; the accepted take waits
        /// for the route to recover, with its samples and identity intact.
        case rejected
        /// The system chose another input while the built-in microphone runs on.
        case chosenInputChanged
        /// The take cannot continue.
        case ended(String)
    }

    /// The take's audio, after the engine stopped.
    struct StoppedCapture {
        /// Every 16 kHz sample the take collected.
        let samples: [Int16]
        /// The samples in `samples` recorded on `deviceUID`.
        let deviceRange: Range<Int>
        let deviceUID: String?
    }

    private let makeEngine: @Sendable () -> CaptureEngine
    private let makeChosenEngine: (@Sendable (String?) -> CaptureEngine?)?
    private let readDeviceUID: @Sendable (CaptureEngine) -> String?
    private let now: @Sendable () -> TimeInterval
    let queue: DispatchQueue
    let publication = CapturePublication()
    /// The answers read from this input, counted on its queue.
    var answersRead = 0
    /// The number of the last answer the handover decided, under its lock.
    var answerDecided = 0
    private let notificationIdentity = EngineIdentity()
    weak var inputs: TakeInputs?
    private struct IdentityFacts {
        var requestedUID: String?
        var deviceUID: String?
        var standbyInput = false
    }
    private let quietLock = NSLock()
    /// Guards the identity facts another input's queue may ask for while this
    /// session is opening or closing.
    private let identityLock = NSLock()
    private var identityFacts = IdentityFacts()
    private func withIdentity<T>(_ body: (inout IdentityFacts) -> T) -> T {
        identityLock.lock()
        defer { identityLock.unlock() }
        return body(&identityFacts)
    }
    private var quiet = QuietRun()
    private var quietSoundAt: TimeInterval?
    private var lastBlockAt: TimeInterval?
    private var lastBlockSeconds: TimeInterval = 0
    private var engine: CaptureEngine?
    private var processor: AudioTapProcessor?
    /// The current take's gate for its one `audio.tap` line.
    ///
    /// A new take gets a new gate in `open`, so a take logs its tap once
    /// across the pending and candidate converters and across a rebuild.
    private var tapFormatLog = TapFormatLog()
    private var store: AudioSampleStore?
    private var gate: FrameGate?
    private var admission: Admission?
    /// The microphone this take was asked to open, or `nil` for the system
    /// default. Kept for the life of the take so a restart or a rebuild opens the
    /// same device again.
    private var requestedDeviceUID: String?
    /// Whether this session follows the system default input.
    var followsSystemDefault: Bool { withIdentity { $0.requestedUID == nil } }
    /// The device this input's audio came from, for the fallback question.
    var deviceIdentityUID: String? { withIdentity { $0.deviceUID } }
    /// What the person is told when this input is gone.
    var unavailableMessage: String {
        withIdentity { $0.standbyInput }
            ? "The microphone was disconnected."
            : "The chosen microphone is no longer available."
    }

    /// Writes the one warning line for an engine that opened another device.
    func logDeviceMismatch(_ logWarning: (String, [String: LogValue]) -> Void) {
        guard let mismatch = deviceMismatch else { return }
        logWarning("capture.device.mismatch", [
            "requested_device": .string(mismatch.requested),
            "opened_device": .string(mismatch.opened),
        ])
    }
    /// What the engine reported when it opened a device other than the one asked
    /// for. The recorder turns this into a failed start and a warning.
    private(set) var deviceMismatch: (requested: String, opened: String)?
    /// When each step of the last open was done, in milliseconds after it began.
    private(set) var openingSteps: [(name: String, milliseconds: Int)] = []
    /// Whether an input tap is installed on bus 0.
    private var tapInstalled = false
    /// The device the engine reports it is running on, read after each start.
    ///
    /// It is the take's identity: what the engine opened, never what the
    /// configuration or the cache expected it to open.
    private(set) var openedDeviceUID: String?
    /// The last device whose frames were admitted to the take.
    ///
    /// A rejected restart keeps this value: a later route event recovers toward
    /// the identity the accepted samples were recorded on, not the device of a
    /// candidate that was stopped before verification.
    private(set) var acceptedDeviceUID: String?
    /// Whether the current input was rejected and the take is waiting to recover.
    private(set) var inputRejected = false
    /// How many rejection episodes this take has had.
    ///
    /// Only the queue increments it, when the input goes from accepted to
    /// rejected. A repeated rejection of the same episode keeps the number it
    /// was given, so the one deadline of that episode is never reset.
    private var rejectionEpisodes = 0
    /// The rejection episode the take is waiting in, or `nil` when it recovered.
    ///
    /// It is the deadline's identity: a deadline armed for an older episode
    /// cannot end the episode that runs now, even when both are rejected.
    private(set) var rejectionEpisode: Int?
    /// When the live rejection episode began, on the same clock the deadline
    /// is measured with.
    ///
    /// The episode gets its two seconds from this instant, not from the moment
    /// a held answer reaches the main actor and asks for the deadline.
    private(set) var rejectionStartedAt: TimeInterval?
    /// Where the accepted device's range in the take's samples begins.
    private var deviceStart = 0
    /// The result of this input's stop, handed again to a second drain.
    private var stoppedCapture: StoppedCapture?
    /// How many reconciliation passes this session has run.
    ///
    /// Read by a test to prove a foreign notification never reached the audio
    /// queue. The counter is lock protected because it is written on the queue
    /// and read from the main actor.
    private let reconcilePassLock = NSLock()
    private var reconcilePasses = 0

    var reconcilePassCount: Int {
        reconcilePassLock.lock()
        defer { reconcilePassLock.unlock() }
        return reconcilePasses
    }

    /// Whether the take is running on the direct engine right now.
    ///
    /// Read on the audio queue right after a start's reconciliation, so the
    /// timing line names the engine that really runs after a swap.
    var usesDirectEngine: Bool { engine is DirectCaptureEngine }

    private let afterAdmission: (@Sendable () -> Void)?
    private let afterHandle: (@Sendable () -> Void)?
    private let beforePromotion: (@Sendable () -> Void)?
    private let beforeMove: (@Sendable () -> Void)?
    private let logWarning: @Sendable (String, [String: LogValue]) -> Void
    /// The rate the running open asked its engine to tap.
    private var askedRate = 0.0
    /// How long one open or one rebuild may go on looking for an engine: a
    /// refused AirPods engine cost up to 1.96 s and the headset changed its
    /// rate about 0.9 s after selection, so this holds one refused engine, the
    /// change and one more engine. It is not measured beyond those two crashes.
    static let openSeconds: TimeInterval = 6
    /// How long a device's rate has to hold still before a new engine is made.
    private static let steadySeconds: TimeInterval = 0.3
    /// The rate Core Audio names for a device, `nil` for the default input.
    private let deviceRate: @Sendable (String?) -> Double?
    /// The wait between two reads of the device's rate.
    private let enginePause: @Sendable () -> Void
    private let retiredLock = NSLock()
    private var retired = false
    /// Ends a chosen input's start that waits for its first callback.
    private var wakeStart: (@Sendable () -> Void)?

    /// Marks this input's take as over: an open still under way makes no other
    /// engine, and a waiting start ends at once. Called from any thread.
    func retire() {
        let wake = retiredLock.withLock { () -> (@Sendable () -> Void)? in
            retired = true
            return wakeStart
        }
        wake?()
    }

    private var isRetired: Bool { retiredLock.withLock { retired } }

    init(
        makeEngine: @escaping @Sendable () -> CaptureEngine,
        makeChosenEngine: (@Sendable (String?) -> CaptureEngine?)? = nil,
        readDeviceUID: @escaping @Sendable (CaptureEngine) -> String?,
        now: @escaping @Sendable () -> TimeInterval = { CACurrentMediaTime() },
        afterAdmission: (@Sendable () -> Void)? = nil,
        afterHandle: (@Sendable () -> Void)? = nil,
        beforePromotion: (@Sendable () -> Void)? = nil,
        beforeMove: (@Sendable () -> Void)? = nil,
        logWarning: @escaping @Sendable (String, [String: LogValue]) -> Void = {
            Log.shared.warn($0, $1)
        },
        enginePause: @escaping @Sendable () -> Void = { Thread.sleep(forTimeInterval: 0.02) },
        deviceRate: @escaping @Sendable (String?) -> Double? = { _ in nil }
    ) {
        self.deviceRate = deviceRate
        self.enginePause = enginePause
        self.logWarning = logWarning
        self.makeEngine = makeEngine
        self.makeChosenEngine = makeChosenEngine
        self.readDeviceUID = readDeviceUID
        self.now = now
        self.queue = DispatchQueue(
            label: "com.anandlo.dot.capture-session",
            qos: .userInitiated
        )
        self.afterAdmission = afterAdmission
        self.afterHandle = afterHandle
        self.beforePromotion = beforePromotion
        self.beforeMove = beforeMove
    }

    func noteEngine(_ engine: CaptureEngine) {
        notificationIdentity.set(engine.configurationIdentity)
    }

    func acceptsNotification(_ candidate: ObjectIdentifier?) -> Bool {
        notificationIdentity.accepts(candidate)
    }

    var hasNotificationIdentity: Bool { notificationIdentity.hasIdentity }

    // MARK: - Quiet run of the handover
    func acceptSamples(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        quietLock.lock()
        quiet.add(samples)
        if quietSoundAt == nil, quiet.hasSound {
            quietSoundAt = now()
        }
        lastBlockAt = now()
        lastBlockSeconds = Double(samples.count) / Double(WAVSpec.sampleRate)
        quietLock.unlock()
    }

    func quietReading() -> QuietReading {
        quietLock.lock()
        defer { quietLock.unlock() }
        return QuietReading(
            run: quiet,
            soundAt: quietSoundAt,
            lastBlockAt: lastBlockAt,
            lastBlockSeconds: lastBlockSeconds
        )
    }

    /// Whether this input's engine runs now. Asked by the move on its own
    /// queue, while `moveGuard` keeps device work on this session out.
    var engineIsRunning: Bool {
        engine?.isRunning ?? false
    }

    func resetQuiet() {
        quietLock.lock()
        quiet = QuietRun()
        quietSoundAt = nil
        lastBlockAt = nil
        lastBlockSeconds = 0
        quietLock.unlock()
    }

    /// Asked once per block of the input that carries the take, when its
    /// samples are newest.
    private func blockDelivered() {
        guard let inputs else { return }
        guard let move = inputs.claimPartner(from: self, when: { current, next in
            InputHandover.isDue(current: current, next: next)
        }) else { return }
        beforeMove?()
        move.from.queue.async {
            inputs.performHandover(from: move.from, to: move.to)
        }
    }

    /// The engine for the next start of this session.
    ///
    /// A chosen input that the direct path can open gets its own IOProc on the
    /// device, instead of an `AVAudioEngine` AUHAL whose stream format was read
    /// from the default device before the selection.
    private func nextEngine() -> CaptureEngine {
        makeChosenEngine.flatMap { $0(requestedDeviceUID) } ?? makeEngine()
    }

    /// Opens the engine, installs the tap and starts the input.
    ///
    /// An engine that raises is dropped, and a new one reads the format again.
    ///
    /// - Parameters:
    ///   - deviceUID: the microphone the configuration names, or `nil`.
    ///   - matchesDevice: whether the system still lists that microphone, asked
    ///     with the format the engine reports.
    /// - Throws: ``RecorderError`` when the take cannot be opened.
    func open(
        deviceUID: String?,
        matchesDevice: (AVAudioFormat, String) -> Bool,
        engine override: CaptureEngine? = nil,
        standbyInput: Bool = false
    ) throws {
        openingSteps = []
        let openingAt = CACurrentMediaTime()
        func done(_ step: String) {
            openingSteps.append((step, Int(((CACurrentMediaTime() - openingAt) * 1000).rounded())))
        }
        requestedDeviceUID = deviceUID
        withIdentity {
            $0 = IdentityFacts(
                requestedUID: deviceUID, deviceUID: deviceUID, standbyInput: standbyInput
            )
        }
        deviceMismatch = nil
        acceptedDeviceUID = nil
        openedDeviceUID = nil
        inputRejected = false
        rejectionEpisode = nil
        rejectionStartedAt = nil
        deviceStart = 0
        var engine = override ?? nextEngine()
        let deadline = now() + Self.openSeconds
        var refused: [Double]?
        while true {
            openingSteps = []
            askedRate = 0
            do {
                try openOnce(
                    engine, deviceUID: deviceUID, refused: &refused,
                    matchesDevice: matchesDevice, done: done
                )
                return
            } catch let raised as AudioEngineException {
                self.engine = nil
                engine.reset()
                let rate = settledRate(of: deviceUID, until: deadline)
                // A take that ended meanwhile wants no other engine.
                guard !isRetired else { throw RecorderError.noInputDevice }
                log(raised, asked: askedRate, device: rate)
                guard now() < deadline else { throw RecorderError.microphoneUnsettled }
                engine = nextEngine()
            }
        }
    }

    /// Refuses, like a raised tap, an engine whose format is not the one the
    /// chosen device runs at.
    ///
    /// The standby's engine is left out: its ``start`` compares the formats.
    ///
    /// Some devices' two rates never agree. The same pair a second time, with
    /// the device's rate held still in between, is tapped: the guard catches
    /// what the tap raises if the engine was wrong after all.
    private func checkRate(
        of engine: CaptureEngine,
        against format: AVAudioFormat,
        deviceUID: String?,
        refused: inout [Double]?
    ) throws {
        guard !(engine is DirectCaptureEngine), !(engine is DirectChosenEngine),
              let deviceUID, let device = deviceRate(deviceUID), device != format.sampleRate,
              refused != [format.sampleRate, device]
        else { return }
        refused = [format.sampleRate, device]
        throw AudioEngineException(
            name: "DotStaleFormat",
            reason: "The engine reports \(Int(format.sampleRate)) Hz "
                + "and the microphone runs at \(Int(device)) Hz."
        )
    }

    /// Reads the device's rate, which costs nothing beside an engine, until it
    /// has held still, the take ends or the time is up.
    private func settledRate(of deviceUID: String?, until deadline: TimeInterval) -> Double? {
        var rate = deviceRate(deviceUID)
        var since = now()
        while !isRetired, now() - since < Self.steadySeconds, now() < deadline {
            enginePause()
            let read = deviceRate(deviceUID)
            if read != rate {
                rate = read
                since = now()
            }
        }
        return rate
    }

    /// The one line for an engine that raised, with the rate it was asked for
    /// and the rate the device runs at.
    private func log(_ raised: AudioEngineException, asked: Double, device: Double?) {
        logWarning("capture.engine.raised", [
            "rate_hz": .double(asked),
            "device_hz": .double(device ?? 0),
            "exception": .string(raised.name),
            "reason": .string(raised.reason),
        ])
    }

    /// Logs what an engine call outside a try at a tap raised.
    private func noting<T>(_ call: () throws -> T) throws -> T {
        do {
            return try call()
        } catch let raised as AudioEngineException {
            log(raised, asked: 0, device: deviceRate(requestedDeviceUID))
            throw raised
        }
    }

    private func format(of engine: CaptureEngine) -> AVAudioFormat? {
        try? noting { try engine.inputFormat(forBus: 0) }
    }

    private func select(_ deviceUID: String, on engine: CaptureEngine) throws {
        try noting { try engine.selectInputDevice(uid: deviceUID) }
    }

    /// One engine's try at ``open``.
    private func openOnce(
        _ engine: CaptureEngine,
        deviceUID: String?,
        refused: inout [Double]?,
        matchesDevice: (AVAudioFormat, String) -> Bool,
        done: (String) -> Void
    ) throws {
        self.engine = engine
        noteEngine(engine)
        if let deviceUID {
            do {
                try select(deviceUID, on: engine)
            } catch {
                self.engine = nil
                throw RecorderError.noInputDevice
            }
        }
        done("select")
        let format = self.format(of: engine)
        done("format")
        guard let format, format.channelCount > 0, format.sampleRate > 0 else {
            self.engine = nil
            throw RecorderError.noInputDevice
        }
        askedRate = format.sampleRate
        if let deviceUID, !matchesDevice(format, deviceUID) {
            self.engine = nil
            throw RecorderError.noInputDevice
        }

        // A direct engine takes its own cancel.
        if isRetired, !(engine is DirectCaptureEngine) {
            self.engine = nil
            throw RecorderError.noInputDevice
        }
        try checkRate(of: engine, against: format, deviceUID: deviceUID, refused: &refused)

        let store = AudioSampleStore()
        self.store = store
        tapFormatLog = TapFormatLog()
        let candidate: AudioTapProcessor
        let pending: AudioTapProcessor
        let pendingStore: AudioSampleStore
        do {
            candidate = AudioTapProcessor(
                resampler: try Resampler(inputFormat: format),
                store: store,
                generation: store.currentGeneration,
                formatLog: tapFormatLog,
                onAccepted: { [weak self] samples in self?.acceptSamples(samples) }
            )
            // Every start stages what its engine emits before the identity is
            // known. The take's own store is what the start's span decision
            // reads, so a frame from the device that is opening cannot pass for
            // audio the take already accepted.
            let candidateStore = AudioSampleStore()
            pending = AudioTapProcessor(
                resampler: try Resampler(inputFormat: format),
                store: candidateStore,
                generation: candidateStore.currentGeneration,
                formatLog: tapFormatLog
            )
            pendingStore = candidateStore
        } catch {
            self.engine = nil
            self.store = nil
            throw RecorderError.unsupportedFormat(error.localizedDescription)
        }

        let gate = FrameGate(
            target: pending,
            afterAdmission: afterAdmission,
            afterHandle: afterHandle,
            beforePromotion: beforePromotion,
            onStaged: { [weak self] samples in self?.acceptSamples(samples) }
        )
        self.gate = gate
        admission = Admission(
            gate: gate,
            candidate: candidate,
            pending: pending,
            pendingStore: pendingStore
        )
        // Nothing is published as accepted until the engine's device is known;
        // the meter still follows the frames as they arrive.
        publication.publish(processor: pending, store: store)

        do {
            // 1024 frames is about 21 ms at 48 kHz: short enough for the meter
            // to feel live, long enough to keep the callback cheap.
            try engine.installTap(
                onBus: 0,
                bufferSize: 1024,
                format: format,
                block: tapBlock(for: gate)
            )
            tapInstalled = true
            done("tap")
            try engine.prepare()
            done("prepare")
            try start(engine)
            done("start")
        } catch {
            if tapInstalled {
                engine.removeTap(onBus: 0)
                tapInstalled = false
            }
            admission = nil
            self.gate = nil
            processor = nil
            self.store = nil
            self.engine = nil
            publication.publish(processor: nil, store: nil)
            if let raised = error as? AudioEngineException {
                engine.stop()
                throw raised
            }
            if let directFailure = error as? DirectCaptureFailure {
                throw directFailure
            }
            if let recorderError = error as? RecorderError, recorderError == .noInputDevice {
                throw recorderError
            }
            throw RecorderError.engineFailed(error.localizedDescription)
        }
    }

    /// Starts the engine and reads the device it is running on.
    ///
    /// Every successful start goes through here, so the take's identity is never
    /// older than the engine: an open, a restart of an engine that a route change
    /// stopped, and a rebuild onto another format all read it again. The read is a
    /// property of the audio unit, not of the configuration, because the device can
    /// change while the take is running.
    private func start(_ engine: CaptureEngine) throws {
        if let chosen = engine as? DirectChosenEngine {
            let isOver = retiredLock.withLock { () -> Bool in
                wakeStart = { chosen.cancelStart() }
                return retired
            }
            if isOver { chosen.cancelStart() }
        }
        defer { retiredLock.withLock { wakeStart = nil } }
        try engine.start()
        // The samples the take had accepted before this start are the only ones
        // that can make it a take on two devices. The frames this start emitted
        // are staged for the identity that is about to be read, and the
        // predecessor's tail was already flushed into the accepted store by the
        // rebuild that preceded this start; a buffer that produced no samples
        // and no tail is not audio.
        let hadAcceptedAudio = (store?.count ?? 0) > 0
        let previous = acceptedDeviceUID
        let reported = readDeviceUID(engine)
        let accepted: String?
        if let requestedDeviceUID {
            // The engine's own readback, not the reporting seam, decides whether
            // an explicit route may be admitted. An unreadable unit fails closed.
            let actual = engine.currentDeviceUID()
            guard let actual, actual == requestedDeviceUID else {
                deviceMismatch = (requestedDeviceUID, actual ?? "unknown")
                rejectCandidate(engine: engine)
                throw RecorderError.noInputDevice
            }
            accepted = actual
        } else {
            accepted = reported
        }
        // A take that already holds audio and is now on another device ran on
        // both. The comparison includes a device that became readable and one
        // that stopped being readable, because either means the take's audio
        // came from two answers.
        if hadAcceptedAudio, accepted != previous {
            deviceStart = store?.count ?? 0
        }
        openedDeviceUID = accepted
        acceptedDeviceUID = accepted
        withIdentity { $0.deviceUID = accepted }
        deviceMismatch = nil
        inputRejected = false
        rejectionEpisode = nil
        rejectionStartedAt = nil
        // The staged frames enter the take only now: their device is the one
        // just accepted, and the span decision above was made without them.
        commitAdmission()
    }

    /// Stops a candidate that failed verification and discards only its frames.
    ///
    /// The accepted store, its converter and its identity are left alone, so a
    /// later route event can recover the take that was recording before the
    /// rejected start.
    private func rejectCandidate(engine: CaptureEngine) {
        engine.stop()
        if let admission {
            admission.gate.discard(
                pending: admission.pending,
                pendingStore: admission.pendingStore
            )
            publication.publish(processor: processor, store: store)
        }
        admission = nil
        enterRejectionEpisode()
    }

    /// Starts the rejection episode this input belongs to.
    ///
    /// The transition from accepted to rejected is what numbers a new episode.
    /// A rejection that lands while the take is already waiting is the same
    /// episode, so the deadline it already has is the one that applies.
    private func enterRejectionEpisode() {
        if !inputRejected {
            rejectionEpisodes += 1
            rejectionEpisode = rejectionEpisodes
            rejectionStartedAt = now()
        }
        inputRejected = true
    }

    /// What a rejected restart means for the take.
    ///
    /// The candidate's frames are discarded and the accepted take waits for the
    /// requested device to come back. The take's deadline bounds that wait.
    private func rejectionOutcome() -> RouteOutcome {
        .rejected
    }

    /// Promotes a verified candidate's frames and converter into the take.
    private func commitAdmission() {
        guard let admission, let store else { return }
        admission.gate.accept(
            admission.candidate,
            from: admission.pending,
            pendingStore: admission.pendingStore,
            into: store
        )
        processor = admission.candidate
        publication.publish(processor: admission.candidate, store: store)
        self.admission = nil
    }

    /// Answers a microphone configuration change.
    ///
    /// The decision is ``CaptureRouteChange``'s; everything that needs the
    /// device is here. A build of the new converter that fails ends the take
    /// instead of leaving a stopped engine behind a recording that looks live.
    ///
    /// - Returns: what happened, for the recorder to log or to end the take on.
    func reconcile() -> RouteOutcome {
        let outcome = reconcilePass()
        switch outcome {
        case .rejected, .restarted, .reinstalled, .formatChanged: resetQuiet()
        default: break
        }
        return outcome
    }

    private func reconcilePass() -> RouteOutcome {
        reconcilePassLock.lock()
        reconcilePasses += 1
        reconcilePassLock.unlock()
        guard let engine, let processor, let store else {
            // A stopped input never reads as recovered.
            return stoppedCapture == nil ? .unchanged : .ended(unavailableMessage)
        }
        let directEngine = engine as? DirectCaptureEngine
        if let direct = directEngine {
            let route = direct.routeForReconcile()
            if route != .usable {
                // A direct engine on the default route whose own device is still
                // usable means the system chose another input while the built-in
                // microphone runs on.
                if requestedDeviceUID == nil, direct.ownDeviceUsable() {
                    return .chosenInputChanged
                }
            }
            switch route {
            case .usable:
                break
            case .ineligible:
                return replaceEngineAfterRoute(direct, store: store)
            case .noInput:
                // On the default route the alive listener can fire before the
                // system has named the next input. The replacement's own format
                // read is the one place that decides whether input is left.
                if requestedDeviceUID != nil {
                    return .ended(unavailableMessage)
                }
                return replaceEngineAfterRoute(direct, store: store)
            }
        }
        // A stale or foreign notification may still reach this generation. Only
        // a mismatch of the engine's own readback justifies a device write, and
        // that write happens after the engine has been stopped.
        let needsSelection = requestedDeviceUID.map { engine.currentDeviceUID() != $0 } ?? false
        if needsSelection || inputRejected {
            gate?.suspend()
            if engine.isRunning { engine.stop() }
            if let requestedDeviceUID {
                do {
                    try select(requestedDeviceUID, on: engine)
                } catch {
                    publication.publish(processor: processor, store: store)
                    return .ended(unavailableMessage)
                }
            }
            let format = self.format(of: engine)
            guard let format, format.channelCount > 0, format.sampleRate > 0 else {
                return .ended("The microphone was disconnected.")
            }
            return restart(on: engine, format: format, succeeded: Self.reinstalled)
        }

        let format = self.format(of: engine)
        guard let format else { return .ended("The microphone was disconnected.") }
        switch CaptureRouteChange.decision(
            hasInput: format.channelCount > 0 && format.sampleRate > 0,
            formatMatches: processor.inputFormat.isEqual(format),
            tapInstalled: tapInstalled,
            engineIsRunning: engine.isRunning
        ) {
        case .ignore:
            return .unchanged
        case .endTake:
            return .ended("The microphone was disconnected.")
        case .restartEngine:
            // A restart always gets a converter of its own, bound to the store
            // generation that is live now, and it stages what it emits until
            // its device is known. A processor that a failed rebuild fenced is
            // retired and never re-armed.
            return restart(on: engine, format: format) { _, rate in .restarted(rate: rate) }
        case .rebuild:
            return restart(on: engine, format: format, succeeded: Self.reinstalled)
        }
    }

    private static func reinstalled(
        _ details: (sameFormat: Bool, previousRate: Double),
        rate: Double
    ) -> RouteOutcome {
        details.sameFormat
            ? .reinstalled(rate: rate)
            : .formatChanged(from: details.previousRate, to: rate)
    }

    /// Prepares a candidate and starts it, on a new engine each time one raises.
    ///
    /// When every attempt raised, the take is left as after a start that failed:
    /// it keeps its audio, holds an engine that has never had a tap, and waits
    /// for the input inside the rejection episode's deadline.
    private func restart(
        on first: CaptureEngine,
        format initial: AVAudioFormat,
        succeeded: ((sameFormat: Bool, previousRate: Double), Double) -> RouteOutcome
    ) -> RouteOutcome {
        var engine = first
        var format = initial
        let deadline = now() + Self.openSeconds
        var refused: [Double]?
        while true {
            var prepared = false
            do {
                try checkRate(
                    of: engine, against: format,
                    deviceUID: requestedDeviceUID, refused: &refused
                )
                let details = try prepareCandidate(on: engine, format: format)
                try engine.prepare()
                prepared = true
                try start(engine)
                return succeeded(details, format.sampleRate)
            } catch let raised as AudioEngineException {
                gate?.suspend()
                if tapInstalled {
                    engine.removeTap(onBus: 0)
                    tapInstalled = false
                }
                engine.stop()
                engine.reset()
                let rate = settledRate(of: requestedDeviceUID, until: deadline)
                // The stop queued behind this collects what the take holds.
                guard !isRetired else { return .unchanged }
                log(raised, asked: format.sampleRate, device: rate)
                let next = nextEngine()
                self.engine = next
                noteEngine(next)
                guard now() < deadline else {
                    retireFailedCandidate(on: next)
                    // With every engine refused before its tap there was no
                    // candidate, and the input still needs its deadline.
                    enterRejectionEpisode()
                    return rejectionOutcome()
                }
                if let requestedDeviceUID {
                    do {
                        try select(requestedDeviceUID, on: next)
                    } catch {
                        retireFailedCandidate(on: next)
                        return .ended(unavailableMessage)
                    }
                }
                guard let read = self.format(of: next),
                      read.channelCount > 0, read.sampleRate > 0
                else {
                    retireFailedCandidate(on: next)
                    return .ended("The microphone was disconnected.")
                }
                // Making an engine takes seconds; the take may have ended.
                guard !isRetired else { return .unchanged }
                engine = next
                format = read
            } catch {
                guard prepared else {
                    return .ended("The microphone changed to a format Dot cannot use.")
                }
                if let direct = engine as? DirectCaptureEngine, let store,
                   let replaced = replaceAfterFailedStart(error, direct: direct, store: store) {
                    return replaced
                }
                retireFailedCandidate(on: engine)
                return rejectionOutcome()
            }
        }
    }

    /// Discards a candidate whose engine would not start.
    ///
    /// The replacement converter was built and the accepted processor is
    /// already fenced, so the take cannot go back to it. The candidate's frames
    /// are dropped, the accepted audio and its identity stay, and the take
    /// enters a rejection episode: the requested device has to come back, and
    /// the recorder's deadline ends the take if it does not.
    private func retireFailedCandidate(on engine: CaptureEngine) {
        guard admission != nil else { return }
        rejectCandidate(engine: engine)
    }

    /// Moves a direct take to the engine after its route left the direct path.
    /// The direct engine hands its IOProc back and the accepted samples and
    /// converter stay, so the new device's range and identity follow it.
    private func replaceEngineAfterRoute(
        _ direct: CaptureEngine,
        store: AudioSampleStore
    ) -> RouteOutcome {
        direct.finishInput()
        gate?.suspend()
        if tapInstalled {
            direct.removeTap(onBus: 0)
            tapInstalled = false
        }
        direct.stop()
        direct.reset()
        let replacement = nextEngine()
        engine = replacement
        noteEngine(replacement)
        if let requestedDeviceUID {
            do {
                try select(requestedDeviceUID, on: replacement)
            } catch {
                return .ended(unavailableMessage)
            }
        }
        let format = self.format(of: replacement)
        guard let format, format.channelCount > 0, format.sampleRate > 0 else {
            return .ended("The microphone was disconnected.")
        }
        return restart(on: replacement, format: format, succeeded: Self.reinstalled)
    }

    /// Handles a failed start of a direct engine.
    ///
    /// A cancelled start is not a route failure: it must never open the
    /// ordinary engine. Any other failure moves the take to the engine.
    private func replaceAfterFailedStart(
        _ error: Error,
        direct: DirectCaptureEngine,
        store: AudioSampleStore
    ) -> RouteOutcome? {
        if let failure = error as? DirectCaptureFailure, failure.reason == "cancelled" {
            return nil
        }
        return replaceEngineAfterRoute(direct, store: store)
    }

    /// Builds a fresh converter for a start that follows a route change.
    ///
    /// The engine is stopped and the accepted converter is flushed before the
    /// replacement is published, so the old tail lands at the end of the
    /// accepted samples and no callback can cross the swap. The replacement's
    /// frames are staged in a candidate store: the engine emits them before its
    /// device is known, and the start commits them only once that device is
    /// accepted.
    private func prepareCandidate(
        on engine: CaptureEngine,
        format: AVAudioFormat
    ) throws -> (sameFormat: Bool, previousRate: Double) {
        guard let store else { throw RecorderError.noInputDevice }
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw RecorderError.noInputDevice
        }
        let sameFormat = processor?.inputFormat.isEqual(format) ?? false
        let previousRate = processor?.inputFormat.sampleRate ?? format.sampleRate
        engine.finishInput()
        gate?.suspend()
        if engine.isRunning { engine.stop() }
        if tapInstalled {
            engine.removeTap(onBus: 0)
            tapInstalled = false
        }
        // The predecessor's tail is part of the accepted audio, and it belongs
        // before every frame of the replacement: flush it now, while the tap is
        // still fenced, so the store's order survives the swap. A tail that
        // produces no samples adds nothing, which is what keeps a take that
        // only ever received an empty buffer from being labelled as mixed.
        if let previous = processor {
            let tail = previous.flushTail()
            store.append(contentsOf: tail)
            acceptSamples(tail)
            if let error = previous.error {
                Log.shared.error("recorder.convert.failed", ["error": .string(error)])
            }
        }
        // The store moves to the generation the replacement appends with before
        // the tap can deliver: a buffer the engine emits while it starts is then
        // part of the take instead of being fenced out. A new processor is the
        // only one that can append with it; the fenced predecessor is never
        // re-armed.
        let generation = store.beginGeneration()
        let candidate = AudioTapProcessor(
            resampler: try Resampler(inputFormat: format),
            store: store,
            generation: generation,
            formatLog: tapFormatLog,
            onAccepted: { [weak self] samples in self?.acceptSamples(samples) }
        )
        // The tap can deliver while the engine starts. The candidate store
        // holds those frames until the identity is verified, and a rejected or
        // failed candidate takes them with it.
        let candidateStore = AudioSampleStore()
        let pending = AudioTapProcessor(
            resampler: try Resampler(inputFormat: format),
            store: candidateStore,
            generation: candidateStore.currentGeneration,
            formatLog: tapFormatLog
        )
        // A fresh tap gets a gate of its own. The retired callback keeps the
        // gate it was installed with, and that gate stays suspended, so a
        // buffer the old tap still holds cannot reach the converter that
        // replaced it.
        let nextGate = FrameGate(
            target: pending,
            afterAdmission: afterAdmission,
            afterHandle: afterHandle,
            beforePromotion: beforePromotion,
            onStaged: { [weak self] samples in self?.acceptSamples(samples) }
        )
        gate = nextGate
        admission = Admission(
            gate: nextGate,
            candidate: candidate,
            pending: pending,
            pendingStore: candidateStore
        )
        try engine.installTap(
            onBus: 0,
            bufferSize: 1024,
            format: format,
            block: tapBlock(for: nextGate)
        )
        tapInstalled = true
        publication.publish(processor: pending, store: store)
        return (sameFormat, previousRate)
    }

    /// Rebuilds the converter for the microphone's new format.
    ///
    /// The take keeps its store, so samples collected before the change keep
    /// their absolute offsets and the staged candidate appends only after its
    /// device has been verified. The only caller is a start whose route moved
    /// to another device, so the requested device is selected again first.
    private func rebuild(
        with format: AVAudioFormat,
        on engine: CaptureEngine
    ) -> RouteOutcome {
        var format: AVAudioFormat? = format
        if let requestedDeviceUID {
            gate?.suspend()
            if engine.isRunning { engine.stop() }
            do {
                try select(requestedDeviceUID, on: engine)
            } catch {
                return .ended(unavailableMessage)
            }
            format = self.format(of: engine)
        }
        guard let format, format.channelCount > 0, format.sampleRate > 0 else {
            return .ended("The microphone was disconnected.")
        }
        return restart(on: engine, format: format, succeeded: Self.reinstalled)
    }

    /// Fences this input and returns the take it collected; the engine's last
    /// frames reach the store and nothing here waits for another device.
    func prepareHandover() -> [Int16] {
        if engine == nil, let stoppedCapture { return stoppedCapture.samples }
        engine?.finishInput()
        gate?.suspend()
        if let processor {
            let tail = processor.flushTail()
            if !tail.isEmpty {
                store?.append(contentsOf: tail)
                acceptSamples(tail)
            }
            if let error = processor.error {
                Log.shared.error("recorder.convert.failed", ["error": .string(error)])
            }
        }
        return store?.all() ?? []
    }

    /// Whether this input can take the take over before it is fenced.
    var canAdoptHandover: Bool { gate != nil && store != nil }

    /// Replaces the store's content under its gate, so every sample index the
    /// live loop used stays valid and the samples heard before the move are
    /// dropped. Returns `false` when this input has no gate or store.
    func adoptHandover(take: [Int16]) -> Bool {
        guard let gate, let store else { return false }
        gate.exclusively {
            store.replace(with: take)
            deviceStart = take.count
        }
        return true
    }

    /// Stops the engine and hands over every sample the take collected.
    ///
    /// The gate is suspended first, so no new callback can be admitted; the tap
    /// and the engine go next. The converter may still hold part of its last
    /// frame, and a callback may still be finishing one: the fence `suspend()`
    /// put in place is what lets the flush take the stream lock without a later
    /// buffer adding audio after the snapshot.
    ///
    /// The result is kept for a second caller that arrives before the next
    /// open. A claimed stop that lands after the deadline of a lost input already cut
    /// the take off gets the same audio instead of an empty take.
    func stopCapture(deliveringInput: Bool = true) -> StoppedCapture {
        if let stoppedCapture, engine == nil, processor == nil, store == nil {
            return stoppedCapture
        }
        // The engine is still pointed at its gate here: a direct IOProc hands
        // the frames it still holds through the tap before the gate closes. A
        // cancelled take skips the delivery.
        if deliveringInput {
            engine?.finishInput()
        }
        gate?.suspend()
        if let engine {
            if tapInstalled {
                engine.removeTap(onBus: 0)
                tapInstalled = false
            }
            engine.stop()
            engine.reset()
            self.engine = nil
        }
        // The take is ending: the gate is suspended, so no callback can be in
        // flight, and the last converter's tail belongs to the accepted audio
        // even when a rejected candidate had moved the store's generation on.
        let tail = processor?.flushTail() ?? []
        if let error = processor?.error {
            Log.shared.error("recorder.convert.failed", ["error": .string(error)])
        }
        store?.append(contentsOf: tail)
        let samples = store?.all() ?? []
        // The take's identity is the device whose frames were admitted, not the
        // readback of a candidate that was stopped before verification.
        let range = min(deviceStart, samples.count)..<samples.count
        let result = StoppedCapture(samples: samples, deviceRange: range, deviceUID: acceptedDeviceUID)
        processor = nil
        store = nil
        gate = nil
        admission = nil
        openedDeviceUID = nil
        acceptedDeviceUID = nil
        requestedDeviceUID = nil
        withIdentity { $0 = IdentityFacts() }
        deviceMismatch = nil
        inputRejected = false
        rejectionEpisode = nil
        rejectionStartedAt = nil
        deviceStart = 0
        stoppedCapture = result
        publication.finish(with: samples)
        return result
    }

    /// What a take that has just opened found waiting for it.
    enum StartReadiness: Equatable {
        /// The engine is running on the format the device has now.
        case ready
        /// The take rebuilt or restarted before it was published.
        case reconciled(RouteOutcome)
        /// The device is gone or cannot be used.
        case unusable
    }

    /// Reconciles a take that has just opened, before it is published as running.
    ///
    /// Opening the engine is a question to the device, and the device can change
    /// inside that window: a headset that finishes connecting, a route the system
    /// switched, a sample rate that settled after the engine asked for one. The
    /// take settles once here, so the converter the first buffer lands in is the
    /// one the device is running. A configured microphone that is no longer
    /// listed ends the start instead of publishing a recording nothing feeds.
    ///
    /// - Parameters:
    ///   - deviceChanged: whether the system would record from a different device
    ///     than the one the open began for.
    ///   - deviceUID: the microphone the configuration names, or `nil`.
    ///   - matchesDevice: whether the system still lists that microphone.
    func reconcileForStart(
        deviceChanged: Bool,
        deviceUID: String?,
        matchesDevice: (AVAudioFormat, String) -> Bool
    ) -> StartReadiness {
        guard let engine, let processor else { return .unusable }
        if let direct = engine as? DirectCaptureEngine {
            if deviceChanged {
                // The catalog names another device than the one the open began
                // for: the direct engine has to resolve the route again before
                // the take decides how to continue.
                direct.markRouteChanged()
            }
            let replaces: Bool
            switch direct.routeForReconcile() {
            case .usable:
                replaces = false
            case .ineligible:
                replaces = true
            case .noInput:
                if deviceUID != nil { return .unusable }
                replaces = true
            }
            if replaces {
                guard let store else { return .unusable }
                let outcome = replaceEngineAfterRoute(direct, store: store)
                if case .ended = outcome { return .unusable }
                if case .rejected = outcome { return .unusable }
                return .reconciled(outcome)
            }
        }
        if deviceUID != nil {
            // A chosen device was selected before the first format read in
            // `open`, and the connected check was made there. Settle the take
            // through `reconcile`, which reads the format after selecting that
            // device again, so the converter cannot be left on an older format.
            if deviceChanged { return .unusable }
            let outcome = reconcile()
            if case .ended = outcome { return .unusable }
            if case .rejected = outcome { return .unusable }
            if case .unchanged = outcome { return .ready }
            return .reconciled(outcome)
        }
        let format = self.format(of: engine)
        guard let format, format.channelCount > 0, format.sampleRate > 0 else { return .unusable }
        if deviceChanged {
            // The route moved to a device that happens to run the same format:
            // the tap is installed again, so the take starts on the device it
            // opened on rather than on the one that replaced it.
            let outcome = rebuild(with: format, on: engine)
            if case .ended = outcome { return .unusable }
            if case .rejected = outcome { return .unusable }
            return .reconciled(outcome)
        }
        guard !processor.inputFormat.isEqual(format) || !engine.isRunning || !tapInstalled else {
            return .ready
        }
        let outcome = reconcile()
        if case .ended = outcome { return .unusable }
        if case .rejected = outcome { return .unusable }
        return .reconciled(outcome)
    }

    /// Builds the callback the input tap runs.
    ///
    /// The callback runs on the audio thread, so it is built outside any actor:
    /// a closure that inherited the main actor's isolation would be reported by
    /// the concurrency runtime every time the audio thread called it.
    private func tapBlock(
        for gate: FrameGate
    ) -> (AVAudioPCMBuffer, AVAudioTime) -> Void {
        { [weak self] buffer, _ in
            gate.handle(buffer)
            self?.blockDelivered()
        }
    }
}

/// Records the microphone and turns it into the WAV every provider receives.
///
/// The audio goes through `AVAudioEngine`'s input tap, is down-mixed and
/// resampled to 16 kHz mono by `AVAudioConverter` and is wrapped in the
/// canonical 44-byte header by ``WAVWriter``.
///
/// The class is `@MainActor` for its callers, but nothing in this file touches
/// the audio hardware on the main thread: opening the engine, installing the tap
/// and starting the input run on one private serial queue, and a start is
/// answered through a completion instead of a return value.
@MainActor
final class Recorder {
    /// The result of a recording.
    struct Recording: Sendable {
        /// Every 16 kHz mono sample the recording produced.
        ///
        /// The whole take is kept so the tail can be cut out of it: the audio
        /// that is already transcribed is final, and only the tail is encoded
        /// into the WAV the stop sends.
        let samples: [Int16]
        /// How long the recording was, in seconds.
        let duration: TimeInterval
        /// The loudest moment of the recording, in dBFS.
        let peakDBFS: Double
        /// The samples in `samples` recorded on `deviceUID`; a moved take's
        /// calibration learns only from this range.
        var deviceRange: Range<Int> = 0..<Int.max
        /// The device the take was running on when it stopped, when it is known.
        var deviceUID: String?

        /// How many 16 kHz samples were recorded.
        var sampleCount: Int { samples.count }

        var deviceSamples: [Int16] {
            let lower = min(max(deviceRange.lowerBound, 0), samples.count)
            let upper = min(max(deviceRange.upperBound, lower), samples.count)
            return Array(samples[lower..<upper])
        }

        /// How many samples the device range holds, without copying them.
        var deviceSampleCount: Int {
            let lower = min(max(deviceRange.lowerBound, 0), samples.count)
            let upper = min(max(deviceRange.upperBound, lower), samples.count)
            return upper - lower
        }
    }

    /// Where a take is in its life.
    enum State: Equatable {
        /// Nothing is open.
        case idle
        /// The audio queue is opening the engine.
        case starting
        /// The microphone is running.
        case recording
        /// A normal stop has claimed the take and the audio queue has not
        /// drained it yet.
        ///
        /// The card has already left recording: what is left is the microphone,
        /// which belongs to the drain until it answers. Opening a new take over
        /// it is what the state refuses.
        case stopping
    }

    /// What a start cost, for the timing line the app writes once the card is up.
    struct StartTiming {
        /// How long the start waited for the audio queue, in milliseconds.
        let queueWaitMilliseconds: Int
        /// How long the engine took to open and run, in milliseconds.
        let engineMilliseconds: Int
        /// When each step of opening the engine was done, in milliseconds after
        /// the opening began.
        let steps: [(name: String, milliseconds: Int)]
        /// Which engine the take ran on.
        let backend: CaptureBackend
        /// How the press found the standby IOProc.
        let standby: StandbyOutcome
        /// When the first device callback arrived, in milliseconds after the
        /// press. Nil for the engine backend.
        let firstCallbackMilliseconds: Int?
    }

    /// What a start answers.
    ///
    /// The generation names the start it belongs to. A take that a stop took back
    /// can still be answering while the next take is opening, and the app may
    /// only act on the answer of the newest start.
    struct StartReport: Sendable {
        /// The start this answer belongs to.
        let generation: Int
        /// The microphone the take actually opened, or `nil` when it opened none.
        ///
        /// It is the take's identity: a start that fell back to the system
        /// default input because the device cache did not answer names the device
        /// it really opened, not the one the configuration asked for.
        let openedDeviceUID: String?
        /// How it went.
        let result: Result<Void, RecorderError>
    }

    /// What the recorder asks the system for.
    ///
    /// The engine is built through ``CaptureEngine`` so a test can measure a take
    /// without a microphone, and the permission question is injected with it for
    /// the same reason: a test binary has no microphone entitlement to answer
    /// with.
    struct Environment: Sendable {
        /// Builds the engine one take records with.
        var makeEngine: @Sendable () -> CaptureEngine
        /// Builds a direct IOProc engine for a chosen input, or nil when that
        /// device has to use `AVAudioEngine`.
        var makeChosenEngine: (@Sendable (String?) -> CaptureEngine?)? = nil
        /// Whether the app may use the microphone right now.
        var isAuthorized: @Sendable () -> Bool
        /// Hands a start's answer to the main actor.
        ///
        /// Every hop the recorder makes to the main actor goes through it: a
        /// start's answer and a route change's outcome. It is the seam a test
        /// uses to hold the gap between the audio queue finishing and the app
        /// hearing about it, because the ownership checks and the take's identity
        /// have to hold inside that gap. The app's own delivery is
        /// ``MainThreadTick``.
        var deliver: @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void
        /// Reads the device an opened engine is running on.
        ///
        /// The engine is the only witness of what it opened. A test supplies a
        /// reader whose answer is not the device the default lookup would name,
        /// which is what proves the take is labelled by the engine.
        var openedDeviceUID: @Sendable (CaptureEngine) -> String? = { $0.recordingDeviceUID() }
        /// Writes a warning line. The app's own is ``Log``.
        var logWarning: @Sendable (String, [String: LogValue]) -> Void = {
            Log.shared.warn($0, $1)
        }
        /// Reads the clock a lost input's deadline runs on.
        var now: @Sendable () -> TimeInterval = { CACurrentMediaTime() }
        /// Schedules the check at that deadline.
        ///
        /// The app's schedule runs it on the audio queue, where the take's state
        /// lives. A test supplies one it can fire from its own clock.
        var scheduleRecovery:
            (@Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void)?
        /// Called inside the tap gate after a buffer found its converter.
        ///
        /// Nil in the app. A test holds a callback here to prove the hand-over
        /// cannot close a processor whose buffer is already being admitted.
        var afterAdmission: (@Sendable () -> Void)?
        /// Called inside the tap gate after the admitted buffer was handled.
        ///
        /// Nil in the app. A test reads the publication at the end of the
        /// callback boundary, where a transiently published frame would still
        /// be visible.
        var afterHandle: (@Sendable () -> Void)?
        /// Called before a hand-over takes the gate lock.
        ///
        /// Nil in the app. A test pauses promotion itself and reads the take
        /// before the candidate's frames are appended.
        var beforePromotion: (@Sendable () -> Void)?
        /// Called at the start of a claimed stop's drain, on the audio queue.
        ///
        /// Nil in the app. A test holds the drain here so the take's published
        /// samples can be read before the engine is released.
        var beforeDrain: (@Sendable () -> Void)?
        /// Called after a move is claimed and before it is scheduled.
        ///
        /// Nil in the app. A test pauses here so an event can reach the table
        /// while the chosen input is moving.
        var beforeMove: (@Sendable () -> Void)?
        /// The standby microphone of a direct take.
        ///
        /// Nil in every test that does not play a device: a live standby under
        /// XCTest would create an IOProc on the owner's microphone.
        var directCapture: StandbyMicrophone?
        /// The wait between two reads of a rate while a route settles.
        var enginePause: @Sendable () -> Void = { Thread.sleep(forTimeInterval: 0.02) }
        /// The nominal rate of a device by UID, of the default input for `nil`.
        var deviceRate: @Sendable (String?) -> Double? = {
            CoreAudioInput.nominalSampleRate(forUID: $0)
        }

        /// The engine and the permission of the running app.
        static let live = Environment(
            makeEngine: { LiveCaptureEngine() },
            makeChosenEngine: { DirectChosenEngine.live(uid: $0) },
            isAuthorized: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
            deliver: { MainThreadTick.run($0) },
            directCapture: DirectCaptureRuntime.shared
        )
    }

    /// One question to the audio queue, and whether it was taken back.
    ///
    /// A stop or an Escape that arrives while the engine is opening cannot wait
    /// for the open to finish, so it leaves a mark here instead. The queued start
    /// reads it when it is done and takes its own take apart.
    final class StartRequest: @unchecked Sendable {
        /// The start this request belongs to.
        let generation: Int
        let session: CaptureSession
        private let lock = NSLock()
        private var abandoned = false
        private var opened = false
        private var cleanupTaken = false
        private var completed = false
        private var cutoff: StopCutoff?
        private var abandonHandler: (@Sendable () -> Void)?

        init(generation: Int, session: CaptureSession) {
            self.generation = generation
            self.session = session
        }

        /// Installs the work a cancel has to do at once, such as waking a direct
        /// start that is waiting for its first callback.
        func setAbandonHandler(_ handler: @escaping @Sendable () -> Void) {
            lock.lock()
            let alreadyAbandoned = abandoned
            if !alreadyAbandoned { abandonHandler = handler }
            lock.unlock()
            if alreadyAbandoned { handler() }
        }

        func abandon() {
            session.retire()
            lock.lock()
            abandoned = true
            let handler = abandonHandler
            lock.unlock()
            handler?()
        }

        var isAbandoned: Bool {
            lock.lock()
            defer { lock.unlock() }
            return abandoned
        }

        func markOpened() {
            lock.lock()
            opened = true
            lock.unlock()
        }

        /// Takes the one cleanup of an open that was already started.
        ///
        /// The start block and a quit can both reach the abandoned open. Only
        /// the first caller gets the cleanup and performs the stop.
        func takeCleanup() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !cleanupTaken, opened else { return false }
            cleanupTaken = true
            return true
        }

        /// Installs the cutoff a quit waits for, or finishes it when the start
        /// already cleaned itself up.
        func installCutoff() -> StopCutoff {
            lock.lock()
            let cutoff = self.cutoff ?? StopCutoff()
            self.cutoff = cutoff
            let done = completed
            lock.unlock()
            if done { cutoff.finish() }
            return cutoff
        }

        /// Records that the start block no longer owns the engine.
        func complete() {
            lock.lock()
            completed = true
            let cutoff = self.cutoff
            lock.unlock()
            cutoff?.finish()
        }
    }

    /// One normal stop, claimed on the main actor before the take is drained.
    ///
    /// The claim is what lets the card leave recording on the turn Stop was
    /// pressed: the samples the take had already published are read here, on
    /// the main actor, and the drain of the engine is queued on the audio queue
    /// behind whatever it was already doing. The drain's answer comes back
    /// through the claim, and a quit or a cancel takes the delivery back
    /// without waiting for the queue.
    @MainActor
    final class StopClaim {
        /// How a claimed stop ended.
        enum Outcome {
            /// The audio queue drained the take, and this is all of its audio.
            case drained(Recording)
            /// The delivery was taken back before the queue answered.
            case abandoned
        }

        /// How many samples the take had already published when Stop was
        /// accepted.
        ///
        /// The card reads it to decide what it can show before the queue
        /// answers: a take with audio is transcribing now; one with none waits,
        /// because the converter's flushed tail can still make it non-empty.
        let publishedSamples: Int

        private var outcome: Outcome?
        private var waiters: [CheckedContinuation<Outcome, Never>] = []

        init(publishedSamples: Int) {
            self.publishedSamples = publishedSamples
        }

        /// How the claim ended.
        ///
        /// Awaiting it suspends the caller, not the main actor: the audio queue
        /// answers when it answers.
        var result: Outcome {
            get async {
                if let outcome { return outcome }
                return await withCheckedContinuation { waiters.append($0) }
            }
        }

        /// Whether the delivery was taken back before the queue answered.
        var isAbandoned: Bool {
            if case .abandoned = outcome { return true }
            return false
        }

        /// Records the one outcome of the claim.
        ///
        /// The first answer wins: a drain that finishes after the delivery was
        /// taken back changes nothing.
        func resolve(_ outcome: Outcome) {
            guard self.outcome == nil else { return }
            self.outcome = outcome
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume(returning: outcome) }
        }

        /// Takes the delivery back without waiting for the drain.
        func abandon() {
            resolve(.abandoned)
        }
    }

    /// The end of a claimed stop's audio work, for a quit that joins it.
    ///
    /// It is signalled on the audio queue after the one drain, not by the
    /// claim's delivery, so the join can only ever wait for the engine being
    /// released. It is a lock and continuations rather than a task so that
    /// ``Recorder/claimStop()`` enqueues the drain on the caller's turn instead
    /// of from a task that may start after a newer route callback.
    final class StopCutoff: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int
        private var finished = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(_ remaining: Int = 1) {
            self.remaining = remaining
        }

        /// Records that one audio queue finished its drain.
        func finish() {
            lock.lock()
            remaining -= 1
            guard remaining <= 0, !finished else {
                lock.unlock()
                return
            }
            finished = true
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in pending { waiter.resume() }
        }

        /// Waits for the audio queue to finish the drain.
        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if finished {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }
    }

    /// How long the start path waits for the device cache, off the main thread.
    nonisolated static let catalogWaitSeconds: TimeInterval = 2

    private let environment: Environment
    /// How long a lost input has before the take ends visibly.
    private nonisolated static let recoverySeconds: TimeInterval = 2.0
    private var inputs: TakeInputs?
    private nonisolated let publicationSlot = PublicationSlot()
    private var current: CaptureSession? { inputs?.current }
    private var nextStopCutoff: StopCutoff?

    /// Where the take is in its life.
    private(set) var state: State = .idle
    /// The newest start the recorder accepted, so an answer can say which one it
    /// belongs to.
    private(set) var startGeneration = 0
    private var pendingStart: StartRequest?
    private var startedAt: Date?
    private var ticker: DispatchSourceTimer?
    private var configurationObserver: NSObjectProtocol?
    /// The start whose route the observer belongs to.
    private var observedGeneration: Int?
    private var standbyHandlerGeneration: Int?
    /// Whether a route change arrived while the take was still starting.
    ///
    /// The take runs the rebuild path for it as soon as it is published. It is
    /// readable so a test can wait for the change to have been noted instead of
    /// sleeping.
    private(set) var pendingRouteCheck = false
    /// The take a failed conversion left behind, waiting for a stop or a cancel.
    ///
    /// A rebuild that fails ends the recording. The samples it already collected
    /// are kept here, because a stop that follows still has them even though the
    /// microphone is no longer running.
    private var endedTake: Recording?
    /// The normal stop that owns the microphone while it drains.
    ///
    /// It is the take's identity for the delivery of the drain's answer: only
    /// this claim's answer is recorded, and a claim that was taken back never
    /// delivers.
    private var activeStop: StopClaim?
    /// The audio-queue drain of that stop, for a quit that joins it.
    private var stopCutoff: StopCutoff?
    /// The cleanup of a start that was abandoned, for a quit that joins it.
    private var startCutoff: StopCutoff?
    /// What the last successful start cost.
    private(set) var lastStartTiming: StartTiming?
    /// The device the running take is published on, so a route change that lands
    /// it elsewhere is reported once.
    private var publishedDeviceUID: String?
    private var takePressedAt: TimeInterval = 0


    /// Called with the microphone level (RMS) and the elapsed time.
    var onTick: ((Double, TimeInterval) -> Void)?
    /// Called when the microphone goes away or the take cannot continue.
    var onFailure: ((String) -> Void)?
    /// Called when the running take is on another device than it was published
    /// on, so the app files its calibration under the device recording now.
    var onDeviceChange: ((String?) -> Void)?

    init(environment: Environment = .live) {
        self.environment = environment
    }

    private nonisolated static func makeSession(environment: Environment) -> CaptureSession {
        let makeEngine = environment.makeEngine
        return CaptureSession(
            makeEngine: { makeEngine() },
            makeChosenEngine: environment.makeChosenEngine,
            readDeviceUID: environment.openedDeviceUID,
            now: environment.now,
            afterAdmission: environment.afterAdmission,
            afterHandle: environment.afterHandle,
            beforePromotion: environment.beforePromotion,
            beforeMove: environment.beforeMove,
            logWarning: environment.logWarning,
            enginePause: environment.enginePause,
            deviceRate: environment.deviceRate
        )
    }

    /// Whether a recording is running.
    var isRecording: Bool { state == .recording }

    /// The time the recording started.
    var elapsed: TimeInterval {
        guard let startedAt else { return 0 }
        return Date().timeIntervalSince(startedAt)
    }

    /// The level of the microphone right now, from `0` to `1`.
    ///
    /// The HUD reads this on every frame: it is the real level of the last
    /// block of audio, not an animation.
    var level: Double {
        inputs?.publication.level ?? 0
    }

    /// The real-time 5-band acoustic spectrum of the microphone right now.
    var spectrum: AudioSpectrumFrame {
        inputs?.publication.spectrum ?? .zero
    }

    /// How the visualizer's own thread reads the microphone: straight from the
    /// take's publication, under its lock, without the main thread. The reader
    /// outlives takes, so each read takes the take that is current then.
    nonisolated var visualizerReader: VisualizerAudioReader {
        let slot = publicationSlot
        return VisualizerAudioReader(
            read: {
                let latest = slot.current?.latest ?? (0, .zero)
                return VisualizerAudioReading(level: latest.level, spectrum: latest.spectrum)
            },
            waveBins: { stream, index in
                slot.current?.takeWaveBins(stream: stream, after: index) ?? .empty
            }
        )
    }

    /// Starts recording.
    ///
    /// The permission question is answered here, because it is a system call and
    /// cheap; everything that opens the device runs on the audio queue, and the
    /// answer arrives on the main actor.
    ///
    /// - Parameters:
    ///   - deviceUID: the microphone to use; `nil` means the system default
    ///     input.
    ///   - pressedAt: when the press was answered, for the timing line; `nil`
    ///     measures from this call.
    ///   - completion: the answer, delivered on the main actor with the
    ///     generation of the start it belongs to. A start that a stop or a
    ///     cancel took back reports ``RecorderError/cancelled``.
    func start(
        deviceUID: String?,
        pressedAt: TimeInterval? = nil,
        completion: @escaping @MainActor (StartReport) -> Void
    ) {
        // A take that is already open, opening, or being drained by a stop is
        // not started twice, and the caller must not be left waiting for an
        // answer that will never come. A take whose drain has not answered still
        // owns the microphone; opening over it would drain the new take's store
        // in the old one's cutoff.
        let canTakeOverAbandonedStop = state == .stopping && activeStop?.isAbandoned == true
        guard state == .idle || canTakeOverAbandonedStop else {
            completion(StartReport(
                generation: startGeneration,
                openedDeviceUID: nil,
                result: .failure(.cancelled)
            ))
            return
        }
        guard environment.isAuthorized() else {
            completion(StartReport(
                generation: startGeneration,
                openedDeviceUID: nil,
                result: .failure(.permissionDenied)
            ))
            return
        }
        if canTakeOverAbandonedStop {
            activeStop = nil
        }
        // A take left over from a failed capture is not part of this one.
        endedTake = nil
        startGeneration += 1
        let generation = startGeneration
        let requestedAt = CACurrentMediaTime()
        let pressReference = pressedAt ?? requestedAt
        let startEnvironment = environment
        let directService = startEnvironment.directCapture
        let logWarning = startEnvironment.logWarning
        let inputs = TakeInputs(
            standby: directService,
            makeSession: { Self.makeSession(environment: startEnvironment) },
            now: startEnvironment.now,
            recoverySeconds: Self.recoverySeconds,
            schedule: startEnvironment.scheduleRecovery,
            logWarning: logWarning
        )
        self.inputs = inputs
        publicationSlot.set(inputs.publication)
        let deliver = startEnvironment.deliver
        inputs.onEvent = { [weak self, weak inputs] event in
            deliver { [weak self] in
                guard let self, let inputs, self.inputs === inputs else { return }
                self.handle(event, of: inputs, take: generation)
            }
        }
        let session = Self.makeSession(environment: startEnvironment)
        inputs.install(session)
        takePressedAt = pressReference
        let request = StartRequest(generation: generation, session: session)
        pendingStart = request
        state = .starting

        // The observer is installed before anything is opened, so a route change
        // that arrives while the take is being reconciled is not missed: it is
        // noted here and run once the take is published.
        observeConfigurationChanges(generation: generation)
        installStandbyEventHandler(inputs: inputs, generation: generation)
        session.queue.async { [weak self] in
            let queuedAt = CACurrentMediaTime()
            // The device cache is enumerated on its own queue. Waiting for it is
            // allowed here, off the main thread, and only here. A timeout never
            // turns an explicit choice into the system default: when the cache
            // is unavailable the HAL translation and the unit's readback are the
            // authority, and a device that cannot be verified fails closed.
            let requestedDeviceUID = deviceUID
            var waitedOut = false
            let catalogAvailable = MicrophoneCatalog.awaitSnapshot(
                timeout: Self.catalogWaitSeconds
            ) != nil
            if !catalogAvailable { waitedOut = true }
            let plannedDeviceUID = MicrophoneCatalog.recordingDeviceUID(configured: deviceUID)
            func deliverCancelled() {
                deliver { [weak self] in
                    guard let self else { return }
                    if self.pendingStart === request {
                        self.pendingStart = nil
                        self.state = .idle
                        self.removeConfigurationObserver(generation: generation)
                        self.pendingRouteCheck = false
                    }
                    completion(StartReport(
                        generation: generation,
                        openedDeviceUID: nil,
                        result: .failure(.cancelled)
                    ))
                }
            }
            // A quit or cancel that landed while this block waited owns the take.
            if request.isAbandoned {
                request.complete()
                deliverCancelled()
                return
            }
            var failure: RecorderError?
            var opened = false
            var standby: StandbyOutcome = .missing
            var directEngine: DirectCaptureEngine?
            let matches: @Sendable (AVAudioFormat, String) -> Bool = { format, uid in
                if catalogAvailable { return Self.formatMatchesDevice(format, deviceUID: uid) }
                return true
            }
            var reconcileDeviceUID: String? = deviceUID
            var reconcilePlannedDeviceUID = plannedDeviceUID
            var directTargetUID: String?
            let ownAttempt: () -> TakeInputs.ChosenOpening = {
                let transport = directService?.transportName(uid: deviceUID)
                    ?? MicrophoneCatalog.transportName(kAudioDeviceTransportTypeUnknown)
                var opening = TakeInputs.ChosenOpening(
                    context: HandoverContext(pressedAt: pressReference, deviceName: transport),
                    deviceUID: deviceUID
                )
                opening.seen = directService?.chosenEnvironment(uid: deviceUID)
                    ?? ChosenEnvironment(defaultInputUID: nil, listedAndAlive: false)
                return opening
            }
            do {
                let attempt = directService?.beginTake(requestedDeviceUID: deviceUID) ?? .notApplicable
                switch attempt {
                case .notApplicable:
                    let own = ownAttempt()
                    try session.open(
                        deviceUID: deviceUID,
                        matchesDevice: matches
                    )
                    inputs.setOwnOpening(own)
                    opened = true
                case .fallback(let reason, let status, let outcome):
                    standby = outcome
                    logWarning("capture.fallback", [
                        "reason": .string(reason),
                        "status": .int(Int(status)),
                    ])
                    let own = ownAttempt()
                    try session.open(
                        deviceUID: deviceUID,
                        matchesDevice: matches
                    )
                    inputs.setOwnOpening(own)
                    opened = true
                case .direct(let take):
                    standby = take.standby
                    directEngine = take.engine
                    directTargetUID = take.uid
                    take.engine.setTakeGeneration(generation)
                    request.setAbandonHandler { take.engine.cancelStart() }
                    let directMatches: (AVAudioFormat, String) -> Bool = { format, uid in
                        if uid == take.uid { return true }
                        if catalogAvailable { return Self.formatMatchesDevice(format, deviceUID: uid) }
                        return true
                    }
                    let chosenMatches: @Sendable (AVAudioFormat, String) -> Bool = { format, uid in
                        if deviceUID == nil, uid == take.chosenUID { return true }
                        if catalogAvailable { return Self.formatMatchesDevice(format, deviceUID: uid) }
                        return true
                    }
                    if !take.isChosenInput {
                        // The built-in microphone is bound to its own device and
                        // the chosen input opens beside it on its own queue.
                        reconcileDeviceUID = take.uid
                        reconcilePlannedDeviceUID = take.uid
                        let nextSession = Self.makeSession(environment: startEnvironment)
                        let opening = TakeInputs.ChosenOpening(
                            context: HandoverContext(
                                pressedAt: pressReference,
                                deviceName: take.chosenTransport
                            ),
                            deviceUID: take.chosenUID
                        )
                        if inputs.attachNext(nextSession, opening: opening) {
                            nextSession.queue.async {
                                inputs.openNext(
                                    nextSession,
                                    isAbandoned: { request.isAbandoned },
                                    deviceUID: take.chosenUID,
                                    matches: chosenMatches
                                )
                            }
                        }
                    }
                    do {
                        try session.open(
                            deviceUID: reconcileDeviceUID,
                            matchesDevice: directMatches,
                            engine: take.engine,
                            standbyInput: !take.isChosenInput
                        )
                        opened = true
                    } catch {
                        take.engine.abandon()
                        directEngine = nil
                        standby = take.standby
                        if let abandoned = inputs.abandonHandover() {
                            abandoned.queue.async { inputs.closeSession(abandoned) }
                        }
                        reconcileDeviceUID = deviceUID
                        reconcilePlannedDeviceUID = plannedDeviceUID
                        // A cancel during the direct start owns the take: the
                        // ordinary engine must not be opened for it at all.
                        if !request.isAbandoned {
                            let fallback = error.directFallback
                            logWarning("capture.fallback", [
                                "reason": .string(fallback.reason),
                                "status": .int(Int(fallback.status)),
                            ])
                            let own = ownAttempt()
                            try session.open(
                                deviceUID: deviceUID,
                                matchesDevice: matches
                            )
                            inputs.setOwnOpening(own)
                            opened = true
                        }
                    }
                }
            } catch {
                failure = (error as? RecorderError) ?? .engineFailed(error.localizedDescription)
            }
            // The abandonment read is made again right after the open returns,
            // so an engine that opened while a quit was in flight is closed on
            // this queue before anything is reconciled or published.
            if opened { request.markOpened() }
            let didOpen = opened
            if request.isAbandoned {
                if didOpen {
                    if request.takeCleanup() {
                        _ = session.stopCapture(deliveringInput: false)
                        request.complete()
                    }
                } else {
                    request.complete()
                }
                deliverCancelled()
                return
            }
            if failure == nil {
                // A device can change inside the window the engine takes to
                // open: a headset that finishes connecting, a route the system
                // switched, a sample rate that settled after the engine asked
                // for one. The take settles once here, so the converter the first
                // buffer lands in is the one the device is running.
                let movedDevice = MicrophoneCatalog.recordingDeviceUID(configured: reconcileDeviceUID)
                    != reconcilePlannedDeviceUID
                switch session.reconcileForStart(
                    deviceChanged: movedDevice,
                    deviceUID: reconcileDeviceUID,
                    matchesDevice: { format, uid in
                        if uid == directTargetUID { return true }
                        if catalogAvailable { return Self.formatMatchesDevice(format, deviceUID: uid) }
                        return true
                    }
                ) {
                case .ready, .reconciled:
                    break
                case .unusable:
                    if didOpen {
                        _ = session.stopCapture(deliveringInput: false)
                    }
                    failure = .noInputDevice
                }
            }
            // The engine is the only witness of what it opened. A take that
            // opened another device than the one asked for is unusable, even when
            // the system still lists the configured microphone.
            if session.deviceMismatch != nil {
                session.logDeviceMismatch(logWarning)
                if failure == nil {
                    if didOpen {
                        _ = session.stopCapture(deliveringInput: false)
                    }
                    failure = .noInputDevice
                }
            }
            // The take's identity is the device whose frames were admitted. The
            // raw readback is kept for a warning about a device that was rejected.
            let acceptedDeviceUID = session.acceptedDeviceUID
            let openedDeviceUID = session.openedDeviceUID
            if waitedOut {
                logWarning("catalog.wait.timeout", [
                    "seconds": .double(Self.catalogWaitSeconds),
                    "requested_device": .string(requestedDeviceUID ?? "system"),
                    "opened_device": .string(
                        session.deviceMismatch?.opened ?? openedDeviceUID ?? "unknown"
                    ),
                ])
            }
            // The engine that runs after the start's reconciliation names the
            // backend; a direct start that the route moved to the ordinary
            // engine must not report the direct engine's callback times.
            let timingBackend: CaptureBackend = session.usesDirectEngine ? .direct : .engine
            let timingStandby = standby
            let directTimings = timingBackend == .direct ? directEngine?.startTimings : nil
            let firstCallbackMilliseconds = directTimings?.firstCallbackAt.map {
                Int((($0 - pressReference) * 1000).rounded())
            }
            let engineMilliseconds = Int(((CACurrentMediaTime() - queuedAt) * 1000).rounded())
            let openingSteps = session.openingSteps
            let queueWait = Int(((queuedAt - requestedAt) * 1000).rounded())

            // A stop or an Escape that arrived while the engine was opening owns
            // the take now: its own open is drained, and the cancellation is what
            // the caller is waiting for.
            if request.isAbandoned {
                if didOpen {
                    if request.takeCleanup() {
                        _ = session.stopCapture(deliveringInput: false)
                        request.complete()
                    }
                } else {
                    request.complete()
                }
                deliverCancelled()
                return
            }
            if let failure {
                // The open is over and the engine is released; a quit that
                // waited for this start has nothing left to join.
                if let abandoned = inputs.abandonHandover() {
                    abandoned.queue.async { inputs.closeSession(abandoned) }
                }
                request.complete()
                deliver { [weak self] in
                    guard let self else { return }
                    // Only the newest start may put the recorder back to idle: an
                    // answer that has been replaced must not touch the take that
                    // replaced it.
                    let ownsStart = self.pendingStart === request && !request.isAbandoned
                    if ownsStart {
                        self.pendingStart = nil
                        self.state = .idle
                        self.removeConfigurationObserver(generation: generation)
                        self.pendingRouteCheck = false
                    }
                    completion(StartReport(
                        generation: generation,
                        openedDeviceUID: nil,
                        result: .failure(ownsStart ? failure : .cancelled)
                    ))
                }
                return
            }
            deliver { [weak self] in
                guard let self else { return }
                // The cancel may have landed between the check above and this
                // block, and the next start may already own the recorder. Only
                // this start's own open is drained, and only a start that is
                // still the newest one changes the recorder.
                let owned = self.pendingStart === request
                if owned { self.pendingStart = nil }
                guard owned, !request.isAbandoned else {
                    if owned {
                        self.removeConfigurationObserver(generation: generation)
                        self.pendingRouteCheck = false
                    }
                    // A quit may already have taken the cleanup of this open
                    // and be waiting on it; only the path that takes the
                    // cleanup queues the stop, so the engine is released once.
                    if didOpen {
                        if request.takeCleanup() {
                            session.queue.async {
                                _ = session.stopCapture(deliveringInput: false)
                                request.complete()
                            }
                        }
                    } else {
                        request.complete()
                    }
                    completion(StartReport(
                        generation: generation,
                        openedDeviceUID: nil,
                        result: .failure(.cancelled)
                    ))
                    return
                }
                self.startedAt = Date()
                self.state = .recording
                self.publishedDeviceUID = acceptedDeviceUID
                self.lastStartTiming = StartTiming(
                    queueWaitMilliseconds: queueWait,
                    engineMilliseconds: engineMilliseconds,
                    steps: openingSteps,
                    backend: timingBackend,
                    standby: timingStandby,
                    firstCallbackMilliseconds: firstCallbackMilliseconds
                )
                self.startTicker()
                // A route change that arrived while the take was being
                // reconciled was noted rather than acted on: the take runs the
                // rebuild path now that it is published as recording.
                if self.pendingRouteCheck {
                    self.pendingRouteCheck = false
                    self.checkForFormatChange()
                }
                completion(StartReport(
                    generation: generation,
                    openedDeviceUID: acceptedDeviceUID,
                    result: .success(())
                ))
            }
        }
    }

    /// Stops recording and returns the WAV.
    ///
    /// This is the stop that waits for the audio queue. The normal stop of the
    /// app is ``claimStop()``, which does not: the card must leave recording
    /// before the queue answers, and a route reconciliation queued ahead of the
    /// drain can take as long as the device. Every caller that has to have the
    /// audio before it returns, such as the failed-capture recovery and the
    /// cancel paths, keeps using this one.
    func stop() -> Recording {
        if let endedTake {
            self.endedTake = nil
            return endedTake
        }
        switch state {
        case .idle:
            return Recording(samples: [], duration: 0, peakDBFS: -.infinity)
        case .starting:
            // Nothing was opened, so there is nothing to drain: the take is
            // taken back here and the queued start tears its engine down when it
            // finishes.
            abandonStart()
            return Recording(samples: [], duration: 0, peakDBFS: -.infinity)
        case .stopping:
            // A claimed stop already owns the one drain of this take. A second
            // stop must not stop the engine again, and it has no audio to hand
            // over: the claim's answer is the only result of that drain.
            return Recording(samples: [], duration: 0, peakDBFS: -.infinity)
        case .recording:
            let ended = endCapture()
            return Recording(
                samples: ended.samples,
                duration: ended.duration,
                peakDBFS: AudioLevel.peakDBFS(samples: ended.samples),
                deviceRange: ended.deviceRange,
                deviceUID: ended.deviceUID
            )
        }
    }

    /// Claims the running take for a normal stop.
    ///
    /// Everything a stop decides on the main actor happens on the caller's turn:
    /// the take is marked as stopping, its clock and its route observer are
    /// released, and exactly one drain of the engine is queued on the audio
    /// queue. The queue is not waited for, so a route reconciliation that was
    /// already running (the slow part, because it opens the device again) holds
    /// only the drain, not the card.
    ///
    /// The drain itself is unchanged: the tap is removed, the engine is stopped
    /// and reset, the converter is flushed, and the samples and the device are
    /// snapshotted in that order. The claim is the answer's identity: only its
    /// own drain is recorded, and a claim that was taken back delivers nothing.
    ///
    /// - Returns: the claim, or `nil` when there is no running take to claim.
    ///   A take a route failure already ended is answered here from the audio it
    ///   kept, without a drain. A second stop of the same take, a stop of a take
    ///   that has not opened, or a stop of a take that has already been drained
    ///   changes nothing and queues no second drain.
    func claimStop(deliveringInput: Bool = true) -> StopClaim? {
        // A take a visible route failure already ended keeps its audio and its
        // identity for the stop that follows, and the answer is known here: no
        // queue is asked and no second drain is queued.
        if let endedTake {
            self.endedTake = nil
            let claim = StopClaim(publishedSamples: endedTake.samples.count)
            claim.resolve(.drained(endedTake))
            return claim
        }
        guard state == .recording, let inputs = self.inputs else { return nil }
        let publishedSamples = inputs.publication.sampleCount
        let plan = inputs.beginStop()
        logHandoverReport(plan.report)
        guard let session = plan.current else { return nil }
        let claim = StopClaim(publishedSamples: publishedSamples)
        activeStop = claim
        beginTeardown(next: .stopping)
        // The take ended when Stop was accepted, not when the queue answered.
        let duration = elapsed
        startedAt = nil
        let deliver = environment.deliver
        // The claim's answer, prepared before the queue is asked so the closure
        // the queue runs does not have to reach back to this recorder on another
        // thread.
        let settled: @MainActor @Sendable (CaptureSession.StoppedCapture, TimeInterval, Double) -> Void = {
            [weak self] stopped, duration, peakDBFS in
            self?.finishStop(
                claim,
                stopped: stopped,
                duration: duration,
                peakDBFS: peakDBFS
            )
        }
        // The join a quit may make: it is the audio queue releasing the engine,
        // not the claim's delivery, so a quit can wait for it without waiting
        // for a main-actor completion. It is signalled by the queue itself,
        // after the one drain, so nothing about the join can move the enqueue
        // below off this turn.
        let cutoff = StopCutoff()
        stopCutoff = cutoff
        nextStopCutoff = closeSessions(plan.next.map { [$0] } ?? [], join: true)
        let beforeDrain = environment.beforeDrain
        session.queue.async {
            // A reconcile that was queued before this block runs first, exactly
            // as the synchronous stop used to wait for it.
            beforeDrain?()
            let stopped = session.stopCapture(deliveringInput: deliveringInput)
            let peakDBFS = AudioLevel.peakDBFS(samples: stopped.samples)
            deliver { settled(stopped, duration, peakDBFS) }
            cutoff.finish()
        }
        return claim
    }

    /// Closes sessions on their own queues; a quit joins the one cutoff when
    /// `join` is set.
    @discardableResult
    private func closeSessions(_ sessions: [CaptureSession], join: Bool) -> StopCutoff? {
        guard !sessions.isEmpty, let inputs = self.inputs else { return nil }
        let cutoff = join ? StopCutoff(sessions.count) : nil
        for session in sessions {
            session.queue.async {
                inputs.closeSession(session)
                cutoff?.finish()
            }
        }
        return cutoff
    }

    /// Puts the recorder back to idle when a claimed stop's drain answers.
    ///
    /// The claim is the identity: a drain that answers after the delivery was
    /// taken back still releases the microphone, and only this claim's own
    /// answer is ever recorded.
    private func finishStop(
        _ claim: StopClaim,
        stopped: CaptureSession.StoppedCapture,
        duration: TimeInterval,
        peakDBFS: Double
    ) {
        guard activeStop === claim else { return }
        activeStop = nil
        stopCutoff = nil
        state = .idle
        claim.resolve(.drained(Recording(
            samples: stopped.samples,
            duration: duration,
            peakDBFS: peakDBFS,
            deviceRange: stopped.deviceRange,
            deviceUID: stopped.deviceUID
        )))
    }

    /// The audio-queue work a quit may wait for, handed over once.
    ///
    /// A normal stop leaves one drain behind, and an abandoned start leaves the
    /// cleanup of the engine it opened. Both are the engine being released,
    /// which is the only stop work a quit waits for; the claim's own delivery is
    /// not waited for, because the quit has already taken it back.
    func takePendingStopCutoff() -> Task<Void, Never>? {
        let stop = stopCutoff
        let next = nextStopCutoff
        let start = startCutoff
        stopCutoff = nil
        nextStopCutoff = nil
        startCutoff = nil
        guard stop != nil || next != nil || start != nil else { return nil }
        return Task {
            if let stop { await stop.wait() }
            if let next { await next.wait() }
            if let start { await start.wait() }
        }
    }

    /// Takes back the delivery of a normal stop that is still draining.
    ///
    /// The one drain the claim queued is left alone: it is what stops the
    /// engine, and a quit may neither wait for the audio queue on the main
    /// actor nor ask for a second drain.
    func invalidateStopDelivery() {
        activeStop?.abandon()
    }

    /// Releases the take a quit found, without waiting for the audio queue.
    ///
    /// A quit has to close the microphone on the turn it is accepted. A take
    /// that has not opened yet is taken back the way a cancel takes it back; an
    /// open that has already started is closed on the audio queue, and the quit
    /// can join that cleanup through ``takePendingStopCutoff()``. A take that
    /// is recording is claimed exactly as ``claimStop()`` claims it, so one
    /// drain is queued behind whatever the audio queue was doing and the
    /// claim's delivery is taken back at once; a take that is already draining
    /// only loses its delivery. Nothing here reaches for the queue: a route
    /// reconciliation that is still running is held only by the work that was
    /// already behind it, never by the thread asking for the quit.
    ///
    /// - Returns: the claim the quit took back, when the take was recording.
    @discardableResult
    func shutDown() -> StopClaim? {
        switch state {
        case .idle:
            return nil
        case .starting:
            // `abandonStart` installs the cutoff before it takes the start
            // back, so the cleanup the held open still owes has something to
            // signal.
            abandonStart()
            return nil
        case .recording:
            // The claim is what carries the one drain and the identity of the
            // answer; taking its delivery back is what keeps a quit from
            // publishing, while the queue still releases the microphone.
            let claim = claimStop(deliveringInput: false)
            claim?.abandon()
            return claim
        case .stopping:
            // A second quit, or the cancel of the teardown that follows it, adds
            // nothing: the one drain is already on the queue and its answer is
            // already taken back.
            activeStop?.abandon()
            return activeStop
        }
    }

    /// Throws the recording away and stops the engine.
    func cancel() {
        if endedTake != nil {
            endedTake = nil
            return
        }
        switch state {
        case .idle:
            return
        case .starting:
            abandonStart()
        case .stopping:
            // The drain belongs to a normal stop that is already on the audio
            // queue. Taking it back means dropping its delivery, not stopping
            // the engine a second time or waiting for the queue on this thread.
            activeStop?.abandon()
        case .recording:
            let claim = claimStop(deliveringInput: false)
            claim?.abandon()
        }
    }

    /// Takes back a start that has not opened the engine yet.
    ///
    /// Everything the start put in place goes with it: its route observer and the
    /// change it may have noted. A later answer for this start cannot take them
    /// from the start that replaced it, because both are matched by generation.
    ///
    /// Whatever the open is still doing, this start owes the engine a cleanup.
    /// The cutoff is registered before the request is abandoned, so a quit that
    /// follows a stop or a cancel has something to join: the open may return
    /// long after both, and the quit must not let the process end with the
    /// engine still running.
    private func abandonStart() {
        let inputs = self.inputs
        let request = pendingStart
        let plan: TakeInputs.StopPlan =
            inputs?.beginStop() ?? (current: nil, next: nil, report: nil)
        logHandoverReport(plan.report)
        var closing: [CaptureSession] = []
        if let current = plan.current, current !== request?.session { closing.append(current) }
        if let next = plan.next { closing.append(next) }
        nextStopCutoff = closeSessions(closing, join: true)
        if let request {
            startCutoff = request.installCutoff()
            request.abandon()
            removeConfigurationObserver(generation: request.generation)
            pendingRouteCheck = false
            // The open may already have returned on the audio queue. Close that
            // engine here rather than waiting for the held answer, and let the
            // cleanup signal the cutoff a quit joined.
            if request.takeCleanup() {
                let session = request.session
                session.queue.async {
                    _ = session.stopCapture(deliveringInput: false)
                    request.complete()
                }
            }
        }
        pendingStart = nil
        state = .idle
    }

    /// How many samples the current recording holds.
    ///
    /// The live loop reads this to decide whether a whole chunk can be
    /// committed, without copying the audio it does not need. The count comes
    /// from the take's store, so it does not fall back to zero when the
    /// converter is rebuilt.
    var sampleCount: Int {
        state == .idle ? 0 : inputs?.publication.sampleCount ?? 0
    }

    /// The take's samples, for work that runs off the main actor. The source
    /// is the take's publication, which follows it across a move and a borrow
    /// and keeps the whole take after the stop.
    var takeSampleSource: (any AppleLiveSampleSource)? { inputs?.publication }

    /// How many reconciliation passes the audio queue has run.
    ///
    /// It is the observable a test uses to prove a foreign notification never
    /// reached the queue. The counter belongs to the session, where the pass
    /// runs.
    var reconcilePassCount: Int { current?.reconcilePassCount ?? 0 }

    #if DEBUG
    /// Blocks until the open inputs' queues have run their queued work; the
    /// queues never wait on the main actor, so it cannot deadlock.
    func drainAudioQueueForTesting() {
        inputs?.drainForTesting()
    }

    var hasOverdueLossForTesting: Bool { inputs?.hasOverdueLoss ?? false }
    var hasUnarmedLossForTesting: Bool { inputs?.hasUnarmedLoss ?? false }
    #endif

    /// How many takes ended through the synchronous `audioQueue.sync` path.
    ///
    /// A recovery deadline stops the take on the audio queue itself, so its
    /// end must not add a pass here. It is readable so a test can assert that.
    private(set) var synchronousCapturePasses = 0

    /// A copy of the samples in `range` from the current recording.
    func samples(in range: Range<Int>) -> [Int16] {
        inputs?.publication.samples(in: range) ?? []
    }

    /// A WAV of one range of the current recording.
    ///
    /// - Parameter range: the samples to send, as offsets from the start of the
    ///   recording.
    /// - Returns: `nil` when the range holds nothing that has arrived yet.
    func wav(range: Range<Int>) -> Data? {
        let slice = inputs?.publication.samples(in: range) ?? []
        guard !slice.isEmpty else { return nil }
        return WAVWriter.encode(samples: slice)
    }

    /// Answers a route change of the take's own input.
    ///
    /// One that comes back with another sample rate gets a new converter, and
    /// the recording continues over the samples already collected, so every
    /// offset the live loop used still names the same audio. The engine is read
    /// on the input's queue.
    func checkForFormatChange() {
        guard state == .recording else { return }
        guard let session = current, let inputs = self.inputs else { return }
        session.queue.async { inputs.answer(session) }
    }

    /// Applies what the handover table asks for; the table decides everything
    /// about the take's inputs.
    ///
    /// - Parameter take: the start the inputs belong to. An event of a take
    ///   that has been claimed or replaced cannot touch the one that runs now.
    private func handle(_ event: TakeInputs.Event, of inputs: TakeInputs, take: Int) {
        if case .report(let report) = event { return handoverReported(report) }
        guard state == .recording, take == startGeneration else { return }
        switch event {
        case .report:
            break
        case .open(let opening):
            openChosen(inputs, opening: opening, take: take)
        case .answered(let answer, let decided):
            let decision = decided ?? inputs.apply(answer)
            if case .ignore = decision { return }
            switch answer.outcome {
            case .unchanged, .restarted, .reinstalled, .formatChanged, .ended:
                follow(answer.deviceUID)
            case .rejected, .chosenInputChanged:
                break
            }
            logOwnOutcome(answer.outcome)
            switch decision {
            case .openDefaultChosen: openChosen(inputs, opening: nil, take: take)
            case .settle(let retry?): openChosen(inputs, opening: retry, take: take)
            case .ignore, .settle, .lost: break
            }
        case .borrowed(let deviceUID):
            follow(deviceUID)
        case .ended(let stopped, let peakDBFS, let report, let message):
            fail(message, stopped: stopped, peakDBFS: peakDBFS, report: report)
        }
    }

    /// The identity follows the engine, so the app's calibration does too.
    private func follow(_ deviceUID: String?) {
        guard deviceUID != publishedDeviceUID else { return }
        publishedDeviceUID = deviceUID
        onDeviceChange?(deviceUID)
    }

    private func logOwnOutcome(_ outcome: CaptureSession.RouteOutcome) {
        switch outcome {
        case .restarted(let rate):
            Log.shared.info("recorder.engine.restarting", ["rate": .double(rate)])
        case .reinstalled(let rate):
            Log.shared.info("recorder.tap.reinstalled", ["rate": .double(rate)])
        case .formatChanged(let from, let to):
            Log.shared.info("recorder.format.changed", [
                "from": .double(from),
                "to": .double(to),
            ])
        default:
            break
        }
    }

    /// Opens a chosen input beside the take's own input. Without an opening,
    /// the system default is read on the chosen input's queue, never on main.
    private func openChosen(
        _ inputs: TakeInputs,
        opening: TakeInputs.ChosenOpening?,
        take: Int
    ) {
        guard state == .recording, take == startGeneration else { return }
        let standby = opening == nil ? environment.directCapture : nil
        if opening == nil, standby == nil { return }
        let pressedAt = takePressedAt
        let preliminary = opening ?? TakeInputs.ChosenOpening(
            context: HandoverContext(
                pressedAt: pressedAt,
                deviceName: MicrophoneCatalog.transportName(kAudioDeviceTransportTypeUnknown)
            ),
            deviceUID: nil
        )
        let next = Self.makeSession(environment: environment)
        guard inputs.attachNext(next, opening: preliminary) else { return }
        next.queue.async {
            var resolved = preliminary
            if opening == nil {
                guard let standby else { return }
                let uid = standby.defaultInputUID()
                let name = standby.defaultInputTransportName()
                resolved = TakeInputs.ChosenOpening(
                    context: HandoverContext(pressedAt: pressedAt, deviceName: name),
                    deviceUID: uid
                )
                inputs.updateOpening(next, opening: resolved)
            }
            inputs.openNext(
                next,
                isAbandoned: { false },
                deviceUID: resolved.deviceUID,
                matches: { format, deviceUID in
                    if let uid = resolved.deviceUID { return deviceUID == uid }
                    return Recorder.formatMatchesDevice(format, deviceUID: deviceUID)
                }
            )
        }
    }

    /// Ends the take because no input is left to record it.
    ///
    /// The lost input's queue already stopped it, so nothing here reaches for
    /// an engine. The audio waits in `endedTake` for the stop or the cancel
    /// that follows; the failure is reported once.
    ///
    /// - Parameter message: what the person is told.
    private func fail(
        _ message: String,
        stopped: CaptureSession.StoppedCapture,
        peakDBFS: Double,
        report: HandoverReport?
    ) {
        beginTeardown(next: .idle)
        logHandoverReport(report)
        let duration = elapsed
        startedAt = nil
        endedTake = Recording(
            samples: stopped.samples,
            duration: duration,
            peakDBFS: peakDBFS,
            deviceRange: stopped.deviceRange,
            deviceUID: stopped.deviceUID
        )
        onFailure?(message)
    }

    /// Stops the engine, the clock and the observer of a take.
    ///
    /// - Returns: every sample the take collected and how long it ran. The
    ///   store is given up here, so a take is drained exactly once.
    private func endCapture() -> (
        samples: [Int16],
        duration: TimeInterval,
        deviceRange: Range<Int>,
        deviceUID: String?
    ) {
        beginTeardown(next: .idle)
        let plan: TakeInputs.StopPlan =
            inputs?.beginStop() ?? (current: nil, next: nil, report: nil)
        logHandoverReport(plan.report)
        closeSessions(plan.next.map { [$0] } ?? [], join: false)
        synchronousCapturePasses += 1
        // The audio queue is serial and a start that had not finished was
        // abandoned, so the engine is not in the middle of anything: this block
        // runs after the last call that touched it.
        let stopped: CaptureSession.StoppedCapture
        if let session = plan.current {
            stopped = session.queue.sync { session.stopCapture() }
        } else {
            stopped = CaptureSession.StoppedCapture(samples: [], deviceRange: 0..<0, deviceUID: nil)
        }
        let duration = elapsed
        startedAt = nil
        return (stopped.samples, duration, stopped.deviceRange, stopped.deviceUID)
    }

    /// Releases the main-actor machinery of the take that is ending.
    ///
    /// The clock and the route observer go first, then the change a route may
    /// have noted, so a queued answer of this take has nothing left to act on.
    /// The engine is not touched: only the audio queue may, and what it is told
    /// to do depends on where the take is going.
    ///
    /// - Parameter next: the state the recorder is left in.
    private func beginTeardown(next: State) {
        state = next
        ticker?.cancel()
        ticker = nil
        removeConfigurationObserver()
        clearStandbyEventHandler(generation: startGeneration)
        pendingRouteCheck = false
        publishedDeviceUID = nil
    }

    /// Whether the configured microphone is still one the system lists.
    ///
    /// The answer comes from the catalog's cache, not from a discovery session:
    /// the device list is enumerated once, off the main thread, and the press
    /// only takes a lock. The format is checked where it always was, through the
    /// channel count the engine reports.
    nonisolated static func formatMatchesDevice(
        _ format: AVAudioFormat,
        deviceUID: String
    ) -> Bool {
        format.channelCount > 0 && MicrophoneCatalog.isConnected(deviceUID)
    }

    /// Watches the route for the start that is opening.
    ///
    /// - Parameter generation: the start this observer belongs to. A notification
    ///   that reaches an observer of an older start is ignored, because that take
    ///   no longer owns the microphone.
    private func observeConfigurationChanges(generation: Int) {
        removeConfigurationObserver()
        // A new take starts with no change noted: a flag left by the take before
        // it is not this take's to consume.
        pendingRouteCheck = false
        observedGeneration = generation
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            // A notification posted with no object must stay accepted: casting a
            // nil `Any?` to `AnyObject` yields a boxed optional, not nil, and
            // that would be read as a foreign engine.
            let identity: ObjectIdentifier? = note.object.map { ObjectIdentifier($0 as AnyObject) }
            MainThreadTick.run { [weak self] in
                guard let self else { return }
                guard let identity else {
                    self.noteConfigurationChange(for: generation)
                    return
                }
                guard let target = self.inputs?.notifyingSession(matching: identity) else { return }
                switch target.role {
                case .own:
                    self.noteConfigurationChange(for: generation)
                case .chosen:
                    self.checkHandoverNext(target.session)
                case .gone:
                    break
                }
            }
        }
    }

    /// How many route observers the recorder holds, 0 or 1.
    ///
    /// It is readable so a test can prove that a cancelled start leaves none
    /// behind.
    var routeObserverCount: Int { configurationObserver == nil ? 0 : 1 }

    /// Removes the observer of the route of the take.
    private func removeConfigurationObserver() {
        if let observer = configurationObserver {
            NotificationCenter.default.removeObserver(observer)
            configurationObserver = nil
        }
        observedGeneration = nil
    }

    /// Removes the observer only when it belongs to `generation`.
    ///
    /// A completion of an older start arrives after the next one has installed
    /// its own observer; the generation is what keeps it from taking that one
    /// away.
    private func removeConfigurationObserver(generation: Int) {
        clearStandbyEventHandler(generation: generation)
        guard observedGeneration == generation else { return }
        removeConfigurationObserver()
    }

    /// Notes a route change for the start that is opening, or acts on it once the
    /// take is recording.
    ///
    /// A change that arrives while the take is being reconciled is left to the
    /// take itself; one that arrives after that moment but before the take is
    /// published is run as soon as it is.
    private func noteConfigurationChange(for generation: Int) {
        guard generation == startGeneration else { return }
        if state == .recording {
            checkForFormatChange()
        } else if state == .starting {
            pendingRouteCheck = true
        }
    }
    private func checkHandoverNext(_ next: CaptureSession) {
        guard let inputs = self.inputs else { return }
        next.queue.async {
            // A move made this input the take's own: the answer is its own.
            if inputs.reconcileNext(next) { inputs.answer(next) }
        }
    }

    private func handoverReported(_ report: HandoverReport) {
        logHandoverReport(report)
        guard report.outcome == .moved, state == .recording else { return }
        publishedDeviceUID = report.deviceUID
        onDeviceChange?(report.deviceUID)
    }

    /// Tells the table which system route events happen, on the standby queue.
    private func installStandbyEventHandler(inputs: TakeInputs, generation: Int) {
        guard let standby = environment.directCapture else { return }
        standbyHandlerGeneration = generation
        standby.setSystemEventHandler { [weak inputs] event in inputs?.systemEvent(event) }
    }

    private func clearStandbyEventHandler(generation: Int) {
        guard standbyHandlerGeneration == generation else { return }
        standbyHandlerGeneration = nil
        environment.directCapture?.setSystemEventHandler(nil)
    }

    private func logHandoverReport(_ report: HandoverReport?) {
        guard let report else { return }
        Log.shared.info("handover", [
            "outcome": .string(report.outcome.rawValue),
            "device": .string(report.context.deviceName),
            "next_sound_ms": .int(report.nextSoundMilliseconds),
            "moved_ms": .int(report.movedMilliseconds),
            "current_quiet_ms": .int(report.currentQuietMilliseconds),
            "next_quiet_ms": .int(report.nextQuietMilliseconds),
        ])
    }

    private func startTicker() {
        guard onTick != nil else { return }
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + 1.0 / 30.0, repeating: 1.0 / 30.0)
        // The source is scheduled on the main queue, so every tick is already
        // on the main thread: it runs in place instead of allocating a task
        // thirty times a second for the length of the recording.
        source.setEventHandler { [weak self] in
            MainThreadTick.run {
                guard let self, self.isRecording else { return }
                self.onTick?(self.level, self.elapsed)
            }
        }
        source.resume()
        ticker = source
    }
}

import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import QuartzCore
import DotCore

/// The chosen Bluetooth input resolved from its own device stream format,
/// without an `AVAudioEngine` AUHAL in between.
struct DirectChosenTarget: Sendable {
    let deviceID: AudioDeviceID
    let uid: String
    let stream: AudioStreamID
    /// The format the HAL says the device's input stream runs at.
    let native: AudioStreamBasicDescription
    /// The Float32 layout the direct ring and the tap publisher use.
    let format: AVAudioFormat

    /// Builds the Float32 representation of a device's own native-endian
    /// linear PCM stream format. Integer samples are converted before the ring.
    static func floatFormat(from native: AudioStreamBasicDescription) -> AVAudioFormat? {
        guard native.mFormatID == kAudioFormatLinearPCM,
              native.mSampleRate > 0,
              native.mChannelsPerFrame > 0,
              native.mFramesPerPacket == 0 || native.mFramesPerPacket == 1,
              native.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              native.mFormatFlags & kAudioFormatFlagIsFloat != 0
                  || native.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        else { return nil }
        let isFloat = native.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bits = Int(native.mBitsPerChannel)
        guard isFloat ? bits == 32 : [16, 24, 32].contains(bits)
        else { return nil }
        let bytesPerSample = bits / 8
        let planar = native.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let expectedBytesPerFrame = planar
            ? bytesPerSample
            : bytesPerSample * Int(native.mChannelsPerFrame)
        if native.mBytesPerFrame != 0,
           Int(native.mBytesPerFrame) != expectedBytesPerFrame {
            return nil
        }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: native.mSampleRate,
            channels: AVAudioChannelCount(native.mChannelsPerFrame),
            interleaved: false
        )
    }

    /// Resolves an explicitly chosen Bluetooth (or Bluetooth LE) input with one
    /// input stream of native-endian linear PCM. Every other device is recorded
    /// through `AVAudioEngine`.
    static func resolve(hardware: AudioHardware, uid: String) -> DirectChosenTarget? {
        do {
            guard let deviceID = try hardware.deviceID(forUID: uid),
                  try hardware.isAlive(deviceID),
                  let resolvedUID = try hardware.deviceUID(deviceID),
                  resolvedUID == uid
            else { return nil }
            let transport = try hardware.transportType(deviceID)
            guard transport == kAudioDeviceTransportTypeBluetooth
                    || transport == kAudioDeviceTransportTypeBluetoothLE
            else { return nil }
            let streams = try hardware.inputStreams(deviceID)
            guard streams.count == 1, let stream = streams.first else { return nil }
            let native = try hardware.deviceStreamFormat(deviceID)
            guard let format = floatFormat(from: native) else { return nil }
            return DirectChosenTarget(
                deviceID: deviceID, uid: resolvedUID, stream: stream,
                native: native, format: format
            )
        } catch {
            return nil
        }
    }
}

/// The direct input path for an explicitly chosen Bluetooth microphone.
///
/// A headset may change its rate when its microphone opens, and an
/// `AVAudioEngine` input node keeps the rate it read before. This engine opens
/// one IOProc on the device and always reads the format from the device.
///
/// Everything that belongs to one IOProc is one ``Opening``, and ``stateLock``
/// guards which opening is current, what it is doing and whether the take has
/// ended. A listener event only seals its own opening's sink and marks it stale;
/// the next opening reads the format again. No lock is held across a HAL call.
///
/// `CaptureSession` makes every call on its serial queue, except
/// ``cancelStart()``, which comes from any thread.
final class DirectChosenEngine: CaptureEngine, @unchecked Sendable {
    /// A started IOProc with no callback at all is restarted after this long.
    static let noCallbackSeconds: TimeInterval = 3.0
    /// A start that keeps restarting gives up here.
    static let startLimitSeconds: TimeInterval = 6.0
    private static let stopWaitSeconds: TimeInterval = 0.05
    private static let consumerStopWaitSeconds: TimeInterval = 0.5

    /// One IOProc with the ring it fills and the consumer that empties it.
    private final class Opening: @unchecked Sendable {
        let native: AudioStreamBasicDescription
        let format: AVAudioFormat
        let ring: DirectSampleRing
        let sink: DirectFormatSink
        let proc: AudioIOProcHandle
        let startedAt = CACurrentMediaTime()
        let consumerDone = DispatchSemaphore(value: 0)

        private let lock = NSLock()
        private var stop: (requested: Bool, delivers: Bool) = (false, false)

        init(
            native: AudioStreamBasicDescription, format: AVAudioFormat,
            ring: DirectSampleRing, sink: DirectFormatSink, proc: AudioIOProcHandle
        ) {
            self.native = native
            self.format = format
            self.ring = ring
            self.sink = sink
            self.proc = proc
        }

        var stopRequest: (requested: Bool, delivers: Bool) { lock.withLock { stop } }

        func requestStop(delivering: Bool) { lock.withLock { stop = (true, delivering) } }

        var waitedMs: Int { Int(((CACurrentMediaTime() - startedAt) * 1000).rounded()) }
    }

    private enum Phase { case idle, starting, running, stale, ended }

    /// What became of an opening that waited for its first callback.
    private enum Answer { case running, stale, cancelled, silent }

    private let hardware: AudioHardware
    private let target: DirectChosenTarget
    private let identity = NSObject()
    private let consumerQueue = DispatchQueue(
        label: "com.anandlo.dot.chosen-direct-consumer", qos: .userInitiated
    )
    private let stopQueue = DispatchQueue(
        label: "com.anandlo.dot.chosen-direct-stop", qos: .userInitiated
    )
    private let listenerQueue = DispatchQueue(
        label: "com.anandlo.dot.chosen-direct-listener", qos: .userInitiated
    )
    private let notifyQueue = DispatchQueue(
        label: "com.anandlo.dot.chosen-direct-notify", qos: .userInitiated
    )
    /// Signalled by the first callback, by an event and by a cancel.
    private let wake = DispatchSemaphore(value: 0)

    private let stateLock = NSLock()
    // Protected by stateLock.
    private var phase: Phase = .idle
    private var current: Opening?
    private var isCancelled = false
    private var listeners: [AudioListenerRegistration] = []

    private let tapLock = NSLock()
    // Protected by tapLock.
    private var tap: (format: AVAudioFormat, block: (AVAudioPCMBuffer, AVAudioTime) -> Void)?
    private var mismatch: (since: TimeInterval, blocks: Int, blockRate: Double, tapRate: Double)?

    #if DEBUG
    /// A test puts an event between the first callback and the running state.
    var beforeRunningForTesting: (@Sendable () -> Void)?
    #endif

    init(hardware: AudioHardware, target: DirectChosenTarget) {
        self.hardware = hardware
        self.target = target
    }

    /// The live direct input for an explicitly chosen Bluetooth microphone.
    static func live(uid: String?) -> DirectChosenEngine? {
        guard let uid else { return nil }
        let hardware = LiveAudioHardware()
        guard let target = DirectChosenTarget.resolve(hardware: hardware, uid: uid)
        else { return nil }
        return DirectChosenEngine(hardware: hardware, target: target)
    }

    // MARK: - CaptureEngine

    var configurationIdentity: AnyObject? { identity }

    var isRunning: Bool { stateLock.withLock { phase == .running } }

    func currentDeviceUID() -> String? { target.uid }

    func selectInputDevice(uid: String) throws {
        guard uid == target.uid else { throw RecorderError.noInputDevice }
    }

    /// Reads the device's own stream format every time, never a format cached
    /// from before the headset's microphone opened.
    func inputFormat(forBus bus: AVAudioNodeBus) throws -> AVAudioFormat {
        guard let fresh = freshFormat() else { throw RecorderError.noInputDevice }
        return fresh.format
    }

    func installTap(
        onBus bus: AVAudioNodeBus,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        block: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws {
        let device = try inputFormat(forBus: bus)
        if let format, !Self.matches(format, device) {
            throw AudioEngineException(
                name: "DotStaleFormat",
                reason: "The tap asked for \(Int(format.sampleRate)) Hz "
                    + "and the microphone runs at \(Int(device.sampleRate)) Hz."
            )
        }
        tapLock.withLock { tap = (device, block) }
    }

    func removeTap(onBus bus: AVAudioNodeBus) {
        tapLock.withLock { tap = nil }
    }

    func prepare() {}

    /// Ends a start that still waits, and every later one. A start whose
    /// opening already holds sound completes, so that Stop can collect it.
    func cancelStart() {
        stateLock.withLock { isCancelled = true }
        wake.signal()
    }

    /// Opens the device and waits for its first callback.
    ///
    /// An opening whose format changed meanwhile is replaced by one at the new
    /// format; one that stays silent for ``noCallbackSeconds`` is started again.
    func start() throws {
        try requireUse()
        release(delivering: false)
        do {
            try open()
        } catch {
            release(delivering: false)
            throw error
        }
    }

    func stop() { release(delivering: false) }

    func finishInput() { release(delivering: true) }

    func reset() {
        stateLock.withLock { phase = .ended }
        release(delivering: false)
    }

    func abandon() { reset() }

    // MARK: - Opening

    private func open() throws {
        let deadline = CACurrentMediaTime() + Self.startLimitSeconds
        var fresh = try requireFormat()
        guard let tapped = tapLock.withLock({ tap?.format }), Self.matches(tapped, fresh.format) else {
            throw AudioEngineException(
                name: "DotStaleFormat",
                reason: "The chosen microphone changed to \(Int(fresh.format.sampleRate)) Hz."
            )
        }
        while true {
            try requireUse()
            let opening = try replaceOpening(native: fresh.native, format: fresh.format)
            switch waitForSound(of: opening) {
            case .running:
                // The recorder still converts from the rate the tap was
                // installed at, so it has to install a new one.
                if !Self.matches(tapped, opening.format) { notifyConfigurationChange() }
                return
            case .cancelled:
                throw cancelled
            case .stale:
                break
            case .silent:
                logRestart(of: opening, reason: "no_callback")
                release(delivering: false)
            }
            guard CACurrentMediaTime() < deadline else {
                throw AudioEngineException(
                    name: "DotChosenNoSamples",
                    reason: "The chosen microphone delivered no sound in \(opening.waitedMs) ms."
                )
            }
            fresh = try requireFormat()
        }
    }

    private let cancelled = AudioEngineException(name: "DotChosenCancelled", reason: "The take ended.")

    private func requireUse() throws {
        guard stateLock.withLock({ phase != .ended && !isCancelled }) else { throw cancelled }
    }

    /// Starts an IOProc at `format` and only then closes the one before it, so
    /// a headset does not fall back to its music rate in between.
    ///
    /// When it throws, the opening before it is still current and the caller
    /// releases it.
    private func replaceOpening(
        native: AudioStreamBasicDescription, format: AVAudioFormat
    ) throws -> Opening {
        let minimum = try? hardware.bufferFrameSizeRange(target.deviceID).mMinimum
        let ring = DirectSampleRing(
            format: format, slotFrames: max(1, Int((minimum ?? 512).rounded(.up)))
        )
        let sink = DirectFormatSink(native: native, ring: ring)
        let proc: AudioIOProcHandle
        do {
            proc = try hardware.createIOProc(device: target.deviceID, sink: sink)
        } catch let error {
            throw AudioEngineException(
                name: "DotChosenIOProc",
                reason: "AudioDeviceCreateIOProcIDWithBlock failed: \(error.status)"
            )
        }
        do {
            try hardware.startIOProc(proc)
        } catch let error {
            Self.destroy(proc, ring: ring, hardware: hardware)
            throw AudioEngineException(
                name: "DotChosenIOProc", reason: "AudioDeviceStart failed: \(error.status)"
            )
        }
        let opening = Opening(native: native, format: format, ring: ring, sink: sink, proc: proc)
        consumerQueue.async { [weak self] in self?.consume(opening) }
        let previous = stateLock.withLock { () -> Opening? in
            defer {
                current = opening
                phase = .starting
            }
            return current
        }
        if let previous { close(previous, delivering: false) }
        installListeners(for: opening)
        return opening
    }

    private func waitForSound(of opening: Opening) -> Answer {
        while true {
            let (phase, isCancelled) = stateLock.withLock {
                (current === opening ? self.phase : .ended, self.isCancelled)
            }
            if phase == .ended { return .cancelled }
            if phase == .stale { return .stale }
            if opening.sink.hasDelivered {
                // A change from before the listeners were there shows here.
                guard isCurrentFormat(of: opening) else {
                    _ = makeStale(opening)
                    continue
                }
                #if DEBUG
                beforeRunningForTesting?()
                #endif
                let runs = stateLock.withLock { () -> Bool in
                    guard current === opening, self.phase == .starting else { return false }
                    self.phase = .running
                    return true
                }
                if runs { return .running }
                continue
            }
            if isCancelled { return .cancelled }
            let remaining = opening.startedAt + Self.noCallbackSeconds - CACurrentMediaTime()
            guard remaining > 0 else { return .silent }
            _ = wake.wait(timeout: .now() + remaining)
        }
    }

    /// Takes the current opening out of use and closes it.
    private func release(delivering: Bool) {
        removeListeners()
        let opening = stateLock.withLock { () -> Opening? in
            defer {
                current = nil
                if phase != .ended { phase = .idle }
            }
            return current
        }
        if let opening { close(opening, delivering: delivering) }
        logMismatch()
    }

    private func close(_ opening: Opening, delivering: Bool) {
        let (hardware, uid) = (self.hardware, target.uid)
        let stopped = stopIO(of: opening)
        opening.requestStop(delivering: delivering)
        if opening.consumerDone.wait(timeout: .now() + Self.consumerStopWaitSeconds) == .timedOut {
            // The next consumer would wait behind this one.
            Log.shared.error("capture.chosen.consumer_stop_timeout")
            stateLock.withLock { phase = .ended }
        }
        if stopped {
            Self.dispose(of: opening, uid: uid, hardware: hardware)
        } else {
            stopQueue.async { Self.dispose(of: opening, uid: uid, hardware: hardware) }
        }
    }

    /// Destroys a stopped IOProc. The dropped blocks are read only here,
    /// because the IO thread counts them without a lock.
    private static func dispose(of opening: Opening, uid: String, hardware: AudioHardware) {
        destroy(opening.proc, ring: opening.ring, hardware: hardware)
        let blocks = opening.ring.droppedBlocks + opening.sink.droppedBlocks
        guard blocks > 0 else { return }
        Log.shared.error("capture.chosen.ring.dropped", [
            "blocks": .int(blocks),
            "frames": .int(opening.ring.droppedFrames + opening.sink.droppedFrames),
            "device": .string(uid),
        ])
    }

    /// Stops the IOProc on a queue of its own, because the HAL may hold the call.
    private func stopIO(of opening: Opening) -> Bool {
        let completion = StopCompletion()
        let (hardware, proc) = (self.hardware, opening.proc)
        stopQueue.async {
            do {
                try hardware.stopIOProc(proc)
                completion.finish(true)
            } catch {
                Log.shared.error("capture.chosen.stop_failed", [
                    "status": .int(Int((error as? AudioHALError)?.status ?? 0)),
                ])
                completion.finish(false)
            }
        }
        guard let succeeded = completion.wait(Self.stopWaitSeconds) else {
            Log.shared.error("capture.chosen.stop_timeout")
            return false
        }
        return succeeded
    }

    private final class StopCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var succeeded = false

        func finish(_ succeeded: Bool) {
            lock.withLock { self.succeeded = succeeded }
            semaphore.signal()
        }

        /// The outcome, or `nil` when it did not come in time.
        func wait(_ seconds: TimeInterval) -> Bool? {
            guard semaphore.wait(timeout: .now() + seconds) == .success else { return nil }
            return lock.withLock { succeeded }
        }
    }

    /// Keeps the ring alive for the process if the HAL refuses to destroy the
    /// IOProc, so a late callback cannot touch freed storage.
    private static func destroy(
        _ proc: AudioIOProcHandle, ring: DirectSampleRing, hardware: AudioHardware
    ) {
        do {
            try hardware.destroyIOProc(proc)
        } catch let error {
            Log.shared.error("capture.chosen.destroy_failed", ["status": .int(Int(error.status))])
            AbandonedAudioStorage.retain(ring)
        }
    }

    // MARK: - Consumer

    private func consume(_ opening: Opening) {
        let ring = opening.ring
        var builder = DirectBlockBuilder(
            format: opening.format,
            channels: ring.channelCount,
            framesPerBlock: max(1, Int((ring.sampleRate * 0.1).rounded())),
            zeroFrames: 0
        )
        let emit: (PCMBlock) -> Void = { [weak self] in self?.deliver($0, from: opening) }
        func takeBlock(delivering: Bool) {
            guard delivering else { return ring.discardNextBlock() }
            ring.processNextBlock { builder.append($0, frames: $1, emit: emit) }
        }
        var isFirst = true
        while true {
            let hasBlock = ring.waitForBlock(timeout: .now() + 0.01)
            if hasBlock, isFirst {
                isFirst = false
                wake.signal()
            }
            let stop = opening.stopRequest
            if hasBlock { takeBlock(delivering: !stop.requested || stop.delivers) }
            guard stop.requested else { continue }
            while ring.takeAvailableBlock() { takeBlock(delivering: stop.delivers) }
            if stop.delivers, let block = builder.takePartial() { emit(block) }
            break
        }
        opening.consumerDone.signal()
    }

    /// Hands a block to the tap, unless the tap still expects another format:
    /// the recorder installs a new one, and until then the sound is dropped
    /// rather than converted at the wrong rate.
    private func deliver(_ block: PCMBlock, from opening: Opening) {
        let tapBlock = tapLock.withLock { () -> ((AVAudioPCMBuffer, AVAudioTime) -> Void)? in
            guard let tap else { return nil }
            if Self.matches(tap.format, opening.format) { return tap.block }
            var seen = mismatch ?? (
                CACurrentMediaTime(), 0, opening.format.sampleRate, tap.format.sampleRate
            )
            seen.blocks += 1
            mismatch = seen
            return nil
        }
        guard let tapBlock else { return }
        logMismatch()
        block.buffer.frameLength = AVAudioFrameCount(block.frames)
        tapBlock(block.buffer, AVAudioTime(sampleTime: 0, atRate: opening.format.sampleRate))
    }

    /// Writes one line for a run of blocks the tap could not take.
    private func logMismatch() {
        let ended = tapLock.withLock { () -> (since: TimeInterval, blocks: Int, blockRate: Double, tapRate: Double)? in
            defer { mismatch = nil }
            return mismatch
        }
        guard let ended else { return }
        Log.shared.error("capture.chosen.stamp_drop", [
            "blocks": .int(ended.blocks),
            "ms": .int(Int(((CACurrentMediaTime() - ended.since) * 1000).rounded())),
            "block_hz": .double(ended.blockRate),
            "tap_hz": .double(ended.tapRate),
        ])
    }

    // MARK: - Device events

    private func installListeners(for opening: Opening) {
        removeListeners()
        var added: [AudioListenerRegistration] = []
        for property: AudioHardwareProperty in [
            .deviceInputStreamFormat(target.deviceID),
            .deviceNominalSampleRate(target.deviceID),
            .deviceAlive(target.deviceID),
        ] {
            do {
                added.append(try hardware.addListener(property: property, queue: listenerQueue) {
                    [weak self, weak opening] in
                    guard let self, let opening else { return }
                    self.handle(property, for: opening)
                })
            } catch let error {
                Log.shared.error("capture.chosen.listener_failed", ["status": .int(Int(error.status))])
            }
        }
        stateLock.withLock { listeners = added }
    }

    private func removeListeners() {
        let removed = stateLock.withLock { () -> [AudioListenerRegistration] in
            defer { listeners = [] }
            return listeners
        }
        for listener in removed { hardware.removeListener(listener) }
    }

    /// The device reports one change through several properties, so a format
    /// event that finds it as the opening left it needs nothing. The IOProc of
    /// a device that was gone may be dead even when the device is back.
    private func handle(_ property: AudioHardwareProperty, for opening: Opening) {
        if property != .deviceAlive(target.deviceID), isCurrentFormat(of: opening) { return }
        if makeStale(opening) == .running { notifyConfigurationChange() }
    }

    /// Seals an opening that is still in use and wakes a start that waits on it.
    ///
    /// - Returns: what the opening was doing, or `nil` when it is not in use.
    private func makeStale(_ opening: Opening) -> Phase? {
        let was = stateLock.withLock { () -> Phase? in
            guard current === opening, phase == .starting || phase == .running else { return nil }
            defer { phase = .stale }
            opening.sink.seal()
            return phase
        }
        guard let was else { return nil }
        logRestart(of: opening, reason: "format_changed")
        wake.signal()
        return was
    }

    /// Asks the recorder to read the format again and to install a new tap.
    ///
    /// The recorder observes this on the main queue, so posting it waits for the
    /// main thread, which may itself wait in Stop for the queue that calls here.
    private func notifyConfigurationChange() {
        notifyQueue.async { [self] in
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: identity)
        }
    }

    #if DEBUG
    /// Returns once every change reported so far has been posted.
    func drainNotificationsForTesting() { notifyQueue.sync {} }
    #endif

    // MARK: - Formats

    private func requireFormat() throws -> (native: AudioStreamBasicDescription, format: AVAudioFormat) {
        guard let fresh = freshFormat() else {
            throw AudioEngineException(name: "DotChosenDeviceGone", reason: "The chosen microphone is gone.")
        }
        return fresh
    }

    private func freshFormat() -> (native: AudioStreamBasicDescription, format: AVAudioFormat)? {
        guard (try? hardware.isAlive(target.deviceID)) == true,
              let native = try? hardware.deviceStreamFormat(target.deviceID),
              let format = DirectChosenTarget.floatFormat(from: native)
        else { return nil }
        return (native, format)
    }

    /// Whether the device still delivers what this opening's sink reads.
    private func isCurrentFormat(of opening: Opening) -> Bool {
        guard let native = freshFormat()?.native else { return false }
        return native.mSampleRate == opening.native.mSampleRate
            && native.mChannelsPerFrame == opening.native.mChannelsPerFrame
            && native.mFormatFlags == opening.native.mFormatFlags
            && native.mBitsPerChannel == opening.native.mBitsPerChannel
    }

    private static func matches(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate && lhs.channelCount == rhs.channelCount
    }

    private func logRestart(of opening: Opening, reason: String) {
        Log.shared.info("capture.chosen.restart", [
            "waited_ms": .int(opening.waitedMs),
            "reason": .string(reason),
            "device": .string(target.uid),
        ])
    }
}

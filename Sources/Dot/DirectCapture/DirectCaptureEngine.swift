import AVFoundation
import CoreAudio
import Foundation
import QuartzCore
import DotCore

/// Borrows one standby IOProc and its ring for one take.
///
/// `@unchecked Sendable`: the engine is touched on the recorder's audio control
/// queue, the standby's route queue and the consumer queue; the flags that
/// cross those queues are under locks and the ring is the only real-time shared state.
final class DirectCaptureEngine: CaptureEngine, @unchecked Sendable {
    private let hardware: AudioHardware
    private let handback: StandbyMicrophone
    private let requestedUID: String?
    private let isDefaultRoute: Bool
    private let identity = NSObject()
    private let consumerQueue: DispatchQueue
    private let stopQueue: DispatchQueue
    /// The longest the audio queue waits for AudioDeviceStop.
    private static let stopWaitSeconds: TimeInterval = 0.05
    /// The longest the audio queue waits for the consumer to finish its
    /// remaining frames; the audio queue is what the main actor waits on at a
    /// stop, so this bound caps that wait too.
    private static let consumerStopWaitSeconds: TimeInterval = 0.5

    private let stateLock = NSLock()
    private let routeLock = NSLock()
    private let tapLock = NSLock()
    private let probeLock = NSLock()

    // Protected by stateLock.
    private var running = false
    private var terminal = false
    private var resetDone = false
    private var firstCallbackValue: TimeInterval?
    private var takeGenerationValue: Int?

    // Protected by routeLock.
    private var invalidated = false

    // Touched only on the recorder's audio control queue.
    private let target: DirectDeviceTarget
    private var procHandle: AudioIOProcHandle?
    private var ring: DirectSampleRing?
    private var ioStarted = false
    /// The current IOProc must never be handed back or started again.
    private var unusable = false
    /// The consumer did not answer its stop in time and may still read its ring.
    private var consumerStopTimedOut = false
    private var lastStopStatus: Int32 = 0
    /// Whether this take has already had its first start; only that start zeroes its first 30 ms.
    private var hasStarted = false

    // Protected by tapLock.
    private var tapBlock: ((AVAudioPCMBuffer, AVAudioTime) -> Void)?
    private var tapFormat: AVAudioFormat?

    // Protected by probeLock, shared with the consumer.
    private var consumerRunning = false
    private var stopRequested = false
    private var deliverOnStop = false
    private var firstCallbackAt: TimeInterval?
    private var cancelRequested = false
    private var outcome = DispatchSemaphore(value: 0)
    private var done = DispatchSemaphore(value: 0)

    init(
        hardware: AudioHardware,
        handback: StandbyMicrophone,
        target: DirectDeviceTarget,
        isDefaultRoute: Bool,
        proc: AudioIOProcHandle,
        ring: DirectSampleRing
    ) {
        self.hardware = hardware
        self.handback = handback
        self.requestedUID = isDefaultRoute ? nil : target.uid
        self.isDefaultRoute = isDefaultRoute
        self.consumerQueue = DispatchQueue(
            label: "com.anandlo.dot.direct-capture-consumer",
            qos: .userInitiated
        )
        self.stopQueue = DispatchQueue(
            label: "com.anandlo.dot.direct-capture-stop",
            qos: .userInitiated
        )
        self.target = target
        self.procHandle = proc
        self.ring = ring
        ring.resetDropsForTake()
    }

    // MARK: - CaptureEngine

    var configurationIdentity: AnyObject? { identity }

    func setTakeGeneration(_ generation: Int) {
        stateLock.withLock { takeGenerationValue = generation }
    }

    /// Wakes ``start``'s wait at once with a cancellation failure.
    func cancelStart() {
        let signal = probeLock.withLock { () -> DispatchSemaphore in
            cancelRequested = true
            return outcome
        }
        signal.signal()
    }

    func markRouteChanged() {
        setInvalidated(true)
    }

    /// Called by the standby on its route queue for the route this engine borrowed.
    func routeDidChange() {
        guard !isTerminal() else { return }
        setInvalidated(true)
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: identity
        )
    }

    var isRunning: Bool {
        !routeLock.withLock { invalidated } && stateLock.withLock { running }
    }

    /// Bound to the device its IOProc was created on.
    func selectInputDevice(uid: String) throws {
        guard uid == target.uid else { throw RecorderError.noInputDevice }
    }

    /// Whether the device this engine runs on is still one the direct path can
    /// open, whatever device the system's route currently names.
    func ownDeviceUsable() -> Bool {
        guard case .eligible(let resolved) = DirectDeviceEligibility.resolve(
            hardware: hardware, targetUID: target.uid
        ) else { return false }
        return resolved.matches(target)
    }

    func inputFormat(forBus bus: AVAudioNodeBus) -> AVAudioFormat {
        target.format
    }

    func routeForReconcile() -> DirectRouteState {
        guard isInvalidated() else { return .usable }
        switch DirectDeviceEligibility.resolve(hardware: hardware, targetUID: requestedUID) {
        case .eligible(let resolved) where resolved.matches(target):
            return .usable
        case .noInput:
            return .noInput
        case .eligible, .ineligible, .unsupportedFormat:
            return .ineligible
        case .hardwareError(let error):
            Log.shared.error("capture.route.read_failed", ["status": .int(Int(error.status))])
            return .ineligible
        }
    }

    func installTap(
        onBus bus: AVAudioNodeBus,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        block: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) {
        tapLock.withLock {
            tapBlock = block
            tapFormat = format ?? target.format
        }
    }

    func removeTap(onBus bus: AVAudioNodeBus) {
        tapLock.withLock { tapBlock = nil }
    }

    func prepare() {}

    /// Returns at the first callback; ``DirectCaptureFailure`` lets the recorder
    /// retry once with `LiveCaptureEngine` in the same start.
    func start() throws {
        if isTerminal() {
            throw DirectCaptureFailure(reason: "engine_ended", status: 0)
        }
        if isCancelRequested() {
            throw DirectCaptureFailure(reason: "cancelled", status: 0)
        }
        if consumerStopTimedOut {
            throw DirectCaptureFailure(reason: "consumer_stuck", status: 0)
        }
        // Listeners belong to the standby; the flag is cleared before the
        // device resolve, so any later event stays set.
        setInvalidated(false)
        let resolved: DirectDeviceTarget
        switch DirectDeviceEligibility.resolve(hardware: hardware, targetUID: requestedUID) {
        case .eligible(let found) where found.matches(target):
            resolved = found
        case .unsupportedFormat:
            throw DirectCaptureFailure(reason: "unsupported_format", status: 0)
        case .eligible, .noInput, .ineligible:
            throw DirectCaptureFailure(reason: "no_device", status: 0)
        case .hardwareError(let error):
            throw DirectCaptureFailure(reason: "hal_error", status: error.status)
        }
        let installedFormat = currentTapFormat() ?? resolved.format
        guard Self.formatsMatch(installedFormat, resolved.format) else {
            throw DirectCaptureFailure(reason: "format_changed", status: 0)
        }

        let io = try ensureIOProc()
        if isCancelRequested() {
            throw DirectCaptureFailure(reason: "cancelled", status: 0)
        }
        let stopped = stopIO()
        let consumerStopped = requestConsumerStop(deliver: false)
        if !stopped {
            throw DirectCaptureFailure(reason: "hal_error", status: lastStopStatus)
        }
        if !consumerStopped {
            throw DirectCaptureFailure(reason: "consumer_stuck", status: 0)
        }
        io.ring.resetStartTimes()
        io.ring.discardAvailableBlocks()

        stateLock.lock()
        firstCallbackValue = nil
        stateLock.unlock()
        probeLock.lock()
        firstCallbackAt = nil
        stopRequested = false
        deliverOnStop = false
        outcome = DispatchSemaphore(value: 0)
        done = DispatchSemaphore(value: 0)
        consumerRunning = true
        let startOutcome = outcome
        let startDone = done
        probeLock.unlock()

        let zeroFrames = hasStarted ? 0 : Int((installedFormat.sampleRate * 0.03).rounded())
        hasStarted = true
        setRunning(false)
        consumerQueue.async { [weak self] in
            self?.consume(
                ring: io.ring,
                format: installedFormat,
                zeroFrames: zeroFrames,
                outcome: startOutcome,
                finished: startDone
            )
        }
        do {
            try hardware.startIOProc(io.proc)
            ioStarted = true
        } catch let error {
            unusable = true
            requestConsumerStop(deliver: false)
            throw DirectCaptureFailure(reason: "hal_error", status: error.status)
        }
        // The 500 ms without a callback counts from the return of the start
        // call: a device that takes its time to start is not a failure.
        let startedAt = CACurrentMediaTime()

        while true {
            if isCancelRequested() {
                stopIO()
                requestConsumerStop(deliver: false)
                throw DirectCaptureFailure(reason: "cancelled", status: 0)
            }
            let now = CACurrentMediaTime()
            probeLock.lock()
            let first = firstCallbackAt
            probeLock.unlock()
            if let first {
                finishStart(first: first)
                return
            }
            if now >= startedAt + 0.5 {
                unusable = true
                stopIO()
                requestConsumerStop(deliver: false)
                throw DirectCaptureFailure(reason: "no_callback", status: 0)
            }
            let remaining = max(0.001, startedAt + 0.5 - now)
            _ = startOutcome.wait(timeout: .now() + remaining)
        }
    }

    /// Stops IO and discards the ring, keeping the IOProc for a restart on the
    /// same device.
    func stop() {
        stopIO()
        requestConsumerStop(deliver: false)
        setRunning(false)
    }

    /// Delivers every frame in the ring, including the partial block, before
    /// the recorder suspends the gate.
    func finishInput() {
        stopIO()
        requestConsumerStop(deliver: true)
        setRunning(false)
    }

    func reset() { finish(allowReuse: true) }

    func abandon() { finish(allowReuse: false) }

    /// The borrow ends in every branch, including one where a failed stop
    /// already destroyed the IOProc.
    private func finish(allowReuse: Bool) {
        let alreadyDone = stateLock.withLock { () -> Bool in
            let done = resetDone
            resetDone = true
            terminal = true
            running = false
            return done
        }
        guard !alreadyDone else { return }
        let stopped = stopIO()
        let consumerStopped = requestConsumerStop(deliver: false)
        let handle = procHandle
        let returnedRing = ring
        let returnedTarget = target
        procHandle = nil
        ring = nil
        let droppedBlocks = returnedRing?.droppedBlocks ?? 0
        let droppedFrames = returnedRing?.droppedFrames ?? 0
        if droppedBlocks > 0 {
            logDroppedBlocks(blocks: droppedBlocks, frames: droppedFrames, device: returnedTarget.uid)
        }
        if let handle, let returnedRing {
            let reusable = allowReuse
                && stopped
                && consumerStopped
                && !unusable
                && !consumerStopTimedOut
            handback.giveBack(
                handle: handle,
                ring: returnedRing,
                target: returnedTarget,
                reusable: reusable
            )
        } else {
            handback.endBorrow()
        }
    }

    private func logDroppedBlocks(blocks: Int, frames: Int, device: String) {
        let take = stateLock.withLock { takeGenerationValue }
        var fields: [String: LogValue] = [
            "blocks": .int(blocks),
            "frames": .int(frames),
            "device": .string(device),
        ]
        if let take { fields["take"] = .int(take) }
        Log.shared.error("capture.ring.dropped", fields)
    }

    func currentDeviceUID() -> String? {
        target.uid
    }

    var startTimings: DirectStartTimings? {
        stateLock.withLock {
            firstCallbackValue.map(DirectStartTimings.init(firstCallbackAt:))
        }
    }

    // MARK: - Device and IOProc

    private func isTerminal() -> Bool { stateLock.withLock { terminal } }

    private func setRunning(_ value: Bool) {
        stateLock.withLock { running = value }
    }

    private func setInvalidated(_ value: Bool) {
        routeLock.withLock { invalidated = value }
    }

    private func isInvalidated() -> Bool { routeLock.withLock { invalidated } }

    private func isCancelRequested() -> Bool { probeLock.withLock { cancelRequested } }

    private func currentTapFormat() -> AVAudioFormat? {
        tapLock.withLock { tapFormat }
    }

    private func currentTapBlock() -> ((AVAudioPCMBuffer, AVAudioTime) -> Void)? {
        tapLock.withLock { tapBlock }
    }

    private static func formatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate
            && lhs.channelCount == rhs.channelCount
            && lhs.isInterleaved == rhs.isInterleaved
    }

    /// The engine keeps the IOProc and ring it borrowed; a failed stop has
    /// already destroyed its handle, so the next start fails instead.
    private func ensureIOProc() throws -> (proc: AudioIOProcHandle, ring: DirectSampleRing) {
        guard let proc = procHandle, let ring else {
            throw DirectCaptureFailure(reason: "no_handle", status: 0)
        }
        return (proc, ring)
    }

    /// Bounded so the recorder's audio queue cannot be held. A stop that fails
    /// or times out marks the IOProc unusable, forgets the handle at once and
    /// destroys it behind the stop on the serial stop queue.
    @discardableResult
    private func stopIO() -> Bool {
        guard let proc = procHandle else {
            ioStarted = false
            return false
        }
        guard ioStarted else { return !unusable }
        ioStarted = false
        let completion = StopCompletion()
        let hardware = self.hardware
        let stopQueue = self.stopQueue
        stopQueue.async {
            Self.runStop(hardware: hardware, proc: proc, completion: completion)
        }
        if completion.wait(timeout: Self.stopWaitSeconds) == .timedOut {
            Log.shared.error("capture.ioproc.stop_timeout")
            lastStopStatus = 0
        } else if let status = completion.status {
            lastStopStatus = status
        } else {
            lastStopStatus = 0
            return true
        }
        unusable = true
        procHandle = nil
        let ring = self.ring
        stopQueue.async {
            Self.destroyProc(hardware: hardware, handle: proc, ring: ring)
        }
        return false
    }

    private static func runStop(
        hardware: AudioHardware,
        proc: AudioIOProcHandle,
        completion: StopCompletion
    ) {
        do {
            try hardware.stopIOProc(proc)
            completion.finish(status: nil)
        } catch let error {
            Log.shared.error("capture.ioproc.stop_failed", ["status": .int(Int(error.status))])
            completion.finish(status: error.status)
        }
    }

    private final class StopCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var result: OSStatus?

        func finish(status: OSStatus?) {
            lock.withLock { result = status }
            semaphore.signal()
        }

        func wait(timeout: TimeInterval) -> DispatchTimeoutResult {
            semaphore.wait(timeout: .now() + timeout)
        }

        var status: OSStatus? {
            lock.withLock { result }
        }
    }

    private static func destroyProc(
        hardware: AudioHardware,
        handle: AudioIOProcHandle,
        ring: DirectSampleRing?
    ) {
        do {
            try hardware.destroyIOProc(handle)
        } catch let error {
            Log.shared.error("capture.ioproc.destroy_failed", ["status": .int(Int(error.status))])
            if let ring { AbandonedAudioStorage.retain(ring) }
        }
    }

    // MARK: - Consumer

    @discardableResult
    private func requestConsumerStop(deliver: Bool) -> Bool {
        let (running, done) = probeLock.withLock { () -> (Bool, DispatchSemaphore) in
            if consumerRunning {
                stopRequested = true
                deliverOnStop = deliver
            }
            return (consumerRunning, self.done)
        }
        guard running else { return !consumerStopTimedOut }
        let outcome = done.wait(timeout: .now() + Self.consumerStopWaitSeconds)
        if outcome == .timedOut {
            Log.shared.error("capture.consumer.stop_timeout")
            consumerStopTimedOut = true
        }
        probeLock.withLock { consumerRunning = false }
        return outcome == .success
    }

    private func consume(
        ring: DirectSampleRing,
        format: AVAudioFormat,
        zeroFrames: Int,
        outcome: DispatchSemaphore,
        finished: DispatchSemaphore
    ) {
        let channels = max(1, Int(format.channelCount))
        let framesPerBlock = max(1, Int((format.sampleRate * 0.1).rounded()))
        var builder = BlockBuilder(
            format: format,
            channels: channels,
            framesPerBlock: framesPerBlock,
            zeroFrames: zeroFrames
        )
        let emit: (PCMBlock) -> Void = { [weak self] block in
            self?.deliverBlock(block.buffer, frames: block.frames, format: format)
        }
        while true {
            let hasBlock = ring.waitForBlock(timeout: .now() + 0.01)
            if hasBlock {
                updateStartProbe(ring: ring, outcome: outcome)
            }
            probeLock.lock()
            let stopping = stopRequested
            let deliver = deliverOnStop
            probeLock.unlock()
            if stopping {
                if hasBlock {
                    handleNextBlock(ring: ring, deliver: deliver, builder: &builder, emit: emit)
                }
                while ring.takeAvailableBlock() {
                    handleNextBlock(ring: ring, deliver: deliver, builder: &builder, emit: emit)
                }
                if deliver, let block = builder.takePartial() {
                    emit(block)
                }
                break
            }
            if hasBlock {
                handleNextBlock(ring: ring, deliver: true, builder: &builder, emit: emit)
            }
        }
        probeLock.lock()
        consumerRunning = false
        probeLock.unlock()
        finished.signal()
    }

    private func handleNextBlock(
        ring: DirectSampleRing,
        deliver: Bool,
        builder: inout BlockBuilder,
        emit: (PCMBlock) -> Void
    ) {
        guard deliver else {
            ring.discardNextBlock()
            return
        }
        ring.processNextBlock { pointer, frames in
            builder.append(pointer, frames: frames, emit: emit)
        }
    }

    private func updateStartProbe(ring: DirectSampleRing, outcome: DispatchSemaphore) {
        let ringFirst = ring.firstCallbackAt
        guard ringFirst > 0 else { return }
        probeLock.lock()
        let changed = firstCallbackAt == nil
        if changed { firstCallbackAt = ringFirst }
        probeLock.unlock()
        if changed {
            stateLock.withLock {
                if firstCallbackValue == nil { firstCallbackValue = ringFirst }
            }
            outcome.signal()
        }
    }

    private func deliverBlock(_ buffer: AVAudioPCMBuffer, frames: Int, format: AVAudioFormat) {
        buffer.frameLength = AVAudioFrameCount(frames)
        guard let block = currentTapBlock() else { return }
        block(buffer, AVAudioTime(sampleTime: 0, atRate: format.sampleRate))
    }

    private func finishStart(first: TimeInterval) {
        stateLock.withLock {
            if firstCallbackValue == nil { firstCallbackValue = first }
            running = true
        }
    }

    private struct PCMBlock {
        let buffer: AVAudioPCMBuffer
        let frames: Int
    }

    /// Assembles 100 ms blocks in the tap's layout from the ring's frame-major slots.
    private struct BlockBuilder {
        let format: AVAudioFormat
        let channels: Int
        let framesPerBlock: Int
        private var buffer: AVAudioPCMBuffer?
        private var frames = 0
        private var zeroFramesRemaining: Int

        init(format: AVAudioFormat, channels: Int, framesPerBlock: Int, zeroFrames: Int) {
            self.format = format
            self.channels = channels
            self.framesPerBlock = framesPerBlock
            self.zeroFramesRemaining = zeroFrames
        }

        mutating func append(
            _ source: UnsafePointer<Float>,
            frames count: Int,
            emit: (PCMBlock) -> Void
        ) {
            var offset = 0
            while offset < count {
                if buffer == nil {
                    buffer = AVAudioPCMBuffer(
                        pcmFormat: format,
                        frameCapacity: AVAudioFrameCount(framesPerBlock)
                    )
                    frames = 0
                }
                guard let buffer, let data = buffer.floatChannelData else { return }
                let run = min(framesPerBlock - frames, count - offset)
                copy(
                    source.advanced(by: offset * channels),
                    frames: run,
                    into: data,
                    at: frames
                )
                frames += run
                offset += run
                if frames == framesPerBlock {
                    let finished = buffer
                    self.buffer = nil
                    frames = 0
                    emit(PCMBlock(buffer: finished, frames: framesPerBlock))
                }
            }
        }

        private mutating func copy(
            _ source: UnsafePointer<Float>,
            frames count: Int,
            into data: UnsafePointer<UnsafeMutablePointer<Float>>,
            at start: Int
        ) {
            let zeros = min(zeroFramesRemaining, count)
            zeroFramesRemaining -= zeros
            let copied = count - zeros
            if format.isInterleaved {
                let destination = data[0].advanced(by: start * channels)
                for frame in 0..<zeros {
                    for channel in 0..<channels {
                        destination[frame * channels + channel] = 0
                    }
                }
                if copied > 0 {
                    destination.advanced(by: zeros * channels).update(
                        from: source.advanced(by: zeros * channels),
                        count: copied * channels
                    )
                }
            } else {
                for channel in 0..<channels {
                    let destination = data[channel].advanced(by: start)
                    for frame in 0..<zeros { destination[frame] = 0 }
                    for frame in 0..<copied {
                        destination[zeros + frame] = source[(zeros + frame) * channels + channel]
                    }
                }
            }
        }

        mutating func takePartial() -> PCMBlock? {
            guard frames > 0, let buffer else { return nil }
            let count = frames
            self.buffer = nil
            frames = 0
            return PCMBlock(buffer: buffer, frames: count)
        }
    }
}

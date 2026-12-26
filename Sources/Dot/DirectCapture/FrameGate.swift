import AVFoundation
import DotCore
import Foundation

/// The hand-over from a candidate input to the take's accepted samples.
///
/// An explicit route cannot let frames into the take before its readback has
/// answered: the audio unit can start yielding audio before the device identity
/// is known. The gate holds a candidate converter until verification succeeds,
/// then flushes its samples into the accepted store in one lock. A rejected
/// candidate is fenced by advancing its store generation, so a callback already
/// in flight cannot land late frames in the recovered take.
final class FrameGate: @unchecked Sendable {
    private let lock = NSLock()
    private var target: AudioTapProcessor?
    /// Called inside the lock after a target was found for a buffer.
    ///
    /// Nil in the app. A test holds a callback here to prove the hand-over
    /// cannot close the processor whose buffer is already being admitted.
    let afterAdmission: (@Sendable () -> Void)?
    /// Called inside the lock after the admitted buffer was handled.
    ///
    /// Nil in the app. A test reads the publication at the end of the callback
    /// boundary, where a transiently published frame would still be visible.
    let afterHandle: (@Sendable () -> Void)?
    /// Called before the hand-over takes the gate lock.
    ///
    /// Nil in the app. A test pauses promotion itself and reads the take before
    /// the candidate's frames are appended.
    let beforePromotion: (@Sendable () -> Void)?

    /// Called inside the lock with the frames the staged converter held, in
    /// the order the take reads them.
    let onStaged: (@Sendable ([Int16]) -> Void)?

    init(
        target: AudioTapProcessor?,
        afterAdmission: (@Sendable () -> Void)? = nil,
        afterHandle: (@Sendable () -> Void)? = nil,
        beforePromotion: (@Sendable () -> Void)? = nil,
        onStaged: (@Sendable ([Int16]) -> Void)? = nil
    ) {
        self.target = target
        self.afterAdmission = afterAdmission
        self.afterHandle = afterHandle
        self.beforePromotion = beforePromotion
        self.onStaged = onStaged
    }

    func handle(_ buffer: AVAudioPCMBuffer) {
        // The lock is held for the whole callback. Promotion clears the target
        // and flushes the candidate under this lock, so it cannot close a
        // processor whose buffer has already been admitted: a callback either
        // finishes before the hand-over or finds no target afterwards.
        lock.lock()
        defer { lock.unlock() }
        guard let target else { return }
        afterAdmission?()
        target.handle(buffer)
        afterHandle?()
    }

    /// Fences callbacks while the engine is being stopped or re-opened.
    func suspend() {
        lock.lock()
        target = nil
        lock.unlock()
    }

    func accept(
        _ accepted: AudioTapProcessor,
        from pending: AudioTapProcessor?,
        pendingStore: AudioSampleStore?,
        into store: AudioSampleStore
    ) {
        beforePromotion?()
        lock.lock()
        target = nil
        pending?.finish()
        if let pendingStore {
            // The tail is now in the candidate store. Advancing its generation
            // drops any callback that was already in flight when the swap began.
            _ = pendingStore.beginGeneration()
            let staged = pendingStore.all()
            store.append(contentsOf: staged)
            onStaged?(staged)
        }
        target = accepted
        lock.unlock()
    }

    /// Runs `body` under the gate lock, so no callback appends while the
    /// store is replaced.
    func exclusively(_ body: () -> Void) {
        lock.lock()
        body()
        lock.unlock()
    }

    func discard(pending: AudioTapProcessor?, pendingStore: AudioSampleStore?) {
        lock.lock()
        target = nil
        _ = pendingStore?.beginGeneration()
        lock.unlock()
    }
}

/// What a microphone configuration change means for a running take.
///
/// The decision is pure: the engine is the only part that needs a device, and
/// its state is read before this is asked. A configuration notification also
/// arrives when the route changed but the format did not; the engine may have
/// stopped in that case, and the same converter can simply be started again.
enum CaptureRouteChange {
    /// What the take has to do about the change.
    enum Decision: Equatable {
        /// The engine is running and nothing the take uses has changed.
        case ignore
        /// The format is the same and the tap is installed; the engine stopped.
        case restartEngine
        /// The tap has to be installed again, with a converter for the format.
        case rebuild
        /// There is no usable input: the take cannot continue.
        case endTake
    }

    /// Decides between leaving the take alone, restarting the engine,
    /// rebuilding the converter and ending the take.
    ///
    /// A missing tap is rebuilt even when the format matches: starting the
    /// engine with no tap would report a running take that captures nothing.
    static func decision(
        hasInput: Bool,
        formatMatches: Bool,
        tapInstalled: Bool,
        engineIsRunning: Bool
    ) -> Decision {
        guard hasInput else { return .endTake }
        guard tapInstalled, formatMatches else { return .rebuild }
        return engineIsRunning ? .ignore : .restartEngine
    }
}

/// The identity the notifications of the current engine carry.
final class EngineIdentity: @unchecked Sendable {
    private let lock = NSLock()
    private var identifier: ObjectIdentifier?

    func set(_ object: AnyObject?) {
        lock.lock()
        identifier = object.map(ObjectIdentifier.init)
        lock.unlock()
    }

    var hasIdentity: Bool {
        lock.lock()
        defer { lock.unlock() }
        return identifier != nil
    }

    func accepts(_ candidate: ObjectIdentifier?) -> Bool {
        guard let candidate else { return true }
        lock.lock()
        defer { lock.unlock() }
        return identifier == nil || identifier == candidate
    }
}

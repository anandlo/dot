import AVFoundation
import DotCore
import Foundation

/// The inputs of the take that is open now, and the handover between them.
/// Made with the take, so its locks and a hanging chosen input belong to that
/// take alone. `moveGuard` serializes the chosen input's device work with the
/// move; no main-actor call takes it, so a stop never waits for a device.
final class TakeInputs: @unchecked Sendable {
    typealias Schedule = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
    typealias WarningLog = @Sendable (String, [String: LogValue]) -> Void
    typealias Match = (AVAudioFormat, String) -> Bool
    typealias StopPlan = (current: CaptureSession?, next: CaptureSession?, report: HandoverReport?)
    enum SessionRole { case own, chosen, gone }
    private enum Handover {
        case none, opening(HandoverContext), ready(HandoverContext), rejected(HandoverContext), moving(HandoverContext), over, ending
    }
    struct ChosenOpening: Sendable {
        let context: HandoverContext
        var deviceUID: String?
    }
    let publication = ActivePublication()
    private let now: @Sendable () -> TimeInterval
    private let recoverySeconds: TimeInterval
    private let lock = NSLock()
    private let moveGuard = NSLock()
    private var currentSession: CaptureSession?
    private var nextSession: CaptureSession?
    private var handover: Handover = .none
    private var currentLost = false
    private var movedSession: CaptureSession?
    private var openingAttempt: ChosenOpening?
    private var failedOpen: ChosenOpening?

    var onReport: (@Sendable (HandoverReport) -> Void)?
    init(now: @escaping @Sendable () -> TimeInterval = { CACurrentMediaTime() }, recoverySeconds: TimeInterval) {
        self.now = now
        self.recoverySeconds = recoverySeconds
    }
    var current: CaptureSession? { lock.withLock { currentSession } }
    var next: CaptureSession? { lock.withLock { nextSession } }
    func install(_ session: CaptureSession) {
        lock.withLock {
            currentSession = session
            nextSession = nil
            handover = .none
            currentLost = false
            movedSession = nil
            openingAttempt = nil
            failedOpen = nil
        }
        session.inputs = self
        publication.publish(session.publication)
    }
    @discardableResult func attachNext(_ session: CaptureSession, context: HandoverContext) -> Bool {
        let attached = lock.withLock { () -> Bool in
            guard currentSession != nil, nextSession == nil else { return false }
            switch handover {
            case .none, .over: break
            default: return false
            }
            nextSession = session
            handover = .opening(context)
            openingAttempt = ChosenOpening(context: context, deviceUID: nil)
            failedOpen = nil
            return true
        }
        if attached { session.inputs = self }
        return attached
    }
    /// What a failed opening of the chosen input needs to try again on the
    /// next default-input or configuration event.
    func failedOpening() -> ChosenOpening? {
        lock.withLock { failedOpen }
    }
    func isActiveNext(_ session: CaptureSession) -> Bool {
        lock.withLock {
            guard nextSession === session else { return false }
            switch handover {
            case .opening, .ready, .rejected: return true
            default: return false
            }
        }
    }
    func markNextReady(_ session: CaptureSession) {
        lock.withLock {
            guard nextSession === session else { return }
            switch handover {
            case .opening(let context), .rejected(let context):
                handover = .ready(context)
                openingAttempt = nil
                failedOpen = nil
            default: break
            }
        }
    }

    /// Which input a notification names, decided for the take under one lock.
    func notifyingSession(
        matching identity: ObjectIdentifier
    ) -> (session: CaptureSession, role: SessionRole)? {
        lock.withLock {
            if let current = currentSession, current.acceptsNotification(identity) {
                return (current, .own)
            }
            if let next = nextSession, next.hasNotificationIdentity,
               next.acceptsNotification(identity) {
                return (next, .chosen)
            }
            return nil
        }
    }

    private func role(of session: CaptureSession) -> SessionRole {
        lock.withLock {
            if currentSession === session { return .own }
            guard nextSession === session else { return .gone }
            switch handover {
            case .opening, .ready, .rejected: return .chosen
            default: return .gone
            }
        }
    }

    /// The input that carried the take has gone; the chosen input may still
    /// take over inside the recovery deadline.
    func beginWaitingForChosen(after session: CaptureSession) -> Bool {
        lock.withLock {
            guard currentSession === session, nextSession != nil else { return false }
            switch handover {
            case .opening, .ready, .rejected: currentLost = true; return true
            default: return false
            }
        }
    }
    func isWaitingForChosen(after session: CaptureSession) -> Bool {
        lock.withLock { currentLost && currentSession === session }
    }
    func isMovedChosen(_ session: CaptureSession) -> Bool {
        lock.withLock { currentSession === session && movedSession === session }
    }

    /// Claims the move when the take is due. With the current input lost, a
    /// chosen input with sound moves the take without waiting for a pause, and
    /// the chosen input's own block may ask for it.
    func claimPartner(
        from session: CaptureSession,
        when due: (QuietRun, QuietRun) -> Bool
    ) -> (from: CaptureSession, to: CaptureSession)? {
        lock.withLock {
            guard let next = nextSession else { return nil }
            if currentSession === session {
                guard case .ready(let context) = handover else { return nil }
                let currentReading = session.quietReading()
                let nextReading = next.quietReading()
                let recent = nextReading.hasRecentBlock(now: now())
                let dueNow = currentLost
                    ? nextReading.hasSound && recent
                    : recent && due(currentReading.run, nextReading.run)
                guard dueNow else { return nil }
                handover = .moving(context)
                return (session, next)
            }
            if next === session, currentLost, let current = currentSession {
                guard case .ready(let context) = handover else { return nil }
                let reading = session.quietReading()
                guard reading.hasSound, reading.hasRecentBlock(now: now()) else { return nil }
                handover = .moving(context)
                return (current, next)
            }
            return nil
        }
    }

    /// A chosen input that became ready while the take's own input was lost
    /// and already has sound takes over at once.
    func offerLostMove(afterReady next: CaptureSession) {
        let current = lock.withLock { () -> CaptureSession? in
            guard currentLost, let current = currentSession, nextSession === next,
                  case .ready(let context) = handover
            else { return nil }
            let reading = next.quietReading()
            guard reading.hasSound, reading.hasRecentBlock(now: now()) else { return nil }
            handover = .moving(context)
            return current
        }
        guard let current else { return }
        current.queue.async { self.performHandover(from: current, to: next) }
    }

    func openNext(
        _ next: CaptureSession, isAbandoned: @escaping @Sendable () -> Bool, deviceUID: String?,
        matches: @escaping Match, logWarning: @escaping WarningLog
    ) {
        moveGuard.lock()
        var becameReady = false
        defer {
            moveGuard.unlock()
            if becameReady { offerLostMove(afterReady: next) }
        }
        lock.withLock {
            if nextSession === next, case .opening = handover {
                openingAttempt?.deviceUID = deviceUID
            }
        }
        guard !isAbandoned(), isActiveNext(next) else { return stop(next, logWarning) }
        do {
            try next.open(deviceUID: deviceUID, matchesDevice: matches)
        } catch {
            stop(next, logWarning)
            if !isAbandoned() { failNext(next) }
            return
        }
        guard !isAbandoned(), isActiveNext(next) else { return stop(next, logWarning) }
        let moved = MicrophoneCatalog.recordingDeviceUID(configured: deviceUID) != deviceUID
        let readiness = next.reconcileForStart(
            deviceChanged: moved, deviceUID: deviceUID, matchesDevice: matches
        )
        guard readiness != .unusable, next.deviceMismatch == nil else {
            stop(next, logWarning)
            failNext(next)
            return
        }
        guard !isAbandoned(), isActiveNext(next) else { return stop(next, logWarning) }
        markNextReady(next)
        becameReady = true
    }

    /// A rejected chosen input stays open for the two seconds the take's own
    /// input gets. Returns true when the notifying session has become the
    /// take's own input and the caller must run its own-input path.
    func reconcileNext(
        _ next: CaptureSession, schedule: Schedule?, logWarning: @escaping WarningLog
    ) -> Bool {
        moveGuard.lock()
        switch role(of: next) {
        case .own:
            moveGuard.unlock()
            return true
        case .gone:
            moveGuard.unlock()
            return false
        case .chosen:
            break
        }
        let outcome = next.reconcile()
        next.logDeviceMismatch(logWarning)
        var becameReady = false
        switch outcome {
        case .rejected:
            armNextRecovery(next, schedule: schedule)
        case .ended:
            stop(next)
            failNext(next)
        case .unchanged, .restarted, .reinstalled, .formatChanged, .chosenInputChanged:
            if next.deviceMismatch != nil {
                stop(next)
                failNext(next)
            } else {
                markNextReady(next)
                becameReady = true
            }
        }
        moveGuard.unlock()
        if becameReady { offerLostMove(afterReady: next) }
        return false
    }
    private func armNextRecovery(_ next: CaptureSession, schedule: Schedule?) {
        let armed = lock.withLock { () -> Bool in
            guard nextSession === next else { return false }
            switch handover {
            case .opening(let c), .ready(let c), .rejected(let c): handover = .rejected(c)
            default: return false
            }
            return true
        }
        guard armed, let episode = next.rejectionEpisode, let startedAt = next.rejectionStartedAt
        else { return }
        let remaining = max(0, startedAt + recoverySeconds - now())
        let work: @Sendable () -> Void = { [weak self, weak next] in
            guard let self, let next else { return }
            next.queue.async { self.expireNext(next, episode: episode) }
        }
        if let schedule {
            schedule(remaining, work)
        } else {
            next.queue.asyncAfter(deadline: .now() + remaining, execute: work)
        }
    }
    private func expireNext(_ next: CaptureSession, episode: Int) {
        moveGuard.lock()
        defer { moveGuard.unlock() }
        let waiting = lock.withLock { () -> Bool in
            guard nextSession === next, case .rejected = handover else { return false }
            return true
        }
        guard waiting, next.inputRejected, next.rejectionEpisode == episode else { return }
        stop(next)
        failNext(next)
    }
    func closeSession(_ session: CaptureSession) {
        moveGuard.lock()
        defer { moveGuard.unlock() }
        stop(session)
    }

    /// Makes a replacement the take's own input at once, for an input that
    /// disappeared while the built-in microphone is alive.
    func replace(_ old: CaptureSession, with replacement: CaptureSession) -> Bool {
        let swapped = lock.withLock { () -> Bool in
            guard currentSession === old, nextSession == nil else { return false }
            switch handover {
            case .ending, .moving: return false
            default: handover = .over
            }
            currentSession = replacement
            currentLost = false
            failedOpen = nil
            openingAttempt = nil
            if movedSession === old { movedSession = nil }
            return true
        }
        guard swapped else { return false }
        replacement.inputs = self
        publication.publish(replacement.publication)
        return true
    }
    private func failNext(_ session: CaptureSession) {
        let (context, currentReading, nextReading) = lock.withLock {
            var context: HandoverContext?
            if nextSession === session {
                switch handover {
                case .opening(let value), .ready(let value), .rejected(let value): context = value
                default: break
                }
                if case .opening = handover, let attempt = openingAttempt {
                    failedOpen = attempt
                } else {
                    failedOpen = nil
                }
                openingAttempt = nil
                nextSession = nil
                handover = .none
            }
            return (context, currentSession?.quietReading() ?? .empty, session.quietReading())
        }
        guard let context else { return }
        onReport?(HandoverReport(
            outcome: .failed, context: context,
            current: currentReading, next: nextReading
        ))
    }
    func abandonHandover() -> CaptureSession? {
        lock.withLock { detachNextLocked(ending: false).next }
    }

    func beginStop() -> StopPlan {
        lock.withLock { detachNextLocked(ending: true) }
    }

    private func detachNextLocked(ending: Bool) -> StopPlan {
        let current = currentSession
        let next = nextSession
        var report: HandoverReport?
        switch handover {
        case .opening(let c), .ready(let c), .rejected(let c), .moving(let c):
            if ending {
                report = HandoverReport(
                    outcome: (next?.quietReading().hasSound ?? false) ? .stopped : .silent,
                    context: c,
                    current: current?.quietReading() ?? .empty,
                    next: next?.quietReading() ?? .empty
                )
            } else {
                handover = .over
            }
        default:
            break
        }
        if ending { handover = .ending }
        nextSession = nil
        currentLost = false
        openingAttempt = nil
        failedOpen = nil
        return (current, next, report)
    }

    /// Runs the move after `from` delivered a quiet block. A chosen input busy
    /// with device work skips this attempt; the next block asks again.
    func performHandover(from: CaptureSession, to next: CaptureSession) {
        guard moveGuard.try() else {
            lock.withLock {
                if currentSession === from, nextSession === next, case .moving(let c) = handover {
                    handover = .ready(c)
                }
            }
            return
        }
        let report = performHandoverLocked(from: from, to: next)
        moveGuard.unlock()
        if let report { onReport?(report) }
    }
    private func performHandoverLocked(from: CaptureSession, to next: CaptureSession) -> HandoverReport? {
        let ready = lock.withLock { () -> Bool in
            guard currentSession === from, nextSession === next else { return false }
            if case .moving = handover { return true }
            return false
        }
        guard ready else { return nil }
        guard next.engineIsRunning else {
            lock.withLock {
                if currentSession === from, nextSession === next, case .moving(let context) = handover {
                    handover = .ready(context)
                }
            }
            return nil
        }
        let collected = from.prepareHandover()
        let report = lock.withLock { () -> HandoverReport? in
            guard currentSession === from, nextSession === next, case .moving(let c) = handover
            else { return nil }
            guard next.adoptHandover(take: collected) else {
                handover = .ready(c)
                return nil
            }
            currentSession = next
            nextSession = nil
            movedSession = next
            currentLost = false
            handover = .over
            let report = HandoverReport(
                outcome: .moved, context: c,
                current: from.quietReading(), next: next.quietReading(),
                movedAt: now(), deviceUID: next.acceptedDeviceUID
            )
            publication.publish(next.publication)
            return report
        }
        guard let report else { return nil }
        next.resetQuiet()
        stop(from)
        return report
    }
    func drainForTesting() {
        let (current, next) = lock.withLock { (currentSession, nextSession) }
        current?.queue.sync {}
        next?.queue.sync {}
    }
    private func stop(_ session: CaptureSession, _ logWarning: WarningLog? = nil) {
        if let logWarning { session.logDeviceMismatch(logWarning) }
        _ = session.stopCapture(deliveringInput: false)
    }
}

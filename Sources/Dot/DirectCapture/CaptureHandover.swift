import AVFoundation
import DotCore
import Foundation

/// What a chosen attempt saw when it started, for the retry rule.
struct ChosenEnvironment: Equatable, Sendable {
    let defaultInputUID: String?
    let listedAndAlive: Bool
}

/// The inputs of the take that is open now, and the handover between them.
/// Its state is decided here under one lock, and every answer and event is
/// decided by these rules and nowhere else.
final class TakeInputs: @unchecked Sendable {
    typealias Schedule = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
    typealias WarningLog = @Sendable (String, [String: LogValue]) -> Void
    typealias Match = (AVAudioFormat, String) -> Bool
    typealias StopPlan = (current: CaptureSession?, next: CaptureSession?, report: HandoverReport?)
    typealias EnvironmentReader = @Sendable (String?) -> ChosenEnvironment
    typealias BuiltInFallback = @Sendable (String?) -> Bool
    enum SessionRole { case own, chosen, gone }
    enum SystemEvent { case defaultInputChanged, deviceListChanged }

    /// What a chosen input needs to open, and what a failed one remembers.
    struct ChosenOpening: Sendable {
        let context: HandoverContext
        var deviceUID: String?
        /// What the attempt saw in the environment when it started.
        var seen: ChosenEnvironment?
    }

    private enum OwnState {
        case live(CaptureSession)
        case lost(CaptureSession, episode: Int, message: String)
    }
    private enum ChosenStage: Equatable {
        case opening, ready, rejected, moving, carryingOut, failed
    }
    private struct Chosen {
        var stage: ChosenStage
        var opening: ChosenOpening
    }
    private enum Phase {
        case running, ending
        case switchingBack(from: CaptureSession)
    }

    /// What the table decided for one answer of the take's own input.
    enum OwnDecision {
        case ignore, settle, recover, openDefaultChosen
        case settleAndRetry(ChosenOpening)
        case retry(ChosenOpening)
        case waitForChosen(episode: Int, message: String, offerMove: CaptureSession?)
        case switchBack(from: CaptureSession, message: String)
        case end(String)
    }
    private struct ChosenFailure {
        let report: HandoverReport
        let switchBack: (from: CaptureSession, message: String)?
    }

    let publication = ActivePublication()
    private let now: @Sendable () -> TimeInterval
    private let recoverySeconds: TimeInterval
    private let readEnvironment: EnvironmentReader
    private let builtInFallback: BuiltInFallback
    private let lock = NSLock()
    private let moveGuard = NSLock()
    private var own: OwnState?
    private var chosen: Chosen?
    private var nextSession: CaptureSession?
    private var phase: Phase = .running
    /// The chosen input this take's own input was when it started directly on
    /// one or moved to it, recalled when the take switches back from it.
    private var ownOpening: ChosenOpening?
    private var episodeCounter = 0

    var onReport: (@Sendable (HandoverReport) -> Void)?
    /// A failed chosen input that a real environment change may open again.
    var onRetry: (@Sendable (ChosenOpening) -> Void)?
    /// A move the fence refused while the take was neither stopping nor cancelled.
    var onMoveFailed: (@Sendable (String) -> Void)?
    /// A switch back the table decided off the main actor, such as a chosen
    /// input that vanished while the own input was already lost.
    var onSwitchBack: (@Sendable (CaptureSession, String) -> Void)?

    init(
        now: @escaping @Sendable () -> TimeInterval = { CACurrentMediaTime() },
        recoverySeconds: TimeInterval,
        environment: @escaping EnvironmentReader = { _ in
            ChosenEnvironment(defaultInputUID: nil, listedAndAlive: false)
        },
        builtInFallback: @escaping BuiltInFallback = { _ in false }
    ) {
        self.now = now
        self.recoverySeconds = recoverySeconds
        self.readEnvironment = environment
        self.builtInFallback = builtInFallback
    }
    var current: CaptureSession? { lock.withLock { ownSessionLocked } }
    private var isRunningPhase: Bool {
        if case .running = phase { return true }
        return false
    }
    private var ownSessionLocked: CaptureSession? {
        switch own {
        case .live(let session), .lost(let session, _, _): return session
        case nil: return nil
        }
    }
    private var chosenOpeningLocked: ChosenOpening? {
        chosen.flatMap { $0.stage == .failed ? nil : $0.opening }
    }

    func install(_ session: CaptureSession) {
        lock.withLock {
            own = .live(session)
            chosen = nil
            nextSession = nil
            phase = .running
            ownOpening = nil
            episodeCounter = 0
        }
        session.inputs = self
        publication.publish(session.publication)
    }

    func setOwnOpening(_ opening: ChosenOpening?) {
        lock.withLock { ownOpening = opening }
    }

    @discardableResult func attachNext(_ session: CaptureSession, opening: ChosenOpening) -> Bool {
        let attached = lock.withLock { () -> Bool in
            guard isRunningPhase, ownSessionLocked != nil, nextSession == nil,
                  chosen == nil || chosen?.stage == .failed
            else { return false }
            nextSession = session
            chosen = Chosen(stage: .opening, opening: opening)
            return true
        }
        if attached { session.inputs = self }
        return attached
    }

    func updateOpening(_ next: CaptureSession, opening: ChosenOpening) {
        lock.withLock {
            guard nextSession === next, chosen?.stage == .opening else { return }
            chosen?.opening = opening
        }
    }

    /// Records what this attempt saw when it started, before it opens.
    func attemptStarted(_ next: CaptureSession, environment: ChosenEnvironment) {
        lock.withLock {
            guard nextSession === next, chosen?.stage == .opening else { return }
            chosen?.opening.seen = environment
        }
    }

    /// The ChosenOpening of a failed chosen input, when it waits for an event.
    func failedOpening() -> ChosenOpening? {
        lock.withLock { chosen?.stage == .failed ? chosen?.opening : nil }
    }

    /// Which input a notification names, decided for the take under one lock.
    func notifyingSession(matching identity: ObjectIdentifier)
        -> (session: CaptureSession, role: SessionRole)? {
        lock.withLock {
            guard isRunningPhase else { return nil }
            if let own = ownSessionLocked, own.acceptsNotification(identity) {
                return (own, .own)
            }
            if let next = nextSession, isChosenSessionLocked(next),
               next.hasNotificationIdentity, next.acceptsNotification(identity) {
                return (next, .chosen)
            }
            return nil
        }
    }

    private func isChosenSessionLocked(_ session: CaptureSession) -> Bool {
        guard nextSession === session, let stage = chosen?.stage else { return false }
        return stage != .failed
    }

    private func roleLocked(of session: CaptureSession) -> SessionRole {
        guard isRunningPhase else { return .gone }
        if ownSessionLocked === session { return .own }
        return isChosenSessionLocked(session) ? .chosen : .gone
    }

    func ownAnswer(
        session: CaptureSession,
        outcome: CaptureSession.RouteOutcome,
        fallbackAvailable: Bool,
        environment: ChosenEnvironment
    ) -> OwnDecision {
        lock.withLock {
            ownAnswerLocked(
                session: session,
                outcome: outcome,
                fallbackAvailable: fallbackAvailable,
                environment: environment
            )
        }
    }

    private func ownAnswerLocked(
        session: CaptureSession,
        outcome: CaptureSession.RouteOutcome,
        fallbackAvailable: Bool,
        environment: ChosenEnvironment
    ) -> OwnDecision {
        guard isRunningPhase, let ownSession = ownSessionLocked, ownSession === session else {
            return .ignore
        }
        switch outcome {
        case .unchanged, .restarted, .reinstalled, .formatChanged:
            if case .lost(let lostSession, _, _) = own {
                own = .live(lostSession)
                if chosen?.stage == .moving { chosen?.stage = .ready }
            }
            if let attempt = retryIfChangedLocked(environment) {
                return .settleAndRetry(attempt)
            }
            return .settle
        case .chosenInputChanged:
            if chosen?.stage == .failed { return .openDefaultChosen }
            if chosen == nil, session.followsSystemDefault { return .openDefaultChosen }
            return .ignore
        case .rejected, .ended:
            let message: String
            if case .ended(let text) = outcome {
                message = text
            } else {
                message = session.unavailableMessage
            }
            // A second notification of an own input already lost does nothing.
            guard case .live = own else { return .ignore }
            if let stage = chosen?.stage, stage != .failed {
                episodeCounter += 1
                own = .lost(session, episode: episodeCounter, message: message)
                var offer: CaptureSession?
                if stage == .ready, let next = nextSession {
                    let reading = next.quietReading()
                    if reading.hasSound, reading.hasRecentBlock(now: now()) { offer = next }
                }
                return .waitForChosen(episode: episodeCounter, message: message, offerMove: offer)
            }
            if fallbackAvailable {
                phase = .switchingBack(from: session)
                own = .live(session)
                if var ownOpen = ownOpening {
                    ownOpen.seen = environment
                    chosen = Chosen(stage: .failed, opening: ownOpen)
                }
                return .switchBack(from: session, message: message)
            }
            guard case .rejected = outcome else {
                phase = .ending
                return .end(message)
            }
            episodeCounter += 1
            own = .lost(session, episode: episodeCounter, message: message)
            return .recover
        }
    }

    /// The failed chosen input is asked again only when the pair it saw when
    /// its attempt started differs from the environment now, and its device is
    /// listed and alive.
    private func retryIfChangedLocked(_ environment: ChosenEnvironment) -> ChosenOpening? {
        guard isRunningPhase, var current = chosen, current.stage == .failed,
              current.opening.seen != environment
        else { return nil }
        current.opening.seen = environment
        chosen = current
        guard environment.listedAndAlive else { return nil }
        return current.opening
    }

    /// Reads the environment now and asks again without holding the lock.
    private func retryAfterChange() {
        guard let failed = failedOpening() else { return }
        let environment = readEnvironment(failed.deviceUID)
        guard let attempt = lock.withLock({ retryIfChangedLocked(environment) }) else { return }
        onRetry?(attempt)
    }

    /// The own input's device UID and whether another built-in microphone can
    /// replace it, read off the main actor on the caller's queue.
    private func ownFallbackFacts() -> (fallback: Bool, environment: ChosenEnvironment) {
        let excluded = lock.withLock { ownSessionLocked?.deviceIdentityUID }
        return (builtInFallback(excluded), readEnvironment(excluded))
    }

    /// The deadline of a lost own episode, while that session is still its own.
    func lostExpired(session: CaptureSession, episode: Int) -> String? {
        lock.withLock {
            guard isRunningPhase, case .lost(let ownSession, let current, let message) = own,
                  ownSession === session, current == episode
            else { return nil }
            phase = .ending
            return message
        }
    }

    func ownsForRecovery(_ session: CaptureSession) -> Bool {
        lock.withLock { isRunningPhase && ownSessionLocked === session }
    }

    /// The failed chosen input a system event may try again, when the pair it
    /// saw at its attempt changed and its device is listed and alive.
    func systemEvent(_ event: SystemEvent, environment: ChosenEnvironment) -> ChosenOpening? {
        lock.withLock {
            guard isRunningPhase, chosen?.stage == .failed else { return nil }
            if event == .defaultInputChanged, let own = ownSessionLocked,
               own.followsSystemDefault {
                return nil
            }
            return retryIfChangedLocked(environment)
        }
    }

    /// Claims the move when the take is due. With the own input lost, a chosen
    /// input with sound moves the take without waiting for a pause.
    func claimPartner(from session: CaptureSession, when due: (QuietRun, QuietRun) -> Bool)
        -> (from: CaptureSession, to: CaptureSession)? {
        lock.withLock {
            guard isRunningPhase, let next = nextSession, chosen?.stage == .ready
            else { return nil }
            let ownSession: CaptureSession
            switch own {
            case .lost(let found, _, _):
                guard session === found || session === next else { return nil }
                let reading = next.quietReading()
                guard reading.hasSound, reading.hasRecentBlock(now: now()) else { return nil }
                ownSession = found
            case .live(let found):
                guard session === found else { return nil }
                let current = found.quietReading()
                let nextReading = next.quietReading()
                guard nextReading.hasRecentBlock(now: now()),
                      due(current.run, nextReading.run) else { return nil }
                ownSession = found
            case nil:
                return nil
            }
            chosen?.stage = .moving
            return (ownSession, next)
        }
    }

    /// A chosen input that became ready while the own input was lost and
    /// already has sound takes over at once.
    func offerLostMove(afterReady next: CaptureSession) {
        let current = lock.withLock { () -> CaptureSession? in
            guard isRunningPhase, case .lost(let ownSession, _, _) = own,
                  nextSession === next, chosen?.stage == .ready
            else { return nil }
            let reading = next.quietReading()
            guard reading.hasSound, reading.hasRecentBlock(now: now()) else { return nil }
            chosen?.stage = .moving
            return ownSession
        }
        guard let current else { return }
        current.queue.async { self.performHandover(from: current, to: next) }
    }

    private enum MoveOutcome {
        case none
        case moved(HandoverReport)
        case failed(String)
    }

    private enum MoveReady { case proceed, stop, failed(String) }

    /// Runs on the own input's queue and holds `moveGuard` from start to end,
    /// so the chosen input's device work cannot run beside the move.
    func performHandover(from: CaptureSession, to next: CaptureSession) {
        guard moveGuard.try() else {
            lock.withLock {
                if isRunningPhase, ownSessionLocked === from, nextSession === next,
                   chosen?.stage == .moving {
                    chosen?.stage = .ready
                }
            }
            return
        }
        defer { moveGuard.unlock() }
        let opening = lock.withLock { () -> ChosenOpening? in
            guard isRunningPhase, ownSessionLocked === from, nextSession === next,
                  chosen?.stage == .moving
            else { return nil }
            chosen?.stage = .carryingOut
            return chosen?.opening
        }
        guard let opening else { return }
        // The engine's answer is read between the two lock sections, with no
        // `lock` held. `moveGuard` already keeps our own device work on this
        // session out; a slow answer holds only the own input's queue.
        let running = next.engineIsRunning
        let canAdopt = next.canAdoptHandover
        let ready = lock.withLock { () -> MoveReady in
            if case .ending = phase { return .stop }
            guard isRunningPhase, ownSessionLocked === from, nextSession === next,
                  chosen?.stage == .carryingOut
            else { return .failed(next.unavailableMessage) }
            guard running, canAdopt else {
                chosen?.stage = .ready
                return .stop
            }
            return .proceed
        }
        guard case .proceed = ready else {
            if case .failed(let message) = ready { onMoveFailed?(message) }
            return
        }
        let collected = from.prepareHandover()
        let outcome = lock.withLock { () -> MoveOutcome in
            if case .ending = phase { return .none }
            guard ownSessionLocked === from, nextSession === next,
                  chosen?.stage == .carryingOut else {
                return .failed(next.unavailableMessage)
            }
            guard next.adoptHandover(take: collected) else {
                phase = .ending
                return .failed(next.unavailableMessage)
            }
            let report = HandoverReport(
                outcome: .moved, context: opening.context,
                current: from.quietReading(), next: next.quietReading(),
                movedAt: now(), deviceUID: next.acceptedDeviceUID
            )
            own = .live(next)
            nextSession = nil
            chosen = nil
            ownOpening = opening
            publication.publish(next.publication)
            return .moved(report)
        }
        switch outcome {
        case .none:
            break
        case .failed(let message):
            onMoveFailed?(message)
        case .moved(let report):
            next.resetQuiet()
            stop(from)
            onReport?(report)
        }
    }

    func openNext(
        _ next: CaptureSession,
        isAbandoned: @escaping @Sendable () -> Bool,
        deviceUID: String?,
        matches: @escaping Match,
        logWarning: @escaping WarningLog
    ) {
        moveGuard.lock()
        attemptStarted(next, environment: readEnvironment(deviceUID))
        var offerNext: CaptureSession?
        var failure: ChosenFailure?
        if !isAbandoned(), isOpening(next) {
            do {
                try next.open(
                    deviceUID: deviceUID, matchesDevice: matches
                )
            } catch {
                stop(next, logWarning)
                if !isAbandoned() {
                    let facts = ownFallbackFacts()
                    failure = recordChosenFailure(
                        next,
                        fallbackAvailable: facts.fallback,
                        ownEnvironment: facts.environment
                    )
                }
            }
        } else {
            stop(next, logWarning)
        }
        if failure == nil, !isAbandoned(), isOpening(next) {
            let moved = MicrophoneCatalog.recordingDeviceUID(configured: deviceUID) != deviceUID
            let readiness = next.reconcileForStart(
                deviceChanged: moved, deviceUID: deviceUID, matchesDevice: matches
            )
            if readiness == .unusable || next.deviceMismatch != nil {
                stop(next, logWarning)
                if !isAbandoned() {
                    let facts = ownFallbackFacts()
                    failure = recordChosenFailure(
                        next,
                        fallbackAvailable: facts.fallback,
                        ownEnvironment: facts.environment
                    )
                }
            } else if isAbandoned() || !isOpening(next) {
                stop(next, logWarning)
            } else if let ready = markNextReady(next) {
                offerNext = ready
            }
        }
        moveGuard.unlock()
        if let failure {
            publish(failure)
            retryAfterChange()
        }
        if let offerNext { offerLostMove(afterReady: offerNext) }
    }

    private func isOpening(_ next: CaptureSession) -> Bool {
        lock.withLock { isRunningPhase && nextSession === next && chosen?.stage == .opening }
    }

    @discardableResult
    private func markNextReady(_ next: CaptureSession) -> CaptureSession? {
        lock.withLock {
            guard isRunningPhase, nextSession === next else { return nil }
            guard chosen?.stage == .opening || chosen?.stage == .rejected else { return nil }
            chosen?.stage = .ready
            return next
        }
    }

    /// Reconciles a notification that named the chosen input, and answers
    /// whether it named the take's own input instead. A moving chosen input
    /// counts as chosen: this holds `moveGuard`, so the move cannot run.
    func reconcileNext(_ next: CaptureSession, schedule: Schedule?,
                       logWarning: @escaping WarningLog) -> Bool {
        moveGuard.lock()
        let (role, wasMoving) = lock.withLock {
            (roleLocked(of: next), chosen?.stage == .moving)
        }
        guard role == .chosen else {
            moveGuard.unlock()
            return role == .own
        }
        let outcome = next.reconcile()
        next.logDeviceMismatch(logWarning)
        let canFail: Bool
        switch outcome {
        case .ended: canFail = true
        default: canFail = next.deviceMismatch != nil
        }
        let facts: (fallback: Bool, environment: ChosenEnvironment)
        if canFail {
            facts = ownFallbackFacts()
        } else {
            facts = (
                false,
                ChosenEnvironment(defaultInputUID: nil, listedAndAlive: false)
            )
        }
        var becameReady: CaptureSession?
        var failure: ChosenFailure?
        lock.withLock {
            guard isRunningPhase, nextSession === next, let current = chosen,
                  current.stage != .carryingOut
            else { return }
            let opening = current.opening
            let movingNow = current.stage == .moving
            switch outcome {
            case .rejected:
                chosen?.stage = .rejected
            case .ended:
                failure = takeChosenFailure(
                    opening: opening, next: next,
                    fallbackAvailable: facts.0, ownEnvironment: facts.1
                )
            case .unchanged, .restarted, .reinstalled, .formatChanged, .chosenInputChanged:
                if next.deviceMismatch != nil {
                    failure = takeChosenFailure(
                        opening: opening, next: next,
                        fallbackAvailable: facts.0, ownEnvironment: facts.1
                    )
                } else if !(wasMoving && movingNow && outcome == .unchanged) {
                    chosen?.stage = .ready
                    becameReady = next
                }
            }
        }
        if failure != nil { stop(next) }
        if case .rejected = outcome { armNextRecovery(next, schedule: schedule) }
        moveGuard.unlock()
        if let failure {
            publish(failure)
            retryAfterChange()
        }
        if let becameReady { offerLostMove(afterReady: becameReady) }
        return false
    }

    private func armNextRecovery(_ next: CaptureSession, schedule: Schedule?) {
        let armed = lock.withLock { nextSession === next && chosen?.stage == .rejected }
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
        var failure: ChosenFailure?
        let facts = ownFallbackFacts()
        let expired = lock.withLock { () -> Bool in
            guard isRunningPhase, nextSession === next, chosen?.stage == .rejected,
                  let opening = chosen?.opening,
                  next.inputRejected, next.rejectionEpisode == episode
            else { return false }
            failure = takeChosenFailure(
                opening: opening, next: next,
                fallbackAvailable: facts.fallback, ownEnvironment: facts.environment
            )
            return true
        }
        if expired { stop(next) }
        moveGuard.unlock()
        if let failure {
            publish(failure)
            retryAfterChange()
        }
    }

    /// Records a chosen input that failed as `failed(opening)`, switching back
    /// once when the own input was already lost and a built-in microphone can
    /// replace it.
    private func recordChosenFailure(
        _ next: CaptureSession,
        fallbackAvailable: Bool,
        ownEnvironment: ChosenEnvironment
    ) -> ChosenFailure? {
        lock.withLock {
            guard nextSession === next, let opening = chosenOpeningLocked else { return nil }
            return takeChosenFailure(
                opening: opening, next: next,
                fallbackAvailable: fallbackAvailable, ownEnvironment: ownEnvironment
            )
        }
    }

    /// Caller holds `lock`.
    private func takeChosenFailure(
        opening: ChosenOpening,
        next: CaptureSession,
        fallbackAvailable: Bool,
        ownEnvironment: ChosenEnvironment
    ) -> ChosenFailure? {
        guard nextSession === next else { return nil }
        let report = HandoverReport(
            outcome: .failed, context: opening.context,
            current: ownSessionLocked?.quietReading() ?? .empty, next: next.quietReading()
        )
        chosen = Chosen(stage: .failed, opening: opening)
        nextSession = nil
        var switchBack: (from: CaptureSession, message: String)?
        if case .lost(let ownSession, _, let message) = own, isRunningPhase,
           fallbackAvailable {
            phase = .switchingBack(from: ownSession)
            own = .live(ownSession)
            if var ownOpen = ownOpening {
                ownOpen.seen = ownEnvironment
                chosen = Chosen(stage: .failed, opening: ownOpen)
            }
            switchBack = (ownSession, message)
        }
        return ChosenFailure(report: report, switchBack: switchBack)
    }

    private func publish(_ failure: ChosenFailure) {
        onReport?(failure.report)
        if let switchBack = failure.switchBack {
            onSwitchBack?(switchBack.from, switchBack.message)
        }
    }

    /// Makes a replacement the take's own input, only for the switch back asking.
    func completeSwitchBack(from old: CaptureSession, to replacement: CaptureSession) -> Bool {
        let swapped = lock.withLock { () -> Bool in
            guard case .switchingBack(let from) = phase, from === old, ownSessionLocked === old
            else { return false }
            own = .live(replacement)
            phase = .running
            ownOpening = nil
            return true
        }
        guard swapped else { return false }
        replacement.inputs = self
        publication.publish(replacement.publication)
        retryAfterChange()
        return true
    }

    /// Whether a failed switch back may end the take: only while it owns the take.
    func switchBackFailed(from old: CaptureSession) -> Bool {
        lock.withLock {
            guard case .switchingBack(let from) = phase, from === old, ownSessionLocked === old
            else { return false }
            phase = .ending
            return true
        }
    }

    func closeSession(_ session: CaptureSession) {
        moveGuard.lock()
        defer { moveGuard.unlock() }
        stop(session)
    }

    func abandonHandover() -> CaptureSession? {
        lock.withLock { detachNextLocked(ending: false).next }
    }

    func beginStop() -> StopPlan {
        lock.withLock { detachNextLocked(ending: true) }
    }

    private func detachNextLocked(ending: Bool) -> StopPlan {
        let current = ownSessionLocked
        let next = nextSession
        var report: HandoverReport?
        if ending, let opening = chosenOpeningLocked {
            report = HandoverReport(
                outcome: (next?.quietReading().hasSound ?? false) ? .stopped : .silent,
                context: opening.context,
                current: current?.quietReading() ?? .empty,
                next: next?.quietReading() ?? .empty
            )
        }
        if ending { phase = .ending }
        nextSession = nil
        chosen = nil
        if ending { ownOpening = nil }
        if case .lost(let session, _, _) = own { own = .live(session) }
        return (current, next, report)
    }

    func drainForTesting() {
        let (current, next) = lock.withLock { (ownSessionLocked, nextSession) }
        current?.queue.sync {}
        next?.queue.sync {}
    }

    private func stop(_ session: CaptureSession, _ logWarning: WarningLog? = nil) {
        if let logWarning { session.logDeviceMismatch(logWarning) }
        _ = session.stopCapture(deliveringInput: false)
    }
}

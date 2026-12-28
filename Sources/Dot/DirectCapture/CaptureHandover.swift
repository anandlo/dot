import AVFoundation
import DotCore
import Foundation

/// What a chosen attempt saw when it started, for the retry rule.
struct ChosenEnvironment: Equatable, Sendable {
    let defaultInputUID: String?
    let listedAndAlive: Bool
}

/// The environment as one call found it, numbered when the call began.
struct EnvironmentReading: Sendable {
    let number: Int
    let environment: ChosenEnvironment
}

/// The inputs of the take that is open now, and the handover between them.
/// Its state is decided here under one lock, and every answer and event is
/// decided by these rules and nowhere else.
final class TakeInputs: @unchecked Sendable {
    typealias Schedule = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
    typealias WarningLog = @Sendable (String, [String: LogValue]) -> Void
    typealias Match = (AVAudioFormat, String) -> Bool
    typealias StopPlan = (current: CaptureSession?, next: CaptureSession?, report: HandoverReport?)
    enum SessionRole { case own, chosen, gone }
    enum SystemEvent { case defaultInputChanged, deviceListChanged }
    /// What the table asks of the main actor.
    enum Event {
        case report(HandoverReport)
        /// A failed chosen input, or with `nil` the system default, to open.
        case open(ChosenOpening?)
        /// With the decision already made, or `nil` for the main actor to make.
        case answered(Answer, Decision?)
        case borrowed(deviceUID: String?)
        case ended(CaptureSession.StoppedCapture, peakDBFS: Double,
                   report: HandoverReport?, message: String)
    }

    /// What the take's own input answered on its queue, for the main actor to
    /// apply.
    struct Answer: Sendable {
        let session: CaptureSession
        /// Its place among the answers read from `session`.
        let number: Int
        let outcome: CaptureSession.RouteOutcome
        let deviceUID: String?
        let environment: EnvironmentReading
        /// The input's rejection episode, and when it was lost should this
        /// answer report a loss.
        let rejection: Int?
        let lostAt: TimeInterval
    }

    /// What a chosen input needs to open, and what a failed one remembers.
    struct ChosenOpening: Sendable {
        let context: HandoverContext
        var deviceUID: String?
        /// What the attempt saw in the environment when it started.
        var seen: ChosenEnvironment?
    }

    /// The own input while it delivers nothing: the take waits for the first
    /// input that works, until one deadline counted from the loss.
    private struct Loss {
        let episode: Int
        let until: TimeInterval
        let deviceUID: String?
        let message: String
        /// The input cannot come back by waiting with its engine held.
        var ended: Bool
        /// The input's rejection episode while it is only rejected.
        var rejection: Int?
        /// The take is leaving this input or has stopped it; it cannot recover.
        var stopped = false
        /// Built-in microphones that did not start since the last system event.
        var refused: Set<String> = []
        /// A deadline is scheduled and has not fired.
        var armed = false
        /// The take's sample count when a borrow ended this loss.
        var samples = 0
        /// A stopped input may itself be borrowed again, as a new session.
        var excluded: Set<String> {
            stopped ? refused : refused.union([deviceUID].compactMap { $0 })
        }
    }
    private enum ChosenStage: Equatable {
        case opening, ready, rejected, moving, carryingOut, failed
    }
    private struct Chosen {
        var stage: ChosenStage
        var opening: ChosenOpening
    }
    enum Decision {
        case ignore, openDefaultChosen
        case settle(retry: ChosenOpening?)
        case lost
    }

    let publication = ActivePublication()
    private let now: @Sendable () -> TimeInterval
    private let recoverySeconds: TimeInterval
    private let standby: StandbyMicrophone?
    private let makeSession: @Sendable () -> CaptureSession
    private let schedule: Schedule?
    private let logWarning: WarningLog
    private let lock = NSLock()
    private let moveGuard = NSLock()
    private var own: CaptureSession?
    private var loss: Loss?
    /// The loss a borrow ended. It counts while its deadline is ahead and the
    /// take has less than a second of new samples, so microphones that start
    /// and fail soon cannot take turns.
    private var previous: Loss?
    private var chosen: Chosen?
    private var nextSession: CaptureSession?
    /// The last input taken off the take, which may still be opening. A test
    /// waits for its queue.
    private weak var detached: CaptureSession?
    private var ending = false
    /// The chosen input this take's own input was when it started directly on
    /// one or moved to it, recalled when the take leaves it for the built-in
    /// microphone.
    private var ownOpening: ChosenOpening?
    private var episodeCounter = 0
    /// Readings are applied out of order, so the retry rule judges only one
    /// newer than the last it knows.
    private var readings = 0
    private var judgedReading = 0

    var onEvent: (@Sendable (Event) -> Void)?

    init(
        standby: StandbyMicrophone?,
        makeSession: @escaping @Sendable () -> CaptureSession,
        now: @escaping @Sendable () -> TimeInterval,
        recoverySeconds: TimeInterval,
        schedule: Schedule?,
        logWarning: @escaping WarningLog
    ) {
        self.standby = standby
        self.makeSession = makeSession
        self.now = now
        self.recoverySeconds = recoverySeconds
        self.schedule = schedule
        self.logWarning = logWarning
    }
    var current: CaptureSession? { lock.withLock { own } }
    private var chosenOpeningLocked: ChosenOpening? {
        chosen.flatMap { $0.stage == .failed ? nil : $0.opening }
    }

    private func readEnvironment(_ uid: String?) -> EnvironmentReading {
        let number = lock.withLock {
            readings += 1
            return readings
        }
        return EnvironmentReading(
            number: number,
            environment: standby?.chosenEnvironment(uid: uid)
                ?? ChosenEnvironment(defaultInputUID: nil, listedAndAlive: false)
        )
    }

    #if DEBUG
    /// A take that is still open with a lost input past its deadline; the
    /// deadline should have ended it or given it another input.
    var hasOverdueLoss: Bool {
        lock.withLock { !ending && loss.map { $0.until + 0.001 < now() } == true }
    }

    /// A take with a lost input that no deadline is waiting for.
    var hasUnarmedLoss: Bool {
        lock.withLock { !ending && loss?.armed == false }
    }
    #endif

    func install(_ session: CaptureSession) {
        lock.withLock {
            own = session
            loss = nil
            previous = nil
            chosen = nil
            nextSession = nil
            ending = false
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
            guard !ending, own != nil, nextSession == nil,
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
    func attemptStarted(_ next: CaptureSession, reading: EnvironmentReading) {
        lock.withLock {
            guard nextSession === next, chosen?.stage == .opening else { return }
            chosen?.opening.seen = reading.environment
            judgedReading = max(judgedReading, reading.number)
        }
    }

    /// Which input a notification names, decided for the take under one lock.
    func notifyingSession(matching identity: ObjectIdentifier)
        -> (session: CaptureSession, role: SessionRole)? {
        lock.withLock {
            guard !ending else { return nil }
            if let own, own.acceptsNotification(identity) {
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
        guard !ending else { return .gone }
        if own === session { return .own }
        return isChosenSessionLocked(session) ? .chosen : .gone
    }

    // MARK: - The take's own input

    /// Reconciles the take's own input on its own queue and reports the answer.
    /// A notification of this input, a system event and an answer of the chosen
    /// input ask here.
    func answer(_ session: CaptureSession) {
        guard lock.withLock({ !ending && own === session }) else { return }
        onEvent?(.answered(read(session), nil))
    }

    /// Runs on the input's queue, so the numbers follow the order of reading.
    private func read(_ session: CaptureSession) -> Answer {
        session.answersRead += 1
        let number = session.answersRead
        let outcome = session.reconcile()
        session.logDeviceMismatch(logWarning)
        let asked = lock.withLock { chosen?.stage == .failed ? chosen?.opening.deviceUID : nil }
        return Answer(
            session: session, number: number, outcome: outcome, deviceUID: session.acceptedDeviceUID,
            environment: readEnvironment(asked ?? session.deviceIdentityUID),
            rejection: session.rejectionEpisode,
            lostAt: session.rejectionStartedAt ?? now()
        )
    }

    /// Asks a lost input itself, there and then, before the take leaves it.
    /// Nothing is queued for a loss that goes on.
    private func recovered(_ lost: CaptureSession) -> Bool {
        guard lock.withLock({ !ending && own === lost && loss?.stopped == false })
        else { return false }
        let answer = read(lost)
        let decision = decide(answer)
        guard case .settle = decision else { return false }
        onEvent?(.answered(answer, decision))
        return true
    }

    /// Decides an answer and arms the one deadline of a loss it starts.
    private func decide(_ answer: Answer) -> Decision {
        let (decision, episode) = lock.withLock { () -> (Decision, Int?) in
            let before = episodeCounter
            let decision = decideLocked(answer)
            return (decision, episodeCounter == before ? nil : episodeCounter)
        }
        if let episode { arm(answer.session, episode: episode) }
        return decision
    }

    /// Applies an answer of the own input on the main actor. Every answer of a
    /// lost input looks for another one.
    func apply(_ answer: Answer) -> Decision {
        let session = answer.session
        let decision = decide(answer)
        if case .lost = decision { session.queue.async { self.seek(session) } }
        return decision
    }

    /// Caller holds `lock`.
    private func decideLocked(_ answer: Answer) -> Decision {
        let session = answer.session
        // An answer read before one already decided says nothing any more.
        guard !ending, own === session, answer.number > session.answerDecided else { return .ignore }
        session.answerDecided = answer.number
        switch answer.outcome {
        case .unchanged, .restarted, .reinstalled, .formatChanged:
            if loss != nil {
                // A stopped input cannot recover; this answer predates the stop.
                if loss?.stopped == true { return .lost }
                loss = nil
                if chosen?.stage == .moving { chosen?.stage = .ready }
            }
            return .settle(retry: retryIfChangedLocked(answer.environment))
        case .chosenInputChanged:
            if chosen?.stage == .failed { return .openDefaultChosen }
            if chosen == nil, session.followsSystemDefault { return .openDefaultChosen }
            return .ignore
        case .rejected, .ended:
            var message = session.unavailableMessage
            var ended = false
            if case .ended(let text) = answer.outcome { (message, ended) = (text, true) }
            // Another rejection episode means the input worked in between, and
            // this is a new loss with its own deadline.
            if let held = loss,
               ended || held.ended || held.stopped || held.rejection == answer.rejection {
                if ended {
                    loss?.ended = true
                    loss?.rejection = nil
                }
                return .lost
            }
            episodeCounter += 1
            let unheard = previous.flatMap {
                now() < $0.until && publication.sampleCount < $0.samples + WAVSpec.sampleRate
                    ? $0 : nil
            }
            loss = Loss(
                episode: episodeCounter,
                until: unheard?.until ?? answer.lostAt + recoverySeconds,
                deviceUID: session.deviceIdentityUID, message: message, ended: ended,
                rejection: ended ? nil : answer.rejection,
                refused: unheard.map { $0.refused.union([$0.deviceUID].compactMap { $0 }) } ?? []
            )
            return .lost
        }
    }

    private func later(
        _ delay: TimeInterval, on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void
    ) {
        if let schedule {
            schedule(max(0, delay)) { queue.async(execute: work) }
        } else {
            queue.asyncAfter(deadline: .now() + max(0, delay), execute: work)
        }
    }

    /// The one deadline of a loss; it looks once more before the take ends.
    private func arm(_ session: CaptureSession, episode: Int) {
        let found = lock.withLock { () -> TimeInterval? in
            guard loss?.episode == episode else { return nil }
            loss?.armed = true
            return loss?.until
        }
        guard let until = found else { return }
        later(until - now(), on: session.queue) { [weak self, weak session] in
            guard let self, let session else { return }
            let waiting = self.lock.withLock { () -> Bool in
                guard self.own === session, self.loss?.episode == episode else { return false }
                self.loss?.armed = false
                return true
            }
            guard waiting else { return }
            if self.now() < until { return self.arm(session, episode: episode) }
            self.seek(session)
        }
    }

    /// Takes the first input that works for a lost own input, or ends the take
    /// when none does at the deadline. Runs on the lost input's queue.
    private func seek(_ lost: CaptureSession) {
        if let next = claimLostMove(of: lost) { performHandover(from: lost, to: next) }
        let current = { self.lock.withLock { !self.ending && self.own === lost ? self.loss : nil } }
        var asked = false
        // Each microphone that does not start is refused, so this ends.
        while let loss = current() {
            // A rejected input that holds the borrowed engine keeps it and waits.
            guard loss.ended || !lost.usesDirectEngine,
                  let target = standby?.lendableBuiltIn(excluding: loss.excluded)
            else { break }
            if !asked {
                asked = true
                if recovered(lost) { return }
                continue
            }
            if borrow(target, replacing: lost, episode: loss.episode) { return }
        }
        if let loss = current(), now() >= loss.until, !recovered(lost) { end(lost) }
    }

    /// A chosen input that is ready and has sound takes over from a lost own
    /// input without waiting for a pause.
    private func claimLostMove(of lost: CaptureSession) -> CaptureSession? {
        lock.withLock {
            guard !ending, own === lost, loss != nil, let next = nextSession,
                  chosen?.stage == .ready || chosen?.stage == .moving
            else { return nil }
            let reading = next.quietReading()
            guard reading.hasSound, reading.hasRecentBlock(now: now()) else { return nil }
            chosen?.stage = .moving
            return next
        }
    }

    /// Moves the take to another built-in microphone. Runs on the old input's
    /// queue, so nothing else changes that input meanwhile.
    ///
    /// - Returns: `false` when the microphone did not start.
    private func borrow(
        _ target: DirectDeviceTarget, replacing old: CaptureSession, episode: Int
    ) -> Bool {
        var recalled = lock.withLock { ownOpening }
        let found = recalled?.deviceUID.map { readEnvironment($0) }
        if let found { recalled?.seen = found.environment }
        // An ended input may hold the engine that is about to be borrowed.
        if old.usesDirectEngine {
            lock.withLock {
                if loss?.episode == episode {
                    loss?.stopped = true
                    loss?.rejection = nil
                }
            }
            _ = old.stopCapture()
        }
        let refuse = {
            self.lock.withLock {
                if self.loss?.episode == episode { _ = self.loss?.refused.insert(target.uid) }
            }
        }
        guard let replacement = openBuiltIn(target) else {
            refuse()
            return false
        }
        // From here the old input is fenced, so no late answer may revive it.
        let leaving = lock.withLock { () -> Bool in
            guard !ending, own === old, loss?.episode == episode else { return false }
            loss?.stopped = true
            loss?.rejection = nil
            return true
        }
        guard leaving else {
            _ = replacement.stopCapture(deliveringInput: false)
            return true
        }
        replacement.inputs = self
        let adopted = replacement.adoptHandover(take: old.prepareHandover())
        let committed = lock.withLock { () -> Bool in
            guard adopted, !ending, own === old, loss?.episode == episode else { return false }
            own = replacement
            ownOpening = nil
            if chosen == nil || chosen?.stage == .failed, let recalled {
                chosen = Chosen(stage: .failed, opening: recalled)
                judgedReading = max(judgedReading, found?.number ?? 0)
            } else if chosen?.stage == .moving {
                chosen?.stage = .ready
            }
            publication.publish(replacement.publication)
            previous = loss
            previous?.samples = publication.sampleCount
            loss = nil
            return true
        }
        guard committed else {
            _ = replacement.stopCapture(deliveringInput: false)
            // Only an ending take or another owner leaves nothing to look for.
            if adopted { return true }
            refuse()
            return false
        }
        _ = old.stopCapture(deliveringInput: false)
        onEvent?(.borrowed(deviceUID: replacement.acceptedDeviceUID))
        // A change that arrived during the borrow is not lost.
        replacement.queue.async { self.answer(replacement) }
        return true
    }

    private func openBuiltIn(_ target: DirectDeviceTarget) -> CaptureSession? {
        _ = MicrophoneCatalog.awaitSnapshot(timeout: Recorder.catalogWaitSeconds)
        guard let engine = standby?.borrow(target) else { return nil }
        let matches: Match = { Recorder.formatMatchesDevice($0, deviceUID: $1) }
        let session = makeSession()
        do {
            try session.open(
                deviceUID: target.uid, matchesDevice: matches, engine: engine, standbyInput: true
            )
            let readiness = session.reconcileForStart(
                deviceChanged: false, deviceUID: target.uid, matchesDevice: matches
            )
            if readiness != .unusable, session.deviceMismatch == nil { return session }
            _ = session.stopCapture(deliveringInput: false)
        } catch {}
        engine.abandon()
        return nil
    }

    private func end(_ lost: CaptureSession) {
        let ended = lock.withLock { () -> (plan: StopPlan, message: String)? in
            // A loss that began since the caller looked has its own time.
            guard !ending, own === lost, let loss, now() >= loss.until else { return nil }
            return (detachNextLocked(ending: true), loss.message)
        }
        guard let ended else { return }
        if let next = ended.plan.next { next.queue.async { self.closeSession(next) } }
        let stopped = lost.stopCapture()
        onEvent?(.ended(
            stopped, peakDBFS: AudioLevel.peakDBFS(samples: stopped.samples),
            report: ended.plan.report, message: ended.message
        ))
    }

    /// Asks again for a lost own input, on its queue.
    private func askIfLost() {
        guard let lost = lock.withLock({ !ending && loss != nil ? own : nil }) else { return }
        lost.queue.async { self.answer(lost) }
    }

    // MARK: - The chosen input

    /// The failed chosen input is asked again only when the pair it saw when
    /// its attempt started differs from the environment now, and its device is
    /// listed and alive.
    private func retryIfChangedLocked(_ reading: EnvironmentReading) -> ChosenOpening? {
        guard !ending, var current = chosen, current.stage == .failed,
              reading.number > judgedReading
        else { return nil }
        judgedReading = reading.number
        guard current.opening.seen != reading.environment else { return nil }
        current.opening.seen = reading.environment
        chosen = current
        guard reading.environment.listedAndAlive else { return nil }
        return current.opening
    }

    /// Opens a failed chosen input again when the environment really changed.
    private func retryFailed(after event: SystemEvent? = nil) {
        guard let failed = lock.withLock({ chosen?.stage == .failed ? chosen?.opening : nil })
        else { return }
        let reading = readEnvironment(failed.deviceUID)
        let attempt = lock.withLock { () -> ChosenOpening? in
            if event == .defaultInputChanged, own?.followsSystemDefault == true { return nil }
            return retryIfChangedLocked(reading)
        }
        if let attempt { onEvent?(.open(attempt)) }
    }

    /// A system event also lets a lost input try refused microphones again.
    func systemEvent(_ event: SystemEvent) {
        lock.withLock {
            if let loss, now() < loss.until { self.loss?.refused = [] }
        }
        askIfLost()
        retryFailed(after: event)
    }

    /// Claims the move when the take is due. With the own input lost, a chosen
    /// input with sound moves the take without waiting for a pause.
    func claimPartner(from session: CaptureSession, when due: (QuietRun, QuietRun) -> Bool)
        -> (from: CaptureSession, to: CaptureSession)? {
        lock.withLock {
            guard !ending, let found = own, let next = nextSession, chosen?.stage == .ready
            else { return nil }
            let nextReading = next.quietReading()
            guard nextReading.hasRecentBlock(now: now()) else { return nil }
            if loss != nil {
                guard session === found || session === next, nextReading.hasSound
                else { return nil }
            } else {
                guard session === found, due(found.quietReading().run, nextReading.run)
                else { return nil }
            }
            chosen?.stage = .moving
            return (found, next)
        }
    }

    private enum MoveReady { case proceed, stop }

    /// Runs on the own input's queue and holds `moveGuard` from start to end,
    /// so the chosen input's device work cannot run beside the move.
    func performHandover(from: CaptureSession, to next: CaptureSession) {
        guard moveGuard.try() else {
            lock.withLock {
                if !ending, own === from, nextSession === next,
                   chosen?.stage == .moving {
                    chosen?.stage = .ready
                }
            }
            return
        }
        defer { moveGuard.unlock() }
        let opening = lock.withLock { () -> ChosenOpening? in
            guard !ending, own === from, nextSession === next,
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
            guard !ending, own === from, nextSession === next, chosen?.stage == .carryingOut
            else { return .stop }
            guard running, canAdopt else {
                chosen?.stage = .ready
                return .stop
            }
            return .proceed
        }
        guard case .proceed = ready else { return }
        let collected = from.prepareHandover()
        let report = lock.withLock { () -> HandoverReport? in
            guard !ending, own === from, nextSession === next, chosen?.stage == .carryingOut,
                  next.adoptHandover(take: collected)
            else { return nil }
            let report = HandoverReport(
                outcome: .moved, context: opening.context,
                current: from.quietReading(), next: next.quietReading(),
                movedAt: now(), deviceUID: next.acceptedDeviceUID
            )
            own = next
            loss = nil
            nextSession = nil
            chosen = nil
            ownOpening = opening
            publication.publish(next.publication)
            return report
        }
        guard let report else { return }
        next.resetQuiet()
        stop(from)
        onEvent?(.report(report))
    }

    func openNext(
        _ next: CaptureSession,
        isAbandoned: @escaping @Sendable () -> Bool,
        deviceUID: String?,
        matches: @escaping Match
    ) {
        moveGuard.lock()
        attemptStarted(next, reading: readEnvironment(deviceUID))
        var usable = !isAbandoned() && isOpening(next)
        if usable {
            do {
                try next.open(deviceUID: deviceUID, matchesDevice: matches)
            } catch {
                usable = false
            }
        }
        if usable, !isAbandoned(), isOpening(next) {
            let moved = MicrophoneCatalog.recordingDeviceUID(configured: deviceUID) != deviceUID
            let readiness = next.reconcileForStart(
                deviceChanged: moved, deviceUID: deviceUID, matchesDevice: matches
            )
            usable = readiness != .unusable && next.deviceMismatch == nil
        }
        var failure: HandoverReport?
        if usable, !isAbandoned(), isOpening(next) {
            lock.withLock {
                if nextSession === next, chosen?.stage == .opening { chosen?.stage = .ready }
            }
        } else {
            stop(next, logWarning)
            if !usable, !isAbandoned() {
                failure = lock.withLock {
                    guard let opening = chosenOpeningLocked else { return nil }
                    return takeChosenFailureLocked(opening: opening, next: next)
                }
            }
        }
        moveGuard.unlock()
        settleChosen(failure)
    }

    private func settleChosen(_ failure: HandoverReport?) {
        if let failure {
            onEvent?(.report(failure))
            retryFailed()
        }
        askIfLost()
    }

    private func isOpening(_ next: CaptureSession) -> Bool {
        lock.withLock { !ending && nextSession === next && chosen?.stage == .opening }
    }

    /// Reconciles a notification that named the chosen input, and answers
    /// whether it named the take's own input instead. A moving chosen input
    /// counts as chosen: this holds `moveGuard`, so the move cannot run.
    func reconcileNext(_ next: CaptureSession) -> Bool {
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
        var failure: HandoverReport?
        lock.withLock {
            guard !ending, nextSession === next, let current = chosen,
                  current.stage != .carryingOut
            else { return }
            switch outcome {
            case .rejected:
                chosen?.stage = .rejected
            case .ended:
                failure = takeChosenFailureLocked(opening: current.opening, next: next)
            case .unchanged, .restarted, .reinstalled, .formatChanged, .chosenInputChanged:
                if next.deviceMismatch != nil {
                    failure = takeChosenFailureLocked(opening: current.opening, next: next)
                } else if !(wasMoving && current.stage == .moving && outcome == .unchanged) {
                    chosen?.stage = .ready
                }
            }
        }
        if failure != nil { stop(next) }
        if case .rejected = outcome { armNextRecovery(next) }
        moveGuard.unlock()
        settleChosen(failure)
        return false
    }

    private func armNextRecovery(_ next: CaptureSession) {
        let armed = lock.withLock { nextSession === next && chosen?.stage == .rejected }
        guard armed, let episode = next.rejectionEpisode, let startedAt = next.rejectionStartedAt
        else { return }
        later(startedAt + recoverySeconds - now(), on: next.queue) { [weak self, weak next] in
            guard let self, let next else { return }
            self.expireNext(next, episode: episode)
        }
    }

    private func expireNext(_ next: CaptureSession, episode: Int) {
        moveGuard.lock()
        let failure = lock.withLock { () -> HandoverReport? in
            guard !ending, nextSession === next, chosen?.stage == .rejected,
                  let opening = chosen?.opening,
                  next.inputRejected, next.rejectionEpisode == episode
            else { return nil }
            return takeChosenFailureLocked(opening: opening, next: next)
        }
        if failure != nil { stop(next) }
        moveGuard.unlock()
        if failure != nil { settleChosen(failure) }
    }

    /// Records a chosen input that failed as `failed(opening)`. Caller holds
    /// `lock`.
    private func takeChosenFailureLocked(
        opening: ChosenOpening, next: CaptureSession
    ) -> HandoverReport? {
        guard nextSession === next else { return nil }
        let report = HandoverReport(
            outcome: .failed, context: opening.context,
            current: own?.quietReading() ?? .empty, next: next.quietReading()
        )
        chosen = Chosen(stage: .failed, opening: opening)
        nextSession = nil
        return report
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
        let current = own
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
        if ending {
            self.ending = true
            current?.retire()
        }
        next?.retire()
        if let next { detached = next }
        nextSession = nil
        chosen = nil
        if ending { ownOpening = nil }
        loss = nil
        return (current, next, report)
    }

    func drainForTesting() {
        let (current, next, gone) = lock.withLock { (own, nextSession, detached) }
        current?.queue.sync {}
        next?.queue.sync {}
        gone?.queue.sync {}
    }

    private func stop(_ session: CaptureSession, _ logWarning: WarningLog? = nil) {
        if let logWarning { session.logDeviceMismatch(logWarning) }
        _ = session.stopCapture(deliveringInput: false)
    }
}

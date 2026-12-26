import AVFoundation
import Foundation
import Speech

/// The time a speech result covers, in seconds from the start of the take.
public struct AppleLiveAudioRange: Equatable, Sendable {
    public let start: Double
    public let duration: Double

    public init(start: Double, duration: Double) {
        self.start = start
        self.duration = duration
    }
}

/// One result from the live transcriber, without any Speech type.
public struct AppleLiveSpeechResult: Sendable {
    public let text: String
    public let isFinal: Bool
    public let range: AppleLiveAudioRange
    /// The time, in seconds from the start of the take, up to which the
    /// recognizer will not revise anything.
    public let finalizedThrough: Double

    public init(text: String, isFinal: Bool, range: AppleLiveAudioRange, finalizedThrough: Double = 0) {
        self.text = text
        self.isFinal = isFinal
        self.range = range
        self.finalizedThrough = finalizedThrough
    }
}

/// A flag the feeder reads off the main actor to see whether its take is still wanted.
public final class AppleLivePreviewFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var token: UInt64

    public init(token: UInt64) {
        self.token = token
    }

    public func matches(_ token: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self.token == token
    }

    public func invalidate() {
        lock.lock()
        self.token &+= 1
        lock.unlock()
    }
}

/// The take's samples, read by absolute offsets from sample zero.
public protocol AppleLiveSampleSource: Sendable {
    var sampleCount: Int { get }
    func samples(in range: Range<Int>) -> [Int16]
}

/// The speech engine behind a live take. The production conformance owns
/// `SpeechAnalyzer`; tests use one that records what it was fed and emits
/// scripted results.
public protocol AppleLiveSpeechEngine: Sendable {
    func start(
        locale: Locale,
        onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void
    ) async throws
    func feed(_ samples: [Int16]) async throws
    /// Closes the input, keeping the audio that is queued, and returns after the
    /// last result of the take has been handed to `onResult`.
    func finishAndWait() async throws
    /// Closes the input and drops what is queued, without waiting for the
    /// analyzer.
    func finishInput()
    func cancelAndFinishNow() async
}

/// Why a live session ended before a stop finished it.
public enum AppleLiveTermination: String, Sendable, Equatable {
    case cancelled
    case feed
    case analyzer
    case stalled
}

/// How one input yield settled.
public enum AppleLiveInputYieldResult: Sendable, Equatable {
    case enqueued
    case closed
    case stalled
}

/// An input sequence that suspends its producer while the analyzer has ten buffers outstanding.
public struct AppleLiveInputQueue<Element: Sendable>: Sendable, AsyncSequence {
    public struct Iterator: AsyncIteratorProtocol {
        private let queue: AppleLiveInputQueue

        init(queue: AppleLiveInputQueue) {
            self.queue = queue
        }

        public mutating func next() async -> Element? {
            await queue.next()
        }
    }

    private final class Producer: @unchecked Sendable {
        let id = UUID()
        let element: Element
        private let continuation: CheckedContinuation<AppleLiveInputYieldResult, Never>
        private let lock = NSLock()
        private var settled = false
        private var timeout: Task<Void, Never>?

        init(
            element: Element,
            continuation: CheckedContinuation<AppleLiveInputYieldResult, Never>
        ) {
            self.element = element
            self.continuation = continuation
        }

        func installTimeout(_ task: Task<Void, Never>) {
            lock.lock()
            if settled {
                lock.unlock()
                task.cancel()
                return
            }
            timeout = task
            lock.unlock()
        }

        func resume(_ result: AppleLiveInputYieldResult) {
            lock.lock()
            guard !settled else {
                lock.unlock()
                return
            }
            settled = true
            let task = timeout
            timeout = nil
            lock.unlock()
            task?.cancel()
            continuation.resume(returning: result)
        }
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private let stallAfter: Duration
        private let onPark: @Sendable () -> Void
        private var buffered: [Element] = []
        private var producers: [Producer] = []
        private var consumers: [CheckedContinuation<Element?, Never>] = []
        private var finished = false

        init(limit: Int, stallAfter: Duration, onPark: @escaping @Sendable () -> Void) {
            self.limit = Swift.max(1, limit)
            self.stallAfter = stallAfter
            self.onPark = onPark
        }

        var outstandingCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return buffered.count
        }

        func yield(
            _ element: Element,
            continuation: CheckedContinuation<AppleLiveInputYieldResult, Never>
        ) {
            let producer = Producer(element: element, continuation: continuation)
            lock.lock()
            if finished {
                lock.unlock()
                producer.resume(.closed)
                return
            }
            if let consumer = consumers.isEmpty ? nil : consumers.removeFirst() {
                lock.unlock()
                consumer.resume(returning: element)
                producer.resume(.enqueued)
                return
            }
            if buffered.count < limit {
                buffered.append(element)
                lock.unlock()
                producer.resume(.enqueued)
                return
            }
            producers.append(producer)
            lock.unlock()
            onPark()
            let delay = stallAfter
            let timeout = Task { [weak self, weak producer] in
                try? await Task.sleep(for: delay)
                guard let self, let producer else { return }
                self.stall(producer)
            }
            producer.installTimeout(timeout)
        }

        func stall(_ producer: Producer) {
            lock.lock()
            guard let index = producers.firstIndex(where: { $0.id == producer.id }) else {
                lock.unlock()
                return
            }
            producers.remove(at: index)
            lock.unlock()
            producer.resume(.stalled)
        }

        func next() async -> Element? {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let element = buffered.isEmpty ? nil : buffered.removeFirst() {
                    var waitingProducer: Producer?
                    if !producers.isEmpty {
                        let producer = producers.removeFirst()
                        buffered.append(producer.element)
                        waitingProducer = producer
                    }
                    lock.unlock()
                    waitingProducer?.resume(.enqueued)
                    continuation.resume(returning: element)
                    return
                }
                if finished {
                    lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                consumers.append(continuation)
                lock.unlock()
            }
        }

        func finishAfterQueued() {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let waiting = producers
            producers.removeAll()
            buffered.append(contentsOf: waiting.map(\.element))
            // A consumer waits only while nothing is queued, so it is at the end.
            let idle = consumers
            consumers.removeAll()
            lock.unlock()
            for producer in waiting { producer.resume(.enqueued) }
            for consumer in idle { consumer.resume(returning: nil) }
        }

        func finish() {
            lock.lock()
            finished = true
            buffered.removeAll()
            let pendingConsumers = consumers
            let pendingProducers = producers
            consumers.removeAll()
            producers.removeAll()
            lock.unlock()
            for consumer in pendingConsumers { consumer.resume(returning: nil) }
            for producer in pendingProducers { producer.resume(.closed) }
        }
    }

    private let state: State

    public init(limit: Int, stallAfter: Duration = .seconds(5)) {
        state = State(limit: limit, stallAfter: stallAfter, onPark: {})
    }

    init(
        limit: Int,
        stallAfter: Duration = .seconds(5),
        onPark: @escaping @Sendable () -> Void
    ) {
        state = State(limit: limit, stallAfter: stallAfter, onPark: onPark)
    }

    public var outstandingCount: Int { state.outstandingCount }

    public func makeAsyncIterator() -> Iterator {
        Iterator(queue: self)
    }

    /// Adds one element, suspending while the analyzer has a full window.
    @discardableResult
    public func yield(_ element: Element) async -> AppleLiveInputYieldResult {
        await withCheckedContinuation { continuation in
            state.yield(element, continuation: continuation)
        }
    }

    public func next() async -> Element? {
        await state.next()
    }

    /// Closes the queue and drops what is in it, for a session that is over.
    public func finish() {
        state.finish()
    }

    /// Closes the queue and keeps what is in it: the consumer reads the queued
    /// elements, those of producers still waiting for room included, and then
    /// the end.
    public func finishAfterQueued() {
        state.finishAfterQueued()
    }
}

/// The live session of one take, as the app holds it.
public protocol AppleLiveSessionControlling: AnyObject, Sendable {
    /// The words of the take, readable at any moment.
    var transcript: AppleLiveTranscript { get }
    /// Finishes the session for a stop that has `sampleCount` samples, waiting
    /// for no longer than `deadline` takes to return.
    func finish(sampleCount: Int, deadline: @escaping @Sendable () async -> Void) async -> AppleLiveFinish
    /// Closes the input now, without waiting for the analyzer.
    func finishInputNow()
    func cancelAndFinishNow() async
}

/// Feeds one continuous range of a take to the engine from a serial worker.
///
/// The cursor only moves by the samples the engine accepted, so a buffer that
/// was appended while an earlier buffer was being fed is picked up at its own
/// offset. There are no gaps and no repeats. The engine suspends when its input
/// window is full. The samples stay in the source, so an engine that falls
/// behind catches up later.
public struct AppleLiveAudioFeeder: Sendable {
    private let source: any AppleLiveSampleSource
    private let engine: any AppleLiveSpeechEngine
    private let maxBufferSamples: Int
    private let pollInterval: Duration
    private let isCurrent: @Sendable () -> Bool
    private let shouldStop: @Sendable () -> Bool
    private let takeEnd: @Sendable () -> Int?
    private let willFeed: @Sendable (Int) -> Void
    private let onTermination: @Sendable (AppleLiveTermination) -> Void

    /// - Parameters:
    ///   - takeEnd: the number of samples of the take once it has stopped, and
    ///     `nil` while it still records.
    ///   - willFeed: told how many samples the engine is about to have been
    ///     handed.
    public init(
        source: any AppleLiveSampleSource,
        engine: any AppleLiveSpeechEngine,
        maxBufferSamples: Int = WAVSpec.sampleRate / 2,
        pollInterval: Duration = .milliseconds(50),
        isCurrent: @escaping @Sendable () -> Bool = { true },
        shouldStop: @escaping @Sendable () -> Bool = { false },
        takeEnd: @escaping @Sendable () -> Int? = { nil },
        willFeed: @escaping @Sendable (Int) -> Void = { _ in },
        onTermination: @escaping @Sendable (AppleLiveTermination) -> Void = { _ in }
    ) {
        self.source = source
        self.engine = engine
        self.maxBufferSamples = max(1, maxBufferSamples)
        self.pollInterval = pollInterval
        self.isCurrent = isCurrent
        self.shouldStop = shouldStop
        self.takeEnd = takeEnd
        self.willFeed = willFeed
        self.onTermination = onTermination
    }

    /// Runs until the whole of a stopped take is in or the session is
    /// invalidated.
    ///
    /// - Returns: how many samples the engine accepted.
    @discardableResult
    public func run() async throws -> Int {
        var cursor = 0
        while true {
            try Task.checkCancellation()
            guard !shouldStop() else { return cursor }
            guard isCurrent() else {
                onTermination(.cancelled)
                return cursor
            }
            let end = takeEnd()
            let available = min(source.sampleCount, end ?? .max)
            if cursor < available {
                let upper = min(cursor + maxBufferSamples, available)
                let chunk = source.samples(in: cursor..<upper)
                if !chunk.isEmpty {
                    willFeed(cursor + chunk.count)
                    try await engine.feed(chunk)
                    cursor += chunk.count
                    continue
                }
            }
            if end != nil { return cursor }
            try await Task.sleep(for: pollInterval)
        }
    }
}

/// One owner of the app's reservation of a speech asset.
///
/// A preview and a one-shot transcribe of the same locale overlap on a normal
/// stop. `AssetInventory.reserve` refuses a second reservation and `release`
/// removes the app's reservation altogether, so the owner counts its users and
/// only calls the system when the last one ends.
public actor AppleSpeechAssets {
    /// The system calls, behind a seam so the counting can be tested without Speech.
    public struct Inventory: Sendable {
        public var reserve: @Sendable (Locale) async throws -> Bool
        public var release: @Sendable (Locale) async -> Bool

        public init(
            reserve: @escaping @Sendable (Locale) async throws -> Bool,
            release: @escaping @Sendable (Locale) async -> Bool
        ) {
            self.reserve = reserve
            self.release = release
        }

        public static let live = Inventory(
            reserve: { locale in
                guard #available(macOS 26.0, *) else { return false }
                return try await AssetInventory.reserve(locale: locale)
            },
            release: { locale in
                guard #available(macOS 26.0, *) else { return false }
                return await AssetInventory.release(reservedLocale: locale)
            }
        )
    }

    /// One user's claim on a locale.
    public struct Token: Sendable, Equatable {
        public let id: UUID
        public let locale: Locale

        public init(id: UUID, locale: Locale) {
            self.id = id
            self.locale = locale
        }
    }

    public static let shared = AppleSpeechAssets(inventory: .live)

    private struct ReserveTransition {
        let id: UUID
        let task: Task<Void, Error>
    }

    private struct ReleaseTransition {
        let id: UUID
        let task: Task<Void, Never>
    }

    private let inventory: Inventory
    private let acquireObserver: @Sendable () -> Void
    private let reserveCompletionObserver: @Sendable (Token) async -> Void
    private var users: [String: Int] = [:]
    private var tokens: Set<UUID> = []
    private var reserving: [String: ReserveTransition] = [:]
    private var releasing: [String: ReleaseTransition] = [:]

    public init(inventory: Inventory) {
        self.init(
            inventory: inventory,
            acquireObserver: {},
            reserveCompletionObserver: { _ in }
        )
    }

    init(
        inventory: Inventory,
        acquireObserver: @escaping @Sendable () -> Void,
        reserveCompletionObserver: @escaping @Sendable (Token) async -> Void = { _ in }
    ) {
        self.inventory = inventory
        self.acquireObserver = acquireObserver
        self.reserveCompletionObserver = reserveCompletionObserver
    }

    public func userCount(for locale: Locale) -> Int {
        users[locale.identifier] ?? 0
    }

    /// Adds a user of a locale, reserving the asset with the system on first use.
    public func acquire(locale: Locale) async throws -> Token {
        let key = locale.identifier
        let token = Token(id: UUID(), locale: locale)
        acquireObserver()
        while true {
            if let inFlight = reserving[key] {
                do {
                    try await inFlight.task.value
                } catch {
                    clearReserving(key, id: inFlight.id)
                    throw error
                }
                clearReserving(key, id: inFlight.id)
                continue
            }
            if (users[key] ?? 0) > 0 {
                users[key, default: 0] += 1
                tokens.insert(token.id)
                return token
            }
            if let inFlight = releasing[key] {
                await inFlight.task.value
                clearReleasing(key, id: inFlight.id)
                continue
            }
            let id = UUID()
            let observer = reserveCompletionObserver
            let task = Task {
                _ = try await inventory.reserve(locale)
                completeReserve(key: key, token: token, id: id)
                await observer(token)
            }
            reserving[key] = ReserveTransition(id: id, task: task)
            do {
                try await task.value
            } catch {
                clearReserving(key, id: id)
                throw error
            }
            guard tokens.contains(token.id) else { continue }
            return token
        }
    }

    /// Removes a user and releases the system reservation after the last one.
    public func release(_ token: Token) async {
        guard tokens.remove(token.id) != nil else { return }
        let key = token.locale.identifier
        if let inFlight = reserving[key] {
            try? await inFlight.task.value
            clearReserving(key, id: inFlight.id)
        }
        let remaining = max(0, (users[key] ?? 1) - 1)
        guard remaining == 0 else {
            users[key] = remaining
            return
        }
        users.removeValue(forKey: key)
        let id = UUID()
        let task = Task {
            _ = await inventory.release(token.locale)
        }
        releasing[key] = ReleaseTransition(id: id, task: task)
        await task.value
        clearReleasing(key, id: id)
    }

    private func completeReserve(key: String, token: Token, id: UUID) {
        users[key, default: 0] += 1
        tokens.insert(token.id)
        clearReserving(key, id: id)
    }

    private func clearReserving(_ key: String, id: UUID) {
        guard reserving[key]?.id == id else { return }
        reserving.removeValue(forKey: key)
    }

    private func clearReleasing(_ key: String, id: UUID) {
        guard releasing[key]?.id == id else { return }
        releasing.removeValue(forKey: key)
    }
}

public enum AppleLiveError: Error, Sendable, Equatable {
    case localeUnavailable
    case formatUnavailable
    case assetUnavailable
    case notStarted
    case inputClosed
    case stalled
}

private final class AppleLiveTerminationRelay: @unchecked Sendable {
    private let box = AppleLiveBox<(@Sendable (AppleLiveTermination) -> Void)?>(nil)
    private let reported = AppleLiveBox(false)

    /// Whether anything has ended the session, known on the turn it was said.
    var hasReported: Bool { reported.get() }

    func install(_ handler: @escaping @Sendable (AppleLiveTermination) -> Void) {
        box.set(handler)
    }

    func send(_ reason: AppleLiveTermination) {
        reported.set(true)
        box.get()?(reason)
    }
}

/// Opens once, and lets through everyone who was waiting or comes later.
/// `@unchecked Sendable` because the lock guards both stored properties.
private final class AppleLiveLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.resume() }
    }
}

/// The first of the answers a stop waits for: whether the session finished, or
/// `nil` when the stop stops waiting.
/// `@unchecked Sendable` because the lock guards both stored properties.
private final class AppleLiveFirstAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: Bool??
    private var waiter: CheckedContinuation<Bool?, Never>?

    func give(_ value: Bool?) {
        lock.lock()
        guard answer == nil else {
            lock.unlock()
            return
        }
        answer = .some(value)
        let waiting = waiter
        waiter = nil
        lock.unlock()
        waiting?.resume(returning: value)
    }

    func value() async -> Bool? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let answer {
                lock.unlock()
                continuation.resume(returning: answer)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }
}

/// A streaming session for one take.
///
/// It turns the take's samples into volatile and final results while the take
/// records and keeps the words in its ``transcript``. A stop finishes it: the
/// rest of the take goes in, the input closes and the last results come out.
@available(macOS 26.0, *)
public actor AppleSpeechLiveSession: AppleLiveSessionControlling {
    private let engine: any AppleLiveSpeechEngine
    private let assets: AppleSpeechAssets
    private let suppliedLocale: Locale?
    private let onResult: @Sendable (AppleLiveSpeechResult) -> Void
    private let onTermination: @Sendable (AppleLiveTermination) -> Void
    private var token: AppleSpeechAssets.Token?
    private var feederTask: Task<Int, Never>?
    private var cancelled = false
    private var terminationStarted = false
    private var finished = false
    private let relay = AppleLiveTerminationRelay()
    private let takeEnd = AppleLiveBox<Int?>(nil)
    private let started = AppleLiveLatch()
    private let feeder: AppleLiveAudioFeeder
    public nonisolated let transcript: AppleLiveTranscript

    public init(
        engine: any AppleLiveSpeechEngine,
        source: any AppleLiveSampleSource,
        isCurrent: @escaping @Sendable () -> Bool,
        suppliedLocale: Locale? = nil,
        assets: AppleSpeechAssets = .shared,
        transcript: AppleLiveTranscript = AppleLiveTranscript(),
        onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
        onTermination: @escaping @Sendable (AppleLiveTermination) -> Void
    ) {
        self.engine = engine
        self.assets = assets
        self.suppliedLocale = suppliedLocale
        self.onResult = onResult
        self.transcript = transcript
        self.onTermination = onTermination
        self.feeder = AppleLiveAudioFeeder(
            source: source,
            engine: engine,
            isCurrent: isCurrent,
            takeEnd: { [takeEnd] in takeEnd.get() },
            willFeed: { transcript.willFeed(upTo: $0) },
            onTermination: { [relay] reason in relay.send(reason) }
        )
    }

    /// Resolves the locale, holds the asset, prepares the engine and starts the feeder.
    public func start(localeIdentifier: String) async throws {
        defer { started.open() }
        guard !cancelled, !finished else { return }
        relay.install { [weak self] reason in
            Task { await self?.terminate(reason) }
        }
        let locale: Locale
        if let suppliedLocale {
            locale = suppliedLocale
        } else if let resolved = await AppleSpeechProvider.resolvedLocale(identifier: localeIdentifier) {
            locale = resolved
        } else {
            throw AppleLiveError.localeUnavailable
        }
        guard !cancelled, !finished else { return }

        let claim = try await assets.acquire(locale: locale)
        guard !cancelled, !finished else {
            await assets.release(claim)
            return
        }
        token = claim
        do {
            try await engine.start(
                locale: locale,
                onResult: { [transcript, onResult] result in
                    transcript.record(result)
                    onResult(result)
                },
                onFailure: { [relay] _ in relay.send(.analyzer) }
            )
        } catch {
            await releaseClaim()
            guard !cancelled, !finished else { return }
            throw error
        }
        guard !cancelled, !finished else {
            await engine.cancelAndFinishNow()
            await releaseClaim()
            return
        }
        feederTask = Task.detached(priority: .userInitiated) { [feeder, relay] in
            do {
                return try await feeder.run()
            } catch let error as AppleLiveError {
                switch error {
                case .inputClosed: relay.send(.cancelled)
                case .stalled: relay.send(.stalled)
                default: relay.send(.feed)
                }
            } catch {
                relay.send(.feed)
            }
            return 0
        }
    }

    public nonisolated func finish(
        sampleCount: Int,
        deadline: @escaping @Sendable () async -> Void
    ) async -> AppleLiveFinish {
        // Unstructured tasks, so that neither an engine that never returns nor
        // one that ignores a cancel can hold the stop.
        let first = AppleLiveFirstAnswer()
        Task { first.give(await self.finishThrough(sampleCount)) }
        let clock = Task {
            await deadline()
            first.give(nil)
        }
        let completed = await withTaskCancellationHandler {
            await first.value()
        } onCancel: {
            first.give(nil)
        }
        clock.cancel()
        if completed != true {
            Task.detached(priority: .utility) { await self.cancelAndFinishNow() }
        }
        let held = transcript.snapshot()
        let outcome: AppleLiveFinish.Outcome = if held.isIrregular {
            .irregular
        } else {
            switch completed {
            case true?: .finished
            case false?: .failed
            case nil: .deadline
            }
        }
        return AppleLiveFinish(
            outcome: outcome,
            text: held.text,
            coveredSamples: outcome == .finished ? sampleCount : min(held.samples, sampleCount),
            finals: held.finals,
            longestGapSamples: held.longestGapSamples
        )
    }

    /// Whether the whole take went in and the last result came out.
    private func finishThrough(_ sampleCount: Int) async -> Bool {
        takeEnd.set(sampleCount)
        await started.wait()
        guard !cancelled, let feederTask else { return false }
        let fed = await feederTask.value
        guard !cancelled, !relay.hasReported, fed >= sampleCount else { return false }
        do {
            try await engine.finishAndWait()
        } catch {
            return false
        }
        guard !cancelled, !relay.hasReported else { return false }
        finished = true
        transcript.finishedWithoutError()
        releaseClaimLater()
        return true
    }

    /// Closes the input sequence now, without waiting for the analyzer.
    public nonisolated func finishInputNow() {
        engine.finishInput()
    }

    /// Ends the analyzer and releases the asset.
    public func cancelAndFinishNow() async {
        guard !cancelled, !finished else { return }
        cancelled = true
        feederTask?.cancel()
        await engine.cancelAndFinishNow()
        await releaseClaim()
        finished = true
    }

    private func terminate(_ reason: AppleLiveTermination) async {
        guard !terminationStarted, !cancelled, !finished else { return }
        terminationStarted = true
        onTermination(reason)
        await cancelAndFinishNow()
    }

    /// Gives the asset back without holding the stop for it.
    private func releaseClaimLater() {
        guard let token else { return }
        self.token = nil
        Task { [assets] in await assets.release(token) }
    }

    private func releaseClaim() async {
        guard let token else { return }
        self.token = nil
        await assets.release(token)
    }
}

/// The production engine: one analyzer, one transcriber, one input sequence.
private final class AppleLiveBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

@available(macOS 26.0, *)
public final class AppleSpeechStreamingEngine: AppleLiveSpeechEngine, @unchecked Sendable {
    /// The preset every live session uses.
    public static let preset: SpeechTranscriber.Preset = .transcription

    /// Without fastResults the analyzer held all results until about 4 s of audio; with it, first text arrived at about 1.2 s and updates about once per second.
    public static let reportingOptions: Set<SpeechTranscriber.ReportingOption> =
        preset.reportingOptions.union([.volatileResults, .fastResults])

    private let inputQueue = AppleLiveInputQueue<AnalyzerInput>(limit: 10)
    private let analyzerBox = AppleLiveBox<SpeechAnalyzer?>(nil)
    private let formatBox = AppleLiveBox<AVAudioFormat?>(nil)
    private let handlerBox = AppleLiveBox<(@Sendable (AppleLiveSpeechResult) -> Void)?>(nil)
    private let tasksBox = AppleLiveBox<(collecting: Task<Void, Never>?, analysis: Task<Void, Never>?)>((nil, nil))

    public init() {}

    public func start(
        locale: Locale,
        onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void
    ) async throws {
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: Self.preset.transcriptionOptions,
            reportingOptions: Self.reportingOptions,
            attributeOptions: Self.preset.attributeOptions
        )
        guard let format = Self.audioFormat() else {
            throw AppleLiveError.formatUnavailable
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        analyzerBox.set(analyzer)
        formatBox.set(format)
        handlerBox.set(onResult)

        try await analyzer.prepareToAnalyze(in: format)

        let results = transcriber.results
        let collecting = Task { [weak self] in
            do {
                for try await result in results {
                    guard let self, let handler = self.currentHandler() else { return }
                    handler(AppleLiveSpeechResult(
                        text: String(result.text.characters),
                        isFinal: result.isFinal,
                        range: AppleLiveAudioRange(
                            start: result.range.start.seconds,
                            duration: result.range.duration.seconds
                        ),
                        finalizedThrough: result.resultsFinalizationTime.seconds
                    ))
                }
            } catch {
                guard !Task.isCancelled else { return }
                onFailure(error)
            }
        }
        let input = inputQueue
        let analysis = Task {
            do {
                try await analyzer.start(inputSequence: input)
            } catch {
                guard !Task.isCancelled else { return }
                onFailure(error)
            }
        }
        tasksBox.set((collecting, analysis))
    }

    public func feed(_ samples: [Int16]) async throws {
        guard let format = currentFormat() else { throw AppleLiveError.notStarted }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ), let channel = buffer.int16ChannelData?[0] else {
            throw AppleLiveError.formatUnavailable
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() {
            channel[index] = sample
        }
        switch await inputQueue.yield(AnalyzerInput(buffer: buffer)) {
        case .enqueued:
            return
        case .closed:
            throw AppleLiveError.inputClosed
        case .stalled:
            throw AppleLiveError.stalled
        }
    }

    public func finishAndWait() async throws {
        guard let analyzer = currentAnalyzer() else { throw AppleLiveError.notStarted }
        let tasks = tasksBox.get()
        // The analyzer has to have taken the input sequence before it can be
        // asked to finish through its end.
        if let analysis = tasks.analysis { await analysis.value }
        inputQueue.finishAfterQueued()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        if let collecting = tasks.collecting { await collecting.value }
        handlerBox.set(nil)
    }

    public func finishInput() {
        inputQueue.finish()
    }

    public func cancelAndFinishNow() async {
        finishInput()
        guard let analyzer = currentAnalyzer() else { return }
        await analyzer.cancelAndFinishNow()
        let tasks = tasksBox.get()
        tasks.collecting?.cancel()
        tasks.analysis?.cancel()
        if let collecting = tasks.collecting { _ = await collecting.value }
        if let analysis = tasks.analysis { _ = await analysis.value }
        handlerBox.set(nil)
        tasksBox.set((nil, nil))
    }

    private func currentHandler() -> (@Sendable (AppleLiveSpeechResult) -> Void)? {
        handlerBox.get()
    }

    private func currentFormat() -> AVAudioFormat? {
        formatBox.get()
    }

    private func currentAnalyzer() -> SpeechAnalyzer? {
        analyzerBox.get()
    }

    private static func audioFormat() -> AVAudioFormat? {
        AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(WAVSpec.sampleRate),
            channels: AVAudioChannelCount(WAVSpec.channels),
            interleaved: false
        )
    }
}

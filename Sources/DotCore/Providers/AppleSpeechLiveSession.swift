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

    /// Whether this range and another share any audio.
    public func overlaps(_ other: AppleLiveAudioRange) -> Bool {
        let end = start + max(0, duration)
        let otherEnd = other.start + max(0, other.duration)
        if duration <= 0, other.duration <= 0 { return start == other.start }
        return start < otherEnd && other.start < end
    }
}

/// One result from the live transcriber, without any Speech type.
public struct AppleLiveSpeechResult: Sendable {
    public let text: String
    public let isFinal: Bool
    public let range: AppleLiveAudioRange

    public init(text: String, isFinal: Bool, range: AppleLiveAudioRange) {
        self.text = text
        self.isFinal = isFinal
        self.range = range
    }
}

/// What the HUD may show for a take: finished phrases and the newest volatile one.
///
/// A volatile result is a revision of the phrase it covers. A final result
/// replaces that phrase once and stays in the finished list. The value never
/// decides when a result may be published; the app owns that gate.
public struct AppleLivePreviewText: Equatable, Sendable {
    private struct Phrase: Equatable, Sendable {
        let text: String
        let range: AppleLiveAudioRange
    }

    private var finalized: [String] = []
    private var volatile: Phrase?

    public init() {}

    /// Applies one result and returns the text the HUD should show.
    public mutating func applying(_ result: AppleLiveSpeechResult) -> String {
        apply(result)
        return displayText
    }

    /// Applies one result.
    public mutating func apply(_ result: AppleLiveSpeechResult) {
        let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if result.isFinal {
            if let volatile, result.range.overlaps(volatile.range) {
                self.volatile = nil
            }
            finalized.append(trimmed)
        } else {
            volatile = Phrase(text: trimmed, range: result.range)
        }
    }

    /// The joined text for the card.
    public var displayText: String {
        let pieces = finalized + (volatile.map { [$0.text] } ?? [])
        return TranscriptLedger.join(pieces)
    }
}

/// Serializes changes to the display text when results arrive off the main actor.
public final class AppleLivePreviewAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var text = AppleLivePreviewText()

    public init() {}

    /// Applies a result and returns the text to publish on the main actor.
    public func apply(_ result: AppleLiveSpeechResult) -> String {
        lock.lock()
        defer { lock.unlock() }
        return text.applying(result)
    }
}

/// A flag the feeder reads off the main actor to see whether its take still owns the preview.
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

/// The speech engine behind the preview. The production conformance owns
/// `SpeechAnalyzer`; tests use one that records what it was fed and emits
/// scripted results.
public protocol AppleLiveSpeechEngine: Sendable {
    func start(
        locale: Locale,
        onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void
    ) async throws
    func feed(_ samples: [Int16]) async throws
    /// Closes the input sequence without waiting for the analyzer.
    func finishInput()
    func cancelAndFinishNow() async
}

/// Why a preview ended before the stop delivered the take.
public enum AppleLiveTermination: String, Sendable, Equatable {
    case cancelled
    case feed
    case overflow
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

    public func finish() {
        state.finish()
    }
}

/// Ends a preview without waiting on the speech engine.
public protocol AppleLiveSessionControlling: Sendable {
    func finishInputNow()
    func cancelAndFinishNow() async
}

/// Feeds one continuous range of a take to the engine from a serial worker.
///
/// The cursor only moves by the samples the engine accepted, so a buffer that
/// was appended while an earlier buffer was being fed is picked up at its own
/// offset. There are no gaps and no repeats. The engine suspends when its input
/// window is full; if the source runs more than ten seconds ahead of the feeder,
/// the preview ends instead of dropping audio.
public struct AppleLiveAudioFeeder: Sendable {
    private let source: any AppleLiveSampleSource
    private let engine: any AppleLiveSpeechEngine
    private let maxBufferSamples: Int
    private let maxQueuedSamples: Int
    private let pollInterval: Duration
    private let isCurrent: @Sendable () -> Bool
    private let shouldStop: @Sendable () -> Bool
    private let onTermination: @Sendable (AppleLiveTermination) -> Void

    public init(
        source: any AppleLiveSampleSource,
        engine: any AppleLiveSpeechEngine,
        maxBufferSamples: Int = WAVSpec.sampleRate / 2,
        maxQueuedSamples: Int = WAVSpec.sampleRate * 10,
        pollInterval: Duration = .milliseconds(50),
        isCurrent: @escaping @Sendable () -> Bool = { true },
        shouldStop: @escaping @Sendable () -> Bool = { false },
        onTermination: @escaping @Sendable (AppleLiveTermination) -> Void = { _ in }
    ) {
        self.source = source
        self.engine = engine
        self.maxBufferSamples = max(1, maxBufferSamples)
        self.maxQueuedSamples = max(maxQueuedSamples, self.maxBufferSamples)
        self.pollInterval = pollInterval
        self.isCurrent = isCurrent
        self.shouldStop = shouldStop
        self.onTermination = onTermination
    }

    /// Runs until the take ends, the preview is invalidated, or the source runs ahead.
    public func run() async throws {
        var cursor = 0
        while true {
            try Task.checkCancellation()
            guard !shouldStop() else { return }
            guard isCurrent() else {
                onTermination(.cancelled)
                return
            }
            let available = source.sampleCount
            if available - cursor > maxQueuedSamples {
                onTermination(.overflow)
                return
            }
            if cursor < available {
                let upper = min(cursor + maxBufferSamples, available)
                let chunk = source.samples(in: cursor..<upper)
                if !chunk.isEmpty {
                    cursor += chunk.count
                    try await engine.feed(chunk)
                    continue
                }
            }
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

    func install(_ handler: @escaping @Sendable (AppleLiveTermination) -> Void) {
        box.set(handler)
    }

    func send(_ reason: AppleLiveTermination) {
        box.get()?(reason)
    }
}

/// A streaming session for one take.
///
/// It has no say in delivery: it turns the take's samples into volatile and
/// final results, and the app decides which of those may reach the card.
@available(macOS 26.0, *)
public actor AppleSpeechLiveSession: AppleLiveSessionControlling {
    private let engine: any AppleLiveSpeechEngine
    private let assets: AppleSpeechAssets
    private let suppliedLocale: Locale?
    private let onResult: @Sendable (AppleLiveSpeechResult) -> Void
    private let onTermination: @Sendable (AppleLiveTermination) -> Void
    private var token: AppleSpeechAssets.Token?
    private var feederTask: Task<Void, Never>?
    private var cancelled = false
    private var terminationStarted = false
    private var finishing = false
    private var finished = false
    private let relay = AppleLiveTerminationRelay()

    public nonisolated let engineHandle: any AppleLiveSessionControlling

    public init(
        engine: any AppleLiveSpeechEngine,
        source: any AppleLiveSampleSource,
        isCurrent: @escaping @Sendable () -> Bool,
        suppliedLocale: Locale? = nil,
        assets: AppleSpeechAssets = .shared,
        onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
        onTermination: @escaping @Sendable (AppleLiveTermination) -> Void
    ) {
        self.engine = engine
        self.assets = assets
        self.suppliedLocale = suppliedLocale
        self.onResult = onResult
        self.onTermination = onTermination
        self.engineHandle = EngineHandle(engine: engine)
        self.feeder = AppleLiveAudioFeeder(
            source: source,
            engine: engine,
            isCurrent: isCurrent,
            onTermination: { [relay] reason in relay.send(reason) }
        )
    }

    private let feeder: AppleLiveAudioFeeder

    /// Resolves the locale, holds the asset, prepares the engine and starts the feeder.
    public func start(localeIdentifier: String) async throws {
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
                onResult: onResult,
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
                try await feeder.run()
            } catch let error as AppleLiveError {
                switch error {
                case .inputClosed: relay.send(.cancelled)
                case .stalled: relay.send(.stalled)
                default: relay.send(.feed)
                }
            } catch {
                relay.send(.feed)
            }
        }
    }

    /// Closes the input sequence now, without waiting for the analyzer.
    public nonisolated func finishInputNow() {
        engineHandle.finishInputNow()
    }

    /// Ends the analyzer and releases the asset.
    public func cancelAndFinishNow() async {
        cancelled = true
        terminationStarted = true
        guard !finished, !finishing else { return }
        finishing = true
        feederTask?.cancel()
        await engine.cancelAndFinishNow()
        await releaseClaim()
        finished = true
    }

    private func terminate(_ reason: AppleLiveTermination) async {
        guard !terminationStarted, !finished else { return }
        terminationStarted = true
        cancelled = true
        feederTask?.cancel()
        onTermination(reason)
        await cancelAndFinishNow()
    }

    private func releaseClaim() async {
        guard let token else { return }
        self.token = nil
        await assets.release(token)
    }

    /// The nonisolated handle the main actor uses to close input synchronously.
    private final class EngineHandle: AppleLiveSessionControlling, @unchecked Sendable {
        private let engine: any AppleLiveSpeechEngine

        init(engine: any AppleLiveSpeechEngine) {
            self.engine = engine
        }

        func finishInputNow() {
            engine.finishInput()
        }

        func cancelAndFinishNow() async {
            await engine.cancelAndFinishNow()
        }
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
    /// The preset every live preview uses.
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
                        )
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

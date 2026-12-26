import XCTest
@testable import DotCore

/// A stop finishes the session that already ran.
@available(macOS 26.0, *)
final class AppleLiveSessionFinishTests: XCTestCase {
    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func get() -> Value { lock.withLock { value } }
        func set(_ newValue: Value) { lock.withLock { value = newValue } }
        @discardableResult
        func update(_ change: (inout Value) -> Void) -> Value {
            lock.withLock {
                change(&value)
                return value
            }
        }
    }

    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if open {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        func release() {
            lock.lock()
            open = true
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in pending { waiter.resume() }
        }

        var hasWaiter: Bool { lock.withLock { !waiters.isEmpty } }
    }

    private final class Source: AppleLiveSampleSource, @unchecked Sendable {
        private let box = Box<[Int16]>([])
        init(seconds: Double) { box.set([Int16](repeating: 1, count: Int(seconds * 16_000))) }
        var sampleCount: Int { box.get().count }
        func samples(in range: Range<Int>) -> [Int16] {
            Array(box.get()[range.clamped(to: 0..<box.get().count)])
        }
        func append(seconds: Double) {
            box.update { $0 += [Int16](repeating: 2, count: Int(seconds * 16_000)) }
        }
    }

    private final class Engine: AppleLiveSpeechEngine, @unchecked Sendable {
        let fed = Box(0)
        /// What the engine had been fed when the input was closed for a finish.
        let fedAtFinish = Box<Int?>(nil)
        let cancels = Box(0)
        let startGate: Gate?
        let finishGate: Gate?
        /// Whether a cancel ends a held finish, as the real analyzer's does.
        let cancelEndsFinish: Bool
        private let handler = Box<(@Sendable (AppleLiveSpeechResult) -> Void)?>(nil)
        private let failure = Box<(@Sendable (Error) -> Void)?>(nil)
        let onFinish = Box<(@Sendable () -> Void)?>(nil)

        init(startGate: Gate? = nil, finishGate: Gate? = nil, cancelEndsFinish: Bool = false) {
            self.startGate = startGate
            self.finishGate = finishGate
            self.cancelEndsFinish = cancelEndsFinish
        }

        func start(
            locale: Locale,
            onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
            onFailure: @escaping @Sendable (Error) -> Void
        ) async throws {
            handler.set(onResult)
            failure.set(onFailure)
            await startGate?.wait()
        }

        func feed(_ samples: [Int16]) async throws { fed.update { $0 += samples.count } }

        func finishAndWait() async throws {
            fedAtFinish.set(fed.get())
            await finishGate?.wait()
            onFinish.get()?()
        }

        func finishInput() {}

        func cancelAndFinishNow() async {
            cancels.update { $0 += 1 }
            if cancelEndsFinish { finishGate?.release() }
        }

        func emit(_ text: String, final: Bool, _ start: Double, _ end: Double) {
            handler.get()?(AppleLiveSpeechResult(
                text: text,
                isFinal: final,
                range: AppleLiveAudioRange(start: start, duration: end - start),
                finalizedThrough: final ? end : start
            ))
        }

        func fail() { failure.get()?(ProviderError.transport("analyzer failed")) }
    }

    private func session(_ engine: Engine, _ source: Source) -> AppleSpeechLiveSession {
        AppleSpeechLiveSession(
            engine: engine,
            source: source,
            isCurrent: { true },
            suppliedLocale: Locale(identifier: "en_US"),
            assets: AppleSpeechAssets(inventory: AppleSpeechAssets.Inventory(
                reserve: { _ in true },
                release: { _ in true }
            )),
            onResult: { _ in },
            onTermination: { _ in }
        )
    }

    /// Waits for a condition another task brings about, yielding between looks.
    private func until(_ what: String, _ done: @escaping @Sendable () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !done() {
            guard ContinuousClock.now < deadline else {
                XCTFail("timed out: \(what)")
                throw CancellationError()
            }
            await Task.yield()
        }
    }

    /// A deadline that only a test ends.
    private static func deadline(_ gate: Gate) -> @Sendable () async -> Void { { await gate.wait() } }

    private static let never: @Sendable () async -> Void = { await Gate().wait() }

    func testAStopFeedsTheRestOfTheTakeAndKeepsEveryWord() async throws {
        let engine = Engine()
        let source = Source(seconds: 3)
        let session = session(engine, source)
        try await session.start(localeIdentifier: "en_US")
        try await until("the take was fed") { engine.fed.get() == 48_000 }
        engine.emit("one", final: true, 0, 2)
        engine.onFinish.set { engine.emit("two", final: true, 2.5, 3.4) }
        source.append(seconds: 0.5)

        let finish = await session.finish(sampleCount: source.sampleCount, deadline: Self.never)

        XCTAssertEqual(engine.fedAtFinish.get(), 56_000, "the input closed before the whole take was in")
        XCTAssertEqual(finish.outcome, .finished)
        XCTAssertEqual(finish.text, "one two")
        XCTAssertEqual(finish.coveredSamples, 56_000)
        XCTAssertEqual(finish.finals, 2)
    }

    func testAHungFinishGivesUpAtTheDeadlineAndKeepsTheConfirmedWords() async throws {
        let finishGate = Gate()
        let deadlineGate = Gate()
        let engine = Engine(finishGate: finishGate)
        let source = Source(seconds: 3)
        let session = session(engine, source)
        try await session.start(localeIdentifier: "en_US")
        try await until("the take was fed") { engine.fed.get() == 48_000 }
        engine.emit("confirmed", final: true, 0, 1)
        engine.emit("still open", final: false, 1, 2)

        let deadline = Self.deadline(deadlineGate)
        let finishing = Task { await session.finish(sampleCount: 48_000, deadline: deadline) }
        try await until("the finish reached the engine") { finishGate.hasWaiter }
        try await until("the stop started its clock") { deadlineGate.hasWaiter }
        deadlineGate.release()
        let finish = await finishing.value

        XCTAssertEqual(finish.outcome, .deadline)
        XCTAssertEqual(finish.text, "confirmed")
        XCTAssertEqual(finish.coveredSamples, 16_000)
        try await until("the hung engine was cancelled") { engine.cancels.get() == 1 }
        finishGate.release()
    }

    func testAStopWhileTheSessionIsStillStartingFinishesIt() async throws {
        let startGate = Gate()
        let engine = Engine(startGate: startGate)
        let source = Source(seconds: 1)
        let session = session(engine, source)
        let starting = Task { try await session.start(localeIdentifier: "en_US") }
        try await until("the engine is starting") { startGate.hasWaiter }
        engine.onFinish.set { engine.emit("yes", final: true, 0, 1) }

        let never = Self.never
        let finishing = Task { await session.finish(sampleCount: 16_000, deadline: never) }
        startGate.release()
        let finish = await finishing.value
        try await starting.value

        XCTAssertEqual(finish.outcome, .finished)
        XCTAssertEqual(finish.text, "yes")
        XCTAssertEqual(engine.fedAtFinish.get(), 16_000)
    }

    func testARecognizerThatDiedKeepsTheWordsItHadConfirmed() async throws {
        let engine = Engine()
        let source = Source(seconds: 2)
        let session = session(engine, source)
        try await session.start(localeIdentifier: "en_US")
        try await until("the take was fed") { engine.fed.get() == 32_000 }
        engine.emit("before the fault", final: true, 0, 1.5)
        engine.emit("open", final: false, 1.5, 2)
        engine.fail()
        try await until("the dead engine was cancelled") { engine.cancels.get() == 1 }

        let finish = await session.finish(sampleCount: 32_000, deadline: Self.never)

        XCTAssertEqual(finish.outcome, .failed)
        XCTAssertEqual(finish.text, "before the fault")
        XCTAssertEqual(finish.coveredSamples, 24_000)
    }

    func testCancellingWhileTheSessionFinishesEndsItAtOnce() async throws {
        let finishGate = Gate()
        let engine = Engine(finishGate: finishGate, cancelEndsFinish: true)
        let source = Source(seconds: 1)
        let session = session(engine, source)
        try await session.start(localeIdentifier: "en_US")
        let never = Self.never
        let finishing = Task { await session.finish(sampleCount: 16_000, deadline: never) }
        try await until("the finish reached the engine") { finishGate.hasWaiter }

        await session.cancelAndFinishNow()
        let finish = await finishing.value

        XCTAssertEqual(engine.cancels.get(), 1)
        XCTAssertEqual(finish.outcome, .failed)
    }

    /// A quit cancels the stop's task; the finish may not wait for an engine
    /// that does not answer.
    func testACancelledStopDoesNotWaitForAStuckEngine() async throws {
        let finishGate = Gate()
        let engine = Engine(finishGate: finishGate)
        let source = Source(seconds: 1)
        let session = session(engine, source)
        try await session.start(localeIdentifier: "en_US")
        let never = Self.never
        let finishing = Task { await session.finish(sampleCount: 16_000, deadline: never) }
        try await until("the finish reached the engine") { finishGate.hasWaiter }

        finishing.cancel()
        _ = await finishing.value

        try await until("the stuck engine was cancelled") { engine.cancels.get() == 1 }
        finishGate.release()
    }

    func testQueuedAudioIsStillHeardWhenTheInputCloses() async {
        let queue = AppleLiveInputQueue<Int>(limit: 10)
        for buffer in 0..<10 {
            let accepted = await queue.yield(buffer)
            XCTAssertEqual(accepted, .enqueued)
        }
        queue.finishAfterQueued()
        let refused = await queue.yield(99)
        XCTAssertEqual(refused, .closed)
        var heard: [Int] = []
        while let buffer = await queue.next() { heard.append(buffer) }
        XCTAssertEqual(heard, Array(0..<10))
    }

    func testAudioWaitingForRoomIsStillHeardWhenTheInputCloses() async throws {
        let parked = Box(false)
        let queue = AppleLiveInputQueue<Int>(limit: 1, onPark: { parked.set(true) })
        _ = await queue.yield(1)
        let waiting = Task { await queue.yield(2) }
        try await until("the second buffer is waiting") { parked.get() }
        queue.finishAfterQueued()
        let accepted = await waiting.value
        XCTAssertEqual(accepted, .enqueued)
        var heard: [Int] = []
        while let buffer = await queue.next() { heard.append(buffer) }
        XCTAssertEqual(heard, [1, 2])
    }

    func testASlowRecognizerCatchesUpInsteadOfGivingUp() async throws {
        let engine = Engine()
        let source = Source(seconds: 25)
        let ended = Box<AppleLiveTermination?>(nil)
        let fedAll = Box(false)
        let feeder = AppleLiveAudioFeeder(
            source: source,
            engine: engine,
            pollInterval: .milliseconds(1),
            shouldStop: {
                if engine.fed.get() >= 400_000 { fedAll.set(true) }
                return fedAll.get()
            },
            onTermination: { ended.set($0) }
        )
        try await feeder.run()
        XCTAssertNil(ended.get(), "a backlog ended the session")
        XCTAssertEqual(engine.fed.get(), 400_000)
    }
}

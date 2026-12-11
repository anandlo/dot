import Speech
import XCTest
@testable import DotCore

final class AppleSpeechLivePreviewTests: XCTestCase {
    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ value: Value) { self.value = value }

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
            guard !open else {
                lock.unlock()
                return
            }
            open = true
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in pending { waiter.resume() }
        }
    }

    private final class ExpectationSignal: @unchecked Sendable {
        let expectation: XCTestExpectation
        private let lock = NSLock()
        private var fulfilled = false

        init(_ expectation: XCTestExpectation) {
            self.expectation = expectation
        }

        func fulfill() {
            lock.lock()
            guard !fulfilled else {
                lock.unlock()
                return
            }
            fulfilled = true
            lock.unlock()
            expectation.fulfill()
        }
    }

    private final class Source: AppleLiveSampleSource, @unchecked Sendable {
        private let box = Box<[Int16]>([])

        func fill(_ count: Int) {
            box.set((0..<count).map { Int16($0 % 30_000) })
        }

        func append(_ count: Int, startingAt first: Int) {
            let current = box.get()
            box.set(current + (first..<(first + count)).map { Int16($0 % 30_000) })
        }

        var sampleCount: Int { box.get().count }

        func samples(in range: Range<Int>) -> [Int16] {
            let all = box.get()
            let lower = min(max(range.lowerBound, 0), all.count)
            let upper = min(max(range.upperBound, lower), all.count)
            guard lower < upper else { return [] }
            return Array(all[lower..<upper])
        }
    }

    private final class Engine: AppleLiveSpeechEngine, @unchecked Sendable {
        private let handlerBox = Box<(@Sendable (AppleLiveSpeechResult) -> Void)?>(nil)
        private let fedBox = Box<[Int16]>([])
        private let finishedBox = Box(false)
        private let cancelledBox = Box(false)
        private let onFeed: (@Sendable ([Int16]) -> Void)?

        init(onFeed: (@Sendable ([Int16]) -> Void)? = nil) {
            self.onFeed = onFeed
        }

        func start(
            locale: Locale,
            onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
            onFailure: @escaping @Sendable (Error) -> Void
        ) async throws {
            handlerBox.set(onResult)
        }

        func feed(_ samples: [Int16]) async throws {
            let before = fedBox.get()
            fedBox.set(before + samples)
            onFeed?(samples)
        }

        func finishInput() { finishedBox.set(true) }

        func cancelAndFinishNow() async { cancelledBox.set(true) }

        func emit(_ text: String, isFinal: Bool, start: Double, duration: Double) {
            handlerBox.get()?(AppleLiveSpeechResult(
                text: text,
                isFinal: isFinal,
                range: AppleLiveAudioRange(start: start, duration: duration)
            ))
        }

        var fed: [Int16] { fedBox.get() }
        var didFinishInput: Bool { finishedBox.get() }
        var didCancel: Bool { cancelledBox.get() }
    }

    private final class FailingEngine: AppleLiveSpeechEngine, @unchecked Sendable {
        private let failureBox = Box<(@Sendable (Error) -> Void)?>(nil)
        private let countBox = Box(0)

        func start(
            locale: Locale,
            onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
            onFailure: @escaping @Sendable (Error) -> Void
        ) async throws {
            failureBox.set(onFailure)
        }

        func feed(_ samples: [Int16]) async throws {
            let count = countBox.get() + 1
            countBox.set(count)
            if count == 2 {
                failureBox.get()?(ProviderError.transport("analyzer failed"))
            }
        }

        func finishInput() {}
        func cancelAndFinishNow() async {}

        var fedCount: Int { countBox.get() }
    }

    private final class FeedCountingEngine: AppleLiveSpeechEngine, @unchecked Sendable {
        private let fedBox = Box(0)
        private let onFed: (@Sendable (Int) -> Void)?

        init(onFed: (@Sendable (Int) -> Void)? = nil) {
            self.onFed = onFed
        }

        func start(
            locale: Locale,
            onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
            onFailure: @escaping @Sendable (Error) -> Void
        ) async throws {}

        func feed(_ samples: [Int16]) async throws {
            let total = fedBox.get() + samples.count
            fedBox.set(total)
            onFed?(total)
        }

        func finishInput() {}
        func cancelAndFinishNow() async {}

        var fed: Int { fedBox.get() }
    }

    private final class CancelCountingEngine: AppleLiveSpeechEngine, @unchecked Sendable {
        private let failureBox = Box<(@Sendable (Error) -> Void)?>(nil)
        private let cancelBox = Box(0)
        private let entered = Box(false)
        private let gate = Gate()
        private let enteredSignal: ExpectationSignal

        init(enteredSignal: ExpectationSignal) {
            self.enteredSignal = enteredSignal
        }

        func start(
            locale: Locale,
            onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
            onFailure: @escaping @Sendable (Error) -> Void
        ) async throws {
            failureBox.set(onFailure)
        }

        func feed(_ samples: [Int16]) async throws {}

        func finishInput() {}

        func cancelAndFinishNow() async {
            let count = cancelBox.get() + 1
            cancelBox.set(count)
            if count == 1 {
                entered.set(true)
                enteredSignal.fulfill()
                await gate.wait()
            }
        }

        func fail() {
            failureBox.get()?(ProviderError.transport("analyzer failed"))
        }

        func finishCancel() {
            gate.release()
        }

        var cancelCount: Int { cancelBox.get() }
    }

    private func result(_ text: String, final: Bool, start: Double, duration: Double) -> AppleLiveSpeechResult {
        AppleLiveSpeechResult(
            text: text,
            isFinal: final,
            range: AppleLiveAudioRange(start: start, duration: duration)
        )
    }

    func testVolatileResultsReplaceThePhraseTheyRevise() {
        var preview = AppleLivePreviewText()
        XCTAssertEqual(preview.applying(result("hello", final: false, start: 0, duration: 1)), "hello")
        XCTAssertEqual(preview.applying(result("hello there", final: false, start: 0, duration: 1)), "hello there")
        XCTAssertEqual(preview.applying(result("hello there, friend", final: false, start: 0, duration: 1)), "hello there, friend")
    }

    func testFinalResultsAppendAndClearTheVolatilePhraseTheyCover() {
        var preview = AppleLivePreviewText()
        XCTAssertEqual(preview.applying(result("first", final: false, start: 0, duration: 2)), "first")
        XCTAssertEqual(preview.applying(result("first phrase.", final: true, start: 0, duration: 2)), "first phrase.")
        XCTAssertEqual(preview.applying(result("second", final: false, start: 2, duration: 1)), "first phrase. second")
        XCTAssertEqual(preview.applying(result("second phrase.", final: true, start: 2, duration: 1)), "first phrase. second phrase.")
    }

    func testRepeatedFinalResultsAppendEachFinalPhrase() {
        var preview = AppleLivePreviewText()
        XCTAssertEqual(preview.applying(result("steady", final: false, start: 0, duration: 1)), "steady")
        XCTAssertEqual(preview.applying(result("steady words", final: true, start: 0, duration: 1)), "steady words")
        // Final results are finished statements, not revisions keyed by range, so a repeated final appends.
        XCTAssertEqual(preview.applying(result("steady words", final: true, start: 0, duration: 1)), "steady words steady words")
        XCTAssertEqual(preview.applying(result("next", final: false, start: 1, duration: 1)), "steady words steady words next")
    }

    func testEmptyResultsAddNothing() {
        var preview = AppleLivePreviewText()
        XCTAssertEqual(preview.applying(result("kept", final: false, start: 0, duration: 1)), "kept")
        XCTAssertEqual(preview.applying(result("   ", final: false, start: 0, duration: 1)), "kept")
        XCTAssertEqual(preview.applying(result("", final: true, start: 0, duration: 1)), "kept")
    }

    func testFeederCoversEverySampleOnceIncludingSamplesAppendedWhileFeeding() async throws {
        let source = Source()
        source.fill(20_000)
        let flag = AppleLivePreviewFlag(token: 7)
        let fedCount = Box(0)
        let appended = Box(false)
        let engine = Engine { chunk in
            let total = fedCount.get() + chunk.count
            fedCount.set(total)
            if !appended.get() {
                appended.set(true)
                source.append(4_000, startingAt: 20_000)
            }
            if total >= 24_000 { flag.invalidate() }
        }
        let feeder = AppleLiveAudioFeeder(
            source: source,
            engine: engine,
            maxBufferSamples: 8_000,
            maxQueuedSamples: 80_000,
            pollInterval: .milliseconds(1),
            isCurrent: { flag.matches(7) }
        )
        try await feeder.run()

        let fed = engine.fed
        XCTAssertEqual(fed.count, 24_000)
        XCTAssertEqual(fed, (0..<24_000).map { Int16($0 % 30_000) })
    }

    func testFeederEndsWhenTheSourceRunsAheadByMoreThanTenSeconds() async throws {
        let source = Source()
        source.fill(WAVSpec.sampleRate * 11)
        let ended = Box<String?>(nil)
        let feeder = AppleLiveAudioFeeder(
            source: source,
            engine: Engine(),
            pollInterval: .milliseconds(1),
            onTermination: { ended.set($0.rawValue) }
        )
        try await feeder.run()
        XCTAssertEqual(ended.get(), "overflow")
    }

    func testTwoOverlappingUsersReserveOnceAndReleaseOnlyAfterTheLastEnds() async throws {
        let counts = Box<(reserve: Int, release: Int, held: Bool)>((0, 0, false))
        let inventory = AppleSpeechAssets.Inventory(
            reserve: { _ in
                let current = counts.get()
                counts.set((current.reserve + 1, current.release, true))
                return !current.held
            },
            release: { _ in
                let current = counts.get()
                counts.set((current.reserve, current.release + 1, false))
                return true
            }
        )
        let assets = AppleSpeechAssets(inventory: inventory)
        let locale = Locale(identifier: "en_US")
        let first = try await assets.acquire(locale: locale)
        let second = try await assets.acquire(locale: locale)

        XCTAssertEqual(counts.get().reserve, 1)
        XCTAssertEqual(counts.get().release, 0)

        await assets.release(first)
        XCTAssertEqual(counts.get().reserve, 1)
        XCTAssertEqual(counts.get().release, 0)

        await assets.release(second)
        await assets.release(second)
        XCTAssertEqual(counts.get().reserve, 1)
        XCTAssertEqual(counts.get().release, 1)
    }

    func testThreeConcurrentAcquiresDuringReleaseReserveOnce() async throws {
        let releaseGate = Gate()
        let releaseEntered = ExpectationSignal(expectation(description: "release entered"))
        let allAcquiresEntered = ExpectationSignal(expectation(description: "three acquires entered"))
        let counts = Box<(reserve: Int, release: Int, acquires: Int)>((0, 0, 0))
        let assets = AppleSpeechAssets(inventory: AppleSpeechAssets.Inventory(
            reserve: { _ in
                counts.set((counts.get().reserve + 1, counts.get().release, counts.get().acquires))
                return true
            },
            release: { _ in
                counts.set((counts.get().reserve, counts.get().release + 1, counts.get().acquires))
                releaseEntered.fulfill()
                await releaseGate.wait()
                return true
            }
        ), acquireObserver: {
            let current = counts.get().acquires + 1
            counts.set((counts.get().reserve, counts.get().release, current))
            if current == 4 { allAcquiresEntered.fulfill() }
        })
        let locale = Locale(identifier: "en_US")
        let first = try await assets.acquire(locale: locale)
        let releasing = Task { await assets.release(first) }
        await fulfillment(of: [releaseEntered.expectation], timeout: 5)
        let acquires = (0..<3).map { _ in Task { try await assets.acquire(locale: locale) } }
        await fulfillment(of: [allAcquiresEntered.expectation], timeout: 5)
        XCTAssertEqual(counts.get().reserve, 1)
        releaseGate.release()
        await releasing.value
        let tokens = try await withThrowingTaskGroup(of: AppleSpeechAssets.Token.self) { group in
            for task in acquires { group.addTask { try await task.value } }
            var result: [AppleSpeechAssets.Token] = []
            for try await token in group { result.append(token) }
            return result
        }
        let userCount = await assets.userCount(for: locale)
        XCTAssertEqual(counts.get().reserve, 2, "the three waiters did not share one new reservation")
        XCTAssertEqual(userCount, 3)
        for token in tokens { await assets.release(token) }
        XCTAssertEqual(counts.get().release, 2)
    }

    func testConcurrentAcquiresDuringReserveAcceptFalseAndReserveOnce() async throws {
        let gate = Gate()
        let reserveEntered = ExpectationSignal(expectation(description: "reserve entered"))
        let counts = Box<(reserve: Int, release: Int)>((0, 0))
        let inventory = AppleSpeechAssets.Inventory(
            reserve: { _ in
                counts.set((counts.get().reserve + 1, counts.get().release))
                reserveEntered.fulfill()
                await gate.wait()
                return false
            },
            release: { _ in
                counts.set((counts.get().reserve, counts.get().release + 1))
                return true
            }
        )
        let assets = AppleSpeechAssets(inventory: inventory)
        let locale = Locale(identifier: "en_US")
        let first = Task { try await assets.acquire(locale: locale) }
        await fulfillment(of: [reserveEntered.expectation], timeout: 5)
        let second = Task { try await assets.acquire(locale: locale) }
        gate.release()
        _ = try await first.value
        _ = try await second.value
        XCTAssertEqual(counts.get().reserve, 1)
        XCTAssertEqual(counts.get().release, 0)
    }

    func testAcquireDuringReleaseWaitsForTheSystemRelease() async throws {
        let gate = Gate()
        let releaseEntered = ExpectationSignal(expectation(description: "release entered"))
        let counts = Box<(reserve: Int, release: Int)>((0, 0))
        let inventory = AppleSpeechAssets.Inventory(
            reserve: { _ in
                counts.set((counts.get().reserve + 1, counts.get().release))
                return true
            },
            release: { _ in
                counts.set((counts.get().reserve, counts.get().release + 1))
                releaseEntered.fulfill()
                await gate.wait()
                return true
            }
        )
        let assets = AppleSpeechAssets(inventory: inventory)
        let locale = Locale(identifier: "en_US")
        let first = try await assets.acquire(locale: locale)
        let second = try await assets.acquire(locale: locale)

        let releasing = Task {
            await assets.release(first)
            await assets.release(second)
        }
        await fulfillment(of: [releaseEntered.expectation], timeout: 5)
        let third = Task { try await assets.acquire(locale: locale) }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume() }
        }
        XCTAssertEqual(
            counts.get().reserve,
            1,
            "a new user reserved while the last release was still in flight"
        )
        gate.release()
        await releasing.value
        _ = try await third.value
        XCTAssertEqual(counts.get().reserve, 2, "the next 0 to 1 transition did not reserve again")
        XCTAssertEqual(counts.get().release, 1)
    }

    func testSevenSecondStartupBacklogIsFedWithoutOverflow() async throws {
        let source = Source()
        let expected = WAVSpec.sampleRate * 7
        source.fill(expected)
        let stopped = Box(false)
        let engine = FeedCountingEngine { total in
            if total >= expected { stopped.set(true) }
        }
        let ended = Box<AppleLiveTermination?>(nil)
        let feeder = AppleLiveAudioFeeder(
            source: source,
            engine: engine,
            pollInterval: .milliseconds(1),
            shouldStop: { stopped.get() },
            onTermination: { ended.set($0) }
        )
        try await feeder.run()
        XCTAssertNil(ended.get(), "a seven second startup backlog ended the preview")
        XCTAssertEqual(engine.fed, WAVSpec.sampleRate * 7)
    }

    func testFeederOnlyOverflowAfterTenSecondsRemainUnfed() async throws {
        let source = Source()
        source.fill(WAVSpec.sampleRate * 11)
        let engine = FeedCountingEngine()
        let ended = Box<AppleLiveTermination?>(nil)
        let feeder = AppleLiveAudioFeeder(
            source: source,
            engine: engine,
            pollInterval: .milliseconds(1),
            onTermination: { ended.set($0) }
        )
        try await feeder.run()
        XCTAssertEqual(ended.get(), .overflow)
    }

    @available(macOS 26.0, *)
    func testInputQueueBackpressureCapsOutstandingBuffers() async throws {
        let queue = AppleLiveInputQueue<Int>(limit: 2)
        let firstYielded = ExpectationSignal(expectation(description: "first buffer yielded"))
        let secondYielded = ExpectationSignal(expectation(description: "second buffer yielded"))
        let thirdYielded = ExpectationSignal(expectation(description: "third buffer yielded"))
        let producer = Task {
            await queue.yield(1)
            firstYielded.fulfill()
            await queue.yield(2)
            secondYielded.fulfill()
            await queue.yield(3)
            thirdYielded.fulfill()
        }
        await fulfillment(of: [firstYielded.expectation, secondYielded.expectation], timeout: 5)
        let firstOutstanding = queue.outstandingCount
        let first = await queue.next()
        await fulfillment(of: [thirdYielded.expectation], timeout: 5)
        let secondOutstanding = queue.outstandingCount
        let second = await queue.next()
        let third = await queue.next()
        XCTAssertEqual(firstOutstanding, 2)
        XCTAssertEqual(first, 1)
        XCTAssertLessThanOrEqual(secondOutstanding, 2)
        XCTAssertEqual(second, 2)
        XCTAssertEqual(third, 3)
        await producer.value
        queue.finish()
    }

    @available(macOS 26.0, *)
    func testFinishedInputQueueRejectsFurtherYields() async {
        let queue = AppleLiveInputQueue<Int>(limit: 2)
        let accepted = await queue.yield(1)
        queue.finish()
        let rejected = await queue.yield(2)
        let finishedElement = await queue.next()
        XCTAssertEqual(accepted, .enqueued)
        XCTAssertEqual(rejected, .closed)
        XCTAssertNil(finishedElement)
    }

    @available(macOS 26.0, *)
    func testAnalyzerFailureEndsTheSessionAndStopsTheFeeder() async throws {
        let engine = FailingEngine()
        let source = Source()
        source.fill(80_000)
        let ended = Box<AppleLiveTermination?>(nil)
        let endedSignal = ExpectationSignal(expectation(description: "analyzer failure ended the session"))
        let assets = AppleSpeechAssets(inventory: AppleSpeechAssets.Inventory(
            reserve: { _ in true },
            release: { _ in true }
        ))
        let session = AppleSpeechLiveSession(
            engine: engine,
            source: source,
            isCurrent: { true },
            suppliedLocale: Locale(identifier: "en_US"),
            assets: assets,
            onResult: { _ in },
            onTermination: { reason in
                ended.set(reason)
                endedSignal.fulfill()
            }
        )
        try await session.start(localeIdentifier: "en_US")
        await fulfillment(of: [endedSignal.expectation], timeout: 5)
        XCTAssertEqual(ended.get(), .analyzer)
        let countAtEnd = engine.fedCount
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume() }
        }
        XCTAssertGreaterThan(countAtEnd, 0)
        XCTAssertEqual(engine.fedCount, countAtEnd, "the feeder kept yielding after the analyzer failed")
        await session.cancelAndFinishNow()
    }

    func testReserveWaiterCannotJoinWhileReleaseIsInFlight() async throws {
        let reserveGate = Gate()
        let completionGate = Gate()
        let releaseGate = Gate()
        defer {
            reserveGate.release()
            completionGate.release()
            releaseGate.release()
        }
        let reserveEntered = ExpectationSignal(expectation(description: "reserve entered"))
        let waiterEntered = ExpectationSignal(expectation(description: "waiter entered acquire"))
        let completionReached = ExpectationSignal(expectation(description: "reserve completion reached"))
        let releaseEntered = ExpectationSignal(expectation(description: "release entered"))
        let waiterStayedParked = expectation(description: "waiter did not return during release")
        waiterStayedParked.isInverted = true
        let waiterReturned = ExpectationSignal(expectation(description: "waiter returned"))
        let completedToken = Box<AppleSpeechAssets.Token?>(nil)
        let returnedToken = Box<AppleSpeechAssets.Token?>(nil)
        let counts = Box<(reserve: Int, release: Int)>((0, 0))
        let acquires = Box<Int>(0)
        let assets = AppleSpeechAssets(
            inventory: AppleSpeechAssets.Inventory(
                reserve: { _ in
                    counts.set((counts.get().reserve + 1, counts.get().release))
                    reserveEntered.fulfill()
                    await reserveGate.wait()
                    return true
                },
                release: { _ in
                    counts.set((counts.get().reserve, counts.get().release + 1))
                    releaseEntered.fulfill()
                    await releaseGate.wait()
                    return true
                }
            ),
            acquireObserver: {
                acquires.set(acquires.get() + 1)
                if acquires.get() == 2 { waiterEntered.fulfill() }
            },
            reserveCompletionObserver: { token in
                completedToken.set(token)
                completionReached.fulfill()
                await completionGate.wait()
            }
        )
        let locale = Locale(identifier: "en_US")
        let creator = Task { try await assets.acquire(locale: locale) }
        await fulfillment(of: [reserveEntered.expectation], timeout: 5)
        let waiter = Task {
            let token = try await assets.acquire(locale: locale)
            returnedToken.set(token)
            waiterReturned.fulfill()
        }
        // The waiter has to be parked on the reservation in flight before that
        // reservation completes. Started later, it finds the reservation done
        // and joins it, which is correct and is not what this test is about.
        // `acquire` runs on the actor and calls the observer before its first
        // suspension, so once the observer has seen the waiter, the waiter is
        // waiting on the reservation that the closed reserve gate holds open.
        await fulfillment(of: [waiterEntered.expectation], timeout: 5)
        reserveGate.release()
        await fulfillment(of: [completionReached.expectation], timeout: 5)
        let firstToken = try XCTUnwrap(completedToken.get())
        let releasing = Task { await assets.release(firstToken) }
        await fulfillment(of: [releaseEntered.expectation], timeout: 5)
        completionGate.release()
        await fulfillment(of: [waiterStayedParked], timeout: 0.3)
        XCTAssertEqual(counts.get().release, 1)
        XCTAssertEqual(counts.get().reserve, 1, "the waiter joined while the release was still in flight")
        releaseGate.release()
        await fulfillment(of: [waiterReturned.expectation], timeout: 5)
        _ = try await waiter.value
        _ = try await creator.value
        let waiterToken = try XCTUnwrap(returnedToken.get())
        XCTAssertEqual(counts.get().reserve, 2, "the waiter did not make a new reservation")
        XCTAssertNotEqual(waiterToken.id, firstToken.id)
        await releasing.value
    }

    @available(macOS 26.0, *)
    func testStalledAnalyzerInputEndsPreviewAsStalled() async {
        let queue = AppleLiveInputQueue<Int>(limit: 1)
        let yielded = await queue.yield(1)
        XCTAssertEqual(yielded, .enqueued)
        let neverConsumed = await queue.yield(2)
        XCTAssertEqual(neverConsumed, .stalled)
        queue.finish()
    }

    @available(macOS 26.0, *)
    func testClosedQueueIsNotInputOverflow() async {
        let parked = ExpectationSignal(expectation(description: "second yield parked"))
        let queue = AppleLiveInputQueue<Int>(limit: 1, onPark: { parked.fulfill() })
        let first = await queue.yield(1)
        XCTAssertEqual(first, .enqueued)
        let producer = Task { await queue.yield(2) }
        await fulfillment(of: [parked.expectation], timeout: 5)
        queue.finish()
        let yielded = await producer.value
        XCTAssertEqual(yielded, .closed)
    }

    @available(macOS 26.0, *)
    func testConcurrentTerminateCancelsEngineOnce() async throws {
        let entered = ExpectationSignal(expectation(description: "cancel entered"))
        let engine = CancelCountingEngine(enteredSignal: entered)
        let assets = AppleSpeechAssets(inventory: AppleSpeechAssets.Inventory(
            reserve: { _ in true },
            release: { _ in true }
        ))
        let session = AppleSpeechLiveSession(
            engine: engine,
            source: Source(),
            isCurrent: { true },
            suppliedLocale: Locale(identifier: "en_US"),
            assets: assets,
            onResult: { _ in },
            onTermination: { _ in }
        )
        try await session.start(localeIdentifier: "en_US")
        engine.fail()
        await fulfillment(of: [entered.expectation], timeout: 5)
        async let concurrent: Void = session.cancelAndFinishNow()
        await concurrent
        engine.finishCancel()
        let count = engine.cancelCount
        XCTAssertEqual(count, 1, "the engine was cancelled more than once")
    }

    @available(macOS 26.0, *)
    func testStreamingEngineUsesVolatileAndFastReportingOptions() {
        let reporting = AppleSpeechStreamingEngine.reportingOptions
        XCTAssertTrue(reporting.contains(.volatileResults))
        XCTAssertTrue(reporting.contains(.fastResults))
        XCTAssertEqual(AppleSpeechStreamingEngine.preset, .transcription)
    }
}

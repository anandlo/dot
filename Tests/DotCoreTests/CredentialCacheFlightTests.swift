import Foundation
import XCTest

@testable import DotCore

final class CredentialCacheFlightTests: XCTestCase {
    func testACallerAdmittedBeforeACommitDoesNotReadAgain() async throws {
        let key = "a-key"
        let reads = Counter()
        let readerGate = DispatchSemaphore(value: 0)
        let hookGate = AsyncSignal()
        let admitted = AsyncSignal()
        let hookCalls = Counter()
        let cache = CredentialCache(reader: { _ in
            if reads.incrementAndGet() == 1 { readerGate.wait() }
            return .key(key)
        }, logsReads: false)
        cache.afterAdmissionForTesting = { _ in
            if hookCalls.incrementAndGet() == 2 {
                admitted.signal()
                await hookGate.wait()
            }
        }

        let first = Task { await cache.resolved(for: "probe") }
        try await waitUntil { reads.value == 1 }
        let second = Task { await cache.resolved(for: "probe") }
        await admitted.wait()
        readerGate.signal()
        let firstValue = await first.value
        hookGate.signal()
        let secondValue = await second.value

        XCTAssertEqual(reads.value, 1)
        XCTAssertEqual(firstValue, key)
        XCTAssertEqual(secondValue, key)
    }

    private func waitUntil(_ condition: @escaping () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the first read did not start")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func incrementAndGet() -> Int {
        lock.lock()
        defer { lock.unlock() }
        stored += 1
        return stored
    }
}

private final class AsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var signaled = false

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if signaled {
                lock.unlock()
                continuation.resume()
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    func signal() {
        lock.lock()
        signaled = true
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume()
    }
}

import Darwin
import DotCore
import XCTest
@testable import Dot

/// The nanoseconds one Mach tick lasts on this machine.
private let machNanosPerTick: Double = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info.denom == 0 ? 1 : Double(info.numer) / Double(info.denom)
}()

/// Holds the main thread for the time given, and then until `isDone`, so that a
/// machine which runs the poller late does not fail a test.
@inline(never)
private func busyWorkForStallCapture(milliseconds: Double, until isDone: () -> Bool = { true }) {
    let start = mach_absolute_time()
    let end = start + UInt64(milliseconds * 1_000_000 / machNanosPerTick)
    let limit = start + UInt64(10_000_000_000 / machNanosPerTick)
    while mach_absolute_time() < end {}
    while !isDone(), mach_absolute_time() < limit {}
}

/// The lines the tracker wrote, kept on the test's side: no test here touches
/// the logger, so the owner's log cannot be written.
private final class BusyLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(event: String, fields: [String: LogValue])] = []

    func record(_ event: String, _ fields: [String: LogValue]) {
        lock.lock()
        entries.append((event, fields))
        lock.unlock()
    }

    func all(_ event: String) -> [[String: LogValue]] {
        lock.lock()
        defer { lock.unlock() }
        return entries.filter { $0.event == event }.map(\.fields)
    }

    func count(_ event: String) -> Int {
        all(event).count
    }
}

private extension LogValue {
    var double: Double? {
        if case .double(let value) = self { return value }
        return nil
    }

    var int: Int? {
        if case .int(let value) = self { return value }
        return nil
    }

    var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}

/// Every busy period of the main thread is measured, and a long one is named by
/// the stack the main thread was running.
@MainActor
final class MainThreadBusyTrackerTests: XCTestCase {
    private var trackers: [MainThreadBusyTracker] = []

    override func tearDown() async throws {
        for tracker in trackers { tracker.stop() }
        trackers.removeAll()
        try await super.tearDown()
    }

    /// A started tracker whose first period, the one the test itself runs in,
    /// is over.
    private func startTracker(
        log: BusyLog,
        _ configure: (inout MainThreadBusyConfiguration) -> Void = { _ in }
    ) -> MainThreadBusyTracker {
        var configuration = MainThreadBusyConfiguration()
        configure(&configuration)
        let tracker = MainThreadBusyTracker(configuration: configuration) { log.record($0, $1) }
        trackers.append(tracker)
        tracker.start()
        sleepInLoop()
        return tracker
    }

    /// Lets the main run loop sleep, which ends the period in progress.
    private func sleepInLoop(_ seconds: TimeInterval = 0.02) {
        CFRunLoopRunInMode(.defaultMode, seconds, false)
    }

    /// Runs `body` in a run loop pass and lets the loop go to sleep after it.
    private func runInLoop(_ body: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: 0.001, repeats: false) { _ in
            MainActor.assumeIsolated {
                body()
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        CFRunLoopRunInMode(.defaultMode, 10, false)
        sleepInLoop()
    }

    /// The lines, once there are `count` of them. The poller writes them, so
    /// they arrive after the period.
    private func lines(_ count: Int, in log: BusyLog, line: UInt = #line) -> [[String: LogValue]] {
        let deadline = Date(timeIntervalSinceNow: 5)
        while log.count("main.busy") < count, Date() < deadline { sleepInLoop(0.005) }
        let lines = log.all("main.busy")
        XCTAssertEqual(lines.count, count, "main.busy lines: \(lines)", line: line)
        return lines
    }

    /// Whether the tracker has taken this many stacks.
    private func stacks(_ count: Int, _ tracker: MainThreadBusyTracker) -> () -> Bool {
        { tracker.debugCounts.suspensionsNS.count >= count }
    }

    // MARK: - The line

    func testABusyPeriodNamesTheFunctionThatHeldTheMainThread() throws {
        let log = BusyLog()
        let tracker = startTracker(log: log)
        let taken = stacks(1, tracker)
        runInLoop { busyWorkForStallCapture(milliseconds: 250, until: taken) }

        let line = try XCTUnwrap(lines(1, in: log).first)
        XCTAssertEqual(line["schema"]?.int, MainThreadBusyTracker.schemaVersion)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(line["busy_ms"]?.double), 240)
        let cpu = try XCTUnwrap(line["main_cpu_ms"]?.double)
        XCTAssertGreaterThan(cpu, 20)
        XCTAssertLessThanOrEqual(cpu, try XCTUnwrap(line["busy_ms"]?.double) + 5)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(line["stacks"]?.int), 1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(line["at_ms_1"]?.double), 100)

        // The offsets alone have to be enough to name the frame later.
        let images = try XCTUnwrap(line["images"]?.string).split(separator: ";").map(String.init)
        let header = UnsafeRawPointer(#dsohandle)
        let uuid = try XCTUnwrap(StackImages.uuid(at: header))
        let symbols = try XCTUnwrap(line["frames_1"]?.string).split(separator: ",").compactMap { frame -> String? in
            let parts = frame.split(separator: ":")
            guard parts.count == 2, let image = Int(parts[0]), images[image].hasSuffix("|" + uuid),
                  let offset = UInt(parts[1].dropFirst(2), radix: 16)
            else { return nil }
            var info = Dl_info()
            guard dladdr(header + Int(offset), &info) != 0 else { return nil }
            return info.dli_sname.map { String(cString: $0) }
        }
        let held = try XCTUnwrap(symbols.firstIndex { $0.contains("busyWorkForStallCapture") }, "frames: \(symbols)")
        let caller = symbols.firstIndex { $0.contains("testABusyPeriodNames") }
        XCTAssertGreaterThan(try XCTUnwrap(caller, "the caller is missing: \(symbols)"), held)
        XCTAssertTrue(try XCTUnwrap(line["names_1"]?.string).contains("busyWorkForStallCapture"))
        for (key, value) in line {
            XCTAssertFalse(value.string?.contains("/") ?? false, "\(key) carries a path")
        }
    }

    func testAPeriodTakesASecondStackAndNoThird() throws {
        let log = BusyLog()
        let tracker = startTracker(log: log)
        let taken = stacks(2, tracker)
        runInLoop { busyWorkForStallCapture(milliseconds: 1000, until: taken) }

        let line = try XCTUnwrap(lines(1, in: log).first)
        XCTAssertEqual(line["stacks"]?.int, 2)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(line["at_ms_2"]?.double), 400)
        XCTAssertNil(line["frames_3"])
    }

    func testShortPeriodsAreOnlyCounted() throws {
        let log = BusyLog()
        _ = startTracker(log: log) {
            $0.summaryNS = 300_000_000
            $0.thresholdNS = 5_000_000_000
        }
        for _ in 0..<3 { runInLoop { busyWorkForStallCapture(milliseconds: 60) } }
        sleepInLoop(0.3)
        runInLoop {}

        XCTAssertEqual(log.count("main.busy"), 0)
        var counts: [String: Int] = [:]
        for summary in log.all("main.busy.summary") {
            for pair in try XCTUnwrap(summary["periods_by_ms"]?.string).split(separator: ",") {
                let parts = pair.split(separator: ":")
                counts[String(parts[0]), default: 0] += Int(parts[1]) ?? 0
            }
        }
        // A busy machine can stretch a period into the next bucket.
        XCTAssertEqual((counts["50-100"] ?? 0) + (counts["100-"] ?? 0), 3, "\(counts)")
        XCTAssertGreaterThan(counts["0-10"] ?? 0, 0, "\(counts)")
    }

    // MARK: - What belongs to a period

    /// AppKit runs the loop until an event arrives, leaves it, and handles the
    /// event outside it.
    func testWorkAfterTheLoopReturnsBelongsToThePeriod() throws {
        let log = BusyLog()
        let tracker = startTracker(log: log)
        let timer = Timer(timeInterval: 0.001, repeats: false) { _ in CFRunLoopStop(CFRunLoopGetCurrent()) }
        RunLoop.main.add(timer, forMode: .common)
        CFRunLoopRunInMode(.defaultMode, 10, false)
        busyWorkForStallCapture(milliseconds: 200, until: stacks(1, tracker))
        sleepInLoop()

        let line = try XCTUnwrap(lines(1, in: log).first)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(line["busy_ms"]?.double), 190)
        XCTAssertTrue(try XCTUnwrap(line["names_1"]?.string).contains("busyWorkForStallCapture"))
    }

    /// A menu or an alert waits in a loop of its own.
    func testTheTimeANestedLoopSleepsIsNotBusy() {
        let log = BusyLog()
        _ = startTracker(log: log) { $0.thresholdNS = 1_000_000_000 }
        runInLoop { [self] in
            busyWorkForStallCapture(milliseconds: 30)
            sleepInLoop(1.5)
            busyWorkForStallCapture(milliseconds: 30)
        }
        sleepInLoop(0.1)
        XCTAssertEqual(log.count("main.busy"), 0, "\(log.all("main.busy"))")
    }

    func testWorkInANestedLoopIsBusy() throws {
        let log = BusyLog()
        let taken = stacks(1, startTracker(log: log))
        runInLoop { [self] in
            runInLoop { busyWorkForStallCapture(milliseconds: 200, until: taken) }
            sleepInLoop(0.05)
        }
        let line = try XCTUnwrap(lines(1, in: log).first)
        XCTAssertTrue(try XCTUnwrap(line["names_1"]?.string).contains("busyWorkForStallCapture"))
    }

    func testAStoppedTrackerWritesNothing() {
        let log = BusyLog()
        let tracker = startTracker(log: log)
        tracker.stop()
        runInLoop { busyWorkForStallCapture(milliseconds: 200) }
        sleepInLoop(0.1)
        XCTAssertEqual(log.count("main.busy"), 0)
        XCTAssertEqual(tracker.debugCounts.suspensionsNS.count, 0)
    }

    // MARK: - Limits

    func testTheHourlyLimitStopsStacksAndKeepsLines() {
        let log = BusyLog()
        let tracker = startTracker(log: log) { $0.capturesPerHour = 1 }
        let taken = stacks(1, tracker)
        let limited = { tracker.debugCounts.rateLimited >= 1 }
        runInLoop { busyWorkForStallCapture(milliseconds: 200, until: taken) }
        _ = lines(1, in: log)
        runInLoop { busyWorkForStallCapture(milliseconds: 200, until: limited) }

        let written = lines(2, in: log)
        XCTAssertEqual(written.map { $0["stacks"]?.int }, [1, 0])
        XCTAssertEqual(written.last?["no_stack"]?.string, "rate_limited")
    }

    /// Both periods end while the poller is held up in the first, so it writes
    /// them together, and only the first has anything to show.
    func testAPeriodNeverCarriesTheOutcomeOfAnother() {
        let log = BusyLog()
        let tracker = startTracker(log: log) { $0.capturesPerPeriod = 1 }
        let reached = DispatchSemaphore(value: 0)
        let ended = DispatchSemaphore(value: 0)
        tracker.debugBeforeSuspend = {
            reached.signal()
            _ = ended.wait(timeout: .now() + 10)
        }
        // The lock is held across the suspension, so the first period records
        // a failure that the second would inherit.
        runInLoop {
            XCTAssertEqual(reached.wait(timeout: .now() + 10), .success)
            tracker.debugHoldLock()
            ended.signal()
            busyWorkForStallCapture(milliseconds: 50) { tracker.debugCounts.failed >= 1 }
            tracker.debugHoldsPoller = true
            tracker.debugReleaseLock()
        }
        runInLoop { busyWorkForStallCapture(milliseconds: 150) }
        tracker.debugHoldsPoller = false
        let written = lines(2, in: log)
        XCTAssertEqual(written.map { $0["no_stack"]?.string }, ["lock_held", "missed"])
    }

    func testTheLineLimitHoldsAndCountsWhatItDropped() {
        let log = BusyLog()
        _ = startTracker(log: log) {
            $0.linesPerWindow = 1
            $0.lineWindowNS = 3_000_000_000
            $0.thresholdNS = 20_000_000
        }
        for _ in 0..<3 { runInLoop { busyWorkForStallCapture(milliseconds: 40) } }
        _ = lines(1, in: log)
        sleepInLoop(3)
        XCTAssertEqual(log.count("main.busy"), 1)
        runInLoop { busyWorkForStallCapture(milliseconds: 40) }
        XCTAssertGreaterThanOrEqual(lines(2, in: log).last?["lines_dropped"]?.int ?? 0, 2)
    }

    // MARK: - The suspended main thread

    func testAPeriodThatEndsBeforeTheSuspensionGivesNoStack() throws {
        let log = BusyLog()
        let tracker = startTracker(log: log) { $0.capturesPerPeriod = 1 }
        tracker.debugBeforeSuspend = { [unowned tracker] in tracker.debugEndPeriod() }
        let discarded = { tracker.debugCounts.discarded >= 1 }
        runInLoop { busyWorkForStallCapture(milliseconds: 200, until: discarded) }
        sleepInLoop(0.1)

        XCTAssertEqual(tracker.debugCounts.discarded, 1)
        XCTAssertEqual(tracker.debugCounts.suspensionsNS.count, 0)
        XCTAssertEqual(log.count("main.busy"), 0)
    }

    /// The main thread can be suspended inside its own use of the lock, and
    /// waiting for it then would never end.
    func testTheMainThreadIsResumedWhenItOwnsTheLock() throws {
        let log = BusyLog()
        let tracker = startTracker(log: log) { $0.capturesPerPeriod = 1 }
        let due = DispatchSemaphore(value: 0)
        let held = DispatchSemaphore(value: 0)
        tracker.debugBeforeSuspend = {
            due.signal()
            _ = held.wait(timeout: .now() + 5)
        }
        runInLoop {
            XCTAssertEqual(due.wait(timeout: .now() + 5), .success)
            tracker.debugHoldLock()
            held.signal()
            busyWorkForStallCapture(milliseconds: 100) { tracker.debugCounts.failed >= 1 }
            tracker.debugReleaseLock()
        }
        let line = try XCTUnwrap(lines(1, in: log).first)
        XCTAssertEqual(line["stacks"]?.int, 0)
        XCTAssertEqual(line["no_stack"]?.string, "lock_held")
    }

    func testManyStacksTakenDuringAllocationAndLockingNeverStopTheApp() {
        let log = BusyLog()
        let tracker = startTracker(log: log) {
            $0.thresholdNS = 1_000_000
            $0.recaptureNS = 500_000
            $0.capturesPerPeriod = .max
            $0.capturesPerHour = .max
        }
        let wanted = 2000
        var rounds = 0
        runInLoop {
            let deadline = Date(timeIntervalSinceNow: 30)
            let lock = NSLock()
            var objects: [NSObject] = []
            while Date() < deadline, rounds % 100 != 0 || tracker.debugCounts.suspensionsNS.count < wanted {
                for number in 0..<100 {
                    objects.append(NSObject())
                    _ = String(repeating: "x", count: 128 + number)
                    lock.withLock { rounds += number == 0 ? 1 : 0 }
                }
                if objects.count > 2000 { objects.removeAll() }
            }
        }
        let suspensions = tracker.debugCounts.suspensionsNS.map { Double($0) / 1_000_000 }.sorted()
        XCTAssertGreaterThanOrEqual(suspensions.count, wanted)
        guard !suspensions.isEmpty else { return }
        let median = suspensions[suspensions.count / 2]
        print("SUSPEND_MS n=\(suspensions.count) p50=\(median)",
              "p99=\(suspensions[suspensions.count * 99 / 100]) max=\(suspensions[suspensions.count - 1])")
        XCTAssertLessThan(median, 1, "a stack holds the main thread for \(median) ms")
    }

    // MARK: - Cost

    private func instructions() -> UInt64 {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return status == 0 ? info.ri_instructions : 0
    }

    /// The instructions of one wake and sleep of the main run loop, every
    /// thread of the process included.
    private func instructionsPerWake(every seconds: TimeInterval, count: Int) -> Double {
        for _ in 0..<5 { CFRunLoopRunInMode(.defaultMode, seconds, false) }
        let before = instructions()
        for _ in 0..<count { CFRunLoopRunInMode(.defaultMode, seconds, false) }
        let after = instructions()
        XCTAssertGreaterThan(after, before, "the instruction counter gave no reading")
        return (Double(after) - Double(before)) / Double(count)
    }

    /// Two rates, because wakes in quick succession share one wake of the
    /// poller and single ones each cause their own.
    func testAWakeOfTheRunLoopCostsLittleMore() throws {
        try XCTSkipIf(instructions() == 0, "this machine does not report instruction counts")
        for (seconds, count) in [(0.0005, 500), (0.12, 8)] {
            var added: [Double] = []
            for _ in 0..<5 {
                let without = instructionsPerWake(every: seconds, count: count)
                let tracker = startTracker(log: BusyLog())
                let with = instructionsPerWake(every: seconds, count: count)
                tracker.stop()
                added.append(with - without)
            }
            added.sort()
            print("WAKE_INSTRUCTIONS_ADDED every \(seconds) s:", added.map { Int($0) })
            // The rest of the test process shares the counter, so the limit
            // only catches a poller that keeps running.
            XCTAssertLessThan(added[2], 200_000)
        }
    }
}

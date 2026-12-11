import Darwin
import Foundation
import XCTest
@testable import Dot

/// Keeps the calling thread on a core until its own CPU clock has advanced by
/// the given time, so the work is measured in CPU time however busy the
/// machine is.
func burnThreadCPU(milliseconds: Double) {
    let target = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) + UInt64(milliseconds * 1_000_000)
    var value = 1.0
    while clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) < target {
        for _ in 0..<2_000 { value = value * 1.000_001 + 0.5 }
    }
    withExtendedLifetime(value) {}
}

/// A reading of the main thread and the process says what a stretch of time
/// was spent on, in the units the log reports.
@MainActor
final class ExecutionSampleTests: XCTestCase {
    func testTheMainThreadsCPUTimeAgreesWithItsOwnClock() throws {
        let start = try XCTUnwrap(ExecutionSample.read())
        burnThreadCPU(milliseconds: 50)
        let end = try XCTUnwrap(ExecutionSample.read())
        let delta = ExecutionDelta(from: start, to: end)
        XCTAssertGreaterThanOrEqual(delta.mainCPUMS, 49, "50 ms of work on the main thread was under-counted")
        XCTAssertLessThanOrEqual(delta.mainCPUMS, 60, "50 ms of work on the main thread was over-counted")
    }

    func testWorkOnAnotherThreadIsNotChargedToTheMainThread() throws {
        let start = try XCTUnwrap(ExecutionSample.read())
        let done = DispatchSemaphore(value: 0)
        Thread {
            burnThreadCPU(milliseconds: 60)
            done.signal()
        }.start()
        done.wait()
        let end = try XCTUnwrap(ExecutionSample.read())
        let delta = ExecutionDelta(from: start, to: end)
        XCTAssertLessThan(delta.mainCPUMS, 10, "work on another thread was charged to the main thread")
    }

    func testFreshPagesShowUpAsFaults() throws {
        let page = Int(getpagesize())
        let pages = 1_024
        let size = page * pages
        let mapped = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        guard let memory = mapped, memory != MAP_FAILED else {
            XCTFail("the test could not map memory")
            return
        }
        defer { munmap(memory, size) }

        let start = try XCTUnwrap(ExecutionSample.read())
        for index in 0..<pages {
            memory.storeBytes(of: UInt8(1), toByteOffset: index * page, as: UInt8.self)
        }
        let end = try XCTUnwrap(ExecutionSample.read())
        let delta = ExecutionDelta(from: start, to: end)
        XCTAssertGreaterThanOrEqual(
            delta.faults,
            pages / 2,
            "touching \(pages) fresh pages left \(delta.faults) faults"
        )
        // Page-ins are counted for the whole process, so another thread reading
        // a page of code from disk can land one in this window. Pages counted
        // as read from disk for every page touched would be a miscount.
        XCTAssertLessThan(
            delta.pageins,
            pages / 10,
            "zero-filled pages were counted as read from disk: \(delta.pageins) page-ins for \(pages) pages"
        )
    }

    /// The process's time on the run queue includes its time running, so the
    /// wait for a core is the difference; counters that move backwards give
    /// nothing rather than a negative time or a trap.
    func testTheWaitForACoreIsRunnableTimeLessCPUTime() {
        let start = ExecutionSample(
            mainUserNS: 1_000_000_000,
            mainSystemNS: 200_000_000,
            faults: 50,
            pageins: 3,
            cpuNS: 5_000_000_000,
            runnableNS: 6_000_000_000
        )
        let end = ExecutionSample(
            mainUserNS: 1_008_000_000,
            mainSystemNS: 202_500_000,
            faults: 80,
            pageins: 10,
            cpuNS: 5_012_000_000,
            runnableNS: 6_030_000_000
        )
        let delta = ExecutionDelta(from: start, to: end)
        XCTAssertEqual(delta.mainCPUMS, 10.5, accuracy: 0.000_1)
        XCTAssertEqual(delta.mainSystemMS, 2.5, accuracy: 0.000_1)
        XCTAssertEqual(delta.faults, 30)
        XCTAssertEqual(delta.pageins, 7)
        XCTAssertEqual(delta.cpuWaitMS, 18, accuracy: 0.000_1)

        let backwards = ExecutionDelta(from: end, to: start)
        XCTAssertEqual(backwards.mainCPUMS, 0)
        XCTAssertEqual(backwards.mainSystemMS, 0)
        XCTAssertEqual(backwards.faults, 0)
        XCTAssertEqual(backwards.pageins, 0)
        XCTAssertEqual(backwards.cpuWaitMS, 0)
    }
}

import AppKit
import DotCore
import XCTest
@testable import Dot

/// A stall of the main thread is logged with what the thread did while it
/// lasted, so a stall Dot caused can be told from one it waited through.
@MainActor
final class MainThreadHeartbeatTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = NSApplication.shared
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-heartbeat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Never reopen the default log here: that is the user's real
        // ~/Library/Logs/Dot/Dot.log, and every later test would write to it.
        XCTAssertTrue(Log.shared.openFile(at: directory.appendingPathComponent(Log.fileName)))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    /// The `thread.stall` lines written so far, as (stall, main-thread CPU).
    private func stallReadings() throws -> (stalls: Int, readings: [(ms: Double, cpu: Double)]) {
        Log.shared.flush()
        let url = directory.appendingPathComponent(Log.fileName)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        let stalls = try lines.compactMap {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }.filter { $0["event"] as? String == "thread.stall" }
        let readings = stalls.compactMap { stall -> (ms: Double, cpu: Double)? in
            guard let ms = stall["ms"] as? Double, let cpu = stall["main_cpu_ms"] as? Double else { return nil }
            return (ms, cpu)
        }
        return (stalls.count, readings)
    }

    /// The timer starts with each take, so its first tick is where a stall
    /// at the start of a take lands.
    func testTheFirstStallAfterStartingCarriesAReading() throws {
        let heartbeat = MainThreadHeartbeat()
        heartbeat.start()
        heartbeat.setHUDActive(true)
        defer { heartbeat.stop() }
        burnThreadCPU(milliseconds: 250)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let (stalls, readings) = try stallReadings()
        XCTAssertGreaterThan(stalls, 0, "a 250 ms block right after the start was not logged")
        XCTAssertEqual(readings.count, stalls, "the first stall after the start carried no reading")
        XCTAssertTrue(
            readings.contains { $0.ms >= 250 && $0.cpu >= 240 },
            "the first stall was not charged as work: \(readings)"
        )
    }

    func testAStallLineSaysWhetherTheMainThreadWasWorking() throws {
        let heartbeat = MainThreadHeartbeat()
        heartbeat.start()
        heartbeat.setHUDActive(true)
        defer { heartbeat.stop() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        burnThreadCPU(milliseconds: 250)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        usleep(250_000)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let (stalls, readings) = try stallReadings()
        XCTAssertEqual(readings.count, stalls, "a stall line carried no reading of the main thread")
        XCTAssertTrue(
            readings.allSatisfy { $0.cpu <= $0.ms + 1 },
            "a stall was charged more of the main thread's time than it lasted: \(readings)"
        )
        XCTAssertTrue(
            readings.contains { $0.ms >= 250 && $0.cpu >= 240 },
            "the stall the main thread worked through was not charged as work: \(readings)"
        )
        XCTAssertTrue(
            readings.contains { $0.ms >= 250 && $0.cpu < 20 },
            "the stall the main thread slept through was charged as work: \(readings)"
        )
    }
}

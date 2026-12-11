import AppKit
import DotCore
import XCTest
@testable import Dot

/// A stall of the main thread is logged with what the thread did while it
/// lasted, so a stall Dot caused can be told from one it waited through.
@MainActor
final class MainThreadHeartbeatTests: XCTestCase {
    func testAStallLineSaysWhetherTheMainThreadWasWorking() throws {
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-heartbeat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Never reopen the default log here: that is the user's real
        // ~/Library/Logs/Dot/Dot.log, and every later test would write to it.
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(Log.fileName)
        XCTAssertTrue(Log.shared.openFile(at: url))

        let heartbeat = MainThreadHeartbeat()
        heartbeat.start()
        heartbeat.setHUDActive(true)
        defer { heartbeat.stop() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        burnThreadCPU(milliseconds: 250)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        usleep(250_000)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        Log.shared.flush()

        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        let stalls = try lines.compactMap {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }.filter { $0["event"] as? String == "thread.stall" }
        let readings = stalls.compactMap { stall -> (ms: Double, cpu: Double)? in
            guard let ms = stall["ms"] as? Double, let cpu = stall["main_cpu_ms"] as? Double else { return nil }
            return (ms, cpu)
        }
        XCTAssertEqual(readings.count, stalls.count, "a stall line carried no reading of the main thread: \(stalls)")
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

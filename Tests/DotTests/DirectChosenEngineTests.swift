import AVFoundation
import AudioToolbox
import CoreAudio
import DotCore
import Foundation
import XCTest
@testable import Dot

/// The chosen Bluetooth input path: one state for the open, immediate wake-up
/// on Stop, Cancel and quit, stale listener blocks and deterministic event orders.
@MainActor
final class DirectChosenEngineTests: XCTestCase {
    private struct SeededRandom {
        var state: UInt64
        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
        mutating func int(_ upper: Int) -> Int { Int(next() % UInt64(upper)) }
        mutating func pick<T>(_ items: [T]) -> T { items[int(items.count)] }
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [Float] = []
        private var rates: [Double] = []
        func add(_ samples: [Float], rate: Double) {
            lock.lock()
            self.samples.append(contentsOf: samples)
            rates.append(rate)
            lock.unlock()
        }
        var all: [Float] {
            lock.lock(); defer { lock.unlock() }
            return samples
        }
        var allRates: [Double] {
            lock.lock(); defer { lock.unlock() }
            return rates
        }
        func reset() {
            lock.lock(); samples = []; rates = []; lock.unlock()
        }
    }

    private final class ReportBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Recorder.StartReport?
        func set(_ report: Recorder.StartReport) { lock.lock(); value = report; lock.unlock() }
        var report: Recorder.StartReport? { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func assertEventually(
        _ predicate: @escaping () -> Bool,
        _ message: String,
        timeout: TimeInterval = 8,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(predicate(), message, line: line)
    }

    private func airPodsHardware(rate: Double = 48_000) -> FakeAudioHardware {
        let hardware = FakeAudioHardware()
        hardware.setDevice(FakeAudioDevice(
            id: 2, uid: "airpods", alive: true,
            transport: kAudioDeviceTransportTypeBluetooth,
            streams: [202],
            formats: [202: FakeAudioHardware.floatFormat(rate: rate)]
        ))
        hardware.formatOnSelection[2] = FakeAudioHardware.floatFormat(rate: 24_000)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        return hardware
    }

    private func chosenFactory(_ hardware: FakeAudioHardware)
        -> (@Sendable (String?) -> CaptureEngine?) {
        { uid in
            guard let uid, let target = DirectChosenTarget.resolve(hardware: hardware, uid: uid)
            else { return nil }
            return DirectChosenEngine(hardware: hardware, target: target)
        }
    }

    private func tone(frequency: Double, frames: Int, rate: Double, amplitude: Float) -> [Float] {
        (0..<frames).map {
            amplitude * Float(sin(2 * Double.pi * frequency * Double($0) / rate))
        }
    }

    private nonisolated static func pitch(of samples: [Int16]) -> Double {
        guard samples.count > 100 else { return 0 }
        let mean = Double(samples.reduce(0, +)) / Double(samples.count)
        var crossings = 0
        for index in 1..<samples.count {
            if Double(samples[index - 1]) <= mean, Double(samples[index]) > mean { crossings += 1 }
        }
        return Double(crossings) * Double(WAVSpec.sampleRate) / Double(samples.count)
    }

    private func emitTone(
        _ hardware: FakeAudioHardware,
        device: AudioDeviceID,
        frequency: Double = 1_000,
        frames: Int = 4_800,
        amplitude: Float = 0.03
    ) {
        guard let native = hardware.deviceForTesting(device)?.formats.values.first else { return }
        let rate = native.mSampleRate
        let floatTone = tone(frequency: frequency, frames: frames, rate: rate, amplitude: amplitude)
        if native.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0 {
            hardware.emitInt16(
                floatTone.map { Int16(clamping: Int(($0 * 32_768).rounded())) }, to: device
            )
        } else {
            hardware.emitRunning(floatTone, to: device)
        }
    }

    private func openTempLog() throws -> (url: URL, restore: () -> Void) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-airpods-r3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(Log.fileName)
        let previous = Log.shared.url
        XCTAssertTrue(Log.shared.openFile(at: url))
        return (url, {
            if let previous { _ = Log.shared.openFile(at: previous) }
            try? FileManager.default.removeItem(at: directory)
        })
    }

    private func warningLines(at url: URL, event: String) -> [[String: Any]] {
        Log.shared.flush()
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]).flatMap { $0 }
        }.filter { $0["event"] as? String == event }
    }

    private func field(in line: [String: LogValue], _ key: String) -> String? {
        guard case .string(let value)? = line[key] else { return nil }
        return value
    }

    private func startChosen(_ harness: DirectCaptureHarness) async throws {
        let box = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { box.set($0) }
        await assertEventually({ box.report != nil }, "the start did not answer")
        guard case .success? = box.report?.result else {
            throw RecorderError.engineFailed("the start failed")
        }
    }

    private func finish(_ harness: DirectCaptureHarness, _ hardware: FakeAudioHardware) {
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    // MARK: - An event between the first callback and running

    /// A listener event lands after the first callback of `start()` and before
    /// `start()` returns. The device's Float32 format after the event is still
    /// 48 kHz / 1 channel, so `CaptureRouteChange.decision` answers `.ignore`
    /// even though the event sealed the ring. Sound at 1 kHz must go on.
    func testListenerEventBetweenCallbackAndRunningCommitKeepsSound() async throws {
        for variant in ["same_rate_different_bit_depth", "returning_bit_depth"] {
            let (url, restore) = try openTempLog()
            defer { restore() }
            let hardware = airPodsHardware()
            hardware.autoEmitFrames = 0
            hardware.autoEmitSamples = [Float](repeating: 0, count: 64)
            hardware.autoEmitRepeat = true
            let factory: (@Sendable (String?) -> CaptureEngine?) = { uid in
                guard let uid, let target = DirectChosenTarget.resolve(hardware: hardware, uid: uid)
                else { return nil }
                let engine = DirectChosenEngine(hardware: hardware, target: target)
                let fired = HitCounter()
                // Deliver the listener event once, after the first callback and
                // before `start()` commits to the running state.
                engine.beforeRunningForTesting = {
                    guard fired.value == 0 else { return }
                    fired.increment()
                    let next: AudioStreamBasicDescription =
                        variant == "same_rate_different_bit_depth"
                        ? FakeAudioHardware.int16Format(rate: 48_000)
                        : FakeAudioHardware.floatFormat(rate: 48_000)
                    hardware.updateDevice(2) { $0.formats[202] = next }
                    hardware.triggerSynchronously(.deviceInputStreamFormat(2))
                }
                return engine
            }
            let harness = DirectCaptureHarness(
                hardware: hardware,
                makeChosenEngine: factory,
                deviceRate: { _ in 48_000 }
            )
            harness.warm()
            if variant == "returning_bit_depth" {
                hardware.onCall = { call in
                    guard call == "deviceStreamFormat" else { return }
                    hardware.updateDevice(2) {
                        $0.formats[202] = FakeAudioHardware.int16Format(rate: 48_000)
                    }
                    hardware.clearOnCall()
                }
            }
            try await startChosen(harness)
            await assertEventually({ hardware.startCount >= 2 }, "the chosen input did not start")
            hardware.emitRunning(
                tone(frequency: 440, frames: 14_400, rate: 48_000, amplitude: 0.003), to: 1
            )
            await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no built-in word")
            let soundDeadline = Date().addingTimeInterval(8)
            while Date() < soundDeadline,
                  warningLines(at: url, event: "handover").last?["outcome"] as? String != "moved" {
                emitTone(hardware, device: 2)
                hardware.emitRunning([Float](repeating: 0, count: 4_800), to: 1)
                try? await Task.sleep(for: .milliseconds(20))
            }
            emitTone(hardware, device: 2)
            harness.recorder.drainForDirectCaptureTests()
            let recording = harness.recorder.stop()
            XCTAssertEqual(recording.deviceUID, "airpods", "\(variant): no handover")
            let samples = recording.deviceSamples
            XCTAssertGreaterThan(
                samples.map { Int(abs(Int($0))) }.max() ?? 0, 500,
                "\(variant): no sound from the chosen input reached the take"
            )
            XCTAssertEqual(Self.pitch(of: samples), 1_000, accuracy: 40, "\(variant): wrong pitch")
            finish(harness, hardware)
        }
    }

    // MARK: - Stop, Cancel and quit wake a waiting start

    private enum EndAction {
        case stop, cancel, quit
    }

    private func measure(_ action: EndAction, on recorder: Recorder) -> (seconds: TimeInterval, recording: Recorder.Recording?) {
        let started = Date()
        switch action {
        case .stop:
            let recording = recorder.stop()
            return (Date().timeIntervalSince(started), recording)
        case .cancel:
            recorder.cancel()
            return (Date().timeIntervalSince(started), nil)
        case .quit:
            _ = recorder.shutDown()
            return (Date().timeIntervalSince(started), nil)
        }
    }

    private func assertWoke(
        _ hardware: FakeAudioHardware,
        chosenCreatedBefore: Int,
        builtInSamplesBefore: Int = 0,
        recording: Recorder.Recording? = nil,
        log: WarningLogBox? = nil,
        action: EndAction,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertEventually(
            { hardware.createCount(for: 2) == hardware.destroyCount(for: 2) && hardware.runningProcCount(for: 2) == 0 },
            "the waiting IOProc was not stopped and destroyed (\(action)): create \(hardware.createCount), destroy \(hardware.destroyCount), running \(hardware.runningProcCount), chosen \(hardware.createCount(for: 2)), violations \(hardware.violations), log \(log?.allEvents ?? []), procs \(hardware.liveProcSnapshot), chosenDestroyed \(hardware.destroyCount(for: 2))",
            timeout: 1, line: line
        )
        XCTAssertEqual(
            hardware.createCount(for: 2), chosenCreatedBefore,
            "a second chosen engine was opened after the take ended (\(action))",
            file: file, line: line
        )
        XCTAssertTrue(hardware.violations.isEmpty, "HAL violations: \(hardware.violations)")
        if action == .stop, let recording, builtInSamplesBefore > 0 {
            XCTAssertGreaterThanOrEqual(
                recording.samples.count, builtInSamplesBefore,
                "the words taken by the Mac's microphone were lost on Stop",
                file: file, line: line
            )
        }
    }

    /// A plain chosen start waiting for its first callback.
    func testStopCancelAndQuitWakeAPlainChosenStart() async throws {
        for action in [EndAction.stop, .cancel, .quit] {
            let hardware = airPodsHardware()
            hardware.autoEmitFrames = 0
            hardware.autoEmitSamples = nil
            let harness = DirectCaptureHarness(
                hardware: hardware,
                makeChosenEngine: chosenFactory(hardware),
                deviceRate: { _ in 24_000 }
            )
            harness.warm()
            harness.recorder.start(deviceUID: "airpods") { _ in }
            await assertEventually(
                { hardware.startAttempts >= 2 }, "the chosen start did not wait", timeout: 3
            )
            let chosenCreatedBefore = hardware.createCount(for: 2)
            let result = measure(action, on: harness.recorder)
            XCTAssertLessThan(result.seconds, 0.1, "\(action) blocked the main thread \(result.seconds)s")
            await assertWoke(hardware, chosenCreatedBefore: chosenCreatedBefore, log: harness.log, action: action)
            harness.recorder.drainForDirectCaptureTests()
            harness.standby.flush()
            harness.finish()
        }
    }

    /// The handover candidate's chosen start waits.
    func testStopCancelAndQuitWakeAHandoverCandidate() async throws {
        for action in [EndAction.stop, .cancel, .quit] {
            let hardware = airPodsHardware()
            hardware.autoEmitFrames = 64
            hardware.autoEmitValue = 0
            let harness = DirectCaptureHarness(
                hardware: hardware,
                makeChosenEngine: chosenFactory(hardware),
                deviceRate: { _ in 24_000 }
            )
            harness.warm()
            let box = ReportBox()
            harness.recorder.start(deviceUID: nil) { box.set($0) }
            await assertEventually({ box.report != nil }, "the default take did not answer")
            let word = tone(frequency: 440, frames: 4_800, rate: 48_000, amplitude: 0.003)
            hardware.emitRunning(word, to: 1)
            await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no built-in words")
            // Start the chosen candidate with no callbacks of its own.
            hardware.autoEmitFrames = 0
            hardware.autoEmitSamples = nil
            hardware.setDefaultDevice(2)
            hardware.trigger(.defaultInputDevice)
            await assertEventually(
                { hardware.startAttempts >= 2 }, "the handover candidate did not wait", timeout: 3
            )
            let chosenCreatedBefore = hardware.createCount(for: 2)
            let result = measure(action, on: harness.recorder)
            XCTAssertLessThan(result.seconds, 0.1, "\(action) blocked the main thread \(result.seconds)s")
            await assertWoke(
                hardware, chosenCreatedBefore: chosenCreatedBefore,
                builtInSamplesBefore: harness.recorder.sampleCount,
                recording: result.recording, log: harness.log, action: action
            )
            harness.recorder.drainForDirectCaptureTests()
            harness.standby.flush()
            harness.finish()
        }
    }

    /// A rebuild after a format change in a running take waits.
    /// `Recorder.stop()` uses `session.queue.sync` here, so the main thread
    /// must not be held by the waiting `start()`.
    func testStopCancelAndQuitWakeARebuildAfterFormatChange() async throws {
        for action in [EndAction.stop, .cancel, .quit] {
            let hardware = airPodsHardware()
            hardware.formatOnSelection.removeValue(forKey: 2)
            hardware.autoEmitFrames = 64
            hardware.autoEmitValue = 0
            hardware.triggerFormatListenersOnChange = true
            let harness = DirectCaptureHarness(
                hardware: hardware,
                makeChosenEngine: chosenFactory(hardware),
                deviceRate: { uid in
                    uid == "airpods"
                        ? hardware.deviceForTesting(2)?.formats[202]?.mSampleRate ?? 48_000
                        : 48_000
                }
            )
            harness.warm()
            try await startChosen(harness)
            emitTone(hardware, device: 2)
            let builtInWord = tone(frequency: 440, frames: 14_400, rate: 48_000, amplitude: 0.003)
            hardware.emitRunning(builtInWord, to: 1)
            await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no first word")
            // Now make the rebuilt IOProc wait for a callback that never comes.
            hardware.autoEmitFrames = 0
            hardware.autoEmitSamples = nil
            hardware.updateDevice(2) {
                $0.formats[202] = FakeAudioHardware.floatFormat(rate: 24_000)
            }
            await assertEventually(
                { hardware.startAttempts >= 3 }, "the rebuild did not wait", timeout: 3
            )
            let chosenCreatedBefore = hardware.createCount(for: 2)
            let result = measure(action, on: harness.recorder)
            XCTAssertLessThan(result.seconds, 0.1, "\(action) blocked the main thread \(result.seconds)s")
            await assertWoke(
                hardware, chosenCreatedBefore: chosenCreatedBefore,
                builtInSamplesBefore: 2_000,
                recording: result.recording, log: harness.log, action: action
            )
            harness.recorder.drainForDirectCaptureTests()
            harness.standby.flush()
            harness.finish()
        }
    }

    /// An engine made by `nextEngine()` after a refused start waits.
    func testStopCancelAndQuitWakeAnEngineAfterARefusedStart() async throws {
        for action in [EndAction.stop, .cancel, .quit] {
            let hardware = airPodsHardware()
            hardware.autoEmitFrames = 0
            hardware.autoEmitSamples = nil
            hardware.setStartRefused(true, device: 2)
            let calls = Box()
            hardware.onCall = { call in
                guard call == "createIOProc" else { return }
                calls.add([1], rate: 0)
                if calls.all.count == 2 { hardware.setStartRefused(false, device: 2) }
            }
            let harness = DirectCaptureHarness(
                hardware: hardware,
                makeChosenEngine: chosenFactory(hardware),
                deviceRate: { _ in 24_000 }
            )
            harness.warm()
            harness.recorder.start(deviceUID: "airpods") { _ in }
            await assertEventually(
                { hardware.createCount(for: 2) >= 2 && hardware.startAttempts >= 3 },
                "the replacement engine did not wait", timeout: 3
            )
            let chosenCreatedBefore = hardware.createCount(for: 2)
            let result = measure(action, on: harness.recorder)
            XCTAssertLessThan(result.seconds, 0.1, "\(action) blocked the main thread \(result.seconds)s")
            await assertWoke(hardware, chosenCreatedBefore: chosenCreatedBefore, log: harness.log, action: action)
            harness.recorder.drainForDirectCaptureTests()
            harness.standby.flush()
            harness.finish()
        }
    }

    // MARK: - A listener block that runs after its removal

    func testQueuedListenerBlockAfterRemovalChangesNothing() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        hardware.triggerFormatListenersOnChange = false
        autoEmitTone(hardware)
        let target = try XCTUnwrap(DirectChosenTarget.resolve(hardware: hardware, uid: "airpods"))
        let engine = DirectChosenEngine(hardware: hardware, target: target)
        let box = Box()
        try engine.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            let data = buffer.floatChannelData?[0]
            let frames = Int(buffer.frameLength)
            if let data, frames > 0 { box.add(Array(UnsafeBufferPointer(start: data, count: frames)), rate: buffer.format.sampleRate) }
        }
        let queue = DispatchQueue(label: "test.stale.listener")
        queue.async { try? engine.start() }
        await assertEventually({ engine.isRunning }, "the engine did not start")
        emitTone(hardware, device: 2)
        await assertEventually({ box.all.count > 1_000 }, "no first sound")

        let gate = DispatchSemaphore(value: 0)
        hardware.holdQueuedListeners(on: gate)
        hardware.trigger(.deviceInputStreamFormat(2))
        let baselineDelivered = hardware.deliveredQueuedListeners
        engine.stop()
        // A new opening with a different generation.
        queue.async { try? engine.start() }
        await assertEventually({ engine.isRunning }, "the engine did not restart")
        emitTone(hardware, device: 2)
        await assertEventually(
            { box.all.count > 1_000 + 4_800 }, "no sound on the new opening"
        )
        let beforeStale = box.all.count
        // The stale handler of the earlier generation is now released.
        gate.signal()
        await assertEventually(
            { hardware.deliveredQueuedListeners > baselineDelivered },
            "the queued listener block was not delivered"
        )
        emitTone(hardware, device: 2)
        await assertEventually(
            { box.all.count > beforeStale + 4_000 },
            "the stale listener block interrupted sound", timeout: 1
        )
        XCTAssertTrue(warningLines(at: url, event: "capture.chosen.restart").isEmpty)
        XCTAssertTrue(box.allRates.allSatisfy { $0 == 48_000 })
        engine.stop()
        engine.reset()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    /// An event of one opening still reads the format when the next opening
    /// already runs at it: the event must not concern the next one.
    func testALateEventOfTheOpeningBeforeLeavesTheNextOneAlone() async throws {
        let made = try directStart()
        let (hardware, engine) = (made.hardware, made.engine)
        try engine.start()
        let gate = FormatReadGate()
        hardware.updateDevice(2) { $0.formats[202] = FakeAudioHardware.floatFormat(rate: 24_000) }
        hardware.onCall = gate.onCall
        let handled = expectation(description: "the late event was handled")
        DispatchQueue.global().async {
            hardware.triggerSynchronously(.deviceInputStreamFormat(2))
            handled.fulfill()
        }
        await assertEventually({ gate.waitersCount == 1 }, "the event did not read the format")
        engine.stop()
        try engine.installTap(onBus: 0, bufferSize: 1024, format: nil) { _, _ in }
        try engine.start()
        gate.release()
        await fulfillment(of: [handled], timeout: 5)
        XCTAssertTrue(engine.isRunning, "the event of the opening before stopped this one")
        await awaitReports(of: made.engine)
        XCTAssertEqual(made.notifications.value, 0)
        engine.stop()
        engine.reset()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    /// Blocks the first `deviceStreamFormat` read after arming, so a listener
    /// can be held inside its HAL read while another generation opens.
    private final class FormatReadGate: @unchecked Sendable {
        private let lock = NSLock()
        private var armed = true
        private var waiters = 0
        private let semaphore = DispatchSemaphore(value: 0)

        var onCall: (@Sendable (String) -> Void) {
            { [self] name in
                guard name == "deviceStreamFormat" else { return }
                let shouldWait = lock.withLock { () -> Bool in
                    guard armed else { return false }
                    armed = false
                    waiters += 1
                    return true
                }
                guard shouldWait else { return }
                semaphore.wait()
                lock.withLock { waiters -= 1 }
            }
        }

        var waitersCount: Int { lock.withLock { waiters } }
        func release() { semaphore.signal() }
    }

    /// A cancel that arrives after the chosen engine's ring already holds sound
    /// must not discard it: `start()` completes and Stop's `finishInput()`
    /// drains the sound, as on the built-in path.
    func testCancelDuringChosenRestartWithSoundKeepsTheSound() async throws {
        let hardware = airPodsHardware()
        let target = try XCTUnwrap(DirectChosenTarget.resolve(hardware: hardware, uid: "airpods"))
        let engine = DirectChosenEngine(hardware: hardware, target: target)
        let box = Box()
        try engine.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            let frames = Int(buffer.frameLength)
            guard let data = buffer.floatChannelData?[0], frames > 0 else { return }
            box.add(Array(UnsafeBufferPointer(start: data, count: frames)), rate: buffer.format.sampleRate)
        }
        let queue = DispatchQueue(label: "test.chosen.cancel.restart")
        queue.async { try? engine.start() }
        await assertEventually({ engine.isRunning }, "the first opening did not start")
        emitTone(hardware, device: 2, frames: 4_800)
        await assertEventually({ box.all.count > 4_000 }, "no sound on the first opening")
        let soundBeforeRestart = box.all.count

        let reached = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        engine.beforeRunningForTesting = {
            reached.signal()
            gate.wait()
        }
        DispatchQueue.global().async {
            hardware.triggerSynchronously(.deviceInputStreamFormat(2))
            try? engine.start()
        }
        await assertEventually(
            { hardware.startCount >= 2 }, "the rebuild did not start a new IOProc"
        )
        // The first callback of the new generation wakes start() into the gate
        // with its sound already in the ring.
        emitTone(hardware, device: 2, frames: 4_800)
        XCTAssertEqual(reached.wait(timeout: .now() + 3), .success,
                       "start() did not reach the running commit with sound")
        engine.cancelStart()
        gate.signal()
        await assertEventually({ engine.isRunning }, "the opening with sound did not complete")
        engine.finishInput()
        await assertEventually(
            { box.all.count > soundBeforeRestart + 4_000 },
            "cancel discarded sound that had already arrived"
        )
        engine.stop()
        engine.reset()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    /// The device changes its rate while the input holds less than one block:
    /// what was said before the change belongs to the take.
    func testARateChangeKeepsTheSoundTheInputStillHolds() async throws {
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        hardware.updateDevice(2) { $0.formats[202] = FakeAudioHardware.floatFormat(rate: 24_000) }
        hardware.removeDevice(1)
        hardware.autoEmitRepeat = true
        hardware.triggerFormatListenersOnChange = true
        let harness = DirectCaptureHarness(
            hardware: hardware, makeChosenEngine: chosenFactory(hardware)
        )
        harness.warm()
        try await startChosen(harness)
        // 150 ms, of which the tap has only been given the first 100 ms.
        emitTone(hardware, device: 2, frames: 3_600)
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no first block")
        XCTAssertLessThan(harness.recorder.sampleCount, 1_700)
        hardware.updateDevice(2) { $0.formats[202] = FakeAudioHardware.floatFormat(rate: 48_000) }
        await assertEventually({ hardware.createCount(for: 2) >= 2 }, "the change was not followed")
        harness.recorder.drainForDirectCaptureTests()
        let samples = harness.recorder.stop().samples
        let sound = samples.lastIndex { abs(Int($0)) > 200 } ?? 0
        XCTAssertEqual(Double(sound), 2_440, accuracy: 80, "the last 50 ms before the change are missing")
        finish(harness, hardware)
    }

    // MARK: - One opening after another

    private struct DirectStart {
        let hardware: FakeAudioHardware
        let engine: DirectChosenEngine
        let box = Box()
        let notifications = HitCounter()
    }

    /// An engine of its own at 48 kHz that counts what it asks of the recorder.
    private func directStart() throws -> DirectStart {
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        let target = try XCTUnwrap(DirectChosenTarget.resolve(hardware: hardware, uid: "airpods"))
        let made = DirectStart(
            hardware: hardware, engine: DirectChosenEngine(hardware: hardware, target: target)
        )
        let box = made.box
        try made.engine.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            guard let data = buffer.floatChannelData?[0] else { return }
            box.add(
                Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength))),
                rate: buffer.format.sampleRate
            )
        }
        let notifications = made.notifications
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: made.engine.configurationIdentity, queue: nil
        ) { _ in notifications.increment() }
        addTeardownBlock { NotificationCenter.default.removeObserver(observer) }
        return made
    }

    /// Waits for the engine's reports while the main queue keeps running, on
    /// which other observers may take them.
    private func awaitReports(of engine: DirectChosenEngine) async {
        await withCheckedContinuation { (posted: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                engine.drainNotificationsForTesting()
                posted.resume()
            }
        }
    }

    /// Changes the device to 24 kHz once, between the first callback and the
    /// running state, so that `start()` has to open a second IOProc.
    private func changeRateBeforeRunning(_ made: DirectStart, then: @escaping @Sendable () -> Void) {
        let hardware = made.hardware
        let changed = HitCounter()
        made.engine.beforeRunningForTesting = {
            guard changed.value == 0 else { return }
            changed.increment()
            then()
            hardware.updateDevice(2) { $0.formats[202] = FakeAudioHardware.floatFormat(rate: 24_000) }
            hardware.triggerSynchronously(.deviceInputStreamFormat(2))
        }
    }

    /// The opening before the replacement had sound. A cancel in between must
    /// not take that for sound of the replacement and leave `start()` waiting.
    func testCancelWhileTheReplacementOpensEndsTheStart() throws {
        let made = try directStart()
        let (hardware, engine) = (made.hardware, made.engine)
        let cancelledAt = LockedDate()
        changeRateBeforeRunning(made) {
            hardware.autoEmitFrames = 0
            hardware.onCall = { call in
                guard call == "createIOProc" else { return }
                hardware.clearOnCall()
                cancelledAt.set(Date())
                engine.cancelStart()
            }
        }
        XCTAssertThrowsError(try engine.start()) {
            XCTAssertEqual(($0 as? AudioEngineException)?.name, "DotChosenCancelled")
        }
        let cancelled = try XCTUnwrap(cancelledAt.value, "no replacement was opened")
        // Without the cancel it would wait 3 s for a callback.
        XCTAssertLessThan(Date().timeIntervalSince(cancelled), 1.5, "start() went on after the cancel")
        XCTAssertEqual(hardware.runningProcCount(for: 2), 0, "a start that threw left the microphone open")
        engine.stop()
        engine.reset()
        XCTAssertEqual(hardware.runningProcCount(for: 2), 0)
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
        XCTAssertEqual(hardware.listenerCount, 0)
    }

    func testAReplacementThatCannotStartLeavesNothingOpenAndClosesNothingTwice() throws {
        let made = try directStart()
        let (hardware, engine) = (made.hardware, made.engine)
        changeRateBeforeRunning(made) {
            hardware.failStart = AudioHALError(operation: "AudioDeviceStart", status: -1)
        }
        XCTAssertThrowsError(try engine.start()) {
            XCTAssertEqual(($0 as? AudioEngineException)?.name, "DotChosenIOProc")
        }
        engine.stop()
        engine.reset()
        XCTAssertEqual(hardware.violations, [])
        XCTAssertEqual(hardware.runningProcCount(for: 2), 0)
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
        XCTAssertEqual(hardware.listenerCount, 0)
    }

    /// No event comes for the change, so nothing but `start()` itself can tell
    /// the recorder that its tap is still at the old rate.
    func testAChangeOnlyTheStartNoticesAsksForANewTap() async throws {
        let made = try directStart()
        let hardware = made.hardware
        hardware.onCall = { call in
            guard call == "startIOProc" else { return }
            hardware.clearOnCall()
            hardware.updateDevice(2) { $0.formats[202] = FakeAudioHardware.floatFormat(rate: 24_000) }
        }
        try made.engine.start()
        XCTAssertTrue(made.engine.isRunning)
        await awaitReports(of: made.engine)
        XCTAssertEqual(made.notifications.value, 1, "the recorder keeps a tap that takes no sound")
        XCTAssertEqual(hardware.createCount(for: 2), 2)
        made.engine.stop()
        made.engine.reset()
    }

    func testAFormatThatCannotBeReadStopsTheInputInsteadOfMisreadingIt() async throws {
        let made = try directStart()
        let hardware = made.hardware
        try made.engine.start()
        emitTone(hardware, device: 2, frames: 9_600)
        await assertEventually({ made.box.all.count > 4_000 }, "no sound before the change")
        hardware.updateDevice(2) {
            $0.formats[202]?.mFormatFlags |= kAudioFormatFlagIsBigEndian
        }
        hardware.triggerSynchronously(.deviceInputStreamFormat(2))
        XCTAssertFalse(made.engine.isRunning)
        await awaitReports(of: made.engine)
        XCTAssertEqual(made.notifications.value, 1)
        for _ in 0..<20 { hardware.emitRunning([Float](repeating: 0.5, count: 480), to: 2) }
        made.engine.finishInput()
        XCTAssertFalse(made.box.all.contains(0.5), "sound was read in the wrong format")
        made.engine.stop()
        made.engine.reset()
    }

    /// The recorder observes route changes on the main queue, and Stop waits on
    /// the main thread for the queue that opens the input: an input that waits
    /// for its report to be read would stop Dot for good.
    func testAReportedChangeNeverWaitsForTheMainThread() throws {
        let made = try directStart()
        let (hardware, engine) = (made.hardware, made.engine)
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main
        ) { _ in }
        defer { NotificationCenter.default.removeObserver(observer) }
        changeRateBeforeRunning(made) {}
        let started = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? engine.start()
            started.signal()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 3), .success, "start() waits for the main thread")
        let handled = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            hardware.triggerSynchronously(.deviceAlive(2))
            handled.signal()
        }
        XCTAssertEqual(handled.wait(timeout: .now() + 3), .success, "an event waits for the main thread")
        engine.stop()
        engine.reset()
    }

    /// A stop the HAL holds leaves the IO thread running, so the dropped
    /// blocks are counted only once that stop has returned.
    func testBlocksDroppedDuringASlowStopAreCounted() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let made = try directStart()
        let hardware = made.hardware
        try made.engine.start()
        let gate = DispatchSemaphore(value: 0)
        hardware.holdStop(on: gate)
        made.engine.stop()
        hardware.emitRunning([Float](repeating: 0.5, count: 48_000), to: 2)
        XCTAssertTrue(warningLines(at: url, event: "capture.chosen.ring.dropped").isEmpty)
        gate.signal()
        await assertEventually({ hardware.destroyCount(for: 2) == 1 }, "the IOProc was not destroyed")
        await assertEventually(
            { [self] in warningLines(at: url, event: "capture.chosen.ring.dropped").last?["blocks"] as? Int == 1 },
            "the block dropped during the stop is missing", timeout: 2
        )
        made.engine.reset()
    }

    /// The HAL reports one change through several properties, and some of them
    /// arrive when the new opening already runs at the new format.
    func testRepeatedReportsOfOneChangeDoNotReopenTheMicrophone() async throws {
        let made = try directStart()
        let hardware = made.hardware
        try made.engine.start()
        hardware.triggerSynchronously(.deviceInputStreamFormat(2))
        hardware.triggerSynchronously(.deviceNominalSampleRate(2))
        XCTAssertTrue(made.engine.isRunning, "a report without a change stopped the input")
        await awaitReports(of: made.engine)
        XCTAssertEqual(made.notifications.value, 0)
        // A device that was gone may have left a dead IOProc behind.
        hardware.triggerSynchronously(.deviceAlive(2))
        XCTAssertFalse(made.engine.isRunning)
        await awaitReports(of: made.engine)
        XCTAssertEqual(made.notifications.value, 1)
        made.engine.stop()
        made.engine.reset()
    }

    private final class LockedDate: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date?
        func set(_ date: Date) { lock.withLock { self.date = date } }
        var value: Date? { lock.withLock { date } }
    }

    /// Wraps the take's engine to record the order of the calls on the real
    /// Stop path.
    private final class CallOrderEngine: CaptureEngine, @unchecked Sendable {
        private let wrapped: CaptureEngine
        private let lock = NSLock()
        private var order: [String] = []
        init(_ wrapped: CaptureEngine) { self.wrapped = wrapped }
        var events: [String] { lock.withLock { order } }
        private func note(_ event: String) { lock.withLock { order.append(event) } }
        var configurationIdentity: AnyObject? { wrapped.configurationIdentity }
        var isRunning: Bool { wrapped.isRunning }
        func selectInputDevice(uid: String) throws { try wrapped.selectInputDevice(uid: uid) }
        func inputFormat(forBus bus: AVAudioNodeBus) throws -> AVAudioFormat {
            try wrapped.inputFormat(forBus: bus)
        }
        func installTap(
            onBus bus: AVAudioNodeBus, bufferSize: AVAudioFrameCount,
            format: AVAudioFormat?,
            block: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
        ) throws { try wrapped.installTap(onBus: bus, bufferSize: bufferSize, format: format, block: block) }
        func removeTap(onBus bus: AVAudioNodeBus) { wrapped.removeTap(onBus: bus) }
        func prepare() throws { try wrapped.prepare() }
        func start() throws { try wrapped.start() }
        func stop() { note("stop"); wrapped.stop() }
        func reset() { note("reset"); wrapped.reset() }
        func currentDeviceUID() -> String? { wrapped.currentDeviceUID() }
        func recordingDeviceUID() -> String? { wrapped.recordingDeviceUID() }
        func finishInput() { note("finishInput"); wrapped.finishInput() }
    }

    private final class EngineBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: CallOrderEngine?
        func set(_ engine: CallOrderEngine) { lock.withLock { value = engine } }
        func get() -> CallOrderEngine? { lock.withLock { value } }
    }

    /// The real Stop path: `claimStop` retires the session and drains the
    /// running engine with `finishInput` before `stop`. A signal that changes
    /// frequency in its last 200 ms and ends in a partial block must reach the
    /// take in full, apart from the converter's own known latency.
    /// `DirectCaptureEngine` is the reference.
    func testClaimStopDrainsTheFinalPartialBlock() async throws {
        for backend in ["chosen", "direct_capture"] {
            for queuedReconcile in [false, true] {
                try await checkStopTail(backend: backend, queuedReconcile: queuedReconcile)
            }
        }
    }

    private func checkStopTail(backend: String, queuedReconcile: Bool) async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        guard case .eligible(let builtIn) = DirectDeviceEligibility.resolveBuiltIn(
            hardware: hardware, preferring: 1
        ) else {
            XCTFail("the built-in target did not resolve")
            return
        }
        let chosenBox = EngineBox()
        let referenceBox = EngineBox()
        let chosen = chosenFactory(hardware)
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeEngine: { (referenceBox.get() as CaptureEngine?) ?? SimpleCaptureEngine() },
            makeChosenEngine: { uid in
                guard let uid, let engine = chosen(uid) else { return nil }
                let observed = CallOrderEngine(engine)
                chosenBox.set(observed)
                return observed
            },
            deviceRate: { uid in
                guard uid == "airpods" else { return 48_000 }
                return hardware.deviceForTesting(2)?.formats[202]?.mSampleRate ?? 48_000
            }
        )
        harness.warm()
        if backend == "direct_capture" {
            guard let reference = harness.standby.borrow(builtIn) else {
                XCTFail("the reference engine did not borrow the standby")
                return
            }
            referenceBox.set(CallOrderEngine(reference))
        }
        if backend == "chosen" {
            try await startChosen(harness)
        } else {
            let box = ReportBox()
            harness.recorder.start(deviceUID: nil) { box.set($0) }
            await assertEventually({ box.report != nil }, "the reference start did not answer")
            guard case .success? = box.report?.result else {
                throw RecorderError.engineFailed("the reference start failed")
            }
        }
        harness.recorder.drainForDirectCaptureTests()
        if backend == "chosen" {
            // The chosen take starts as a candidate beside the built-in input;
            // move the handover to AirPods before measuring its final block.
            let builtInWord = tone(frequency: 440, frames: 14_400, rate: 48_000, amplitude: 0.003)
            let chosenWord = tone(frequency: 1_000, frames: 7_200, rate: 24_000, amplitude: 0.03)
            let chosenQuiet = [Float](repeating: 0, count: 7_200)
            var emittedBuiltIn = false
            let moveDeadline = Date().addingTimeInterval(8)
            while Date() < moveDeadline,
                  warningLines(at: url, event: "handover").last?["outcome"] as? String != "moved" {
                hardware.emitRunning(emittedBuiltIn ? chosenQuiet : builtInWord, to: 1)
                emittedBuiltIn = true
                hardware.emitRunning(chosenWord, to: 2)
                try? await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(
                warningLines(at: url, event: "handover").last?["outcome"] as? String,
                "moved", "the take did not move to the chosen input"
            )
            harness.recorder.drainForDirectCaptureTests()
            harness.standby.flush()
        }
        let deviceID: AudioDeviceID = backend == "chosen" ? 2 : 1
        guard let native = hardware.deviceForTesting(deviceID)?.formats.values.first else {
            XCTFail("no native format for device \(deviceID)")
            return
        }
        let rate = native.mSampleRate
        let blockFrames = Int((rate * 0.1).rounded())
        let lead = tone(frequency: 1_000, frames: blockFrames * 3, rate: rate, amplitude: 0.02)
        let changed = tone(frequency: 2_000, frames: blockFrames * 2, rate: rate, amplitude: 0.08)
        // 1500 frames is a partial 100 ms tap block at both 24 and 48 kHz, and
        // long enough that dropping it cannot be hidden by the converter tail.
        let partial = tone(frequency: 2_000, frames: 1_500, rate: rate, amplitude: 0.08)
        let emitted = lead + changed + partial

        // Expected take samples, converted in the same 100 ms chunks the direct
        // engines use and flushed exactly as stopCapture flushes the converter.
        let inputFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false
        ))
        let converter = try Resampler(inputFormat: inputFormat)
        var expected: [Int16] = []
        var offset = 0
        while offset < emitted.count {
            let chunk = Array(emitted[offset..<min(offset + blockFrames, emitted.count)])
            expected.append(contentsOf: try converter.convert(monoSamples: chunk, sampleRate: rate))
            offset += chunk.count
        }
        expected.append(contentsOf: try converter.flush())

        let buffersBefore = harness.handledBuffers
        // Emit in device-sized callbacks; one oversized block is dropped by the
        // sink's scratch, which would not be a real IOProc callback.
        var emittedOffset = 0
        while emittedOffset < emitted.count {
            let chunk = Array(emitted[emittedOffset..<min(emittedOffset + 512, emitted.count)])
            hardware.emitRunning(chunk, to: deviceID)
            emittedOffset += chunk.count
        }
        // Wait until the converter has accepted all emitted blocks before Stop.
        await assertEventually(
            { harness.handledBuffers >= buffersBefore + 5 },
            "the emitted audio did not reach the take: handled \(harness.handledBuffers) "
                + "from \(buffersBefore), running=\(String(describing: (backend == "chosen" ? chosenBox.get() : referenceBox.get())?.isRunning))"
        )
        if queuedReconcile { harness.recorder.checkForFormatChange() }
        guard let claim = harness.recorder.claimStop() else {
            XCTFail("\(backend)/queuedReconcile=\(queuedReconcile): no stop claim")
            return
        }
        guard case .drained(let recording) = await claim.result else {
            XCTFail("the stop claim was abandoned")
            return
        }
        let events = (backend == "chosen" ? chosenBox.get() : referenceBox.get())?.events ?? []
        XCTAssertEqual(events.first, "finishInput", "Stop did not drain the running engine first")
        if let drain = events.firstIndex(of: "finishInput"),
           let stop = events.firstIndex(of: "stop") {
            XCTAssertLessThan(drain, stop, "the engine stopped before the drain")
        } else {
            XCTFail("finishInput or stop was not called on the engine: \(events)")
        }

        // Compare the last 300 ms by 5 ms RMS envelope and pitch. The envelope
        // is insensitive to the converter's sub-sample filter phase, while a
        // two-bin lag allowance covers the converter's own known latency.
        func envelope(_ samples: [Int16], bin: Int) -> [Double] {
            stride(from: 0, to: samples.count, by: bin).map { start in
                let end = min(start + bin, samples.count)
                let sum = samples[start..<end].reduce(0.0) { $0 + Double($1) * Double($1) }
                return sqrt(sum / Double(end - start))
            }
        }
        let bin = 80
        let window = 16_000 * 3 / 10
        let expectedEnvelope = envelope(Array(expected.suffix(window)), bin: bin)
        let recordedEnvelope = envelope(Array(recording.samples.suffix(window)), bin: bin)
        var bestLag = 0
        var bestError = Double.infinity
        for lag in -2...2 {
            var sum = 0.0
            var count = 0
            for i in 0..<expectedEnvelope.count {
                let j = i + lag
                guard j >= 0, j < recordedEnvelope.count else { continue }
                let diff = expectedEnvelope[i] - recordedEnvelope[j]
                sum += diff * diff
                count += 1
            }
            guard count >= expectedEnvelope.count - 4 else { continue }
            let error = sqrt(sum / Double(count))
            if error < bestError { bestError = error; bestLag = lag }
        }
        let detail = "\(backend)/queuedReconcile=\(queuedReconcile): recorded \(recording.samples.count) "
            + "samples, expected \(expected.count), lag \(bestLag), envelope error \(bestError)"
        XCTAssertLessThan(bestError, 250, "the final signal is missing or altered: \(detail)")
        XCTAssertEqual(Self.pitch(of: Array(recording.samples.suffix(3_200))), 2_000, accuracy: 80,
                       "the 2 kHz step did not reach the end of the take: \(detail)")
        XCTAssertEqual(
            recordedEnvelope.last ?? 0, expectedEnvelope.last ?? 0, accuracy: 120,
            "the final partial block is missing: \(detail)"
        )
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    private func autoEmitTone(_ hardware: FakeAudioHardware) {
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        hardware.autoEmitRepeat = true
    }

    // MARK: - Rates that disagree, and a device that comes back

    /// A headset whose nominal rate differs from its device stream format must
    /// not lose an engine to `checkRate`: the chosen engine reads its stream
    /// format itself.
    func testNominalRateMismatchDoesNotDropAChosenEngine() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection[2] = FakeAudioHardware.floatFormat(rate: 24_000)
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: chosenFactory(hardware),
            deviceRate: { _ in 48_000 }
        )
        harness.warm()
        try await startChosen(harness)
        await assertEventually({ hardware.startCount >= 2 }, "the chosen input did not start")
        let chosenWord = tone(frequency: 1_000, frames: 7_200, rate: 24_000, amplitude: 0.03)
        let chosenQuiet = [Float](repeating: 0, count: 7_200)
        let builtInWord = tone(frequency: 440, frames: 14_400, rate: 48_000, amplitude: 0.003)
        let moveDeadline = Date().addingTimeInterval(4)
        var emittedBuiltIn = false
        while Date() < moveDeadline {
            if !emittedBuiltIn {
                hardware.emitRunning(builtInWord, to: 1)
                emittedBuiltIn = true
            } else {
                hardware.emitRunning(chosenQuiet, to: 1)
            }
            hardware.emitRunning(chosenWord, to: 2)
            try? await Task.sleep(for: .milliseconds(20))
            if harness.recorder.sampleCount > 100 { break }
        }
        // Keep the built-in quiet so the handover can move to the chosen input.
        let handoverDeadline = Date().addingTimeInterval(4)
        while Date() < handoverDeadline {
            hardware.emitRunning(chosenWord, to: 2)
            hardware.emitRunning(chosenQuiet, to: 1)
            try? await Task.sleep(for: .milliseconds(20))
            if warningLines(at: url, event: "handover").last?["outcome"] as? String == "moved" { break }
        }
        hardware.emitRunning(chosenWord, to: 2)
        harness.recorder.drainForDirectCaptureTests()
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.deviceUID, "airpods", "the take did not move")
        XCTAssertGreaterThan(
            recording.deviceSamples.map { Int(abs(Int($0))) }.max() ?? 0, 500,
            "no sound from the chosen input"
        )
        XCTAssertEqual(Self.pitch(of: recording.deviceSamples), 1_000, accuracy: 40)
        let raised = harness.log.fields(of: "capture.engine.raised")
        XCTAssertTrue(
            raised.allSatisfy { field(in: $0, "exception") != "DotStaleFormat" },
            "checkRate dropped the chosen engine"
        )
        XCTAssertEqual(hardware.createCount(for: 2), 1, "an extra engine was opened")
        finish(harness, hardware)
    }

    /// A device-alive loss and recovery while `start()` waits must not leave a
    /// sticky `deviceGone` that ends the opening.
    func testDeviceReturningWhileStartWaitsDoesNotStickAsGone() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        hardware.silentStarts[2] = 1
        hardware.suppressFirstStarts(1, device: 2)
        hardware.onCall = { call in
            guard call == "startIOProc",
                  hardware.liveProcSnapshot.contains(where: { $0.device == 2 && $0.running })
            else { return }
            hardware.clearOnCall()
            hardware.updateDevice(2) { $0.alive = false }
            hardware.triggerSynchronously(.deviceAlive(2))
            hardware.updateDevice(2) { $0.alive = true }
            hardware.triggerSynchronously(.deviceAlive(2))
        }
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: chosenFactory(hardware),
            deviceRate: { _ in 48_000 }
        )
        harness.warm()
        try await startChosen(harness)
        let chosenWord = tone(frequency: 1_000, frames: 7_200, rate: 48_000, amplitude: 0.03)
        let chosenQuiet = [Float](repeating: 0, count: 7_200)
        let builtInWord = tone(frequency: 440, frames: 14_400, rate: 48_000, amplitude: 0.003)
        hardware.emitRunning(builtInWord, to: 1)
        await assertEventually({ harness.recorder.sampleCount > 100 }, "no built-in word")
        let moveDeadline = Date().addingTimeInterval(4)
        while Date() < moveDeadline,
              warningLines(at: url, event: "handover").last?["outcome"] as? String != "moved" {
            hardware.emitRunning(chosenWord, to: 2)
            hardware.emitRunning(chosenQuiet, to: 1)
            try? await Task.sleep(for: .milliseconds(20))
        }
        hardware.emitRunning(chosenWord, to: 2)
        harness.recorder.drainForDirectCaptureTests()
        let recording = harness.recorder.stop()
        XCTAssertGreaterThan(
            recording.deviceSamples.map { Int(abs(Int($0))) }.max() ?? 0, 500,
            "no sound from the chosen input"
        )
        let raised = harness.log.fields(of: "capture.engine.raised")
        XCTAssertTrue(
            raised.allSatisfy { field(in: $0, "exception") != "DotChosenDeviceGone" },
            "a recovered device ended the start as gone"
        )
        XCTAssertEqual(hardware.createCount(for: 2), 1, "an extra engine was opened")
        finish(harness, hardware)
    }

    // MARK: - Random orders of events

    private enum RandomEvent: String, CaseIterable {
        case format, rate, alive, callback, stop, rebuild
    }

    private final class RandomTake: @unchecked Sendable {
        let hardware: FakeAudioHardware
        let engine: DirectChosenEngine
        let box = Box()
        let takeQueue = DispatchQueue(label: "test.random.take")
        private let lock = NSLock()
        private var tapFormat: AVAudioFormat
        private var endedWithError = false
        private var ended = false
        private var random: SeededRandom
        let seed: UInt64
        private var observer: NSObjectProtocol?
        private var armed = 0
        private var isSettling = false
        private var reconciles = 0
        private let bursts = DispatchGroup()

        init(seed: UInt64) throws {
            self.seed = seed
            self.random = SeededRandom(state: seed)
            let hardware = airPodsHardwareStatic()
            self.hardware = hardware
            let target = try XCTUnwrap(DirectChosenTarget.resolve(hardware: hardware, uid: "airpods"))
            self.engine = DirectChosenEngine(hardware: hardware, target: target)
            self.tapFormat = try engine.inputFormat(forBus: 0)
            try installTap(tapFormat)
            self.observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine.configurationIdentity, queue: nil
            ) { [weak self] _ in self?.reconcile() }
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }

        private func installTap(_ format: AVAudioFormat) throws {
            tapFormat = format
            try engine.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                let frames = Int(buffer.frameLength)
                guard let data = buffer.floatChannelData?[0], frames > 0 else { return }
                self?.box.add(
                    Array(UnsafeBufferPointer(start: data, count: frames)),
                    rate: buffer.format.sampleRate
                )
            }
        }

        /// Mirrors `CaptureRouteChange.decision` on the engine's serial queue.
        func reconcile() {
            lock.withLock { reconciles += 1 }
            takeQueue.async { [self] in
                guard !self.lock.withLock({ self.ended }) else { return }
                guard (try? hardware.isAlive(2)) != false else { return }
                guard let format = try? engine.inputFormat(forBus: 0) else {
                    lock.withLock { endedWithError = true }
                    return
                }
                let matches = format.sampleRate == tapFormat.sampleRate
                    && format.channelCount == tapFormat.channelCount
                if !engine.isRunning || !matches {
                    engine.removeTap(onBus: 0)
                    do {
                        try installTap(format)
                        try engine.start()
                    } catch {
                        lock.withLock { endedWithError = true }
                    }
                }
            }
        }

        func armFirstCallbackHook() {
            let variant = lock.withLock { random.int(3) }
            hardware.setFirstSinkWriteHook { [weak self] in
                guard let self else { return }
                switch variant {
                case 0:
                    hardware.updateDevice(2) {
                        $0.formats[202] = FakeAudioHardware.int16Format(rate: 48_000)
                    }
                case 1:
                    hardware.updateDevice(2) {
                        $0.formats[202] = FakeAudioHardware.floatFormat(rate: 24_000)
                    }
                default:
                    hardware.updateDevice(2) {
                        $0.formats[202] = FakeAudioHardware.floatFormat(rate: 16_000)
                    }
                }
                // Re-arm for the next IOProc and deliver a short burst so an
                // event can land between a callback and the end of start().
                guard self.lock.withLock({ self.armed < 60 && !self.isSettling }) else { return }
                self.lock.withLock { self.armed += 1 }
                self.armFirstCallbackHook()
                let burst = DispatchQueue(label: "test.random.race", qos: .userInteractive)
                for _ in 0..<60 { burst.async(group: self.bursts) { self.hardware.fireFormatListeners(2) } }
            }
        }

        func runEvents(count: Int) {
            for _ in 0..<count {
                let event = RandomEvent.allCases[lock.withLock { random.int(RandomEvent.allCases.count) }]
                switch event {
                case .format, .rate:
                    let rate = lock.withLock { random.pick([16_000.0, 24_000.0, 48_000.0]) }
                    let intPCM = lock.withLock { random.int(3) } == 0
                    let native = intPCM
                        ? FakeAudioHardware.int16Format(rate: rate)
                        : FakeAudioHardware.floatFormat(rate: rate)
                    hardware.updateDevice(2) { $0.formats[202] = native }
                    if event == .rate { hardware.trigger(.deviceNominalSampleRate(2)) }
                    reconcile()
                case .alive:
                    let alive = lock.withLock { random.int(2) } == 0
                    hardware.updateDevice(2) { $0.alive = alive }
                    hardware.trigger(.deviceAlive(2))
                    reconcile()
                case .callback:
                    emitToneStatic(hardware, device: 2, frames: 2_400)
                case .stop:
                    takeQueue.async { self.engine.stop() }
                case .rebuild:
                    armFirstCallbackHook()
                    reconcile()
                }
            }
        }

        /// Cancels the take while its last events are still being worked on.
        ///
        /// - Returns: how many IOProcs existed when the cancel had returned.
        func cancel() -> Int {
            lock.withLock { ended = true }
            engine.cancelStart()
            let created = hardware.createCount(for: 2)
            takeQueue.sync { [self] in
                engine.stop()
                engine.reset()
            }
            return created
        }

        /// Waits until every event, and all it led to, has been handled: a
        /// whole round in which nothing new was queued.
        private func quiesce() {
            var before: Int
            repeat {
                before = activity
                takeQueue.sync {}
                bursts.wait()
                while hardware.deliveredQueuedListeners < hardware.queuedListenerBlocks {
                    Thread.sleep(forTimeInterval: 0.001)
                }
                engine.drainNotificationsForTesting()
                takeQueue.sync {}
            } while activity != before
        }

        private var activity: Int { hardware.queuedListenerBlocks + lock.withLock { reconciles } }

        /// Brings the device back, changes its rate a last time and plays 1 kHz.
        ///
        /// After the route change that follows a returning device only the
        /// engine's own events may keep the take going.
        func settleAndCollect() -> (samples: [Float], rate: Double, running: Bool, endedWithError: Bool) {
            lock.withLock { isSettling = true }
            quiesce()
            hardware.setFirstSinkWriteHook {}
            hardware.updateDevice(2) { $0.alive = true }
            hardware.trigger(.deviceAlive(2))
            quiesce()
            lock.withLock { endedWithError = false }
            reconcile()
            quiesce()
            let finalRate = lock.withLock { random.pick([16_000.0, 24_000.0, 48_000.0]) }
            hardware.updateDevice(2) {
                $0.formats[202] = FakeAudioHardware.floatFormat(rate: finalRate)
            }
            quiesce()
            box.reset()
            let framesPerChunk = 2_400
            let chunks = Int((finalRate / Double(framesPerChunk)).rounded(.up)) + 1
            for _ in 0..<chunks {
                emitToneStatic(hardware, device: 2, frames: framesPerChunk)
            }
            let running = engine.isRunning
            takeQueue.sync { engine.finishInput() }
            return (box.all, box.allRates.last ?? 0, running, lock.withLock { endedWithError })
        }

        func close() {
            engine.stop()
            engine.reset()
        }
    }

    /// Takes of random events from three logged seeds. Every third take is
    /// cancelled while it works on its last events: it ends with nothing open,
    /// and only an opening the HAL already worked on may still have been made.
    /// Every other take plays 1 kHz at the end, or it has ended with an error;
    /// a take that says it runs and gives no sound fails the test.
    func testRandomisedEventOrdersNeverLeaveARunningTakeWithoutSound() async throws {
        let (_, restore) = try openTempLog()
        defer { restore() }
        try await withCheckedThrowingContinuation { (played: CheckedContinuation<Void, Error>) in
            DispatchQueue.global().async {
                played.resume(with: Result { try Self.playRandomTakes() })
            }
        }
    }

    private nonisolated static func playRandomTakes() throws {
        var (cancelled, sounding, ended) = (0, 0, 0)
        for seed: UInt64 in [0x2026_1229_A5E3_7B19, 0x2026_1229_5EED_1A2B, 0x2026_1229_C0FF_EE01] {
            Log.shared.info("test.random.seed", ["seed": .string(String(seed, radix: 16))])
            for index in 0..<40 {
                let label = "seed \(String(seed, radix: 16)), take \(index)"
                let take = try RandomTake(seed: seed &+ UInt64(index) &* 0x9E37_79B9_7F4A_7C15)
                take.runEvents(count: 24)
                if index % 3 == 0 {
                    cancelled += 1
                    let created = take.cancel()
                    XCTAssertFalse(take.engine.isRunning, "\(label): still running after a cancel")
                    XCTAssertLessThanOrEqual(
                        take.hardware.createCount(for: 2), created + 1,
                        "\(label): the cancelled take opened the device again"
                    )
                } else {
                    let result = take.settleAndCollect()
                    let pcm = result.samples.map { Int16(clamping: Int(($0 * 32_768).rounded())) }
                    if result.running {
                        sounding += 1
                        XCTAssertGreaterThan(
                            pcm.map { abs(Int($0)) }.max() ?? 0, 500, "\(label): runs without sound"
                        )
                        // The pitch at the rate the tap was told, not at 16 kHz.
                        let heard = Self.pitch(of: pcm) * result.rate / Double(WAVSpec.sampleRate)
                        XCTAssertEqual(heard, 1_000, accuracy: 60, "\(label): wrong pitch")
                    } else {
                        ended += 1
                        XCTAssertTrue(result.endedWithError, "\(label): stopped without an error")
                    }
                    take.close()
                }
                XCTAssertEqual(take.hardware.runningProcCount(for: 2), 0, "\(label): an IOProc runs on")
                XCTAssertEqual(take.hardware.createCount, take.hardware.destroyCount, label)
                XCTAssertEqual(take.hardware.listenerCount, 0, label)
                XCTAssertEqual(take.hardware.violations, [], label)
            }
        }
        print("random takes: \(cancelled) cancelled, \(sounding) sounding, \(ended) ended")
        XCTAssertGreaterThan(sounding, 60, "too few takes reached the check for sound")
    }
}

private func airPodsHardwareStatic() -> FakeAudioHardware {
    let hardware = FakeAudioHardware()
    hardware.setDevice(FakeAudioDevice(
        id: 2, uid: "airpods", alive: true,
        transport: kAudioDeviceTransportTypeBluetooth,
        streams: [202],
        formats: [202: FakeAudioHardware.floatFormat(rate: 48_000)]
    ))
    hardware.triggerFormatListenersOnChange = true
    hardware.autoEmitFrames = 64
    hardware.autoEmitValue = 0
    hardware.autoEmitRepeat = true
    return hardware
}

private func emitToneStatic(
    _ hardware: FakeAudioHardware,
    device: AudioDeviceID,
    frequency: Double = 1_000,
    frames: Int = 4_800,
    amplitude: Float = 0.03
) {
    guard let native = hardware.deviceForTesting(device)?.formats.values.first else { return }
    let rate = native.mSampleRate
    let floatTone = (0..<frames).map {
        amplitude * Float(sin(2 * Double.pi * frequency * Double($0) / rate))
    }
    if native.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0 {
        hardware.emitInt16(
            floatTone.map { Int16(clamping: Int(($0 * 32_768).rounded())) }, to: device
        )
    } else {
        hardware.emitRunning(floatTone, to: device)
    }
}

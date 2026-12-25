import AVFoundation
import CoreAudio
import DotCore
import Foundation
import XCTest
@testable import Dot

/// The handover from the built-in microphone to the chosen input.
@MainActor
final class MicrophoneHandoverTests: XCTestCase {
    private final class ReportBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Recorder.StartReport?
        func set(_ report: Recorder.StartReport) {
            lock.lock()
            value = report
            lock.unlock()
        }
        var report: Recorder.StartReport? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private final class StringBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        func set(_ next: String?) {
            lock.lock()
            value = next
            lock.unlock()
        }
        var get: String? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private enum InputChoice: String, CaseIterable {
        case explicit
        case systemDefault

        var deviceUID: String? { self == .explicit ? "airpods" : nil }
    }

    private final class BoolBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool = false) { self.value = value }
        var get: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        func set(_ next: Bool) {
            lock.lock()
            value = next
            lock.unlock()
        }
        func take() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            let current = value
            value = false
            return current
        }
    }

    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: TimeInterval
        init(_ start: TimeInterval = 1_000) { time = start }
        var now: @Sendable () -> TimeInterval {
            { [self] in
                lock.lock()
                defer { lock.unlock() }
                return time
            }
        }
        func advance(_ seconds: TimeInterval) {
            lock.lock()
            time += seconds
            lock.unlock()
        }
    }

    private final class AdmissionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var armed = false
        private var entered = false
        private let release = DispatchSemaphore(value: 0)

        func arm() {
            lock.lock()
            armed = true
            lock.unlock()
        }

        var hook: @Sendable () -> Void {
            { [self] in
                lock.lock()
                let block = armed
                if block {
                    armed = false
                    entered = true
                }
                lock.unlock()
                if block { release.wait() }
            }
        }

        var didEnter: Bool {
            lock.lock()
            defer { lock.unlock() }
            return entered
        }

        func allow() { release.signal() }
    }

    private final class SampleCollector: AppleLiveSpeechEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var collected: [Int16] = []

        func start(
            locale: Locale,
            onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
            onFailure: @escaping @Sendable (Error) -> Void
        ) async throws {}

        func feed(_ samples: [Int16]) async throws {
            append(samples)
        }

        private func append(_ samples: [Int16]) {
            lock.lock()
            collected.append(contentsOf: samples)
            lock.unlock()
        }

        func finishInput() {}
        func cancelAndFinishNow() async {}

        var fed: [Int16] {
            lock.lock()
            defer { lock.unlock() }
            return collected
        }
    }

    private func assertEventually(
        _ predicate: @escaping () -> Bool,
        _ message: String,
        timeout: TimeInterval = 5,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(predicate(), message, line: line)
    }

    private func airPodsHardware(_ choice: InputChoice = .explicit) -> FakeAudioHardware {
        let hardware = FakeAudioHardware()
        hardware.setDevice(FakeAudioDevice(
            id: 2,
            uid: "airpods",
            alive: true,
            transport: kAudioDeviceTransportTypeBluetooth,
            streams: [202],
            formats: [202: FakeAudioHardware.floatFormat()]
        ))
        if choice == .systemDefault {
            hardware.setDefaultDevice(2)
        }
        return hardware
    }

    private func tone(
        frequency: Double,
        frames: Int,
        rate: Double = 48_000,
        amplitude: Float
    ) -> [Float] {
        var samples = [Float](repeating: 0, count: frames)
        for frame in 0..<frames {
            samples[frame] = amplitude
                * Float(sin(2 * Double.pi * frequency * Double(frame) / rate))
        }
        return samples
    }

    private func room(_ frames: Int) -> [Float] {
        tone(frequency: 440, frames: frames, amplitude: 0.003)
    }

    private func speech(_ frames: Int) -> [Float] {
        tone(frequency: 440, frames: frames, amplitude: 0.03)
    }

    private func zeroingFirst30ms(_ samples: [Float], rate: Double = 48_000) -> [Float] {
        var result = samples
        let frames = Int((rate * 0.03).rounded())
        for index in 0..<min(result.count, frames) { result[index] = 0 }
        return result
    }

    private func pcm16(_ samples: [Float], rate: Double = 48_000) throws -> [Int16] {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: rate,
            channels: 1,
            interleaved: false
        ))
        let resampler = try Resampler(inputFormat: format)
        var result = try resampler.convert(monoSamples: samples, sampleRate: rate)
        result.append(contentsOf: try resampler.flush())
        return result
    }

    /// Starts a take on the chosen input with the built-in microphone beside it.
    private func startChosen(
        _ harness: DirectCaptureHarness,
        choice: InputChoice = .explicit
    ) async throws -> ReportBox {
        let box = ReportBox()
        harness.recorder.start(deviceUID: choice.deviceUID) { box.set($0) }
        await assertEventually({ box.report != nil }, "the start did not answer")
        guard case .success? = box.report?.result else {
            throw RecorderError.engineFailed("the start failed")
        }
        return box
    }

    private func airPodsHarness(
        _ choice: InputChoice = .explicit
    ) -> (hardware: FakeAudioHardware, harness: DirectCaptureHarness) {
        let hardware = airPodsHardware(choice)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        return (hardware, DirectCaptureHarness(hardware: hardware))
    }

    private func startDefaultTake(_ harness: DirectCaptureHarness) async -> Bool {
        let box = ReportBox()
        harness.recorder.start(deviceUID: nil) { box.set($0) }
        await assertEventually({ box.report != nil }, "the start did not answer")
        guard case .success? = box.report?.result else {
            harness.standby.flush()
            harness.finish()
            XCTFail("the direct start failed: \(String(describing: box.report))")
            return false
        }
        return true
    }

    private func moveToChosen(_ harness: DirectCaptureHarness, hardware: FakeAudioHardware) async {
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(14_400) + room(14_400))
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "the prefix did not arrive")
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        hardware.emitRunning(room(4_800))
    }

    private func finishTake(_ harness: DirectCaptureHarness, hardware: FakeAudioHardware) {
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    private func stopAndFinish(_ harness: DirectCaptureHarness, hardware: FakeAudioHardware) {
        _ = harness.recorder.stop()
        finishTake(harness, hardware: hardware)
    }

    private func openTempLog() throws -> (url: URL, restore: () -> Void) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-handover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(Log.fileName)
        let previous = Log.shared.url
        XCTAssertTrue(Log.shared.openFile(at: url))
        return (url, {
            if let previous { _ = Log.shared.openFile(at: previous) }
            try? FileManager.default.removeItem(at: directory)
        })
    }

    private func handoverLines(at url: URL) throws -> [[String: Any]] {
        Log.shared.flush()
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]).flatMap { $0 }
        }.filter { $0["event"] as? String == "handover" }
    }

    // MARK: - Start

    func testTheTakeStartsOnTheBuiltInMicrophoneWhileTheChosenInputIsStillOpening() async throws {
        for choice in InputChoice.allCases {
            try await runStart(choice)
        }
    }

    private func runStart(_ choice: InputChoice) async throws {
        let hardware = airPodsHardware(choice)
        hardware.autoEmitFrames = 1
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(hardware: hardware)
        let gate = DispatchSemaphore(value: 0)
        harness.fallback.holdNextStart(on: gate)
        var released = false
        defer { if !released { gate.signal() } }
        harness.warm()

        let pressed = CACurrentMediaTime()
        let box = ReportBox()
        harness.recorder.start(deviceUID: choice.deviceUID) { box.set($0) }
        let callMilliseconds = (CACurrentMediaTime() - pressed) * 1000
        await assertEventually({ box.report != nil }, "the start waited for the chosen input", timeout: 2)
        XCTAssertLessThan(callMilliseconds, 100, "the press waited for the chosen input")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        XCTAssertTrue(harness.recorder.isRecording)
        XCTAssertEqual(harness.fallback.startCount, 0, "the chosen input opened before the press was answered")

        // A word spoken before the chosen input has opened reaches the take.
        let word = tone(frequency: 440, frames: 4_800, amplitude: 0.2)
        hardware.emitRunning(word)
        let expected = try pcm16(zeroingFirst30ms([Float(0)] + word))
        await assertEventually(
            { harness.recorder.sampleCount > 1_000 },
            "nothing from the first word reached the take"
        )
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.samples, expected, "the first word was not in the take")
        XCTAssertTrue(harness.recorder.isRecording == false)

        released = true
        gate.signal()
        await assertEventually({ harness.fallback.stopCount >= 1 }, "the abandoned chosen input was not closed")
        finishTake(harness, hardware: hardware)
    }

    // MARK: - The move

    func testAMovedTakeKeepsTheCurrentPrefixAndOnlyWhatNextDeliversAfterTheMove() async throws {
        for choice in InputChoice.allCases {
            try await runMove(choice)
        }
    }

    private func runMove(_ choice: InputChoice) async throws {
        let (hardware, harness) = airPodsHarness(choice)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        _ = try await startChosen(harness, choice: choice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open beside the built-in microphone"
        )
        harness.recorder.drainForDirectCaptureTests()

        let currentSignal = room(4_800) + speech(14_400) + room(14_400)
        hardware.emitRunning(currentSignal)
        let zeroLead = [Float](repeating: 0, count: 64)
        let prefixUntilTail = try pcm16(zeroingFirst30ms(zeroLead + currentSignal))
        await assertEventually(
            { harness.recorder.sampleCount > 10_000 },
            "the built-in microphone prefix did not arrive"
        )
        let oldSource = harness.recorder.takeSampleSource
        let copied = oldSource?.samples(in: 0..<(prefixUntilTail.count / 2))
        XCTAssertNotNil(copied)

        // What the chosen input heard before the move is dropped.
        let heardBefore = room(4_800) + speech(14_400) + room(14_400)
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let reference = try Resampler(inputFormat: format)
        let beforeOutput = try reference.convert(monoSamples: heardBefore, sampleRate: 48_000)
        let beforeCount = beforeOutput.count
        harness.fallback.feed(heardBefore)

        // Another block of the built-in microphone asks the rule when the
        // chosen input is ready and both have been quiet long enough.
        let tailRoom = room(4_800)
        hardware.emitRunning(tailRoom)
        let prefix = try pcm16(zeroingFirst30ms(zeroLead + currentSignal + tailRoom))
        await assertEventually({ changed.get == "airpods" }, "the take did not move to the chosen input")
        XCTAssertEqual(harness.hardware.runningProcCount, 0, "the built-in IOProc was left running after the move")
        XCTAssertGreaterThanOrEqual(
            harness.recorder.sampleCount,
            prefix.count,
            "the sample count fell at the move"
        )
        XCTAssertEqual(harness.recorder.samples(in: 0..<prefix.count), prefix)

        // A request that copied a range before the move still reads the same
        // samples afterwards, and the take reads the new store.
        if let copied, let oldSource {
            XCTAssertEqual(oldSource.samples(in: 0..<copied.count), copied)
            XCTAssertEqual(harness.recorder.samples(in: 0..<copied.count), copied)
            XCTAssertEqual(
                harness.recorder.takeSampleSource?.samples(in: 0..<prefix.count),
                prefix,
                "the take's sample source does not read the whole take after the move"
            )
        }

        let afterMove = tone(frequency: 660, frames: 4_800, amplitude: 0.2)
        let afterOutput = try reference.convert(monoSamples: afterMove, sampleRate: 48_000)
        let referenceTail = try reference.flush()
        let referenceAll = beforeOutput + afterOutput + referenceTail
        let expected = prefix + Array(referenceAll[beforeCount...])
        harness.fallback.feed(afterMove)
        await assertEventually({ harness.recorder.sampleCount > prefix.count }, "no audio arrived after the move")
        let recording = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        XCTAssertEqual(recording.samples, expected, "the moved take lost, repeated or reordered a sample")
        XCTAssertEqual(recording.deviceUID, "airpods")
        harness.finish()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    // MARK: - Stop

    func testAStopBeforeTheChosenInputOpensReturnsTheWholeTakeWithoutWaiting() async throws {
        for choice in InputChoice.allCases {
            try await runBeforeOpen(choice)
        }
    }

    private func runBeforeOpen(_ choice: InputChoice) async throws {
        let (hardware, harness) = airPodsHarness(choice)
        let gate = DispatchSemaphore(value: 0)
        harness.fallback.holdNextStart(on: gate)
        var released = false
        defer { if !released { gate.signal() } }
        harness.warm()
        _ = try await startChosen(harness, choice: choice)
        await assertEventually({ harness.fallback.startCount == 0 }, "the chosen input opened")

        let word = tone(frequency: 440, frames: 4_800, amplitude: 0.2)
        hardware.emitRunning(word)
        let expected = try pcm16(zeroingFirst30ms([Float](repeating: 0, count: 64) + word))
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "the prefix did not arrive")

        let stoppedAt = CACurrentMediaTime()
        let recording = harness.recorder.stop()
        let stopMilliseconds = (CACurrentMediaTime() - stoppedAt) * 1000
        XCTAssertLessThan(stopMilliseconds, 300, "the stop waited for the opening chosen input")
        XCTAssertEqual(recording.samples, expected, "the stop did not return the whole take once")
        XCTAssertEqual(harness.recorder.stop().sampleCount, 0, "a second stop drained the take again")

        released = true
        gate.signal()
        await assertEventually({ harness.fallback.stopCount >= 1 }, "the abandoned chosen input was not closed")
        finishTake(harness, hardware: hardware)
    }

    func testAStopRightAfterTheMoveReturnsTheWholeTakeOnce() async throws {
        for choice in InputChoice.allCases {
            try await runAfterMove(choice)
        }
    }

    private func runAfterMove(_ choice: InputChoice) async throws {
        let (hardware, harness) = airPodsHarness(choice)
        harness.warm()
        var claimed: Recorder.StopClaim?
        harness.recorder.onDeviceChange = { _ in
            claimed = harness.recorder.claimStop()
        }
        _ = try await startChosen(harness, choice: choice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        let currentSignal = room(4_800) + speech(14_400) + room(14_400)
        hardware.emitRunning(currentSignal)
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "the prefix did not arrive")
        let heardBefore = room(4_800) + speech(14_400) + room(14_400)
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let reference = try Resampler(inputFormat: format)
        _ = try reference.convert(monoSamples: heardBefore, sampleRate: 48_000)
        harness.fallback.feed(heardBefore)
        let referenceTail = try reference.flush()
        let tailRoom = room(4_800)
        hardware.emitRunning(tailRoom)
        let prefix = try pcm16(zeroingFirst30ms([Float](repeating: 0, count: 64) + currentSignal + tailRoom))
        let expected = prefix + referenceTail
        await assertEventually({ claimed != nil }, "the take did not move")
        guard let claim = claimed else { return XCTFail("no stop was claimed at the move") }
        guard case .drained(let recording) = await claim.result else {
            return XCTFail("the claimed stop was abandoned")
        }
        XCTAssertEqual(recording.samples, expected, "the stopped take is not the whole take once")
        XCTAssertEqual(recording.deviceUID, "airpods")
        finishTake(harness, hardware: hardware)
    }

    // MARK: - A chosen input that cannot take over

    func testAChosenInputThatFailsToOpenLeavesTheTakeOnTheBuiltInMicrophone() async throws {
        for choice in InputChoice.allCases {
            try await runFailsToOpen(choice)
        }
    }

    private func runFailsToOpen(_ choice: InputChoice) async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let (hardware, harness) = airPodsHarness(choice)
        harness.fallback.failNextStart()
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness, choice: choice)
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        await assertEventually(
            { (try? self.handoverLines(at: url))?.isEmpty == false },
            "a failed chosen input wrote no handover line"
        )
        XCTAssertTrue(failures.isEmpty, "a failed handover messaged the person: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        let word = tone(frequency: 440, frames: 4_800, amplitude: 0.2)
        hardware.emitRunning(word)
        let expected = try pcm16(zeroingFirst30ms([Float](repeating: 0, count: 64) + word))
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "the take stopped recording")
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.samples, expected, "a failed next changed the take")
        let lines = try handoverLines(at: url)
        XCTAssertEqual(lines.count, 1, "a take with a handover wrote more or fewer than one line")
        XCTAssertEqual(lines.first?["outcome"] as? String, "failed")
        XCTAssertEqual(lines.first?["device"] as? String, "bluetooth")
        for key in ["next_sound_ms", "moved_ms", "current_quiet_ms", "next_quiet_ms"] {
            XCTAssertNotNil(lines.first?[key] as? Int, "\(key) is not a number")
        }
        await assertEventually({ !harness.fallback.isRunning && !harness.fallback.hasTap }, "the failed input was left open")
        finishTake(harness, hardware: hardware)
    }

    func testAChosenInputThatReportsAnotherDeviceIsClosedAndTheTakeStaysOnTheBuiltIn() async throws {
        for choice in InputChoice.allCases {
            try await runReportsAnotherDevice(choice)
        }
    }

    private func runReportsAnotherDevice(_ choice: InputChoice) async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let (hardware, harness) = airPodsHarness(choice)
        harness.fallback.holdDevice("engine-other")
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness, choice: choice)
        await assertEventually(
            { (try? self.handoverLines(at: url))?.isEmpty == false },
            "the mismatched chosen input wrote no handover line"
        )
        XCTAssertTrue(failures.isEmpty)
        XCTAssertTrue(harness.recorder.isRecording)
        let word = tone(frequency: 440, frames: 4_800, amplitude: 0.2)
        hardware.emitRunning(word)
        let expected = try pcm16(zeroingFirst30ms([Float](repeating: 0, count: 64) + word))
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "the take stopped recording")
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.samples, expected)
        let lines = try handoverLines(at: url)
        XCTAssertEqual(lines.first?["outcome"] as? String, "failed")
        await assertEventually({ !harness.fallback.isRunning }, "the mismatched input was left running")
        finishTake(harness, hardware: hardware)
    }

    func testAChosenInputThatDeliversOnlyZerosNeverTakesOverAndLogsSilent() async throws {
        for choice in InputChoice.allCases {
            try await runDeliversOnlyZeros(choice)
        }
    }

    private func runDeliversOnlyZeros(_ choice: InputChoice) async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware(choice)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0.01
        let harness = DirectCaptureHarness(hardware: hardware)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness, choice: choice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(speech(4_800) + room(14_400))
        harness.fallback.feed([Float](repeating: 0, count: 4_800 * 4))
        hardware.emitRunning(room(4_800))
        XCTAssertNil(changed.get, "a chosen input that delivers only zeros took the take over")
        XCTAssertNil(failures.first)
        let recording = harness.recorder.stop()
        XCTAssertTrue(failures.isEmpty)
        XCTAssertNil(changed.get)
        XCTAssertEqual(recording.deviceUID, "builtin-mic")
        let lines = try handoverLines(at: url)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.first?["outcome"] as? String, "silent")
        XCTAssertEqual(lines.first?["device"] as? String, "bluetooth")
        await assertEventually({ !harness.fallback.isRunning }, "the silent chosen input was left running")
        finishTake(harness, hardware: hardware)
    }

    func testAChosenInputThatVanishesIsClosedAndTheTakeStaysOnTheBuiltIn() async throws {
        for choice in InputChoice.allCases {
            try await runVanishes(choice)
        }
    }

    private func runVanishes(_ choice: InputChoice) async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware(choice)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0.01
        let harness = DirectCaptureHarness(hardware: hardware)
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness, choice: choice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.setNoInput(true)
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        await assertEventually(
            { (try? self.handoverLines(at: url))?.isEmpty == false },
            "the vanished chosen input was not closed"
        )
        XCTAssertTrue(failures.isEmpty, "a vanished chosen input messaged the person: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        let word = tone(frequency: 440, frames: 4_800, amplitude: 0.2)
        hardware.emitRunning(word)
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "the take stopped recording")
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.deviceUID, "builtin-mic")
        let lines = try handoverLines(at: url)
        XCTAssertEqual(lines.first?["outcome"] as? String, "failed")
        await assertEventually({ !harness.fallback.isRunning }, "the vanished chosen input was left running")
        finishTake(harness, hardware: hardware)
    }

    // MARK: - A built-in microphone without sound

    func testABuiltInMicrophoneThatGivesZerosMovesAsSoonAsTheChosenInputHasSound() async throws {
        for choice in InputChoice.allCases {
            try await runDeadCurrent(choice)
        }
    }

    private func runDeadCurrent(_ choice: InputChoice) async throws {
        let hardware = airPodsHardware(choice)
        hardware.autoEmitFrames = 1
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(hardware: hardware)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        _ = try await startChosen(harness, choice: choice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()

        // The closed lid makes the built-in microphone deliver only zeros.
        hardware.emitRunning([Float](repeating: 0, count: 4_800 * 6))
        await assertEventually({ harness.recorder.sampleCount > 9_000 }, "the built-in zeros did not arrive")
        harness.fallback.feed(speech(4_800))
        hardware.emitRunning([Float](repeating: 0, count: 4_800))
        await assertEventually({ changed.get == "airpods" }, "the take did not leave the dead built-in microphone")
        XCTAssertEqual(harness.hardware.runningProcCount, 0)
        stopAndFinish(harness, hardware: hardware)
    }

    // MARK: - Cancel and quit

    func testCancelDuringAHandoverLeavesNoEngineOrObserverBehind() async throws {
        for choice in InputChoice.allCases {
            try await runCancel(choice)
        }
    }

    private func runCancel(_ choice: InputChoice) async throws {
        let (hardware, harness) = airPodsHarness(choice)
        harness.warm()
        _ = try await startChosen(harness, choice: choice)
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        harness.recorder.cancel()
        if let cutoff = harness.recorder.takePendingStopCutoff() {
            await cutoff.value
        }
        await assertEventually({ harness.recorder.state == .idle }, "the cancelled take did not settle")
        XCTAssertFalse(harness.fallback.isRunning, "the chosen input was left running")
        XCTAssertFalse(harness.fallback.hasTap, "the chosen input was left with its tap")
        XCTAssertEqual(hardware.runningProcCount, 0, "the built-in IOProc was left running")
        XCTAssertEqual(harness.recorder.routeObserverCount, 0, "the cancelled take kept its route observer")
        harness.standby.flush()
        harness.finish()
        XCTAssertTrue(hardware.violations.isEmpty, "the fake HAL recorded violations: \(hardware.violations)")
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    func testQuitDuringAHandoverLeavesNoEngineOrObserverBehind() async throws {
        for choice in InputChoice.allCases {
            try await runQuit(choice)
        }
    }

    private func runQuit(_ choice: InputChoice) async throws {
        let (hardware, harness) = airPodsHarness(choice)
        harness.warm()
        _ = try await startChosen(harness, choice: choice)
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        harness.recorder.shutDown()
        if let cutoff = harness.recorder.takePendingStopCutoff() {
            await cutoff.value
        }
        XCTAssertFalse(harness.fallback.isRunning, "the chosen input was left running")
        XCTAssertFalse(harness.fallback.hasTap, "the chosen input was left with its tap")
        XCTAssertEqual(hardware.runningProcCount, 0, "the built-in IOProc was left running")
        XCTAssertEqual(harness.recorder.routeObserverCount, 0, "the quit kept the route observer")
        harness.standby.flush()
        harness.finish()
        XCTAssertTrue(hardware.violations.isEmpty, "the fake HAL recorded violations: \(hardware.violations)")
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    // MARK: - The main thread

    func testPressStopAndCancelNeverWaitForTheChosenInputToOpen() async throws {
        let (hardware, harness) = airPodsHarness()
        let gate = DispatchSemaphore(value: 0)
        harness.fallback.holdNextStart(on: gate)
        var released = false
        defer { if !released { gate.signal() } }
        harness.warm()

        let pressStart = CACurrentMediaTime()
        let box = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { box.set($0) }
        let pressMilliseconds = (CACurrentMediaTime() - pressStart) * 1000
        XCTAssertLessThan(pressMilliseconds, 100, "the press waited \(Int(pressMilliseconds)) ms")
        await assertEventually({ box.report != nil }, "the press did not answer")
        let word = tone(frequency: 440, frames: 4_800, amplitude: 0.2)
        hardware.emitRunning(word)
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no audio arrived before the stop")
        let stopStart = CACurrentMediaTime()
        let recording = harness.recorder.stop()
        let stopMilliseconds = (CACurrentMediaTime() - stopStart) * 1000
        XCTAssertLessThan(stopMilliseconds, 300, "the stop waited \(Int(stopMilliseconds)) ms")
        XCTAssertFalse(recording.samples.isEmpty)
        released = true
        gate.signal()
        await assertEventually({ harness.fallback.stopCount >= 1 }, "the abandoned chosen input was not closed")
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()

        // A cancel while the chosen input opens returns at once too.
        let secondGate = DispatchSemaphore(value: 0)
        harness.fallback.holdNextStart(on: secondGate)
        var secondReleased = false
        defer { if !secondReleased { secondGate.signal() } }
        let pressAgain = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { pressAgain.set($0) }
        await assertEventually({ pressAgain.report != nil }, "the second press did not answer")
        let cancelStart = CACurrentMediaTime()
        harness.recorder.cancel()
        let cancelMilliseconds = (CACurrentMediaTime() - cancelStart) * 1000
        XCTAssertLessThan(cancelMilliseconds, 100, "the cancel waited \(Int(cancelMilliseconds)) ms")
        secondReleased = true
        secondGate.signal()
        await assertEventually({ harness.fallback.stopCount >= 2 }, "the second chosen input was not closed")
        harness.recorder.drainForDirectCaptureTests()
        harness.finish()
    }

    // MARK: - Notifications and the log line

    func testANotificationFromTheChosenInputReconcilesOnlyThatInput() async throws {
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0.01
        let harness = DirectCaptureHarness(hardware: hardware)
        harness.warm()
        _ = try await startChosen(harness)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertEqual(harness.fallback.installCount, 1)
        harness.fallback.setFormat(rate: 44_100)
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        await assertEventually(
            { harness.fallback.installCount == 2 },
            "the chosen input's own notification did not reconcile it"
        )
        XCTAssertTrue(harness.recorder.isRecording)
        XCTAssertEqual(harness.hardware.runningProcCount, 1, "the built-in direct take was disturbed")
        stopAndFinish(harness, hardware: hardware)
    }

    func testStoppingBeforeTheMoveLogsStoppedWithTheTransportAndNumbers() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0.01
        let harness = DirectCaptureHarness(hardware: hardware)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        _ = try await startChosen(harness)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        let word = tone(frequency: 440, frames: 4_800, amplitude: 0.1)
        harness.fallback.feed(word)
        hardware.emitRunning(word)
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no audio arrived")
        XCTAssertNil(changed.get, "the take moved before it should have")
        _ = harness.recorder.stop()
        XCTAssertNil(changed.get)
        let lines = try handoverLines(at: url)
        XCTAssertEqual(lines.count, 1, "a stopped handover wrote more or fewer than one line")
        XCTAssertEqual(lines.first?["outcome"] as? String, "stopped")
        XCTAssertEqual(lines.first?["device"] as? String, "bluetooth")
        for key in ["next_sound_ms", "moved_ms", "current_quiet_ms", "next_quiet_ms"] {
            XCTAssertNotNil(lines.first?[key] as? Int, "\(key) is not a number")
        }
        await assertEventually({ !harness.fallback.isRunning }, "the stopped chosen input was left running")
        finishTake(harness, hardware: hardware)
    }

    // MARK: - Reports, recovery and route changes

    private final class HandoverDeliveryGate: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [@MainActor @Sendable () -> Void] = []
        private var holding = true

        func deliver(_ work: @escaping @MainActor @Sendable () -> Void) {
            lock.lock()
            if holding {
                held.append(work)
                lock.unlock()
                return
            }
            lock.unlock()
            MainThreadTick.run(work)
        }

        var heldCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return held.count
        }

        @MainActor
        func waitForHeld(_ count: Int, timeout: TimeInterval = 5) async {
            let deadline = Date().addingTimeInterval(timeout)
            while heldCount < count, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(heldCount, count, "the answers did not reach the delivery gate")
        }

        @MainActor
        func releaseHeld(at index: Int) {
            lock.lock()
            guard held.indices.contains(index) else {
                lock.unlock()
                return
            }
            let work = held.remove(at: index)
            lock.unlock()
            work()
        }
    }

    func testAHandoverReportFromAnEarlierTakeDoesNotReachTheNextTake() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let gate = HandoverDeliveryGate()
        let harness = DirectCaptureHarness(hardware: hardware, deliver: { gate.deliver($0) })
        harness.warm()
        var changes: [String?] = []
        harness.recorder.onDeviceChange = { changes.append($0) }

        let first = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { first.set($0) }
        await gate.waitForHeld(1)
        gate.releaseHeld(at: 0)
        await assertEventually({ first.report != nil }, "the first start did not answer")
        guard case .success? = first.report?.result else {
            return XCTFail("the first start failed: \(String(describing: first.report))")
        }
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        await moveToChosen(harness, hardware: hardware)
        await gate.waitForHeld(1)
        XCTAssertTrue(changes.isEmpty)
        _ = harness.recorder.stop()
        XCTAssertEqual(harness.recorder.state, .idle)

        let second = ReportBox()
        harness.recorder.start(deviceUID: "builtin-mic") { second.set($0) }
        await gate.waitForHeld(2)
        gate.releaseHeld(at: 1)
        await assertEventually({ second.report != nil }, "the second start did not answer")
        guard case .success? = second.report?.result else {
            return XCTFail("the second start failed: \(String(describing: second.report))")
        }
        XCTAssertTrue(harness.recorder.isRecording)
        gate.releaseHeld(at: 0)
        XCTAssertTrue(changes.isEmpty, "the previous take's move reached the new take")
        let lines = try handoverLines(at: url)
        XCTAssertTrue(lines.isEmpty, "the previous take's move was logged after a new take began")
        stopAndFinish(harness, hardware: hardware)
    }

    func testAStopDoesNotWaitForTheChosenInputsReconcile() async throws {
        let (hardware, harness) = airPodsHarness()
        harness.warm()
        _ = try await startChosen(harness)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        harness.fallback.setStartDelay(0.8)
        harness.fallback.setFormat(rate: 44_100)
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        await assertEventually(
            { harness.fallback.installCount == 2 },
            "the chosen input's rebuild did not start"
        )
        let handledBefore = harness.handledBuffers
        hardware.emitRunning(room(4_800) + speech(14_400) + room(14_400) + room(4_800))
        await assertEventually({ harness.handledBuffers > handledBefore }, "the built-in blocks did not arrive")
        try? await Task.sleep(for: .milliseconds(40))
        let stopStart = CACurrentMediaTime()
        let recording = harness.recorder.stop()
        let stopMilliseconds = (CACurrentMediaTime() - stopStart) * 1000
        XCTAssertLessThan(stopMilliseconds, 300, "the stop waited for the chosen input's rebuild")
        XCTAssertFalse(recording.samples.isEmpty)
        await assertEventually(
            { harness.fallback.stopCount >= 2 },
            "the rebuilt chosen input was left running"
        )
        finishTake(harness, hardware: hardware)
    }

    func testAStopDoesNotWaitForTheChosenInputsBlockingIsRunningCheck() async throws {
        let (hardware, harness) = airPodsHarness()
        harness.warm()
        _ = try await startChosen(harness)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.setIsRunningDelay(0.5)
        let callsBefore = harness.fallback.isRunningCallCount
        harness.fallback.setFormat(rate: 44_100)
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        await assertEventually(
            { harness.fallback.isRunningCallCount > callsBefore },
            "the chosen input's rebuild did not reach its running check"
        )
        let handledBefore = harness.handledBuffers
        hardware.emitRunning(room(4_800))
        await assertEventually({ harness.handledBuffers > handledBefore }, "the built-in block did not arrive")
        try? await Task.sleep(for: .milliseconds(40))
        let stopStart = CACurrentMediaTime()
        let recording = harness.recorder.stop()
        let stopMilliseconds = (CACurrentMediaTime() - stopStart) * 1000
        harness.fallback.setIsRunningDelay(0)
        XCTAssertLessThan(stopMilliseconds, 300, "the stop waited for the chosen input's running check")
        XCTAssertFalse(recording.samples.isEmpty)
        await assertEventually(
            { harness.fallback.stopCount >= 2 },
            "the rebuilt chosen input was left running"
        )
        finishTake(harness, hardware: hardware)
    }

    private func rejectTheChosenInput(_ harness: DirectCaptureHarness) async {
        harness.fallback.holdDevice("engine-other")
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        await assertEventually(
            { harness.fallback.stopCount >= 2 },
            "the chosen input's rejected rebuild never finished"
        )
    }

    func testARejectedChosenInputStaysOpenAndRecoversOnItsNextNotification() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let (hardware, harness) = airPodsHarness()
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        _ = try await startChosen(harness)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()

        await rejectTheChosenInput(harness)
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(changed.get, "a rejected chosen input took the take over")
        XCTAssertTrue(try handoverLines(at: url).isEmpty, "a rejected chosen input wrote its line before its two seconds")

        harness.fallback.resumeSelection()
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        await assertEventually(
            { harness.fallback.installCount == 3 && harness.fallback.isRunning },
            "the rejected chosen input did not recover on its next notification"
        )
        harness.recorder.drainForDirectCaptureTests()

        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        hardware.emitRunning(room(4_800) + speech(14_400) + room(14_400))
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "the built-in prefix did not arrive")
        hardware.emitRunning(room(4_800))
        await assertEventually({ changed.get == "airpods" }, "the recovered chosen input never took the take over")
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.deviceUID, "airpods")
        let lines = try handoverLines(at: url)
        XCTAssertEqual(lines.count, 1, "the recovered handover wrote more or fewer than one line")
        XCTAssertEqual(lines.first?["outcome"] as? String, "moved")
        finishTake(harness, hardware: hardware)
    }

    func testARejectedChosenInputThatDoesNotRecoverFailsAfterTwoSeconds() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let (hardware, harness) = airPodsHarness()
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        await rejectTheChosenInput(harness)
        let rejectedAt = CACurrentMediaTime()
        await assertEventually(
            { (try? self.handoverLines(at: url))?.isEmpty == false },
            "the rejected chosen input never failed",
            timeout: 4
        )
        let elapsed = CACurrentMediaTime() - rejectedAt
        XCTAssertGreaterThan(elapsed, 1.7, "the chosen input was dropped before its two seconds were over")
        XCTAssertLessThan(elapsed, 3.5, "the chosen input took longer than its two seconds to fail")
        let lines = try handoverLines(at: url)
        XCTAssertEqual(lines.first?["outcome"] as? String, "failed")
        XCTAssertEqual(lines.first?["device"] as? String, "bluetooth")
        XCTAssertTrue(failures.isEmpty, "a failed chosen input messaged the person: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.deviceUID, "builtin-mic")
        finishTake(harness, hardware: hardware)
    }

    func testADefaultChangeToAirPodsKeepsRecordingOnTheBuiltInMicrophoneWithoutLosingSamples() async throws {
        let (hardware, harness) = airPodsHarness()
        harness.fallback.setStartDelay(0.3)
        harness.warm()
        let box = ReportBox()
        harness.recorder.start(deviceUID: nil) { box.set($0) }
        await assertEventually({ box.report != nil }, "the default start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the default start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        let word = tone(frequency: 440, frames: 4_800, amplitude: 0.2)
        hardware.emitRunning(word)
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "the first word did not arrive")

        hardware.setDefaultDevice(2)
        hardware.trigger(.defaultInputDevice)
        await assertEventually({ harness.fallback.startCount == 1 }, "the new default input never opened")
        XCTAssertEqual(harness.hardware.runningProcCount, 1, "the built-in IOProc stopped while the new input opened")

        let second = tone(frequency: 660, frames: 4_800, amplitude: 0.2)
        let beforeSecond = harness.recorder.sampleCount
        hardware.emitRunning(second)
        await assertEventually({ harness.recorder.sampleCount > beforeSecond + 100 }, "the second word was lost while the new input opened")
        let recording = harness.recorder.stop()
        let expected = try pcm16(zeroingFirst30ms([Float](repeating: 0, count: 64) + word + second))
        XCTAssertEqual(recording.samples, expected, "the take lost or reordered a sample when the default input changed")
        await assertEventually({ !harness.fallback.isRunning }, "the handover input was left running")
        finishTake(harness, hardware: hardware)
    }

    func testAChosenInputThatDisappearsAfterTheMoveSwitchesBackToTheBuiltInMicrophone() async throws {
        for choice in InputChoice.allCases {
            try await runMovedBack(choice)
        }
    }

    private func runMovedBack(_ choice: InputChoice) async throws {
        let (hardware, harness) = airPodsHarness(choice)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness, choice: choice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ changed.get == "airpods" }, "the take did not move to the chosen input")
        let afterMove = tone(frequency: 660, frames: 4_800, amplitude: 0.2)
        harness.fallback.feed(afterMove)
        await assertEventually({ harness.recorder.sampleCount > 12_821 }, "no audio arrived on the chosen input")
        let countBefore = harness.recorder.sampleCount
        changed.set(nil)

        hardware.updateDevice(2) { $0.alive = false }
        harness.fallback.setNoInput(true)
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        await assertEventually({ changed.get == "builtin-mic" }, "the take did not switch back to the built-in microphone")
        XCTAssertTrue(failures.isEmpty, "a vanished chosen input failed the take: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        XCTAssertGreaterThanOrEqual(harness.recorder.sampleCount, countBefore, "the sample count fell at the switch back")
        XCTAssertEqual(harness.hardware.runningProcCount, 1, "the built-in IOProc did not start for the switch back")
        let word = tone(frequency: 880, frames: 4_800, amplitude: 0.2)
        let beforeWord = harness.recorder.sampleCount
        hardware.emitRunning(word)
        await assertEventually({ harness.recorder.sampleCount > beforeWord + 100 }, "the built-in microphone's audio did not arrive after the switch back")
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.deviceUID, "builtin-mic")
        XCTAssertEqual(AppDelegate.calibrationTarget(for: recording), "builtin-mic")
        finishTake(harness, hardware: hardware)
    }

    // MARK: - Calibration range

    func testAMovedTakeCarriesTheRangeRecordedOnItsChosenInput() async throws {
        for choice in InputChoice.allCases {
            try await runRange(choice)
        }
    }

    private func runRange(_ choice: InputChoice) async throws {
        let (hardware, harness) = airPodsHarness(choice)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        _ = try await startChosen(harness, choice: choice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        let currentSignal = room(4_800) + speech(14_400) + room(14_400)
        hardware.emitRunning(currentSignal)
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "the prefix did not arrive")
        let heardBefore = room(4_800) + speech(14_400) + room(14_400)
        harness.fallback.feed(heardBefore)
        let tailRoom = room(4_800)
        hardware.emitRunning(tailRoom)
        let prefix = try pcm16(zeroingFirst30ms([Float](repeating: 0, count: 64) + currentSignal + tailRoom))
        await assertEventually({ changed.get == "airpods" }, "the take did not move to the chosen input")
        let afterMove = tone(frequency: 660, frames: 4_800, amplitude: 0.2)
        harness.fallback.feed(afterMove)
        await assertEventually({ harness.recorder.sampleCount > prefix.count }, "no audio arrived after the move")
        let recording = harness.recorder.stop()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let reference = try Resampler(inputFormat: format)
        _ = try reference.convert(monoSamples: heardBefore, sampleRate: 48_000)
        let afterOutput = try reference.convert(monoSamples: afterMove, sampleRate: 48_000)
        let referenceTail = try reference.flush()
        let secondPart = afterOutput + referenceTail
        XCTAssertEqual(recording.deviceUID, "airpods")
        XCTAssertEqual(AppDelegate.calibrationTarget(for: recording), "airpods")
        XCTAssertEqual(recording.deviceRange, prefix.count..<recording.sampleCount, "the range is not the chosen input's part")
        XCTAssertEqual(recording.deviceSamples, secondPart, "the range does not hold the chosen input's samples alone")
        let learning = stopCalibrationLearning(
            samples: recording.deviceSamples,
            peakDBFS: AudioLevel.peakDBFS(samples: recording.deviceSamples),
            deviceUID: "airpods",
            book: [:],
            at: Date(timeIntervalSince1970: 0)
        )
        XCTAssertNotNil(learning)
        finishTake(harness, hardware: hardware)
    }

    // MARK: - Sample source

    func testTheTakeSampleSourceKeepsDeliveringToAFeederAcrossTheMoveAndASwitchBack() async throws {
        for choice in InputChoice.allCases {
            try await runFeederAcrossMoveAndBack(choice)
        }
    }

    private func runFeederAcrossMoveAndBack(_ choice: InputChoice) async throws {
        let (hardware, harness) = airPodsHarness(choice)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        _ = try await startChosen(harness, choice: choice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        let source = try XCTUnwrap(harness.recorder.takeSampleSource)
        let engine = SampleCollector()
        let stop = BoolBox()
        let feeder = AppleLiveAudioFeeder(
            source: source,
            engine: engine,
            maxBufferSamples: 1_000,
            pollInterval: .milliseconds(1),
            shouldStop: { stop.get }
        )
        let task = Task { try? await feeder.run() }
        defer { task.cancel() }

        hardware.emitRunning(room(4_800) + speech(14_400) + room(14_400))
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "the prefix did not arrive")
        let prefixCount = harness.recorder.sampleCount
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        hardware.emitRunning(room(4_800))
        await assertEventually({ changed.get == "airpods" }, "the take did not move")
        harness.fallback.feed(tone(frequency: 660, frames: 4_800, amplitude: 0.2))
        await assertEventually(
            { harness.recorder.sampleCount > prefixCount + 100 },
            "no audio arrived after the move"
        )
        let afterMoveCount = harness.recorder.sampleCount
        XCTAssertGreaterThan(afterMoveCount, prefixCount)

        changed.set(nil)
        hardware.updateDevice(2) { $0.alive = false }
        harness.fallback.setNoInput(true)
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        await assertEventually({ changed.get == "builtin-mic" }, "the take did not switch back")
        hardware.emitRunning(tone(frequency: 880, frames: 4_800, amplitude: 0.2))
        await assertEventually(
            { harness.recorder.sampleCount > afterMoveCount + 100 },
            "no audio arrived after the switch back"
        )
        let liveCount = harness.recorder.sampleCount
        let live = harness.recorder.samples(in: 0..<liveCount)
        await assertEventually(
            { engine.fed.count == liveCount },
            "the feeder did not receive the whole take",
            timeout: 2
        )
        XCTAssertEqual(engine.fed, live, "the feeder missed, repeated or reordered a sample")
        stop.set(true)
        task.cancel()
        stopAndFinish(harness, hardware: hardware)
    }

    // MARK: - A configuration change during the move

    func testAConfigurationChangeOfTheChosenInputDuringTheMoveIsNotLost() async throws {
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let gate = AdmissionGate()
        let armAfterNextHandle = BoolBox()
        let harness = DirectCaptureHarness(
            hardware: hardware,
            afterAdmission: gate.hook,
            afterHandle: { if armAfterNextHandle.take() { gate.arm() } }
        )
        harness.warm()
        _ = try await startChosen(harness)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(14_400) + room(14_400))
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "the prefix did not arrive")
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        harness.recorder.drainForDirectCaptureTests()

        armAfterNextHandle.set(true)
        hardware.emitRunning(room(4_800))
        hardware.emitRunning(room(4_800))
        await assertEventually({ gate.didEnter }, "the move did not wait at the admission hook")
        await assertEventually({ hardware.stopCount >= 1 }, "the move did not start")
        let passes = harness.recorder.reconcilePassCount
        harness.fallback.setFormat(rate: 44_100)
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        try? await Task.sleep(for: .milliseconds(40))
        gate.allow()
        await assertEventually(
            { harness.fallback.installCount == 2 },
            "the configuration change of the chosen input during the move was lost",
            timeout: 2
        )
        XCTAssertGreaterThan(harness.recorder.reconcilePassCount, passes)
        stopAndFinish(harness, hardware: hardware)
    }

    // MARK: - A chosen input that stopped delivering

    func testTheMoveNeedsARecentBlockFromARunningChosenInput() async throws {
        let clock = ManualClock()
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(hardware: hardware, now: clock.now)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        _ = try await startChosen(harness)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(14_400) + room(14_400))
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "the prefix did not arrive")
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        harness.recorder.drainForDirectCaptureTests()

        clock.advance(2.0)
        let handledBeforeStale = harness.handledBuffers
        hardware.emitRunning(room(4_800))
        await assertEventually(
            { harness.handledBuffers > handledBeforeStale },
            "the quiet block was not handled"
        )
        harness.recorder.drainForDirectCaptureTests()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(changed.get, "the take moved to a chosen input whose last block was stale")

        harness.fallback.stop()
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        let handledBeforeStopped = harness.handledBuffers
        hardware.emitRunning(room(4_800))
        await assertEventually(
            { harness.handledBuffers > handledBeforeStopped },
            "the block was not handled"
        )
        harness.recorder.drainForDirectCaptureTests()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(changed.get, "the take moved to a chosen input whose engine was not running")

        try? harness.fallback.start()
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        hardware.emitRunning(room(4_800))
        await assertEventually(
            { changed.get == "airpods" },
            "the take did not move to a running chosen input with a recent block",
            timeout: 2
        )
        stopAndFinish(harness, hardware: hardware)
    }

    func testAChosenInputsQuietRunStartsAgainAfterARebuildOrARejection() async throws {
        for rejection in [false, true] {
            try await runQuietResetAfterChosenChange(rejection: rejection)
        }
    }

    private func runQuietResetAfterChosenChange(rejection: Bool) async throws {
        let clock = ManualClock()
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(hardware: hardware, now: clock.now)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        _ = try await startChosen(harness)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(14_400) + room(14_400))
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "the prefix did not arrive")
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        harness.recorder.drainForDirectCaptureTests()

        if rejection {
            await rejectTheChosenInput(harness)
            harness.fallback.resumeSelection()
            NotificationCenter.default.post(
                name: .AVAudioEngineConfigurationChange,
                object: harness.fallback.configurationIdentity
            )
            await assertEventually(
                { harness.fallback.installCount == 3 && harness.fallback.isRunning },
                "the rejected chosen input did not recover"
            )
        } else {
            harness.fallback.setFormat(rate: 44_100)
            NotificationCenter.default.post(
                name: .AVAudioEngineConfigurationChange,
                object: harness.fallback.configurationIdentity
            )
            await assertEventually(
                { harness.fallback.installCount == 2 && harness.fallback.isRunning },
                "the chosen input did not rebuild"
            )
        }
        harness.recorder.drainForDirectCaptureTests()

        let handledBefore = harness.handledBuffers
        hardware.emitRunning(room(4_800))
        await assertEventually(
            { harness.handledBuffers > handledBefore },
            "the quiet block was not handled"
        )
        harness.recorder.drainForDirectCaptureTests()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(
            changed.get,
            "the take moved on the chosen input's quiet run from before its rebuild or rejection"
        )

        let rate = rejection ? 48_000.0 : 44_100.0
        harness.fallback.feed(tone(frequency: 660, frames: 9_600, rate: rate, amplitude: 0.2))
        harness.fallback.feed(room(9_600))
        let handledAfterFeed = harness.handledBuffers
        hardware.emitRunning(room(4_800))
        await assertEventually(
            { harness.handledBuffers > handledAfterFeed },
            "the quiet block was not handled"
        )
        await assertEventually(
            { changed.get == "airpods" },
            "the take did not move after the chosen input's new sound and quiet run",
            timeout: 2
        )
        stopAndFinish(harness, hardware: hardware)
    }

    // MARK: - Cancel before the start answer

    func testACancelOrQuitBeforeTheStartAnswerClosesTheChosenInput() async throws {
        for quit in [false, true] {
            try await runAbandonBeforeAnswer(quit: quit)
        }
    }

    private func runAbandonBeforeAnswer(quit: Bool) async throws {
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let gate = HandoverDeliveryGate()
        let harness = DirectCaptureHarness(hardware: hardware, deliver: { gate.deliver($0) })
        harness.warm()
        let box = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { box.set($0) }
        await gate.waitForHeld(1)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        await moveToChosen(harness, hardware: hardware)
        await gate.waitForHeld(2)
        XCTAssertEqual(harness.recorder.state, .starting)
        XCTAssertTrue(harness.fallback.isRunning, "the chosen input was not running before the cancel")
        if quit {
            harness.recorder.shutDown()
        } else {
            harness.recorder.cancel()
        }
        if let cutoff = harness.recorder.takePendingStopCutoff() {
            await cutoff.value
        }
        await assertEventually(
            { !harness.fallback.isRunning && !harness.fallback.hasTap },
            "the chosen microphone was left open after \(quit ? "quit" : "cancel")",
            timeout: 2
        )
        XCTAssertFalse(harness.fallback.isRunning, "the chosen input was left running")
        XCTAssertFalse(harness.fallback.hasTap, "the chosen input was left with its tap")
        XCTAssertEqual(hardware.runningProcCount, 0, "an IOProc was left running")
        while gate.heldCount > 0 { gate.releaseHeld(at: 0) }
        finishTake(harness, hardware: hardware)
    }

    // MARK: - Losing an input

    func testLosingTheBuiltInMicrophoneWhileTheChosenInputIsReadyOrOpeningMovesTheTake() async throws {
        for opening in [false, true] {
            try await runBuiltInGoes(opening: opening)
        }
    }

    private func runBuiltInGoes(opening: Bool) async throws {
        let (hardware, harness) = airPodsHarness()
        var gate: DispatchSemaphore?
        if opening {
            let semaphore = DispatchSemaphore(value: 0)
            harness.fallback.holdNextStart(on: semaphore)
            gate = semaphore
        }
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        if !opening {
            await assertEventually(
                { harness.fallback.startCount == 1 && harness.fallback.hasTap },
                "the chosen input did not open"
            )
        }
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(28_800))
        await assertEventually({ harness.recorder.sampleCount > 8_000 }, "the prefix did not arrive")

        hardware.updateDevice(1) { $0.alive = false }
        hardware.trigger(.deviceAlive(1))
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(
            failures.isEmpty,
            "losing the built-in microphone ended the take while the chosen input was alive: \(failures)"
        )
        XCTAssertTrue(harness.recorder.isRecording, "the take ended although the chosen input was alive")
        gate?.signal()
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.isRunning },
            "the chosen input is not running"
        )
        harness.fallback.feed(room(4_800) + speech(14_400))
        await assertEventually(
            { changed.get == "airpods" },
            "the take did not move to the chosen input after the built-in microphone was lost",
            timeout: 2
        )
        guard changed.get == "airpods" else {
            _ = harness.recorder.stop()
            harness.recorder.drainForDirectCaptureTests()
            harness.standby.flush()
            harness.finish()
            return
        }
        XCTAssertTrue(failures.isEmpty, "the take failed after the move: \(failures)")
        let beforeChosen = harness.recorder.sampleCount
        harness.fallback.feed(tone(frequency: 660, frames: 4_800, amplitude: 0.2))
        await assertEventually(
            { harness.recorder.sampleCount > beforeChosen },
            "no audio arrived on the chosen input after the move"
        )
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.deviceUID, "airpods")
        finishTake(harness, hardware: hardware)
    }

    func testTheTakeEndsAfterTwoSecondsWithTheLostBuiltInMicrophonesMessage() async throws {
        let (hardware, harness) = airPodsHarness()
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(28_800))
        await assertEventually({ harness.recorder.sampleCount > 8_000 }, "the prefix did not arrive")
        let prefixCount = harness.recorder.sampleCount
        hardware.updateDevice(1) { $0.alive = false }
        hardware.trigger(.deviceAlive(1))
        let lostAt = CACurrentMediaTime()
        harness.fallback.feed([Float](repeating: 0, count: 14_400))
        await assertEventually(
            { !failures.isEmpty },
            "the take did not end after the built-in microphone was lost",
            timeout: 5
        )
        let elapsed = CACurrentMediaTime() - lostAt
        guard let message = failures.first else {
            harness.standby.flush()
            harness.finish()
            return XCTFail("no failure message appeared")
        }
        XCTAssertEqual(
            message,
            "The microphone was disconnected.",
            "the message does not name the input that was lost"
        )
        if message == "The microphone was disconnected." {
            XCTAssertGreaterThan(elapsed, 1.7, "the take ended before the two second deadline")
            XCTAssertLessThan(elapsed, 4.0, "the take took longer than its two seconds to end")
        }
        let recording = harness.recorder.stop()
        XCTAssertGreaterThanOrEqual(recording.sampleCount, prefixCount)
        finishTake(harness, hardware: hardware)
    }

    func testAfterTheMoveARejectedChosenInputSwitchesBackToTheBuiltInMicrophoneAtOnce() async throws {
        for restartFailure in [false, true] {
            try await runMovedChosenRejected(restartFailure: restartFailure)
        }
    }

    private func runMovedChosenRejected(restartFailure: Bool) async throws {
        let (hardware, harness) = airPodsHarness()
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ changed.get == "airpods" }, "the take did not move")
        harness.fallback.feed(tone(frequency: 660, frames: 4_800, amplitude: 0.2))
        await assertEventually({ harness.recorder.sampleCount > 12_821 }, "no audio arrived after the move")
        let countBefore = harness.recorder.sampleCount
        changed.set(nil)
        if restartFailure {
            harness.fallback.setFormat(rate: 44_100)
            harness.fallback.failNextStart()
        } else {
            harness.fallback.holdDevice("engine-other")
        }
        let triggeredAt = CACurrentMediaTime()
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        await assertEventually(
            { changed.get == "builtin-mic" },
            "the take did not switch back to the built-in microphone at once after the chosen input was rejected",
            timeout: 1.5
        )
        guard changed.get == "builtin-mic" else {
            _ = harness.recorder.stop()
            harness.recorder.drainForDirectCaptureTests()
            harness.standby.flush()
            harness.finish()
            return
        }
        let elapsed = CACurrentMediaTime() - triggeredAt
        XCTAssertLessThan(elapsed, 1.5, "the switch back waited for a deadline")
        XCTAssertTrue(failures.isEmpty, "a rejected chosen input after the move failed the take: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        XCTAssertGreaterThanOrEqual(harness.recorder.sampleCount, countBefore, "the sample count fell at the switch back")
        XCTAssertEqual(harness.hardware.runningProcCount, 1, "the built-in IOProc did not start for the switch back")
        let beforeWord = harness.recorder.sampleCount
        hardware.emitRunning(tone(frequency: 880, frames: 4_800, amplitude: 0.2))
        await assertEventually(
            { harness.recorder.sampleCount > beforeWord + 100 },
            "the built-in microphone's audio did not arrive after the switch back"
        )
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.deviceUID, "builtin-mic")
        finishTake(harness, hardware: hardware)
    }

    // MARK: - A route answer from an input the take left

    func testARouteAnswerFromAnInputTheTakeLeftIsDropped() async throws {
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let gate = HandoverDeliveryGate()
        let harness = DirectCaptureHarness(hardware: hardware, deliver: { gate.deliver($0) })
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        let box = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { box.set($0) }
        await gate.waitForHeld(1)
        gate.releaseHeld(at: 0)
        await assertEventually({ box.report != nil }, "the start did not answer")
        guard case .success? = box.report?.result else {
            harness.standby.flush()
            harness.finish()
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(14_400) + room(14_400))
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "the prefix did not arrive")
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))

        hardware.updateDevice(1) { $0.alive = false }
        hardware.trigger(.deviceAlive(1))
        await gate.waitForHeld(1)
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        hardware.emitRunning(room(4_800))
        await gate.waitForHeld(2)
        XCTAssertTrue(harness.recorder.isRecording)
        gate.releaseHeld(at: 0)
        try? await Task.sleep(for: .milliseconds(80))
        while gate.heldCount > 0 { gate.releaseHeld(at: 0) }
        try? await Task.sleep(for: .milliseconds(40))
        while gate.heldCount > 0 { gate.releaseHeld(at: 0) }
        XCTAssertTrue(
            failures.isEmpty,
            "the route answer of an input the take left ended the take: \(failures)"
        )
        XCTAssertTrue(harness.recorder.isRecording, "the take ended on an old input's route answer")
        XCTAssertEqual(changed.get, "airpods")
        stopAndFinish(harness, hardware: hardware)
    }

    // MARK: - A failed opening and the HAL device ID

    func testAFailedChosenOpeningTriesAgainOnTheNextConfigurationEventWithoutALoop() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let (hardware, harness) = airPodsHarness(.explicit)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        guard await startDefaultTake(harness) else { return }
        hardware.setDefaultDevice(2)
        harness.fallback.failNextStart()
        hardware.trigger(.defaultInputDevice)
        await assertEventually(
            { (try? self.handoverLines(at: url))?.isEmpty == false },
            "the failed chosen opening wrote no handover line"
        )
        let installsAfterFailure = harness.fallback.installCount
        XCTAssertEqual(installsAfterFailure, 1, "the chosen input was not attempted exactly once")
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(
            harness.fallback.installCount,
            installsAfterFailure,
            "the failed opening retried by itself"
        )
        XCTAssertEqual(harness.fallback.startCount, 0, "the failed opening started the chosen input by itself")

        hardware.trigger(.defaultInputDevice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the next configuration event did not try the chosen input again",
            timeout: 2
        )
        XCTAssertEqual(harness.fallback.installCount, 2, "the chosen input was not opened again")
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ changed.get == "airpods" }, "the take did not move after the retry", timeout: 2)
        stopAndFinish(harness, hardware: hardware)
    }

    func testTheSystemDefaultChosenInputOpensFromTheHALDeviceIDWhenTheCatalogOmitsIt() async throws {
        let hardware = airPodsHardware(.systemDefault)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(hardware: hardware)
        MicrophoneCatalog.cache = CatalogCache(discovery: {
            CatalogCache.Snapshot(devices: [], defaultInputUID: nil)
        })
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        guard await startDefaultTake(harness) else { return }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open from the HAL device ID",
            timeout: 2
        )
        XCTAssertEqual(
            harness.fallback.currentDeviceUID(),
            "airpods",
            "the system default was not opened from the device ID the HAL reports"
        )
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ changed.get == "airpods" }, "the take did not move to the HAL default", timeout: 2)
        stopAndFinish(harness, hardware: hardware)
    }

    func testADefaultChangeToAnInputTheCatalogOmitsStillOpensTheHALDevice() async throws {
        let (hardware, harness) = airPodsHarness(.explicit)
        MicrophoneCatalog.cache = CatalogCache(discovery: {
            CatalogCache.Snapshot(
                devices: [MicrophoneDevice(uid: "builtin-mic", name: "builtin-mic", isAggregate: false)],
                defaultInputUID: "builtin-mic"
            )
        })
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        guard await startDefaultTake(harness) else { return }
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(14_400) + room(14_400))
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "the prefix did not arrive")
        hardware.setDefaultDevice(2)
        hardware.trigger(.defaultInputDevice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the new default did not open from the HAL device ID",
            timeout: 2
        )
        XCTAssertEqual(harness.fallback.currentDeviceUID(), "airpods")
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        hardware.emitRunning(room(4_800))
        await assertEventually({ changed.get == "airpods" }, "the take did not move to the HAL default", timeout: 2)
        stopAndFinish(harness, hardware: hardware)
    }

    // MARK: - Races

    private struct SeededRandom {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed &+ 0x9E37_79B9_7F4A_7C15
        }

        mutating func next() -> UInt64 {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }

        mutating func int(_ upper: Int) -> Int {
            upper <= 0 ? 0 : Int(next() % UInt64(upper))
        }

        mutating func chance(_ numerator: Int, of denominator: Int) -> Bool {
            int(denominator) < numerator
        }

        mutating func seconds(_ upper: Double) -> Double {
            Double(next() % 1_000_000) / 1_000_000 * upper
        }
    }

    private enum RaceCategory: String, CaseIterable {
        case moveOnly
        case switchBackAfterMove
        case staleChosenDoesNotMove
        case removeBuiltInBeforeMove
        case removeChosenBeforeMove
        case stopDuringMove
        case cancelBeforeAnswer
        case configChangeDuringMove
        case staleRouteAnswerDuringMove

        var planCount: Int {
            switch self {
            case .moveOnly: return 35
            case .switchBackAfterMove: return 25
            case .staleChosenDoesNotMove: return 20
            case .removeBuiltInBeforeMove: return 25
            case .removeChosenBeforeMove: return 20
            case .stopDuringMove: return 25
            case .cancelBeforeAnswer: return 20
            case .configChangeDuringMove: return 15
            case .staleRouteAnswerDuringMove: return 15
            }
        }
    }

    private struct RaceResult {
        var moved = false
        var switchedBack = false
        var stopDuringMove = false
    }

    private final class RaceLog: @unchecked Sendable {
        private let lock = NSLock()
        private var failures: [String] = []
        private var changes: [String?] = []

        func failure(_ message: String) {
            lock.lock()
            failures.append(message)
            lock.unlock()
        }

        func change(_ uid: String?) {
            lock.lock()
            changes.append(uid)
            lock.unlock()
        }

        var failureList: [String] {
            lock.lock()
            defer { lock.unlock() }
            return failures
        }

        var changeList: [String?] {
            lock.lock()
            defer { lock.unlock() }
            return changes
        }

        var moved: Bool {
            changeList.contains("airpods")
        }

        var switchedBack: Bool {
            let list = changeList
            guard let moved = list.firstIndex(of: "airpods") else { return false }
            return list[(moved + 1)...].contains("builtin-mic")
        }
    }

    private func raceBuiltInSignal() -> [Float] {
        tone(frequency: 440, frames: 4_800, amplitude: 0.2)
            + room(4_800)
            + tone(frequency: 520, frames: 4_800, amplitude: 0.15)
            + room(14_400)
    }

    private func raceChosenBeforeMove() -> [Float] {
        tone(frequency: 660, frames: 4_800, amplitude: 0.18)
            + room(4_800)
            + tone(frequency: 770, frames: 4_800, amplitude: 0.16)
            + room(14_400)
    }

    private func raceChosenAfterMove(rate: Double = 48_000) -> [Float] {
        tone(frequency: 880, frames: 4_800, rate: rate, amplitude: 0.2)
            + tone(frequency: 990, frames: 4_800, rate: rate, amplitude: 0.15)
    }

    private func raceNewBuiltIn() -> [Float] {
        tone(frequency: 1_100, frames: 4_800, amplitude: 0.2) + room(4_800)
    }

    private func raceExtraBuiltIn() -> [Float] {
        tone(frequency: 620, frames: 4_800, amplitude: 0.18) + room(4_800)
    }

    private func raceZeroLead() -> [Float] {
        [Float](repeating: 0, count: 64)
    }

    private func raceBuiltInExpected(_ blocks: [[Float]]) throws -> [Int16] {
        var samples = raceZeroLead()
        for block in blocks { samples.append(contentsOf: block) }
        return try pcm16(zeroingFirst30ms(samples))
    }

    /// The chosen input's converter runs across the move; what it converted
    /// before the move is dropped except the part still in its converter.
    private func raceContinuationSuffix(
        before: [[Float]],
        after: [[Float]],
        rate: Double = 48_000
    ) throws -> [Int16] {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: rate,
            channels: 1,
            interleaved: false
        ))
        let resampler = try Resampler(inputFormat: format)
        for block in before {
            _ = try resampler.convert(monoSamples: block, sampleRate: rate)
        }
        var suffix: [Int16] = []
        for block in after {
            suffix.append(contentsOf: try resampler.convert(monoSamples: block, sampleRate: rate))
        }
        suffix.append(contentsOf: try resampler.flush())
        return suffix
    }

    /// A format change after the move flushes the old converter's tail and
    /// starts a new converter at the new rate.
    private func raceFormatChangeSuffix(before: [[Float]], after44: [[Float]]) throws -> [Int16] {
        let format48 = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let r48 = try Resampler(inputFormat: format48)
        var preCount = 0
        var all: [Int16] = []
        for block in before {
            let output = try r48.convert(monoSamples: block, sampleRate: 48_000)
            preCount += output.count
            all.append(contentsOf: output)
        }
        all.append(contentsOf: try r48.flush())
        var suffix = Array(all[preCount...])
        let format44 = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 44_100,
            channels: 1,
            interleaved: false
        ))
        let r44 = try Resampler(inputFormat: format44)
        for block in after44 {
            suffix.append(contentsOf: try r44.convert(monoSamples: block, sampleRate: 44_100))
        }
        suffix.append(contentsOf: try r44.flush())
        return suffix
    }

    private func assertRaceSamples(
        _ actual: [Int16],
        _ expected: [Int16],
        _ label: String,
        line: UInt = #line
    ) {
        if actual == expected { return }
        let common = min(actual.count, expected.count)
        var first = common
        for index in 0..<common where actual[index] != expected[index] {
            first = index
            break
        }
        XCTFail(
            "\(label): the take content differs: actual \(actual.count) samples, expected \(expected.count), first different at \(first)",
            line: line
        )
    }

    private func makeRaceHardware(choice: InputChoice) -> FakeAudioHardware {
        let hardware = airPodsHardware(choice)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        return hardware
    }

    private func makeRaceHarness(
        hardware: FakeAudioHardware,
        clock: ManualClock,
        log: RaceLog,
        afterAdmission: (@Sendable () -> Void)? = nil,
        afterHandle: (@Sendable () -> Void)? = nil
    ) -> DirectCaptureHarness {
        let harness = DirectCaptureHarness(
            hardware: hardware,
            now: clock.now,
            afterAdmission: afterAdmission,
            afterHandle: afterHandle
        )
        harness.recorder.onFailure = { log.failure($0) }
        harness.recorder.onDeviceChange = { log.change($0) }
        return harness
    }

    private func startRaceTake(
        _ harness: DirectCaptureHarness,
        choice: InputChoice,
        label: String
    ) async -> Bool {
        let box = ReportBox()
        harness.recorder.start(deviceUID: choice.deviceUID) { box.set($0) }
        await assertEventually({ box.report != nil }, "\(label): the start did not answer")
        guard case .success? = box.report?.result else {
            XCTFail("\(label): the direct start failed: \(String(describing: box.report))")
            return false
        }
        XCTAssertEqual(
            harness.recorder.lastStartTiming?.backend,
            .direct,
            "\(label): the take did not start direct"
        )
        return true
    }

    private func waitForRaceChosenReady(_ harness: DirectCaptureHarness, _ label: String) async {
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "\(label): the chosen input did not open",
            timeout: 2
        )
        harness.recorder.drainForDirectCaptureTests()
    }

    private func startRaceTakeAndPrefix(
        choice: InputChoice,
        label: String,
        builtInSignal: [Float]
    ) async -> (
        log: RaceLog,
        hardware: FakeAudioHardware,
        harness: DirectCaptureHarness,
        clock: ManualClock
    )? {
        let log = RaceLog()
        let clock = ManualClock()
        let hardware = makeRaceHardware(choice: choice)
        let harness = makeRaceHarness(hardware: hardware, clock: clock, log: log)
        harness.warm()
        guard await startRaceTake(harness, choice: choice, label: label) else {
            await raceCleanup(harness, label: label)
            return nil
        }
        await waitForRaceChosenReady(harness, label)
        hardware.emitRunning(builtInSignal)
        await assertEventually(
            { harness.recorder.sampleCount > 8_000 },
            "\(label): the built-in prefix did not arrive",
            timeout: 2
        )
        harness.recorder.drainForDirectCaptureTests()
        return (log, hardware, harness, clock)
    }

    func testSeededInterleavingsMoveSwitchBackAndStopDuringAMoveKeepEverySample() async throws {
        let environment = ProcessInfo.processInfo.environment
        let seed = environment["DOT_RACE_SEED"].flatMap { UInt64($0) } ?? 0x5EED_1224_2026
        let iterations = environment["DOT_RACE_ITERATIONS"].flatMap { Int($0) } ?? 200
        print("handover interleaving check seed \(seed), plans \(iterations)")
        var random = SeededRandom(seed: seed)
        var deck: [RaceCategory] = []
        for category in RaceCategory.allCases {
            deck.append(contentsOf: Array(repeating: category, count: category.planCount))
        }
        for index in stride(from: deck.count - 1, through: 1, by: -1) {
            let other = random.int(index + 1)
            if index != other { deck.swapAt(index, other) }
        }
        var moves = 0
        var switchBacks = 0
        var stopsDuringMove = 0
        for iteration in 0..<iterations {
            let category = deck[iteration % deck.count]
            let choice: InputChoice = random.chance(1, of: 2) ? .explicit : .systemDefault
            let variant = random.int(3)
            let label = "interleaving seed \(seed) plan \(iteration) \(category.rawValue) \(choice.rawValue) variant \(variant)"
            let result = try await runRacePlan(
                category: category,
                choice: choice,
                variant: variant,
                label: label
            )
            if result.moved { moves += 1 }
            if result.switchedBack { switchBacks += 1 }
            if result.stopDuringMove { stopsDuringMove += 1 }
        }
        print("handover interleaving check seed \(seed), plans \(iterations), moves \(moves), switch backs \(switchBacks), stops during a move \(stopsDuringMove)")
        let requiredMoves = max(1, iterations / 2)
        let requiredSwitchBacks = max(1, iterations / 10)
        let requiredStops = max(1, iterations / 10)
        XCTAssertGreaterThanOrEqual(moves, requiredMoves, "too few moves in the interleaving check")
        XCTAssertGreaterThanOrEqual(switchBacks, requiredSwitchBacks, "too few switch backs in the interleaving check")
        XCTAssertGreaterThanOrEqual(stopsDuringMove, requiredStops, "too few stops during a move in the interleaving check")
    }

    private func runRacePlan(
        category: RaceCategory,
        choice: InputChoice,
        variant: Int,
        label: String
    ) async throws -> RaceResult {
        switch category {
        case .moveOnly:
            return try await raceMoveOnly(choice: choice, label: label)
        case .switchBackAfterMove:
            return try await raceSwitchBackAfterMove(choice: choice, label: label)
        case .staleChosenDoesNotMove:
            return try await raceStaleChosenDoesNotMove(choice: choice, label: label)
        case .removeBuiltInBeforeMove:
            return try await raceRemoveBuiltInBeforeMove(choice: choice, label: label)
        case .removeChosenBeforeMove:
            return try await raceRemoveChosenBeforeMove(choice: choice, label: label)
        case .stopDuringMove:
            return try await raceStopDuringMove(choice: choice, variant: variant, label: label)
        case .cancelBeforeAnswer:
            return try await raceCancelBeforeAnswer(choice: choice, variant: variant, label: label)
        case .configChangeDuringMove:
            return try await raceConfigChangeDuringMove(choice: choice, label: label)
        case .staleRouteAnswerDuringMove:
            return try await raceStaleRouteAnswerDuringMove(choice: choice, label: label)
        }
    }

    private func raceMoveOnly(choice: InputChoice, label: String) async throws -> RaceResult {
        let builtInSignal = raceBuiltInSignal()
        let tailQuiet = room(4_800)
        let chosenBefore = raceChosenBeforeMove()
        let chosenAfter = raceChosenAfterMove()
        let prefix = try raceBuiltInExpected([builtInSignal, tailQuiet])
        let expected = prefix + (try raceContinuationSuffix(before: [chosenBefore], after: [chosenAfter]))
        guard let run = await startRaceTakeAndPrefix(
            choice: choice,
            label: label,
            builtInSignal: builtInSignal
        ) else { return RaceResult() }
        let log = run.log
        let hardware = run.hardware
        let harness = run.harness
        harness.fallback.feed(chosenBefore)
        hardware.emitRunning(tailQuiet)
        await assertEventually({ log.moved }, "\(label): the take did not move", timeout: 2)
        harness.fallback.feed(chosenAfter)
        await assertEventually({ harness.recorder.sampleCount > prefix.count + 500 }, "\(label): no chosen audio arrived after the move", timeout: 2)
        let recording = harness.recorder.stop()
        assertRaceSamples(recording.samples, expected, label)
        XCTAssertEqual(recording.deviceUID, "airpods", "\(label): the take identity did not follow the move")
        XCTAssertTrue(log.failureList.isEmpty, "\(label): the take failed: \(log.failureList)")
        await raceCleanup(harness, label: label)
        return RaceResult(moved: log.moved, switchedBack: log.switchedBack)
    }

    private func raceSwitchBackAfterMove(choice: InputChoice, label: String) async throws -> RaceResult {
        let builtInSignal = raceBuiltInSignal()
        let tailQuiet = room(4_800)
        let chosenBefore = raceChosenBeforeMove()
        let chosenAfter = raceChosenAfterMove()
        let newBuiltIn = raceNewBuiltIn()
        let prefix = try raceBuiltInExpected([builtInSignal, tailQuiet])
        let expected = prefix
            + (try raceContinuationSuffix(before: [chosenBefore], after: [chosenAfter]))
            + (try raceBuiltInExpected([newBuiltIn]))
        guard let run = await startRaceTakeAndPrefix(
            choice: choice,
            label: label,
            builtInSignal: builtInSignal
        ) else { return RaceResult() }
        let log = run.log
        let hardware = run.hardware
        let harness = run.harness
        harness.fallback.feed(chosenBefore)
        hardware.emitRunning(tailQuiet)
        await assertEventually({ log.moved }, "\(label): the take did not move", timeout: 2)
        harness.fallback.feed(chosenAfter)
        await assertEventually({ harness.recorder.sampleCount > prefix.count + 500 }, "\(label): no chosen audio arrived before the switch back", timeout: 2)
        let countBeforeSwitchBack = harness.recorder.sampleCount
        hardware.updateDevice(2) { $0.alive = false }
        harness.fallback.setNoInput(true)
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        await assertEventually({ log.switchedBack }, "\(label): the take did not switch back", timeout: 2)
        await assertEventually({ hardware.runningProcCount == 1 }, "\(label): the built-in IOProc did not start for the switch back", timeout: 2)
        hardware.emitRunning(newBuiltIn)
        await assertEventually({ harness.recorder.sampleCount > countBeforeSwitchBack + 200 }, "\(label): no audio arrived after the switch back", timeout: 2)
        let recording = harness.recorder.stop()
        assertRaceSamples(recording.samples, expected, label)
        XCTAssertEqual(recording.deviceUID, "builtin-mic", "\(label): the take identity did not follow the switch back")
        XCTAssertTrue(log.failureList.isEmpty, "\(label): the take failed: \(log.failureList)")
        await raceCleanup(harness, label: label)
        return RaceResult(moved: log.moved, switchedBack: log.switchedBack)
    }

    private func raceStaleChosenDoesNotMove(choice: InputChoice, label: String) async throws -> RaceResult {
        let builtInSignal = raceBuiltInSignal()
        let tailQuiet = room(4_800)
        let extra = raceExtraBuiltIn()
        let chosenBefore = raceChosenBeforeMove()
        let expected = try raceBuiltInExpected([builtInSignal, tailQuiet, extra])
        guard let run = await startRaceTakeAndPrefix(
            choice: choice,
            label: label,
            builtInSignal: builtInSignal
        ) else { return RaceResult() }
        let log = run.log
        let hardware = run.hardware
        let harness = run.harness
        harness.fallback.feed(chosenBefore)
        run.clock.advance(2.0)
        let handledBefore = harness.handledBuffers
        hardware.emitRunning(tailQuiet)
        await assertEventually({ harness.handledBuffers > handledBefore }, "\(label): the quiet block was not handled", timeout: 2)
        harness.recorder.drainForDirectCaptureTests()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(log.moved, "\(label): the take moved to a chosen input whose last block was stale")
        hardware.emitRunning(extra)
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "\(label): the later built-in audio did not arrive", timeout: 2)
        let recording = harness.recorder.stop()
        assertRaceSamples(recording.samples, expected, label)
        XCTAssertEqual(recording.deviceUID, "builtin-mic", "\(label): the take left the built-in microphone after a stale block")
        XCTAssertTrue(log.failureList.isEmpty, "\(label): the take failed: \(log.failureList)")
        await raceCleanup(harness, label: label)
        return RaceResult(moved: log.moved, switchedBack: log.switchedBack)
    }

    private func raceRemoveBuiltInBeforeMove(choice: InputChoice, label: String) async throws -> RaceResult {
        let builtInSignal = raceBuiltInSignal()
        let chosenBefore = raceChosenBeforeMove()
        let chosenAfter = raceChosenAfterMove()
        let expected = (try raceBuiltInExpected([builtInSignal]))
            + (try raceContinuationSuffix(before: [chosenBefore], after: [chosenAfter]))
        guard let run = await startRaceTakeAndPrefix(
            choice: choice,
            label: label,
            builtInSignal: builtInSignal
        ) else { return RaceResult() }
        let log = run.log
        let hardware = run.hardware
        let harness = run.harness
        hardware.updateDevice(1) { $0.alive = false }
        hardware.trigger(.deviceAlive(1))
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(harness.recorder.isRecording, "\(label): losing the built-in microphone ended the take while the chosen input was ready")
        XCTAssertTrue(log.failureList.isEmpty, "\(label): losing the built-in microphone failed the take: \(log.failureList)")
        harness.fallback.feed(chosenBefore)
        await assertEventually({ log.moved }, "\(label): the take did not move to the chosen input after the built-in microphone was lost", timeout: 1.2)
        harness.fallback.feed(chosenAfter)
        await assertEventually({ harness.recorder.sampleCount > expected.count - 400 }, "\(label): no chosen audio arrived after the move", timeout: 2)
        let recording = harness.recorder.stop()
        assertRaceSamples(recording.samples, expected, label)
        XCTAssertEqual(recording.deviceUID, "airpods", "\(label): the take identity did not follow the move")
        XCTAssertTrue(log.failureList.isEmpty, "\(label): the take failed: \(log.failureList)")
        await raceCleanup(harness, label: label)
        return RaceResult(moved: log.moved, switchedBack: log.switchedBack)
    }

    private func raceRemoveChosenBeforeMove(choice: InputChoice, label: String) async throws -> RaceResult {
        let builtInSignal = raceBuiltInSignal()
        let extra = raceExtraBuiltIn()
        let chosenBefore = raceChosenBeforeMove()
        let expected = try raceBuiltInExpected([builtInSignal, extra])
        guard let run = await startRaceTakeAndPrefix(
            choice: choice,
            label: label,
            builtInSignal: builtInSignal
        ) else { return RaceResult() }
        let log = run.log
        let hardware = run.hardware
        let harness = run.harness
        harness.fallback.feed(chosenBefore)
        harness.fallback.setNoInput(true)
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        await assertEventually(
            { !harness.fallback.isRunning && !harness.fallback.hasTap },
            "\(label): the vanished chosen input was not closed",
            timeout: 2
        )
        hardware.emitRunning(extra)
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "\(label): the later built-in audio did not arrive", timeout: 2)
        let recording = harness.recorder.stop()
        assertRaceSamples(recording.samples, expected, label)
        XCTAssertEqual(recording.deviceUID, "builtin-mic", "\(label): the take did not stay on the built-in microphone")
        XCTAssertFalse(log.moved, "\(label): the take moved after the chosen input vanished")
        XCTAssertTrue(log.failureList.isEmpty, "\(label): the take failed: \(log.failureList)")
        await raceCleanup(harness, label: label)
        return RaceResult(moved: log.moved, switchedBack: log.switchedBack)
    }

    private func raceStopDuringMove(choice: InputChoice, variant: Int, label: String) async throws -> RaceResult {
        let builtInSignal = raceBuiltInSignal()
        let tailQuiet = room(4_800)
        let chosenBefore = raceChosenBeforeMove()
        let prefix = try raceBuiltInExpected([builtInSignal, tailQuiet])
        guard let run = await startRaceTakeAndPrefix(
            choice: choice,
            label: label,
            builtInSignal: builtInSignal
        ) else { return RaceResult() }
        let log = run.log
        let hardware = run.hardware
        let harness = run.harness
        let stopGate = DispatchSemaphore(value: 0)
        harness.fallback.feed(chosenBefore)
        hardware.holdStop(on: stopGate)
        hardware.emitRunning(tailQuiet)
        await assertEventually({ hardware.stopAttempts >= 1 }, "\(label): the move did not reach the device stop", timeout: 2)
        var recording: Recorder.Recording?
        switch variant {
        case 0:
            let claim = harness.recorder.claimStop()
            XCTAssertNotNil(claim, "\(label): the take could not be claimed during the move")
            hardware.clearStopHold()
            stopGate.signal()
            if let outcome = await claim?.result, case .drained(let drained) = outcome {
                recording = drained
            }
        case 1:
            harness.recorder.cancel()
            hardware.clearStopHold()
            stopGate.signal()
            if let cutoff = harness.recorder.takePendingStopCutoff() {
                await cutoff.value
            }
        default:
            harness.recorder.shutDown()
            hardware.clearStopHold()
            stopGate.signal()
            if let cutoff = harness.recorder.takePendingStopCutoff() {
                await cutoff.value
            }
        }
        if let recording {
            assertRaceSamples(recording.samples, prefix, label)
        }
        XCTAssertTrue(log.failureList.isEmpty, "\(label): stopping during the move failed the take: \(log.failureList)")
        await raceCleanup(harness, label: label)
        return RaceResult(moved: log.moved, switchedBack: log.switchedBack, stopDuringMove: true)
    }

    private func raceCancelBeforeAnswer(choice: InputChoice, variant: Int, label: String) async throws -> RaceResult {
        let builtInSignal = raceBuiltInSignal()
        let tailQuiet = room(4_800)
        let chosenBefore = raceChosenBeforeMove()
        let log = RaceLog()
        let clock = ManualClock()
        let hardware = makeRaceHardware(choice: choice)
        let gate = HandoverDeliveryGate()
        let harness = DirectCaptureHarness(
            hardware: hardware,
            deliver: { gate.deliver($0) },
            now: clock.now
        )
        harness.recorder.onFailure = { log.failure($0) }
        harness.recorder.onDeviceChange = { log.change($0) }
        harness.warm()
        let box = ReportBox()
        harness.recorder.start(deviceUID: choice.deviceUID) { box.set($0) }
        await gate.waitForHeld(1)
        await waitForRaceChosenReady(harness, label)
        hardware.emitRunning(builtInSignal)
        await assertEventually({ harness.recorder.sampleCount > 8_000 }, "\(label): the built-in prefix did not arrive", timeout: 2)
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.feed(chosenBefore)
        hardware.emitRunning(tailQuiet)
        await assertEventually({ hardware.runningProcCount == 0 }, "\(label): the move did not happen before the cancel", timeout: 2)
        await gate.waitForHeld(2)
        XCTAssertEqual(harness.recorder.state, .starting, "\(label): the start answer was already handled")
        if variant == 0 {
            harness.recorder.cancel()
        } else {
            harness.recorder.shutDown()
        }
        if let cutoff = harness.recorder.takePendingStopCutoff() {
            await cutoff.value
        }
        while gate.heldCount > 0 { gate.releaseHeld(at: 0) }
        try? await Task.sleep(for: .milliseconds(30))
        while gate.heldCount > 0 { gate.releaseHeld(at: 0) }
        XCTAssertTrue(log.failureList.isEmpty, "\(label): cancelling before the start answer failed the take: \(log.failureList)")
        await raceCleanup(harness, label: label)
        return RaceResult()
    }

    private func raceConfigChangeDuringMove(choice: InputChoice, label: String) async throws -> RaceResult {
        let builtInSignal = raceBuiltInSignal()
        let tailQuiet = room(4_800)
        let chosenBefore = raceChosenBeforeMove()
        let chosenAfter44 = raceChosenAfterMove(rate: 44_100)
        let prefix = try raceBuiltInExpected([builtInSignal, tailQuiet])
        let expected = prefix + (try raceFormatChangeSuffix(before: [chosenBefore], after44: [chosenAfter44]))
        guard let run = await startRaceTakeAndPrefix(
            choice: choice,
            label: label,
            builtInSignal: builtInSignal
        ) else { return RaceResult() }
        let log = run.log
        let hardware = run.hardware
        let harness = run.harness
        let stopGate = DispatchSemaphore(value: 0)
        harness.fallback.feed(chosenBefore)
        hardware.holdStop(on: stopGate)
        hardware.emitRunning(tailQuiet)
        await assertEventually({ hardware.stopAttempts >= 1 }, "\(label): the move did not reach the device stop", timeout: 2)
        harness.fallback.setFormat(rate: 44_100)
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        try? await Task.sleep(for: .milliseconds(40))
        hardware.clearStopHold()
        stopGate.signal()
        await assertEventually({ log.moved }, "\(label): the take did not move", timeout: 2)
        await assertEventually(
            { harness.fallback.installCount == 2 && harness.fallback.isRunning },
            "\(label): the configuration change of the chosen input during the move was lost",
            timeout: 2
        )
        try? await Task.sleep(for: .milliseconds(20))
        harness.fallback.feed(chosenAfter44)
        await assertEventually({ harness.recorder.sampleCount > prefix.count + 500 }, "\(label): no audio arrived after the configuration change", timeout: 2)
        let recording = harness.recorder.stop()
        assertRaceSamples(recording.samples, expected, label)
        XCTAssertEqual(recording.deviceUID, "airpods", "\(label): the take identity did not follow the move")
        XCTAssertTrue(log.failureList.isEmpty, "\(label): the take failed: \(log.failureList)")
        await raceCleanup(harness, label: label)
        return RaceResult(moved: log.moved, switchedBack: log.switchedBack)
    }

    private func raceStaleRouteAnswerDuringMove(choice: InputChoice, label: String) async throws -> RaceResult {
        let builtInSignal = raceBuiltInSignal()
        let tailQuiet = room(4_800)
        let chosenBefore = raceChosenBeforeMove()
        let chosenAfter = raceChosenAfterMove()
        let prefix = try raceBuiltInExpected([builtInSignal, tailQuiet])
        let expected = prefix + (try raceContinuationSuffix(before: [chosenBefore], after: [chosenAfter]))
        let log = RaceLog()
        let clock = ManualClock()
        let hardware = makeRaceHardware(choice: choice)
        let gate = HandoverDeliveryGate()
        let harness = DirectCaptureHarness(
            hardware: hardware,
            deliver: { gate.deliver($0) },
            now: clock.now
        )
        harness.recorder.onFailure = { log.failure($0) }
        harness.recorder.onDeviceChange = { log.change($0) }
        harness.warm()
        let box = ReportBox()
        harness.recorder.start(deviceUID: choice.deviceUID) { box.set($0) }
        await gate.waitForHeld(1)
        gate.releaseHeld(at: 0)
        await assertEventually({ box.report != nil }, "\(label): the start did not answer", timeout: 2)
        guard case .success? = box.report?.result else {
            XCTFail("\(label): the direct start failed: \(String(describing: box.report))")
            while gate.heldCount > 0 { gate.releaseHeld(at: 0) }
            await raceCleanup(harness, label: label)
            return RaceResult()
        }
        await waitForRaceChosenReady(harness, label)
        hardware.emitRunning(builtInSignal)
        await assertEventually({ harness.recorder.sampleCount > 8_000 }, "\(label): the built-in prefix did not arrive", timeout: 2)
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.feed(chosenBefore)
        hardware.updateDevice(1) { $0.alive = false }
        hardware.trigger(.deviceAlive(1))
        await gate.waitForHeld(1)
        hardware.emitRunning(tailQuiet)
        await assertEventually({ hardware.runningProcCount == 0 }, "\(label): the move did not complete", timeout: 2)
        await gate.waitForHeld(2)
        while gate.heldCount > 0 { gate.releaseHeld(at: 0) }
        try? await Task.sleep(for: .milliseconds(80))
        while gate.heldCount > 0 { gate.releaseHeld(at: 0) }
        XCTAssertTrue(log.failureList.isEmpty, "\(label): a route answer from an input the take left failed it: \(log.failureList)")
        XCTAssertTrue(log.moved, "\(label): the move did not reach the main actor")
        harness.fallback.feed(chosenAfter)
        await assertEventually({ harness.recorder.sampleCount > prefix.count + 500 }, "\(label): no chosen audio arrived after the move", timeout: 2)
        let recording = harness.recorder.stop()
        assertRaceSamples(recording.samples, expected, label)
        XCTAssertEqual(recording.deviceUID, "airpods", "\(label): the take identity did not follow the move")
        while gate.heldCount > 0 { gate.releaseHeld(at: 0) }
        XCTAssertTrue(log.failureList.isEmpty, "\(label): the take failed: \(log.failureList)")
        await raceCleanup(harness, label: label)
        return RaceResult(moved: log.moved, switchedBack: log.switchedBack)
    }

    private func raceCleanup(_ harness: DirectCaptureHarness, label: String) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let settled = harness.recorder.state == .idle
                && !harness.fallback.isRunning
                && !harness.fallback.hasTap
                && harness.hardware.runningProcCount == 0
            if settled { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        if harness.recorder.state != .idle {
            harness.recorder.cancel()
            if let cutoff = harness.recorder.takePendingStopCutoff() {
                await cutoff.value
            }
            let retry = Date().addingTimeInterval(2)
            while harness.recorder.state != .idle, Date() < retry {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        XCTAssertEqual(harness.recorder.state, .idle, "\(label): the take did not settle")
        XCTAssertFalse(harness.fallback.isRunning, "\(label): the chosen input engine was left running")
        XCTAssertFalse(harness.fallback.hasTap, "\(label): the chosen input engine was left with its tap")
        XCTAssertEqual(harness.hardware.runningProcCount, 0, "\(label): a direct IOProc was left running")
        harness.recorder.drainForDirectCaptureTests()
        let standby = harness.standby
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                standby.flush()
                continuation.resume()
            }
        }
        harness.finish()
        XCTAssertEqual(
            harness.hardware.createCount,
            harness.hardware.destroyCount,
            "\(label): a created IOProc was not destroyed"
        )
    }
}

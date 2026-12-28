import AVFoundation
import CoreAudio
import DotCore
import Foundation
import XCTest
@testable import Dot

private func postChange(_ engine: SimpleCaptureEngine) {
    NotificationCenter.default.post(
        name: .AVAudioEngineConfigurationChange, object: engine.configurationIdentity
    )
}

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

    private final class RecoveryScheduler: @unchecked Sendable {
        private let lock = NSLock()
        private var scheduled: [(delay: TimeInterval, work: @Sendable () -> Void)] = []

        func schedule(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
            lock.lock()
            scheduled.append((delay, work))
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return scheduled.count
        }

        var delays: [TimeInterval] {
            lock.lock()
            defer { lock.unlock() }
            return scheduled.map(\.delay)
        }

        func fireNext() {
            lock.lock()
            guard !scheduled.isEmpty else {
                lock.unlock()
                return
            }
            let work = scheduled.removeFirst().work
            lock.unlock()
            work()
        }
    }

    private final class EngineSequence: @unchecked Sendable {
        private let lock = NSLock()
        private let engines: [CaptureEngine]
        private var index = 0

        init(_ engines: [CaptureEngine]) {
            self.engines = engines
        }

        func next() -> CaptureEngine {
            lock.lock()
            defer { lock.unlock() }
            let engine = engines[min(index, engines.count - 1)]
            index += 1
            return engine
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return index
        }
    }

    private final class FailingEngineFactory: @unchecked Sendable {
        private let lock = NSLock()
        private var created = 0

        func next() -> CaptureEngine {
            lock.lock()
            created += 1
            lock.unlock()
            let engine = SimpleCaptureEngine()
            engine.failNextStart()
            return engine
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return created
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
            entered = false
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

        func disarm() {
            lock.lock()
            armed = false
            lock.unlock()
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

        func finishAndWait() async throws {}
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

    /// Lets every main-queue delivery that was already scheduled run.
    private func flushMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func chosenDidOpen(
        _ harness: DirectCaptureHarness, timeout: TimeInterval = 5, line: UInt = #line
    ) async {
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the chosen input did not open", timeout: timeout, line: line
        )
    }

    private func loseAirPods(_ hardware: FakeAudioHardware, _ harness: DirectCaptureHarness) {
        hardware.updateDevice(2) { $0.alive = false }
        harness.fallback.setNoInput(true)
        postChange(harness.fallback)
    }

    private func stopAndFinish(
        on deviceUID: String, _ harness: DirectCaptureHarness,
        hardware: FakeAudioHardware, line: UInt = #line
    ) {
        XCTAssertEqual(harness.recorder.stop().deviceUID, deviceUID, line: line)
        finishTake(harness, hardware: hardware)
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
        _ choice: InputChoice = .explicit,
        clock: ManualClock? = nil,
        scheduler: RecoveryScheduler? = nil
    ) -> (hardware: FakeAudioHardware, harness: DirectCaptureHarness) {
        let hardware = airPodsHardware(choice)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let now: @Sendable () -> TimeInterval
        if let clock {
            now = clock.now
        } else {
            now = { CACurrentMediaTime() }
        }
        var schedule: (@Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void)?
        if let scheduler { schedule = { scheduler.schedule($0, $1) } }
        return (hardware, DirectCaptureHarness(hardware: hardware, now: now, scheduleRecovery: schedule))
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
        await assertEventually({ box.report != nil }, "the start waited for the chosen input", timeout: 10)
        XCTAssertLessThan(callMilliseconds, 1000, "the press waited for the chosen input")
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
        // A live transcription reads on after the stop, up to the last sample.
        XCTAssertEqual(oldSource?.sampleCount, recording.samples.count, "the stop took samples from the live source")
        XCTAssertEqual(oldSource?.samples(in: 0..<recording.samples.count), recording.samples)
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
        XCTAssertLessThan(stopMilliseconds, 1000, "the stop waited for the opening chosen input")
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
        let clock = ManualClock()
        let (hardware, harness) = airPodsHarness(choice, clock: clock)
        harness.warm()
        var claimed: Recorder.StopClaim?
        harness.recorder.onDeviceChange = { _ in
            claimed = harness.recorder.claimStop()
        }
        _ = try await startChosen(harness, choice: choice)
        await chosenDidOpen(harness)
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
        await chosenDidOpen(harness)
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
        await chosenDidOpen(harness)
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.setNoInput(true)
        postChange(harness.fallback)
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
        // The clock stands still, so the chosen block stays recent.
        let clock = ManualClock()
        let harness = DirectCaptureHarness(hardware: hardware, now: clock.now)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        _ = try await startChosen(harness, choice: choice)
        await chosenDidOpen(harness)
        harness.recorder.drainForDirectCaptureTests()

        // The closed lid makes the built-in microphone deliver only zeros.
        hardware.emitRunning([Float](repeating: 0, count: 4_800 * 6))
        await assertEventually({ harness.recorder.sampleCount > 9_000 }, "the built-in zeros did not arrive")
        harness.fallback.feed(speech(4_800))
        hardware.emitRunning([Float](repeating: 0, count: 4_800))
        // Past the threshold one block from each input is enough.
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
        await chosenDidOpen(harness)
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
        await chosenDidOpen(harness)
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
        XCTAssertLessThan(pressMilliseconds, 1000, "the press waited \(Int(pressMilliseconds)) ms")
        await assertEventually({ box.report != nil }, "the press did not answer")
        let word = tone(frequency: 440, frames: 4_800, amplitude: 0.2)
        hardware.emitRunning(word)
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no audio arrived before the stop")
        let stopStart = CACurrentMediaTime()
        let recording = harness.recorder.stop()
        let stopMilliseconds = (CACurrentMediaTime() - stopStart) * 1000
        XCTAssertLessThan(stopMilliseconds, 1000, "the stop waited \(Int(stopMilliseconds)) ms")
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
        XCTAssertLessThan(cancelMilliseconds, 1000, "the cancel waited \(Int(cancelMilliseconds)) ms")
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
        await chosenDidOpen(harness)
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertEqual(harness.fallback.installCount, 1)
        harness.fallback.setFormat(rate: 44_100)
        postChange(harness.fallback)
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
        await chosenDidOpen(harness)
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

        func setHolding(_ value: Bool) {
            lock.lock()
            holding = value
            let pending = value ? [] : held
            if !value { held.removeAll() }
            lock.unlock()
            for work in pending { MainThreadTick.run(work) }
        }
    }

    func testAHandoverReportFromAnEarlierTakeDoesNotReachTheNextTake() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let gate = HandoverDeliveryGate()
        let clock = ManualClock()
        let harness = DirectCaptureHarness(
            hardware: hardware, deliver: { gate.deliver($0) }, now: clock.now
        )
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
        await chosenDidOpen(harness)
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
        await chosenDidOpen(harness)
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        harness.fallback.setStartDelay(3.0)
        harness.fallback.setFormat(rate: 44_100)
        postChange(harness.fallback)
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
        XCTAssertLessThan(stopMilliseconds, 1000, "the stop waited for the chosen input's rebuild")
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
        await chosenDidOpen(harness)
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.setIsRunningDelay(3.0)
        let callsBefore = harness.fallback.isRunningCallCount
        harness.fallback.setFormat(rate: 44_100)
        postChange(harness.fallback)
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
        XCTAssertLessThan(stopMilliseconds, 1000, "the stop waited for the chosen input's running check")
        XCTAssertFalse(recording.samples.isEmpty)
        await assertEventually(
            { harness.fallback.stopCount >= 2 },
            "the rebuilt chosen input was left running"
        )
        finishTake(harness, hardware: hardware)
    }

    private func rejectTheChosenInput(_ harness: DirectCaptureHarness) async {
        harness.fallback.holdDevice("engine-other")
        postChange(harness.fallback)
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
        await chosenDidOpen(harness)
        harness.recorder.drainForDirectCaptureTests()

        await rejectTheChosenInput(harness)
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(changed.get, "a rejected chosen input took the take over")
        XCTAssertTrue(try handoverLines(at: url).isEmpty, "a rejected chosen input wrote its line before its two seconds")

        harness.fallback.resumeSelection()
        postChange(harness.fallback)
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
        await chosenDidOpen(harness)
        harness.recorder.drainForDirectCaptureTests()
        await rejectTheChosenInput(harness)
        let rejectedAt = CACurrentMediaTime()
        await assertEventually(
            { (try? self.handoverLines(at: url))?.isEmpty == false },
            "the rejected chosen input never failed",
            timeout: 10
        )
        let elapsed = CACurrentMediaTime() - rejectedAt
        XCTAssertGreaterThan(elapsed, 1.7, "the chosen input was dropped before its two seconds were over")
        XCTAssertLessThan(elapsed, 3.5, "the chosen input took longer than its two seconds to fail")
        let lines = try handoverLines(at: url)
        XCTAssertEqual(lines.first?["outcome"] as? String, "failed")
        XCTAssertEqual(lines.first?["device"] as? String, "bluetooth")
        XCTAssertTrue(failures.isEmpty, "a failed chosen input messaged the person: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        stopAndFinish(on: "builtin-mic", harness, hardware: hardware)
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
        let clock = ManualClock()
        let (hardware, harness) = airPodsHarness(choice, clock: clock)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness, choice: choice)
        await chosenDidOpen(harness)
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ changed.get == "airpods" }, "the take did not move to the chosen input")
        let afterMove = tone(frequency: 660, frames: 4_800, amplitude: 0.2)
        harness.fallback.feed(afterMove)
        await assertEventually({ harness.recorder.sampleCount > 12_821 }, "no audio arrived on the chosen input")
        let countBefore = harness.recorder.sampleCount
        changed.set(nil)

        loseAirPods(hardware, harness)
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
        let clock = ManualClock()
        let (hardware, harness) = airPodsHarness(choice, clock: clock)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        _ = try await startChosen(harness, choice: choice)
        await chosenDidOpen(harness)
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
        let clock = ManualClock()
        let (hardware, harness) = airPodsHarness(choice, clock: clock)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        _ = try await startChosen(harness, choice: choice)
        await chosenDidOpen(harness)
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
        loseAirPods(hardware, harness)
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
            timeout: 10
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
        await chosenDidOpen(harness)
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
        postChange(harness.fallback)
        try? await Task.sleep(for: .milliseconds(40))
        gate.allow()
        await assertEventually(
            { harness.fallback.installCount == 2 },
            "the configuration change of the chosen input during the move was lost",
            timeout: 10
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
        await chosenDidOpen(harness)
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
            timeout: 10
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
        await chosenDidOpen(harness)
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(14_400) + room(14_400))
        await assertEventually({ harness.recorder.sampleCount > 10_000 }, "the prefix did not arrive")
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        harness.recorder.drainForDirectCaptureTests()

        if rejection {
            await rejectTheChosenInput(harness)
            harness.fallback.resumeSelection()
            postChange(harness.fallback)
            await assertEventually(
                { harness.fallback.installCount == 3 && harness.fallback.isRunning },
                "the rejected chosen input did not recover"
            )
        } else {
            harness.fallback.setFormat(rate: 44_100)
            postChange(harness.fallback)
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
            timeout: 10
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
        let clock = ManualClock()
        let harness = DirectCaptureHarness(
            hardware: hardware, deliver: { gate.deliver($0) }, now: clock.now
        )
        harness.warm()
        let box = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { box.set($0) }
        await gate.waitForHeld(1)
        await chosenDidOpen(harness)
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
            timeout: 10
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
            await chosenDidOpen(harness)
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
            timeout: 10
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
        stopAndFinish(on: "airpods", harness, hardware: hardware)
    }

    func testTheTakeEndsAfterTwoSecondsWithTheLostBuiltInMicrophonesMessage() async throws {
        let (hardware, harness) = airPodsHarness()
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await chosenDidOpen(harness)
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
            timeout: 10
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
        let clock = ManualClock()
        let (hardware, harness) = airPodsHarness(clock: clock)
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await chosenDidOpen(harness)
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ changed.get == "airpods" }, "the take did not move")
        harness.fallback.feed(tone(frequency: 660, frames: 4_800, amplitude: 0.2))
        await assertEventually({ harness.recorder.sampleCount > 12_821 }, "no audio arrived after the move")
        let countBefore = harness.recorder.sampleCount
        changed.set(nil)
        if restartFailure {
            harness.fallback.setFormat(rate: 44_100)
            harness.fallback.failEveryStart()
        } else {
            harness.fallback.holdDevice("engine-other")
        }
        let triggeredAt = CACurrentMediaTime()
        postChange(harness.fallback)
        await assertEventually(
            { changed.get == "builtin-mic" },
            "the take did not switch back to the built-in microphone at once after the chosen input was rejected",
            timeout: 10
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
        stopAndFinish(on: "builtin-mic", harness, hardware: hardware)
    }

    // MARK: - A lost input

    /// What a take told the app while it ran.
    private final class TakeEvents {
        var changes: [String?] = []
        var failures: [String] = []
    }

    private func watch(_ harness: DirectCaptureHarness) -> TakeEvents {
        let events = TakeEvents()
        harness.recorder.onDeviceChange = { events.changes.append($0) }
        harness.recorder.onFailure = { events.failures.append($0) }
        return events
    }

    /// A take on the built-in microphone alone whose first words have arrived,
    /// with a hand clock for the deadline of a lost input.
    private struct BuiltInTake {
        let hardware: FakeAudioHardware
        let harness: DirectCaptureHarness
        let clock: ManualClock
        let scheduler: RecoveryScheduler
        let events: TakeEvents
        let spoken: [Int16]
    }

    private func startOnBuiltIn(
        deviceUID: String?,
        second: Bool = false,
        third: Bool = false
    ) async throws -> BuiltInTake {
        let hardware = FakeAudioHardware()
        hardware.autoEmitFrames = 64
        if second {
            hardware.setDevice(Self.planBuiltInDevice(id: 3, uid: "builtin-mic-2", stream: 303))
        }
        if third {
            hardware.setDevice(Self.planBuiltInDevice(id: 4, uid: "builtin-mic-3", stream: 404))
        }
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        let harness = DirectCaptureHarness(
            hardware: hardware, now: clock.now, scheduleRecovery: { scheduler.schedule($0, $1) }
        )
        harness.warm()
        let events = watch(harness)
        let box = ReportBox()
        harness.recorder.start(deviceUID: deviceUID) { box.set($0) }
        await assertEventually({ box.report != nil }, "the start did not answer")
        guard case .success? = box.report?.result else {
            throw RecorderError.engineFailed("the start failed")
        }
        let words = room(4_800) + speech(28_800)
        hardware.emitRunning(words)
        await assertEventually({ harness.recorder.sampleCount > 8_000 }, "the first words did not arrive")
        let spoken = try pcm16(zeroingFirst30ms([Float](repeating: 0, count: 64) + words))
        return BuiltInTake(
            hardware: hardware, harness: harness, clock: clock,
            scheduler: scheduler, events: events, spoken: spoken
        )
    }

    private func unplugBuiltIn(_ take: BuiltInTake) {
        take.hardware.updateDevice(1) { $0.alive = false }
        take.harness.fallback.setNoInput(true)
        take.hardware.trigger(.deviceAlive(1))
    }

    /// Runs what the inputs, the standby and the main actor still have queued.
    private func settle(_ harness: DirectCaptureHarness) async {
        for _ in 0..<3 {
            // Off the main thread: a route event on the standby queue posts to
            // an observer that needs the main thread.
            let standby = harness.standby
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    standby.flush()
                    continuation.resume()
                }
            }
            harness.recorder.drainForDirectCaptureTests()
            await flushMainQueue()
        }
    }

    func testARefusedBuiltInMicrophoneLeavesTheTakeOnTheSecondOne() async throws {
        for deviceUID in [nil, "builtin-mic"] {
            let take = try await startOnBuiltIn(deviceUID: deviceUID, second: true)
            take.hardware.failStartByDevice[1] = AudioHALError(operation: "AudioDeviceStart", status: -50)
            take.harness.fallback.failEveryStart()
            take.hardware.trigger(.deviceAlive(1))
            await assertEventually(
                { take.events.changes.last == "builtin-mic-2" },
                "the take did not go on with the second built-in microphone: \(take.events.failures)"
            )
            XCTAssertTrue(take.events.failures.isEmpty, "the take ended: \(take.events.failures)")
            let before = take.harness.recorder.sampleCount
            take.hardware.emitRunning(speech(4_800))
            await assertEventually(
                { take.harness.recorder.sampleCount > before + 100 },
                "the second built-in microphone did not deliver"
            )
            let recording = take.harness.recorder.stop()
            XCTAssertEqual(recording.deviceUID, "builtin-mic-2")
            XCTAssertEqual(Array(recording.samples.prefix(take.spoken.count)), take.spoken)
            finishTake(take.harness, hardware: take.hardware)
        }
    }

    func testBothInputsGoneAndOneBackShortlyAfterKeepsTheTake() async throws {
        for returning in ["builtin-mic", "airpods"] {
            let clock = ManualClock()
            let scheduler = RecoveryScheduler()
            let (hardware, harness) = airPodsHarness(.explicit, clock: clock, scheduler: scheduler)
            harness.warm()
            let events = watch(harness)
            _ = try await startChosen(harness)
            await chosenDidOpen(harness)
            await moveToChosen(harness, hardware: hardware)
            await assertEventually({ events.changes.last == "airpods" }, "the take did not move")
            let heard = harness.recorder.sampleCount

            hardware.updateDevice(1) { $0.alive = false }
            hardware.trigger(.deviceAlive(1))
            loseAirPods(hardware, harness)
            await assertEventually({ scheduler.count >= 1 }, "the lost input armed no deadline")
            clock.advance(0.3)
            await settle(harness)
            XCTAssertTrue(events.failures.isEmpty, "the take ended at once: \(events.failures)")

            if returning == "airpods" {
                hardware.updateDevice(2) { $0.alive = true }
                harness.fallback.setNoInput(false)
            } else {
                hardware.updateDevice(1) { $0.alive = true }
            }
            hardware.trigger(.deviceList)
            if returning == "builtin-mic" {
                await assertEventually(
                    { events.changes.last == "builtin-mic" },
                    "the take did not go on with the built-in microphone that came back"
                )
            }
            await settle(harness)
            let before = harness.recorder.sampleCount
            if returning == "airpods" {
                harness.fallback.feed(tone(frequency: 880, frames: 4_800, amplitude: 0.2))
            } else {
                hardware.emitRunning(tone(frequency: 880, frames: 4_800, amplitude: 0.2))
            }
            await assertEventually(
                { harness.recorder.sampleCount > before + 100 },
                "\(returning) came back but did not deliver"
            )
            clock.advance(2)
            scheduler.fireNext()
            await settle(harness)
            XCTAssertTrue(events.failures.isEmpty, "the old deadline ended the take: \(events.failures)")
            let recording = harness.recorder.stop()
            XCTAssertEqual(recording.deviceUID, returning)
            XCTAssertGreaterThan(recording.sampleCount, heard)
            finishTake(harness, hardware: hardware)
        }
    }

    func testABorrowThatDoesNotStartIsTriedAgainOnlyAfterASystemEvent() async throws {
        let lost = [
            (deviceUID: String?.none, message: "The microphone was disconnected."),
            (deviceUID: "builtin-mic", message: "The chosen microphone is no longer available."),
        ]
        for (deviceUID, message) in lost {
            let take = try await startOnBuiltIn(deviceUID: deviceUID, second: true)
            take.hardware.failStartByDevice[3] = AudioHALError(operation: "AudioDeviceStart", status: -50)
            let started = take.hardware.startAttempts
            unplugBuiltIn(take)
            await assertEventually(
                { take.hardware.startAttempts == started + 1 },
                "the second built-in microphone was not tried: \(take.events.failures)"
            )
            for _ in 0..<3 {
                NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
                await settle(take.harness)
            }
            XCTAssertEqual(
                take.hardware.startAttempts, started + 1,
                "the refused microphone was tried again without a system event"
            )
            take.hardware.trigger(.deviceList)
            await assertEventually(
                { take.hardware.startAttempts == started + 2 },
                "a system event did not try the refused microphone again"
            )
            await settle(take.harness)
            XCTAssertEqual(take.hardware.startAttempts, started + 2, "one system event tried it twice")
            XCTAssertTrue(take.events.failures.isEmpty, "the take ended early: \(take.events.failures)")
            XCTAssertTrue(take.harness.recorder.isRecording)
            take.clock.advance(2)
            take.scheduler.fireNext()
            await assertEventually({ !take.events.failures.isEmpty }, "the take did not end at its deadline")
            XCTAssertEqual(take.events.failures, [message])
            XCTAssertEqual(take.harness.recorder.stop().samples, take.spoken)
            finishTake(take.harness, hardware: take.hardware)
        }
    }

    func testAStoppedMicrophoneThatReturnsCarriesTheTakeWhenTheOtherDoesNotStart() async throws {
        let take = try await startOnBuiltIn(deviceUID: "builtin-mic", second: true)
        take.hardware.failStartByDevice[3] = AudioHALError(operation: "AudioDeviceStart", status: -50)
        unplugBuiltIn(take)
        await assertEventually({ take.scheduler.count >= 1 }, "the loss armed no deadline")
        await settle(take.harness)
        take.clock.advance(1)
        take.hardware.updateDevice(1) { $0.alive = true }
        take.harness.fallback.setNoInput(false)
        take.hardware.trigger(.deviceList)
        await assertEventually(
            { take.hardware.runningProcCount == 1 }, "the microphone that came back was not taken"
        )
        await settle(take.harness)
        let after = tone(frequency: 880, frames: 4_800, amplitude: 0.2)
        take.hardware.emitRunning(after)
        await assertEventually(
            { take.harness.recorder.sampleCount > take.spoken.count + 1_000 },
            "no audio arrived after the microphone came back"
        )
        take.clock.advance(1.5)
        take.scheduler.fireNext()
        await settle(take.harness)
        XCTAssertTrue(take.events.failures.isEmpty, "the take ended: \(take.events.failures)")
        let recording = take.harness.recorder.stop()
        // The borrowed microphone opens with 64 frames and silences 30 ms.
        let heard = try pcm16(zeroingFirst30ms([Float](repeating: 0, count: 64) + after))
        XCTAssertEqual(recording.samples, take.spoken + heard)
        XCTAssertEqual(recording.deviceUID, "builtin-mic")
        finishTake(take.harness, hardware: take.hardware)
    }

    func testAThirdMicrophoneIsAskedWhenTheSecondDoesNotStart() async throws {
        let take = try await startOnBuiltIn(deviceUID: nil, second: true, third: true)
        take.hardware.failStartByDevice[3] = AudioHALError(operation: "AudioDeviceStart", status: -50)
        unplugBuiltIn(take)
        await assertEventually(
            { take.events.changes.last == "builtin-mic-3" },
            "the take did not go on with the third built-in microphone: \(take.events.failures)"
        )
        XCTAssertTrue(take.events.failures.isEmpty, "the take ended: \(take.events.failures)")
        XCTAssertEqual(take.harness.recorder.stop().deviceUID, "builtin-mic-3")
        finishTake(take.harness, hardware: take.hardware)
    }

    func testTwoBuiltInMicrophonesThatFailAtOnceDoNotTakeTurnsForEver() async throws {
        // One frame leaves no sample in the take, 64 leave a few.
        for frames in [1, 64] {
            try await runTakingTurns(frames: frames)
        }
    }

    private func runTakingTurns(frames: Int) async throws {
        let take = try await startOnBuiltIn(deviceUID: nil, second: true)
        take.hardware.autoEmitFrames = frames
        var carrier: AudioDeviceID = 1
        for _ in 0..<6 where take.events.failures.isEmpty {
            // The microphone that carries the take stops and will not restart.
            take.hardware.failStartByDevice = [
                carrier: AudioHALError(operation: "AudioDeviceStart", status: -50)
            ]
            take.harness.fallback.setNoInput(true)
            take.hardware.trigger(.deviceAlive(carrier))
            await settle(take.harness)
            take.hardware.failStartByDevice = [:]
            carrier = take.events.changes.last == "builtin-mic-2" ? 3 : 1
            take.clock.advance(0.5)
            take.scheduler.fireNext()
            await settle(take.harness)
        }
        XCTAssertEqual(take.events.changes, ["builtin-mic-2"], "took turns with \(frames) frames")
        XCTAssertEqual(take.events.failures, ["The microphone was disconnected."])
        XCTAssertEqual(
            Array(take.harness.recorder.stop().samples.prefix(take.spoken.count)), take.spoken
        )
        finishTake(take.harness, hardware: take.hardware)
    }

    func testABorrowedMicrophoneRemovedAfterTheOldDeadlineGivesTheFirstOneAFreshChance() async throws {
        let take = try await startOnBuiltIn(deviceUID: nil, second: true)
        unplugBuiltIn(take)
        await assertEventually({ take.events.changes == ["builtin-mic-2"] }, "the take was not borrowed")
        await settle(take.harness)
        take.hardware.updateDevice(1) { $0.alive = true }
        take.harness.fallback.setNoInput(false)
        take.hardware.trigger(.deviceList)
        await settle(take.harness)

        // 0.77 s of audio from the borrowed microphone, long after the first
        // deadline has passed.
        let before = take.harness.recorder.sampleCount
        for _ in 0..<8 { take.hardware.emitRunning(speech(4_620)) }
        await assertEventually(
            { take.harness.recorder.sampleCount > before + 8_000 },
            "the borrowed microphone delivered too little"
        )
        XCTAssertLessThan(take.harness.recorder.sampleCount - before, 16_000)
        take.clock.advance(2.5)
        take.hardware.updateDevice(3) { $0.alive = false }
        take.hardware.trigger(.deviceAlive(3))
        await settle(take.harness)

        XCTAssertTrue(take.events.failures.isEmpty, "the take ended: \(take.events.failures)")
        XCTAssertEqual(take.events.changes, ["builtin-mic-2", "builtin-mic"])
        XCTAssertTrue(take.harness.recorder.isRecording)
        _ = take.harness.recorder.stop()
        finishTake(take.harness, hardware: take.hardware)
    }

    func testAHealthyAnswerThatArrivesWhileABorrowFencesTheInputDoesNotStrandTheTake() async throws {
        let gate = HandoverDeliveryGate()
        gate.setHolding(false)
        let fence = AdmissionGate()
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(hardware: hardware, deliver: { gate.deliver($0) })
        harness.warm()
        let events = watch(harness)
        _ = try await startChosen(harness)
        await chosenDidOpen(harness)
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ events.changes.last == "airpods" }, "the take did not move")
        await settle(harness)

        // A healthy answer of the input, held, and then a rejection of it.
        gate.setHolding(true)
        postChange(harness.fallback)
        await gate.waitForHeld(1)
        harness.fallback.setFormat(rate: 44_100)
        harness.fallback.failEveryStart()
        postChange(harness.fallback)
        await gate.waitForHeld(2)
        fence.arm()
        harness.fallback.onFinishInput = fence.hook
        gate.releaseHeld(at: 1)
        await assertEventually({ fence.didEnter }, "the borrow did not fence the rejected input")
        gate.releaseHeld(at: 0)
        gate.setHolding(false)
        fence.allow()
        await settle(harness)

        XCTAssertEqual(events.changes.last, "builtin-mic", "the late answer stopped the borrow")
        XCTAssertTrue(events.failures.isEmpty, "the take ended: \(events.failures)")
        let before = harness.recorder.sampleCount
        for _ in 0..<4 { hardware.emitRunning(speech(4_800)) }
        await assertEventually(
            { harness.recorder.sampleCount > before + 1_000 },
            "the take was left on the fenced input"
        )
        _ = harness.recorder.stop()
        finishTake(harness, hardware: hardware)
    }

    // MARK: - Answers decided out of order

    func testAnOlderHealthyAnswerAppliedWhileTheInputIsAskedLeavesTheNewLossWithADeadline() async throws {
        try await runOutOfOrderAnswer(releasedWhileAsked: true, borrowFails: true)
    }

    func testAnOlderHealthyAnswerAppliedWhileTheReplacementOpensDoesNotStopIt() async throws {
        try await runOutOfOrderAnswer(releasedWhileAsked: false, borrowFails: false)
    }

    func testABorrowThatFailsAfterAnOlderHealthyAnswerStillEndsTheTakeAtItsDeadline() async throws {
        try await runOutOfOrderAnswer(releasedWhileAsked: false, borrowFails: true)
    }

    /// AirPods carry the take. Their restart is rejected, then an answer finds
    /// them healthy, and they fail again before the take asks them itself. The
    /// healthy answer reaches the main actor late: while the take asks, or
    /// while the built-in microphone opens.
    private func runOutOfOrderAnswer(releasedWhileAsked: Bool, borrowFails: Bool) async throws {
        let (take, gate) = try await airPodsCarryingAHeldTake()
        let (hardware, harness, clock, scheduler, events) =
            (take.hardware, take.harness, take.clock, take.scheduler, take.events)
        let fence = AdmissionGate()
        gate.setHolding(true)
        harness.fallback.setFormat(rate: 44_100)
        harness.fallback.failNextStart()
        postChange(harness.fallback)
        await gate.waitForHeld(1)
        postChange(harness.fallback)
        await gate.waitForHeld(2)
        // From here the AirPods refuse every start.
        harness.fallback.setFormat(rate: 32_000)
        if borrowFails {
            hardware.failStartByDevice[1] = AudioHALError(operation: "AudioDeviceStart", status: -50)
        }
        fence.arm()
        let hold = fence.hook
        harness.fallback.refusesStart = { _ in
            if releasedWhileAsked { hold() }
            return true
        }
        if !releasedWhileAsked {
            hardware.onCall = { if $0 == "startAttempt" { hold() } }
        }
        gate.releaseHeld(at: 0)
        await assertEventually({ fence.didEnter }, "the take did not reach the point of the late answer")
        gate.releaseHeld(at: 0)
        gate.setHolding(false)
        fence.allow()
        await settle(harness)

        XCTAssertTrue(events.failures.isEmpty, "the take ended early: \(events.failures)")
        XCTAssertEqual(hardware.runningProcCount, borrowFails ? 0 : 1)
        XCTAssertFalse(harness.recorder.hasUnarmedLossForTesting, "a lost input has no deadline")
        if borrowFails {
            XCTAssertEqual(events.changes.last, "airpods")
            clock.advance(2)
            for _ in 0..<4 where scheduler.count > 0 {
                scheduler.fireNext()
                await settle(harness)
            }
            XCTAssertEqual(events.failures.count, 1, "the lost input had no deadline")
        } else {
            XCTAssertEqual(events.changes.last, "builtin-mic", "the late answer stopped the borrow")
            let before = harness.recorder.sampleCount
            for _ in 0..<4 { hardware.emitRunning(speech(4_800)) }
            await assertEventually(
                { harness.recorder.sampleCount > before + 1_000 }, "the replacement delivers nothing"
            )
            _ = harness.recorder.stop()
        }
        finishTake(harness, hardware: hardware)
    }

    /// AirPods carry the take, and the delivery of answers can be held.
    private func airPodsCarryingAHeldTake() async throws -> (BuiltInTake, HandoverDeliveryGate) {
        let gate = HandoverDeliveryGate()
        gate.setHolding(false)
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(
            hardware: hardware, deliver: { gate.deliver($0) }, now: clock.now,
            scheduleRecovery: { scheduler.schedule($0, $1) }
        )
        harness.warm()
        let events = watch(harness)
        _ = try await startChosen(harness)
        await chosenDidOpen(harness)
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ events.changes.last == "airpods" }, "the take did not move")
        await settle(harness)
        let take = BuiltInTake(
            hardware: hardware, harness: harness, clock: clock,
            scheduler: scheduler, events: events, spoken: []
        )
        return (take, gate)
    }

    func testALossFoundAtTheDeadlineGetsItsOwnTwoSeconds() async throws {
        let (take, gate) = try await airPodsCarryingAHeldTake()
        let fence = AdmissionGate()
        take.hardware.failStartByDevice[1] = AudioHALError(operation: "AudioDeviceStart", status: -50)
        take.harness.fallback.setNoInput(true)
        postChange(take.harness.fallback)
        await assertEventually({ take.scheduler.count >= 1 }, "the loss armed no deadline")
        await settle(take.harness)

        // An answer finds the AirPods healthy, and their input is gone again
        // before that answer reaches the main actor.
        gate.setHolding(true)
        take.harness.fallback.setNoInput(false)
        postChange(take.harness.fallback)
        await gate.waitForHeld(1)
        take.harness.fallback.setNoInput(true)
        fence.arm()
        let hold = fence.hook
        // The environment is read between the question and its decision.
        take.hardware.onCall = { if $0 == "defaultInputDevice", !Thread.isMainThread { hold() } }
        take.clock.advance(2)
        take.scheduler.fireNext()
        await assertEventually({ fence.didEnter }, "the deadline did not ask the input")
        gate.releaseHeld(at: 0)
        gate.setHolding(false)
        fence.allow()
        await settle(take.harness)

        XCTAssertTrue(take.events.failures.isEmpty, "the new loss had no time of its own: \(take.events.failures)")
        XCTAssertFalse(take.harness.recorder.hasUnarmedLossForTesting, "the new loss has no deadline")
        take.clock.advance(2)
        for _ in 0..<4 where take.scheduler.count > 0 {
            take.scheduler.fireNext()
            await settle(take.harness)
        }
        XCTAssertEqual(take.events.failures.count, 1, "the new loss had no deadline")
        finishTake(take.harness, hardware: take.hardware)
    }

    func testAnAnswerReadBeforeADefaultChangeDoesNotOpenTheFailedInputAgain() async throws {
        let gate = HandoverDeliveryGate()
        gate.setHolding(false)
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(hardware: hardware, deliver: { gate.deliver($0) })
        harness.warm()
        let events = watch(harness)
        _ = try await startChosen(harness)
        await chosenDidOpen(harness)
        await settle(harness)
        let attempts = AttemptCounter()
        harness.fallback.refusesStart = { _ in
            attempts.add()
            return true
        }
        harness.fallback.setNoInput(true)
        postChange(harness.fallback)
        await settle(harness)
        harness.fallback.setNoInput(false)
        await settle(harness)
        let before = attempts.count

        // An answer of the built-in microphone, read before the default changes.
        gate.setHolding(true)
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
        await gate.waitForHeld(1)
        hardware.setDefaultDevice(2)
        hardware.trigger(.defaultInputDevice)
        await settle(harness)
        gate.releaseHeld(at: 0)
        await settle(harness)
        gate.setHolding(false)
        await settle(harness)
        // A later answer reads the environment as it is now.
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
        await settle(harness)

        XCTAssertEqual(attempts.count - before, 1, "one default change opened the failed input more than once")
        XCTAssertTrue(events.failures.isEmpty)
        _ = harness.recorder.stop()
        finishTake(harness, hardware: hardware)
    }

    private final class AttemptCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }

    func testAnInputThatRecoveredBeforeItsDeadlineIsNotEndedByIt() async throws {
        let (take, gate) = try await airPodsCarryingAHeldTake()
        take.hardware.failStartByDevice[1] = AudioHALError(operation: "AudioDeviceStart", status: -50)
        take.harness.fallback.setFormat(rate: 44_100)
        take.harness.fallback.refusesStart = { _ in true }
        postChange(take.harness.fallback)
        await assertEventually({ take.scheduler.count >= 1 }, "the loss armed no deadline")
        await settle(take.harness)

        // It restarts, and the main actor has not heard so by the deadline.
        take.harness.fallback.refusesStart = nil
        gate.setHolding(true)
        postChange(take.harness.fallback)
        await gate.waitForHeld(1)
        take.clock.advance(2)
        take.scheduler.fireNext()
        take.harness.recorder.drainForDirectCaptureTests()
        gate.setHolding(false)
        await settle(take.harness)

        XCTAssertTrue(take.events.failures.isEmpty, "the take ended: \(take.events.failures)")
        XCTAssertEqual(take.events.changes.last, "airpods")
        XCTAssertTrue(take.harness.recorder.isRecording)
        _ = take.harness.recorder.stop()
        finishTake(take.harness, hardware: take.hardware)
    }

    func testARestartRejectedOnceIsTriedAgainBeforeTheTakeEnds() async throws {
        let take = try await startOnBuiltIn(deviceUID: nil)
        take.hardware.failStartByDevice[1] = AudioHALError(operation: "AudioDeviceStart", status: -50)
        take.harness.fallback.failNextStart()
        take.hardware.trigger(.deviceAlive(1))
        await assertEventually({ take.scheduler.count >= 1 }, "the loss armed no deadline")
        await settle(take.harness)
        take.hardware.failStartByDevice = [:]
        take.clock.advance(2)
        take.scheduler.fireNext()
        await settle(take.harness)
        XCTAssertTrue(take.events.failures.isEmpty, "the take ended: \(take.events.failures)")
        let after = tone(frequency: 880, frames: 4_800, amplitude: 0.2)
        take.harness.fallback.feed(after)
        await assertEventually(
            { take.harness.recorder.sampleCount > take.spoken.count + 1_000 },
            "no audio arrived after the restart"
        )
        XCTAssertEqual(take.harness.recorder.stop().samples, try take.spoken + pcm16(after))
        finishTake(take.harness, hardware: take.hardware)
    }

    func testAnEndedInputThatReturnsBeforeTheDeadlineIsNotEnded() async throws {
        for deviceUID in [nil, "builtin-mic"] {
            let take = try await startOnBuiltIn(deviceUID: deviceUID)
            unplugBuiltIn(take)
            await assertEventually({ take.scheduler.count >= 1 }, "the loss armed no deadline")
            await settle(take.harness)
            // Back without any notification.
            take.hardware.updateDevice(1) { $0.alive = true }
            take.harness.fallback.setNoInput(false)
            take.clock.advance(2)
            take.scheduler.fireNext()
            await settle(take.harness)
            XCTAssertTrue(take.events.failures.isEmpty, "the take ended: \(take.events.failures)")
            XCTAssertTrue(take.harness.recorder.isRecording)
            _ = take.harness.recorder.stop()
            finishTake(take.harness, hardware: take.hardware)
        }
    }

    func testAChosenInputThatRecoversBeforeTheTakeLeavesItKeepsTheTake() async throws {
        let gate = HandoverDeliveryGate()
        gate.setHolding(false)
        let hardware = airPodsHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(hardware: hardware, deliver: { gate.deliver($0) })
        harness.warm()
        let events = watch(harness)
        _ = try await startChosen(harness)
        await chosenDidOpen(harness)
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ events.changes.last == "airpods" }, "the take did not move")
        await settle(harness)

        // The first answer rejects the restart, the second restarts it.
        gate.setHolding(true)
        harness.fallback.setFormat(rate: 44_100)
        harness.fallback.failNextStart()
        postChange(harness.fallback)
        await gate.waitForHeld(1)
        postChange(harness.fallback)
        await gate.waitForHeld(2)
        gate.releaseHeld(at: 0)
        harness.recorder.drainForDirectCaptureTests()
        gate.setHolding(false)
        await settle(harness)

        XCTAssertEqual(events.changes.last, "airpods", "the take left the input that recovered")
        XCTAssertEqual(hardware.runningProcCount, 0, "a built-in microphone was borrowed")
        XCTAssertTrue(events.failures.isEmpty, "the take ended: \(events.failures)")
        stopAndFinish(on: "airpods", harness, hardware: hardware)
    }

    func testTheOnlyMicrophonePluggedBackASecondLaterGoesOnRecording() async throws {
        for deviceUID in [nil, "builtin-mic"] {
            let take = try await startOnBuiltIn(deviceUID: deviceUID)
            take.hardware.autoEmitFrames = 0
            unplugBuiltIn(take)
            await assertEventually(
                { take.scheduler.count >= 1 },
                "unplugging the only microphone armed no deadline: \(take.events.failures)"
            )
            take.clock.advance(1)
            await settle(take.harness)
            XCTAssertTrue(take.events.failures.isEmpty, "the take ended: \(take.events.failures)")
            take.hardware.updateDevice(1) { $0.alive = true }
            take.harness.fallback.setNoInput(false)
            take.hardware.trigger(.deviceList)
            await assertEventually(
                { take.harness.fallback.isRunning || take.hardware.runningProcCount == 1 },
                "the microphone that came back was not opened again"
            )
            await settle(take.harness)
            let after = tone(frequency: 880, frames: 4_800, amplitude: 0.2)
            if take.harness.fallback.isRunning {
                take.harness.fallback.feed(after)
            } else {
                take.hardware.emitRunning(after)
            }
            await assertEventually(
                { take.harness.recorder.sampleCount > take.spoken.count + 1_000 },
                "no audio arrived after the microphone came back"
            )
            take.clock.advance(1.5)
            take.scheduler.fireNext()
            await settle(take.harness)
            XCTAssertTrue(take.events.failures.isEmpty, "the old deadline ended the take")
            XCTAssertEqual(take.harness.recorder.stop().samples, try take.spoken + pcm16(after))
            finishTake(take.harness, hardware: take.hardware)
        }
    }

    func testTheOnlyMicrophoneUnpluggedForGoodEndsAtTwoSecondsWithEverySample() async throws {
        let lost = [
            (deviceUID: String?.none, message: "The microphone was disconnected."),
            (deviceUID: "builtin-mic", message: "The chosen microphone is no longer available."),
        ]
        for (deviceUID, message) in lost {
            let take = try await startOnBuiltIn(deviceUID: deviceUID)
            unplugBuiltIn(take)
            await assertEventually(
                { take.scheduler.count >= 1 },
                "unplugging the only microphone armed no deadline: \(take.events.failures)"
            )
            XCTAssertEqual(take.scheduler.delays.first ?? 0, 2, accuracy: 0.001)
            take.clock.advance(1.999)
            take.scheduler.fireNext()
            await settle(take.harness)
            XCTAssertTrue(take.events.failures.isEmpty, "the take ended before two seconds")
            take.clock.advance(0.002)
            take.scheduler.fireNext()
            await assertEventually({ !take.events.failures.isEmpty }, "the take did not end at two seconds")
            XCTAssertEqual(take.events.failures, [message])
            XCTAssertEqual(take.harness.recorder.stop().samples, take.spoken)
            finishTake(take.harness, hardware: take.hardware)
        }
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
        await chosenDidOpen(harness)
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
        let clock = ManualClock()
        let (hardware, harness) = airPodsHarness(.explicit, clock: clock)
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
            timeout: 10
        )
        XCTAssertEqual(harness.fallback.installCount, 2, "the chosen input was not opened again")
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ changed.get == "airpods" }, "the take did not move after the retry", timeout: 10)
        stopAndFinish(harness, hardware: hardware)
    }

    func testTheSystemDefaultChosenInputOpensFromTheHALDeviceIDWhenTheCatalogOmitsIt() async throws {
        let hardware = airPodsHardware(.systemDefault)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let clock = ManualClock()
        let harness = DirectCaptureHarness(hardware: hardware, now: clock.now)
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
            timeout: 10
        )
        XCTAssertEqual(
            harness.fallback.currentDeviceUID(),
            "airpods",
            "the system default was not opened from the device ID the HAL reports"
        )
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ changed.get == "airpods" }, "the take did not move to the HAL default", timeout: 10)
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
            timeout: 10
        )
        XCTAssertEqual(harness.fallback.currentDeviceUID(), "airpods")
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        hardware.emitRunning(room(4_800))
        await assertEventually({ changed.get == "airpods" }, "the take did not move to the HAL default", timeout: 10)
        stopAndFinish(harness, hardware: hardware)
    }

    // MARK: - Lost inputs and failed chosen inputs

    func testASecondNotificationOfTheVanishedChosenInputDuringTheSwitchBackDoesNothing() async throws {
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let clock = ManualClock()
        let gate = HandoverDeliveryGate()
        let harness = DirectCaptureHarness(
            hardware: hardware, deliver: { gate.deliver($0) }, now: clock.now
        )
        harness.warm()
        var changes: [String?] = []
        var failures: [String] = []
        harness.recorder.onDeviceChange = { changes.append($0) }
        harness.recorder.onFailure = { failures.append($0) }
        let first = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { first.set($0) }
        await gate.waitForHeld(1)
        gate.releaseHeld(at: 0)
        await assertEventually({ first.report != nil }, "the start did not answer", timeout: 10)
        guard case .success? = first.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: first.report))")
        }
        await chosenDidOpen(harness, timeout: 10)
        await moveToChosen(harness, hardware: hardware)
        await gate.waitForHeld(1)
        gate.releaseHeld(at: 0)
        await assertEventually({ changes.last == "airpods" }, "the take did not move", timeout: 10)

        loseAirPods(hardware, harness)
        postChange(harness.fallback)
        await gate.waitForHeld(2)
        let startBlocked = BoolBox()
        let releaseStart = DispatchSemaphore(value: 0)
        let blockOnce = BoolBox(true)
        hardware.onCall = { name in
            guard name == "startIOProc", blockOnce.take() else { return }
            startBlocked.set(true)
            releaseStart.wait()
        }
        gate.releaseHeld(at: 0)
        await assertEventually(
            { startBlocked.get },
            "the switch back did not reach the built-in microphone start",
            timeout: 10
        )
        hardware.onCall = nil
        gate.releaseHeld(at: 0)
        releaseStart.signal()
        await assertEventually({ gate.heldCount >= 1 }, "the switch back did not answer", timeout: 10)
        gate.releaseHeld(at: 0)
        await assertEventually(
            { changes.last == "builtin-mic" },
            "the take did not switch back to the built-in microphone",
            timeout: 10
        )
        XCTAssertEqual(
            changes, ["airpods", "builtin-mic"],
            "the second notification of the vanished input changed the switch back"
        )
        XCTAssertTrue(failures.isEmpty, "the take failed on the vanished chosen input: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        let beforeWord = harness.recorder.sampleCount
        hardware.emitRunning(tone(frequency: 880, frames: 4_800, amplitude: 0.2))
        await assertEventually(
            { harness.recorder.sampleCount > beforeWord + 100 },
            "the built-in microphone did not deliver after the switch back",
            timeout: 10
        )
        stopAndFinish(on: "builtin-mic", harness, hardware: hardware)
    }

    func testBuiltInInputLostDuringAClaimedMoveKeepsOneEpisodeAndMoves() async throws {
        for choice in InputChoice.allCases {
            for moveThrough in [true, false] {
                try await runBuiltInLostDuringClaimedMove(choice: choice, moveThrough: moveThrough)
            }
        }
    }

    private func runBuiltInLostDuringClaimedMove(
        choice: InputChoice,
        moveThrough: Bool
    ) async throws {
        let hardware = airPodsHardware(choice)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        let gate = AdmissionGate()
        let harness = DirectCaptureHarness(
            hardware: hardware,
            now: clock.now,
            scheduleRecovery: { scheduler.schedule($0, $1) },
            beforeMove: gate.hook
        )
        harness.warm()
        let changed = StringBox()
        var changes: [String?] = []
        var failures: [String] = []
        harness.recorder.onDeviceChange = {
            changes.append($0)
            changed.set($0)
        }
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness, choice: choice)
        await chosenDidOpen(harness, timeout: 10)
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(4_800) + room(14_400))
        await assertEventually(
            { harness.recorder.sampleCount > 6_000 },
            "the built-in prefix did not arrive",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.feed(room(4_800) + speech(4_800) + room(14_400))
        harness.recorder.drainForDirectCaptureTests()
        gate.arm()
        hardware.emitRunning(room(4_800))
        await assertEventually({ gate.didEnter }, "the move was not claimed", timeout: 10)

        hardware.updateDevice(1) { $0.alive = false }
        hardware.trigger(.deviceAlive(1))
        await assertEventually(
            { scheduler.count >= 1 },
            "losing the built-in microphone during the claimed move armed no deadline",
            timeout: 10
        )
        XCTAssertEqual(
            scheduler.delays.first ?? 0, 2.0, accuracy: 0.001,
            "the lost episode deadline is not two seconds"
        )
        XCTAssertTrue(failures.isEmpty, "the take failed during the claimed move: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)

        if moveThrough {
            gate.allow()
            await assertEventually(
                { changed.get == "airpods" },
                "the claimed move did not go through after the built-in microphone was lost",
                timeout: 10
            )
            XCTAssertTrue(failures.isEmpty, "the move that went through failed the take: \(failures)")
            scheduler.fireNext()
            XCTAssertTrue(
                failures.isEmpty,
                "the lost episode deadline ended the take after the move went through: \(failures)"
            )
            XCTAssertTrue(harness.recorder.isRecording)
            let beforeChosen = harness.recorder.sampleCount
            harness.fallback.feed(tone(frequency: 660, frames: 4_800, amplitude: 0.2))
            await assertEventually(
                { harness.recorder.sampleCount > beforeChosen },
                "no audio arrived on the chosen input after the move",
                timeout: 10
            )
            stopAndFinish(on: "airpods", harness, hardware: hardware)
            return
        }

        harness.fallback.stop()
        gate.allow()
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertNil(
            changed.get,
            "a move whose chosen engine was not running took the take over"
        )
        XCTAssertTrue(failures.isEmpty, "the failed move failed the take: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        try? harness.fallback.start()
        harness.fallback.feed(room(4_800))
        await assertEventually(
            { changed.get == "airpods" },
            "the chosen input was not offered the move again after it went back to ready",
            timeout: 10
        )
        XCTAssertTrue(failures.isEmpty, "the take failed when the move was offered again: \(failures)")
        scheduler.fireNext()
        XCTAssertTrue(
            failures.isEmpty,
            "the lost episode deadline ended the take after its move went through: \(failures)"
        )
        let beforeChosen = harness.recorder.sampleCount
        harness.fallback.feed(tone(frequency: 660, frames: 4_800, amplitude: 0.2))
        await assertEventually(
            { harness.recorder.sampleCount > beforeChosen },
            "no audio arrived on the chosen input after the move",
            timeout: 10
        )
        stopAndFinish(on: "airpods", harness, hardware: hardware)
    }

    func testALostBuiltInMicrophoneThatRecoversVoidsTheDeadlineAndWaitsForAPause() async throws {
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        let harness = DirectCaptureHarness(
            hardware: hardware,
            now: clock.now,
            scheduleRecovery: { scheduler.schedule($0, $1) }
        )
        harness.warm()
        let changed = StringBox()
        var failures: [String] = []
        harness.recorder.onDeviceChange = { changed.set($0) }
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await chosenDidOpen(harness, timeout: 10)
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(4_800) + room(14_400))
        await assertEventually(
            { harness.recorder.sampleCount > 6_000 },
            "the built-in prefix did not arrive",
            timeout: 10
        )
        hardware.updateDevice(1) { $0.alive = false }
        hardware.trigger(.deviceAlive(1))
        await assertEventually(
            { scheduler.count >= 1 },
            "losing the built-in microphone armed no deadline",
            timeout: 10
        )
        XCTAssertEqual(
            scheduler.delays.first ?? 0, 2.0, accuracy: 0.001,
            "the lost episode deadline is not two seconds"
        )
        XCTAssertTrue(failures.isEmpty, "losing the built-in microphone ended the take: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)

        hardware.updateDevice(1) { $0.alive = true }
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: nil
        )
        await assertEventually(
            { hardware.startCount >= 2 },
            "the built-in microphone did not recover",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()
        await flushMainQueue()
        scheduler.fireNext()
        XCTAssertTrue(
            failures.isEmpty,
            "the recovered built-in microphone's old deadline ended the take: \(failures)"
        )
        XCTAssertTrue(harness.recorder.isRecording)
        XCTAssertNil(changed.get, "the take moved while the built-in microphone recovered")

        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        let handledBefore = harness.handledBuffers
        hardware.emitRunning(room(4_800) + speech(14_400))
        await assertEventually(
            { harness.handledBuffers > handledBefore },
            "the word on the built-in microphone was not handled",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertNil(
            changed.get,
            "the take moved inside a word after the built-in microphone recovered"
        )
        let beforePause = harness.recorder.sampleCount
        hardware.emitRunning(room(19_200))
        await assertEventually(
            { changed.get == "airpods" },
            "the take did not move after the built-in microphone paused again",
            timeout: 10
        )
        await assertEventually(
            { harness.recorder.sampleCount > beforePause + 100 },
            "no audio arrived on the chosen input after the move",
            timeout: 10
        )
        XCTAssertTrue(failures.isEmpty, "the take failed after the move: \(failures)")
        stopAndFinish(on: "airpods", harness, hardware: hardware)
    }

    func testARejectedBuiltInMicrophoneMovesToAChosenInputThatIsAlreadyDelivering() async throws {
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        let chosenEngine = SimpleCaptureEngine()
        let replacementEngine = SimpleCaptureEngine()
        replacementEngine.failNextStart()
        let engines = EngineSequence([chosenEngine, replacementEngine])
        let harness = DirectCaptureHarness(
            hardware: hardware,
            now: clock.now,
            scheduleRecovery: { scheduler.schedule($0, $1) },
            makeEngine: { engines.next() }
        )
        harness.warm()
        let changed = StringBox()
        var failures: [String] = []
        harness.recorder.onDeviceChange = { changed.set($0) }
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await assertEventually(
            { chosenEngine.startCount == 1 && chosenEngine.hasTap },
            "the chosen input did not open",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(4_800) + room(14_400))
        await assertEventually(
            { harness.recorder.sampleCount > 6_000 },
            "the built-in prefix did not arrive",
            timeout: 10
        )
        chosenEngine.feed(room(4_800) + speech(14_400))
        hardware.failStart = AudioHALError(operation: "AudioDeviceStart", status: -50)
        hardware.trigger(.deviceAlive(1))
        await assertEventually(
            { changed.get == "airpods" },
            "the take did not move to the chosen input after the built-in microphone was rejected",
            timeout: 10
        )
        hardware.failStart = nil
        scheduler.fireNext()
        XCTAssertTrue(failures.isEmpty, "the take failed after the move: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        let beforeChosen = harness.recorder.sampleCount
        chosenEngine.feed(tone(frequency: 660, frames: 4_800, amplitude: 0.2))
        await assertEventually(
            { harness.recorder.sampleCount > beforeChosen },
            "the chosen input stopped delivering after the move",
            timeout: 10
        )
        stopAndFinish(on: "airpods", harness, hardware: hardware)
    }

    func testAChosenInputThatFailedFirstMovesWhenItBecomesTheDefaultASecondLater() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let clock = ManualClock()
        let harness = DirectCaptureHarness(hardware: hardware, now: clock.now)
        harness.warm()
        let changed = StringBox()
        var failures: [String] = []
        harness.recorder.onDeviceChange = { changed.set($0) }
        harness.recorder.onFailure = { failures.append($0) }
        harness.fallback.failNextStart()
        _ = try await startChosen(harness)
        await assertEventually(
            { (try? self.handoverLines(at: url))?.isEmpty == false },
            "the first chosen opening did not fail",
            timeout: 10
        )
        XCTAssertEqual(harness.fallback.startCount, 0, "the first chosen opening started a take")
        XCTAssertEqual(harness.fallback.installCount, 1)
        XCTAssertTrue(failures.isEmpty, "the failed chosen opening failed the take: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)

        clock.advance(1.0)
        hardware.setDefaultDevice(2)
        hardware.trigger(.defaultInputDevice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.fallback.hasTap },
            "the default change did not try the failed chosen input again",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()
        await moveToChosen(harness, hardware: hardware)
        await assertEventually(
            { changed.get == "airpods" },
            "the take did not move after the chosen input became the default again",
            timeout: 10
        )
        XCTAssertTrue(failures.isEmpty, "the take failed after the default change: \(failures)")
        stopAndFinish(on: "airpods", harness, hardware: hardware)
    }

    func testAirPodsTakenAwayAfterTheMoveSwitchBackAndReturnToTheTake() async throws {
        let clock = ManualClock()
        let (hardware, harness) = airPodsHarness(.explicit, clock: clock)
        harness.warm()
        let changed = StringBox()
        var changes: [String?] = []
        var failures: [String] = []
        harness.recorder.onDeviceChange = {
            changes.append($0)
            changed.set($0)
        }
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await chosenDidOpen(harness, timeout: 10)
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ changed.get == "airpods" }, "the take did not move", timeout: 10)
        harness.fallback.feed(tone(frequency: 660, frames: 4_800, amplitude: 0.2))
        await assertEventually(
            { harness.recorder.sampleCount > 12_821 },
            "no audio arrived on the chosen input after the move",
            timeout: 10
        )

        loseAirPods(hardware, harness)
        await assertEventually(
            { changed.get == "builtin-mic" },
            "the take did not switch back after AirPods were taken away",
            timeout: 10
        )
        XCTAssertTrue(failures.isEmpty, "taking AirPods away failed the take: \(failures)")

        hardware.updateDevice(2) { $0.alive = true }
        harness.fallback.setNoInput(false)
        hardware.trigger(.deviceList)
        await assertEventually(
            { harness.fallback.startCount == 2 && harness.fallback.hasTap },
            "AirPods were not opened again when they came back",
            timeout: 10
        )
        await moveToChosen(harness, hardware: hardware)
        await assertEventually(
            { changes.count == 3 && changes.last == "airpods" },
            "the take did not return to AirPods after they came back",
            timeout: 10
        )
        XCTAssertTrue(failures.isEmpty, "the returning AirPods failed the take: \(failures)")
        stopAndFinish(on: "airpods", harness, hardware: hardware)
    }

    func testAPermanentlyFailingChosenInputRetriesOnlyAfterARealChange() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let clock = ManualClock()
        let factory = FailingEngineFactory()
        let harness = DirectCaptureHarness(
            hardware: hardware,
            now: clock.now,
            makeEngine: { factory.next() }
        )
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await assertEventually(
            { factory.count == 1 },
            "the chosen input was not attempted once",
            timeout: 10
        )
        await assertEventually(
            { ((try? self.handoverLines(at: url))?.count ?? 0) >= 1 },
            "the failed chosen opening wrote no handover line",
            timeout: 10
        )
        await flushMainQueue()
        XCTAssertEqual(factory.count, 1, "the failed chosen opening retried by itself")

        for _ in 0..<50 { hardware.trigger(.deviceList) }
        harness.standby.flush()
        await flushMainQueue()
        XCTAssertEqual(factory.count, 1, "50 device list events opened the failed input again")

        hardware.setDefaultDevice(2)
        hardware.trigger(.defaultInputDevice)
        await assertEventually(
            { factory.count == 2 },
            "the default change did not try the chosen input once",
            timeout: 10
        )
        await assertEventually(
            { ((try? self.handoverLines(at: url))?.count ?? 0) >= 2 },
            "the retried opening did not fail",
            timeout: 10
        )
        for _ in 0..<50 { hardware.trigger(.deviceList) }
        harness.standby.flush()
        await flushMainQueue()
        XCTAssertEqual(factory.count, 2, "device list events opened the failed input again")

        hardware.updateDevice(2) { $0.alive = false }
        hardware.trigger(.deviceList)
        harness.standby.flush()
        await flushMainQueue()
        hardware.trigger(.deviceList)
        harness.standby.flush()
        await flushMainQueue()
        XCTAssertEqual(factory.count, 2, "the chosen input was tried while its device was not alive")

        hardware.updateDevice(2) { $0.alive = true }
        hardware.trigger(.deviceList)
        await assertEventually(
            { factory.count == 3 },
            "the chosen input was not tried once after its device came back",
            timeout: 10
        )
        for _ in 0..<20 { hardware.trigger(.deviceList) }
        harness.standby.flush()
        await flushMainQueue()
        XCTAssertEqual(factory.count, 3, "the returning device opened the input more than once")

        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: nil
        )
        harness.standby.flush()
        await flushMainQueue()
        XCTAssertEqual(factory.count, 3, "a configuration change without a real change opened the input")
        XCTAssertTrue(failures.isEmpty, "the failing chosen input failed the take: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    func testADefaultChangeWhileTheRetryIsOpeningMakesExactlyOneMoreOpening() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        hardware.setDevice(FakeAudioDevice(
            id: 3,
            uid: "usb-mic",
            alive: true,
            transport: kAudioDeviceTransportTypeUSB,
            streams: [303],
            formats: [303: FakeAudioHardware.floatFormat()]
        ))
        let clock = ManualClock()
        let gate = DispatchSemaphore(value: 0)
        let first = SimpleCaptureEngine()
        first.failNextStart()
        let second = SimpleCaptureEngine()
        second.failNextStart()
        second.holdNextStart(on: gate)
        let third = SimpleCaptureEngine()
        third.failNextStart()
        let engines = EngineSequence([first, second, third])
        let harness = DirectCaptureHarness(
            hardware: hardware,
            now: clock.now,
            makeEngine: { engines.next() }
        )
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await assertEventually(
            { engines.count == 1 },
            "the first chosen attempt was not made",
            timeout: 10
        )
        await assertEventually(
            { ((try? self.handoverLines(at: url))?.count ?? 0) >= 1 },
            "the first chosen attempt did not fail",
            timeout: 10
        )
        hardware.setDefaultDevice(2)
        hardware.trigger(.defaultInputDevice)
        await assertEventually(
            { engines.count == 2 && second.hasTap },
            "the default change did not start the retry",
            timeout: 10
        )
        hardware.setDefaultDevice(3)
        hardware.trigger(.defaultInputDevice)
        harness.standby.flush()
        gate.signal()
        hardware.clearStartHold()
        await assertEventually(
            { engines.count == 3 },
            "the retry that failed after the default changed was not opened once more",
            timeout: 10
        )
        await assertEventually(
            { ((try? self.handoverLines(at: url))?.count ?? 0) >= 3 },
            "the later openings did not fail",
            timeout: 10
        )
        await flushMainQueue()
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(engines.count, 3, "the failed retries looped")
        XCTAssertTrue(failures.isEmpty, "the failing chosen attempts failed the take: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    func testAirPodsGoneAndBackBeforeTheSwitchBackCompletesMoveTheTakeToThemAgain() async throws {
        let clock = ManualClock()
        let (hardware, harness) = airPodsHarness(.explicit, clock: clock)
        harness.warm()
        var changes: [String?] = []
        var failures: [String] = []
        harness.recorder.onDeviceChange = { changes.append($0) }
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await chosenDidOpen(harness, timeout: 10)
        await moveToChosen(harness, hardware: hardware)
        await assertEventually({ changes.last == .some("airpods") }, "the take did not move", timeout: 10)
        harness.fallback.feed(tone(frequency: 660, frames: 4_800, amplitude: 0.2))
        await assertEventually({ harness.recorder.sampleCount > 12_821 }, "no audio arrived on the chosen input after the move", timeout: 10)

        let gate = DispatchSemaphore(value: 0)
        hardware.holdStart(on: gate)
        let attemptsBefore = hardware.startAttempts
        loseAirPods(hardware, harness)
        await assertEventually(
            { hardware.startAttempts > attemptsBefore },
            "the switch back did not reach the internal microphone's start",
            timeout: 10
        )
        hardware.updateDevice(2) { $0.alive = true }
        harness.fallback.setNoInput(false)
        hardware.trigger(.deviceList)
        harness.standby.flush()
        gate.signal()
        hardware.clearStartHold()
        await assertEventually(
            { changes.contains("builtin-mic") },
            "the take did not switch back to the internal microphone",
            timeout: 10
        )
        await assertEventually(
            { harness.fallback.startCount >= 2 && harness.fallback.hasTap },
            "the returning AirPods were not opened again after the switch back",
            timeout: 10
        )
        await moveToChosen(harness, hardware: hardware)
        await assertEventually(
            { changes.last == .some("airpods") },
            "the take did not move back to the returning AirPods",
            timeout: 10
        )
        XCTAssertTrue(failures.isEmpty, "the returning AirPods failed the take: \(failures)")
        stopAndFinish(on: "airpods", harness, hardware: hardware)
    }

    func testAMacWithoutABuiltInMicrophoneKeepsATakeWhoseOwnInputRecoversAfterRejection() async throws {
        let hardware = airPodsHardware(.explicit)
        hardware.removeDevice(1)
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        let harness = DirectCaptureHarness(
            hardware: hardware,
            now: clock.now,
            scheduleRecovery: { scheduler.schedule($0, $1) }
        )
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await chosenDidOpen(harness, timeout: 10)
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.holdDevice("engine-other")
        postChange(harness.fallback)
        await assertEventually(
            { scheduler.count >= 1 },
            "the rejected own input armed no deadline",
            timeout: 10
        )
        XCTAssertTrue(failures.isEmpty, "the rejected own input failed the take: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        XCTAssertEqual(scheduler.delays.first ?? 0, 2.0, accuracy: 0.001)

        harness.fallback.resumeSelection()
        postChange(harness.fallback)
        await assertEventually(
            { harness.fallback.startCount >= 2 && harness.fallback.isRunning },
            "the rejected own input did not recover",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()
        await flushMainQueue()
        scheduler.fireNext()
        XCTAssertTrue(
            failures.isEmpty,
            "the old deadline of the recovered own input ended the take: \(failures)"
        )
        XCTAssertTrue(harness.recorder.isRecording)
        stopAndFinish(on: "airpods", harness, hardware: hardware)
    }

    func testAHeadsetInTheJackChosenFromTheStartSwitchesBackToTheInternalMicrophone() async throws {
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        hardware.setDevice(FakeAudioDevice(
            id: 5,
            uid: "jack-headset",
            alive: true,
            transport: kAudioDeviceTransportTypeBuiltIn,
            streams: [505],
            formats: [505: FakeAudioHardware.floatFormat()]
        ))
        let clock = ManualClock()
        let harness = DirectCaptureHarness(hardware: hardware, now: clock.now)
        harness.warm()
        var changes: [String?] = []
        var failures: [String] = []
        harness.recorder.onDeviceChange = { changes.append($0) }
        harness.recorder.onFailure = { failures.append($0) }
        let box = ReportBox()
        harness.recorder.start(deviceUID: "jack-headset") { box.set($0) }
        await assertEventually({ box.report != nil }, "the headset start did not answer", timeout: 10)
        guard case .success? = box.report?.result else {
            harness.standby.flush()
            harness.finish()
            return XCTFail("the headset start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        hardware.emitRunning(room(4_800) + speech(4_800) + room(14_400))
        await assertEventually(
            { harness.recorder.sampleCount > 6_000 },
            "the headset prefix did not arrive",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()
        hardware.updateDevice(5) { $0.alive = false }
        hardware.trigger(.deviceAlive(5))
        await assertEventually(
            { changes.contains("builtin-mic") },
            "the take did not switch back to the internal microphone",
            timeout: 10
        )
        XCTAssertTrue(failures.isEmpty, "unplugging the headset failed the take: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        XCTAssertEqual(harness.hardware.runningProcCount, 1, "the internal microphone did not start for the switch back")
        let before = harness.recorder.sampleCount
        hardware.emitRunning(tone(frequency: 880, frames: 4_800, amplitude: 0.2))
        await assertEventually(
            { harness.recorder.sampleCount > before + 100 },
            "the internal microphone's audio did not arrive after the switch back",
            timeout: 10
        )
        stopAndFinish(on: "builtin-mic", harness, hardware: hardware)
    }

    func testAHeadsetInTheJackTakenOverByAMoveThenUnpluggedKeepsTheTakeOnTheInternalMicrophone() async throws {
        let hardware = FakeAudioHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        hardware.setDevice(FakeAudioDevice(
            id: 5,
            uid: "jack-headset",
            alive: true,
            transport: kAudioDeviceTransportTypeBuiltIn,
            streams: [505],
            formats: [505: FakeAudioHardware.floatFormat()]
        ))
        let clock = ManualClock()
        let harness = DirectCaptureHarness(hardware: hardware, now: clock.now)
        harness.warm()
        var changes: [String?] = []
        var failures: [String] = []
        harness.recorder.onDeviceChange = { changes.append($0) }
        harness.recorder.onFailure = { failures.append($0) }
        guard await startDefaultTake(harness) else { return }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        hardware.emitRunning(room(4_800) + speech(14_400) + room(14_400))
        await assertEventually(
            { harness.recorder.sampleCount > 10_000 },
            "the internal microphone's prefix did not arrive",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()
        hardware.setDefaultDevice(5)
        hardware.trigger(.defaultInputDevice)
        await assertEventually(
            { harness.fallback.installCount == 1 && harness.fallback.isRunning && harness.fallback.hasTap },
            "the jack headset did not open as the chosen input",
            timeout: 10
        )
        harness.fallback.feed(room(4_800) + speech(14_400) + room(14_400))
        hardware.emitRunning(room(4_800))
        await assertEventually(
            { changes.last == .some("jack-headset") },
            "the take did not move to the jack headset",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertTrue(failures.isEmpty, "moving to the jack headset failed the take: \(failures)")
        let before = harness.recorder.sampleCount
        harness.fallback.setNoInput(true)
        hardware.removeDevice(5)
        hardware.trigger(.defaultInputDevice)
        hardware.trigger(.deviceList)
        postChange(harness.fallback)
        await assertEventually(
            { changes.contains("builtin-mic") },
            "the take did not switch back to the internal microphone",
            timeout: 10
        )
        XCTAssertTrue(failures.isEmpty, "unplugging the jack headset failed the take: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)
        XCTAssertEqual(
            harness.hardware.runningProcCount, 1,
            "the internal microphone did not start for the switch back"
        )
        hardware.emitRunning(tone(frequency: 880, frames: 4_800, amplitude: 0.2))
        await assertEventually(
            { harness.recorder.sampleCount > before + 100 },
            "the internal microphone's audio did not arrive after the switch back",
            timeout: 10
        )
        stopAndFinish(on: "builtin-mic", harness, hardware: hardware)
    }

    func testAStopDoesNotWaitForABlockingRunningCheckWhenNoRebuildRuns() async throws {
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(hardware: hardware)
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await chosenDidOpen(harness, timeout: 10)
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(4_800) + room(14_400))
        await assertEventually({ harness.recorder.sampleCount > 6_000 }, "the built-in prefix did not arrive", timeout: 10)
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.feed(room(4_800) + speech(4_800) + room(14_400))
        harness.recorder.drainForDirectCaptureTests()
        let callsBefore = harness.fallback.isRunningCallCount
        harness.fallback.setIsRunningDelay(3.0)
        hardware.emitRunning(room(4_800))
        await assertEventually(
            { harness.fallback.isRunningCallCount > callsBefore },
            "the move did not reach the chosen input's running check",
            timeout: 10
        )
        let stopStart = CACurrentMediaTime()
        let claim = harness.recorder.claimStop()
        let stopMilliseconds = (CACurrentMediaTime() - stopStart) * 1000
        XCTAssertLessThan(stopMilliseconds, 1000, "the stop waited for the chosen input's running check")
        let outcome = await claim?.result
        harness.fallback.setIsRunningDelay(0)
        guard case .drained(let recording)? = outcome else {
            return XCTFail("the stopped take did not drain")
        }
        XCTAssertFalse(recording.samples.isEmpty, "the stopped take lost its samples")
        XCTAssertTrue(failures.isEmpty, "the stopped move failed the take: \(failures)")
        await assertEventually(
            { harness.fallback.stopCount >= 1 && !harness.fallback.isRunning },
            "the chosen input was left running after the stopped move",
            timeout: 5
        )
        XCTAssertEqual(harness.hardware.runningProcCount, 0)
        finishTake(harness, hardware: hardware)
    }

    func testAClaimedMoveStoppedBeforeTheCheckDrainsBothQueuesAndClosesBothEngines() async throws {
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let gate = AdmissionGate()
        let harness = DirectCaptureHarness(hardware: hardware, beforeMove: gate.hook)
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await chosenDidOpen(harness, timeout: 10)
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(4_800) + room(14_400))
        await assertEventually(
            { harness.recorder.sampleCount > 6_000 },
            "the built-in prefix did not arrive",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.feed(room(4_800) + speech(4_800) + room(14_400))
        harness.recorder.drainForDirectCaptureTests()
        gate.arm()
        hardware.emitRunning(room(4_800))
        await assertEventually({ gate.didEnter }, "the move was not claimed", timeout: 10)
        let stopStart = CACurrentMediaTime()
        let claim = harness.recorder.claimStop()
        let stopMilliseconds = (CACurrentMediaTime() - stopStart) * 1000
        XCTAssertLessThan(stopMilliseconds, 1000, "the stop waited for the claimed move")
        gate.allow()
        let outcome = await claim?.result
        harness.recorder.drainForDirectCaptureTests()
        guard case .drained(let recording)? = outcome else {
            return XCTFail("the stopped take did not drain")
        }
        XCTAssertFalse(recording.samples.isEmpty, "the stopped take lost its samples")
        XCTAssertTrue(failures.isEmpty, "the stopped move failed the take: \(failures)")
        await assertEventually(
            { harness.fallback.stopCount >= 1 && !harness.fallback.isRunning },
            "the chosen input was left open after the stopped move",
            timeout: 5
        )
        XCTAssertEqual(
            hardware.runningProcCount, 0,
            "the built-in IOProc was left running after the stopped move"
        )
        finishTake(harness, hardware: hardware)
    }

    func testAChosenInputChangedWithAFailedChosenInputOpensThePresentDefault() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        hardware.setDevice(FakeAudioDevice(
            id: 3,
            uid: "usb-mic",
            alive: true,
            transport: kAudioDeviceTransportTypeUSB,
            streams: [303],
            formats: [303: FakeAudioHardware.floatFormat()]
        ))
        let clock = ManualClock()
        let harness = DirectCaptureHarness(hardware: hardware, now: clock.now)
        harness.warm()
        var changes: [String?] = []
        var failures: [String] = []
        harness.recorder.onDeviceChange = { changes.append($0) }
        harness.recorder.onFailure = { failures.append($0) }
        guard await startDefaultTake(harness) else { return }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        harness.fallback.failNextStart()
        hardware.setDefaultDevice(2)
        hardware.trigger(.defaultInputDevice)
        await assertEventually(
            { harness.fallback.installCount == 1 && harness.fallback.startCount == 0 },
            "the default change did not attempt the failing AirPods once",
            timeout: 10
        )
        await assertEventually(
            { ((try? self.handoverLines(at: url))?.count ?? 0) >= 1 },
            "the failed AirPods attempt wrote no handover line",
            timeout: 10
        )
        await flushMainQueue()
        hardware.setDefaultDevice(3)
        hardware.trigger(.defaultInputDevice)
        await assertEventually(
            { harness.fallback.installCount == 2 && harness.fallback.isRunning && harness.fallback.hasTap },
            "the default change to the USB microphone did not open it",
            timeout: 10
        )
        await moveToChosen(harness, hardware: hardware)
        await assertEventually(
            { changes.last == .some("usb-mic") },
            "the take did not move to the USB microphone",
            timeout: 10
        )
        XCTAssertTrue(failures.isEmpty, "the failed AirPods default failed the take: \(failures)")
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.deviceUID, "usb-mic")
        finishTake(harness, hardware: hardware)
    }

    func testAConfigurationChangeBetweenTheClaimAndTheMoveWaitsForANewChosenBlock() async throws {
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let clock = ManualClock()
        let gate = AdmissionGate()
        let harness = DirectCaptureHarness(
            hardware: hardware,
            now: clock.now,
            beforeMove: gate.hook
        )
        harness.warm()
        let changed = StringBox()
        var failures: [String] = []
        harness.recorder.onDeviceChange = { changed.set($0) }
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await chosenDidOpen(harness, timeout: 10)
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(4_800) + room(14_400))
        await assertEventually(
            { harness.recorder.sampleCount > 6_000 },
            "the built-in prefix did not arrive",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()
        harness.fallback.feed(room(4_800) + speech(4_800) + room(14_400))
        harness.recorder.drainForDirectCaptureTests()
        gate.arm()
        hardware.emitRunning(room(4_800))
        await assertEventually({ gate.didEnter }, "the move was not claimed", timeout: 10)

        harness.fallback.setFormat(rate: 44_100)
        postChange(harness.fallback)
        await assertEventually(
            { harness.fallback.installCount == 2 },
            "the chosen input was not rebuilt between the claim and the move",
            timeout: 10
        )
        gate.allow()
        harness.recorder.drainForDirectCaptureTests()
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(
            changed.get,
            "the take moved on the rebuilt chosen input without a new block"
        )
        XCTAssertTrue(failures.isEmpty, "the configuration change failed the take: \(failures)")
        XCTAssertTrue(harness.recorder.isRecording)

        harness.fallback.feed(room(4_800) + speech(4_800) + room(14_400))
        hardware.emitRunning(room(4_800))
        await assertEventually(
            { changed.get == "airpods" },
            "the take did not move after the chosen input delivered a new block",
            timeout: 10
        )
        let beforeChosen = harness.recorder.sampleCount
        harness.fallback.feed(tone(frequency: 660, frames: 4_800, amplitude: 0.2))
        await assertEventually(
            { harness.recorder.sampleCount > beforeChosen },
            "no audio arrived on the chosen input after the move",
            timeout: 10
        )
        XCTAssertTrue(failures.isEmpty, "the take failed after the move: \(failures)")
        stopAndFinish(on: "airpods", harness, hardware: hardware)
    }

    func testAHealthyAnswerWhileTheMoveFencesTheOwnInputStillMovesAndDelivers() async throws {
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        let delivery = HandoverDeliveryGate()
        let fence = AdmissionGate()
        let harness = DirectCaptureHarness(
            hardware: hardware,
            deliver: { delivery.deliver($0) },
            now: clock.now,
            scheduleRecovery: { scheduler.schedule($0, $1) },
            afterHandle: fence.hook
        )
        harness.warm()
        let changed = StringBox()
        var failures: [String] = []
        harness.recorder.onDeviceChange = { changed.set($0) }
        harness.recorder.onFailure = { failures.append($0) }
        let box = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { box.set($0) }
        await delivery.waitForHeld(1)
        delivery.releaseHeld(at: 0)
        await assertEventually({ box.report != nil }, "the start did not answer", timeout: 10)
        guard case .success? = box.report?.result else {
            finishTake(harness, hardware: hardware)
            return XCTFail("the start failed: \(String(describing: box.report))")
        }
        delivery.setHolding(false)
        await chosenDidOpen(harness, timeout: 10)
        harness.recorder.drainForDirectCaptureTests()
        hardware.emitRunning(room(4_800) + speech(14_400) + speech(14_400))
        await assertEventually(
            { harness.recorder.sampleCount > 10_000 },
            "the built-in prefix did not arrive",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()
        hardware.updateDevice(1) { $0.alive = false }
        hardware.trigger(.deviceAlive(1))
        await assertEventually(
            { scheduler.count >= 1 },
            "losing the built-in microphone armed no deadline",
            timeout: 10
        )
        harness.recorder.drainForDirectCaptureTests()

        delivery.setHolding(true)
        hardware.updateDevice(1) { $0.alive = true }
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: nil
        )
        await assertEventually(
            { delivery.heldCount >= 1 },
            "the healthy answer of the built-in microphone did not arrive",
            timeout: 10
        )
        let beforeFence = hardware.stopAttempts
        fence.arm()
        hardware.emitRunning(speech(4_800))
        await assertEventually(
            { fence.didEnter },
            "the built-in microphone's consumer did not reach the fence",
            timeout: 10
        )
        harness.fallback.feed(speech(14_400))
        await assertEventually(
            { hardware.stopAttempts > beforeFence },
            "the move did not reach the fence of the built-in microphone",
            timeout: 10
        )
        delivery.releaseHeld(at: 0)
        delivery.setHolding(false)
        fence.allow()
        await assertEventually(
            { changed.get == "airpods" },
            "the move did not finish after the healthy answer during its fence",
            timeout: 10
        )
        XCTAssertTrue(failures.isEmpty, "the take failed during the move: \(failures)")
        let beforeChosen = harness.recorder.sampleCount
        harness.fallback.feed(tone(frequency: 660, frames: 4_800, amplitude: 0.2))
        await assertEventually(
            { harness.recorder.sampleCount > beforeChosen },
            "no audio arrived after the move that a healthy answer crossed",
            timeout: 10
        )
        stopAndFinish(on: "airpods", harness, hardware: hardware)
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

    private enum PlanInput: String {
        case builtIn = "built-in"
        case chosen = "chosen"

        var deviceUID: String? {
            self == .builtIn ? "builtin-mic" : "airpods"
        }
    }

    private static func planScenario(_ index: Int, _ random: inout SeededRandom) -> PlanScenario {
        if index % 5 == 4 { return .noBuiltIn }
        switch random.int(3) {
        case 0: return .standard
        case 1: return .secondBuiltIn
        default: return .thirdMic
        }
    }

    private enum PlanScenario: String {
        case standard
        case secondBuiltIn
        case thirdMic
        case noBuiltIn
    }

    private enum PlanAudioKind: String {
        case speech
        case pause
        case zeros

        var frames: Int {
            switch self {
            case .speech: return 14_400
            case .pause: return 21_600
            case .zeros: return 26_400
            }
        }
    }

    private enum PlanStep: CustomStringConvertible {
        case speech(PlanInput)
        case pause(PlanInput)
        case zeros(PlanInput)
        case notify(PlanInput, Int)
        case remove(PlanInput)
        case bringBack(PlanInput)
        case rejected(PlanInput)
        case rejectedOnce(PlanInput)
        case healthy(PlanInput)
        case defaultChange
        case healthyDuringFence
        case stop
        case cancel
        case quit

        var description: String {
            switch self {
            case .speech(let input): return "speech(\(input.rawValue))"
            case .pause(let input): return "pause(\(input.rawValue))"
            case .zeros(let input): return "zeros(\(input.rawValue))"
            case .notify(let input, let count): return "notify(\(input.rawValue), \(count))"
            case .remove(let input): return "remove(\(input.rawValue))"
            case .bringBack(let input): return "bringBack(\(input.rawValue))"
            case .rejected(let input): return "rejected(\(input.rawValue))"
            case .rejectedOnce(let input): return "rejectedOnce(\(input.rawValue))"
            case .healthy(let input): return "healthy(\(input.rawValue))"
            case .defaultChange: return "defaultChange"
            case .healthyDuringFence: return "healthyDuringFence"
            case .stop: return "stop"
            case .cancel: return "cancel"
            case .quit: return "quit"
            }
        }

        var createsOwnReplacement: Bool {
            switch self {
            case .rejected(.builtIn), .rejectedOnce(.builtIn): return true
            default: return false
            }
        }
    }

    private struct PlanOutcome {
        var moved = false
        var switchedBack = false
        var stopDuringMove = false
        var lostOwn = 0
        var retries = 0
        var fenceOrders = 0
        var refusals = 0
        var oneShotRefusals = 0
        var issues: [String] = []
        var trace: [String] = []
    }

    private final class PlanDelivery: @unchecked Sendable {
        private let lock = NSLock()
        private var pendingCount = 0
        private var deliveredTotal = 0
        private var holding = false
        private var held: [@MainActor @Sendable () -> Void] = []

        private func finishOne() {
            lock.lock()
            pendingCount -= 1
            deliveredTotal += 1
            lock.unlock()
        }

        func deliver(_ work: @escaping @MainActor @Sendable () -> Void) {
            lock.lock()
            pendingCount += 1
            if holding {
                held.append(work)
                lock.unlock()
                return
            }
            lock.unlock()
            MainThreadTick.run {
                work()
                self.finishOne()
            }
        }

        var pending: Int {
            lock.lock()
            defer { lock.unlock() }
            return pendingCount
        }

        var total: Int {
            lock.lock()
            defer { lock.unlock() }
            return deliveredTotal
        }

        var heldCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return held.count
        }

        func setHolding(_ value: Bool) {
            lock.lock()
            holding = value
            let works = value ? [] : held
            if !value { held.removeAll() }
            lock.unlock()
            for work in works {
                MainThreadTick.run {
                    work()
                    self.finishOne()
                }
            }
        }

        @MainActor
        func releaseHeld() {
            while true {
                lock.lock()
                guard !held.isEmpty else {
                    lock.unlock()
                    break
                }
                let work = held.removeFirst()
                lock.unlock()
                work()
                finishOne()
            }
        }
    }

    private final class PlanScheduler: @unchecked Sendable {
        private let clock: ManualClock
        private let lock = NSLock()
        private var items: [(due: TimeInterval, work: @Sendable () -> Void)] = []

        init(clock: ManualClock) {
            self.clock = clock
        }

        func schedule(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
            let due = clock.now() + delay
            lock.lock()
            items.append((due, work))
            lock.unlock()
        }

        @discardableResult
        func fireDue() -> Bool {
            var fired = 0
            while fired < 32 {
                let now = clock.now()
                lock.lock()
                let dueIndex = items.indices
                    .filter { items[$0].due <= now }
                    .min { items[$0].due < items[$1].due }
                guard let dueIndex else {
                    lock.unlock()
                    break
                }
                let work = items.remove(at: dueIndex).work
                lock.unlock()
                work()
                fired += 1
            }
            return fired > 0
        }
    }

    private final class PlanFactory: @unchecked Sendable {
        private let lock = NSLock()
        private var engines: [SimpleCaptureEngine] = []
        private var failNextCreation = false
        var onStart: (@Sendable () -> Void)?
        var onClose: (@Sendable () -> Void)?
        var refusesStart: (@Sendable (String?) -> Bool)?
        /// The default input and the presence of the AirPods, which a chosen
        /// attempt sees when it starts.
        var environment: (@Sendable () -> String)?
        private var seen: [ObjectIdentifier: String] = [:]

        func environmentSeen(by engine: SimpleCaptureEngine) -> String? {
            lock.lock()
            defer { lock.unlock() }
            return seen[ObjectIdentifier(engine)]
        }

        func make() -> CaptureEngine {
            lock.lock()
            let fail = failNextCreation
            failNextCreation = false
            lock.unlock()
            let engine = SimpleCaptureEngine()
            engine.onStart = onStart
            engine.onClose = onClose
            engine.refusesStart = refusesStart
            if fail { engine.failNextStart() }
            let found = environment?()
            lock.lock()
            seen[ObjectIdentifier(engine)] = found
            engines.append(engine)
            lock.unlock()
            return engine
        }

        func requestFailNext() {
            lock.lock()
            failNextCreation = true
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return engines.count
        }

        var latest: SimpleCaptureEngine? {
            lock.lock()
            defer { lock.unlock() }
            return engines.last
        }

        var all: [SimpleCaptureEngine] {
            lock.lock()
            defer { lock.unlock() }
            return engines
        }

        func engine(at index: Int) -> SimpleCaptureEngine? {
            lock.lock()
            defer { lock.unlock() }
            guard engines.indices.contains(index) else { return nil }
            return engines[index]
        }
    }

    /// The device UIDs that refuse every start, each with the role that was
    /// rejected, so that `healthy` lifts what `rejected` set.
    private final class PlanRefusals: @unchecked Sendable {
        private let lock = NSLock()
        private var roles: [String: PlanInput] = [:]

        func insert(_ uid: String, role: PlanInput) {
            lock.lock()
            roles[uid] = role
            lock.unlock()
        }

        func contains(_ uid: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return roles[uid] != nil
        }

        func remove(_ uid: String) {
            lock.lock()
            roles[uid] = nil
            lock.unlock()
        }

        func removeAll(role: PlanInput) {
            lock.lock()
            roles = roles.filter { $0.value != role }
            lock.unlock()
        }
    }

    private static func planPauseValues() -> [Int16] {
        let positive = (33...60).map { Int16($0) }
        let negative = (33...60).map { Int16(-$0) }
        return positive + negative
    }

    private static func planSpeechValues() -> [Int16] {
        let positive = (0..<40).map { Int16(1_200 + $0 * 100) }
        let negative = (0..<40).map { Int16(-(1_200 + $0 * 100)) }
        return positive + negative
    }

    private static func planAllCodeValues() -> Set<Int16> {
        Set(planPauseValues() + planSpeechValues())
    }

    private static func planShuffle<T>(_ values: [T], _ random: inout SeededRandom) -> [T] {
        var result = values
        for index in stride(from: result.count - 1, through: 1, by: -1) {
            let other = random.int(index + 1)
            if index != other { result.swapAt(index, other) }
        }
        return result
    }

    private func planRandomStep(_ random: inout SeededRandom) -> PlanStep {
        func input() -> PlanInput { random.chance(1, of: 2) ? .builtIn : .chosen }
        switch random.int(100) {
        case 0..<18:
            switch random.int(10) {
            case 0..<4: return .speech(input())
            case 4..<8: return .pause(input())
            default: return .zeros(input())
            }
        case 18..<36:
            switch random.int(10) {
            case 0..<4: return .speech(input())
            case 4..<8: return .pause(input())
            default: return .zeros(input())
            }
        case 36..<45:
            return .notify(input(), random.chance(1, of: 2) ? 1 : 2)
        case 45..<55:
            return .remove(input())
        case 55..<63:
            return .bringBack(input())
        case 63..<72:
            return .rejected(input())
        case 72..<77:
            return .healthy(input())
        case 77..<80:
            return .healthyDuringFence
        case 80..<88:
            return .defaultChange
        default:
            switch random.int(3) {
            case 0: return .speech(input())
            case 1: return .pause(input())
            default: return .zeros(input())
            }
        }
    }

    private struct InterleavingPlan {
        var steps: [PlanStep]
        var end: PlanStep
        var holdStop: Bool
    }

    private func makeInterleavingPlan(_ random: inout SeededRandom) -> InterleavingPlan {
        let count = 10 + random.int(7)
        var steps: [PlanStep] = []
        for _ in 0..<count {
            steps.append(planRandomStep(&random))
        }
        let endIndex = count - 1 - random.int(2)
        let ends: [PlanStep] = [.stop, .cancel, .quit]
        let end = ends[random.int(ends.count)]
        steps = Array(steps.prefix(endIndex))
        let holdStop = random.chance(3, of: 4)
        return InterleavingPlan(steps: steps, end: end, holdStop: holdStop)
    }

    private static func planBuiltInDevice(
        id: AudioDeviceID = 1,
        uid: String = "builtin-mic",
        stream: AudioStreamID = 101
    ) -> FakeAudioDevice {
        FakeAudioDevice(
            id: id,
            uid: uid,
            alive: true,
            transport: kAudioDeviceTransportTypeBuiltIn,
            streams: [stream],
            formats: [stream: FakeAudioHardware.floatFormat()]
        )
    }

    private static func planAirPodsDevice() -> FakeAudioDevice {
        FakeAudioDevice(
            id: 2,
            uid: "airpods",
            alive: true,
            transport: kAudioDeviceTransportTypeBluetooth,
            streams: [202],
            formats: [202: FakeAudioHardware.floatFormat()]
        )
    }

    private static func planUSBMicDevice() -> FakeAudioDevice {
        FakeAudioDevice(
            id: 4,
            uid: "usb-mic",
            alive: true,
            transport: kAudioDeviceTransportTypeUSB,
            streams: [404],
            formats: [404: FakeAudioHardware.floatFormat()]
        )
    }

    @MainActor
    private final class InterleavingRun {
        let choice: InputChoice
        let scenario: PlanScenario
        let hasBuiltIn: Bool
        let defaultCycleIDs: [AudioDeviceID]
        let hardware: FakeAudioHardware
        let clock: ManualClock
        let scheduler: PlanScheduler
        let delivery: PlanDelivery
        let factory: PlanFactory
        let fence: AdmissionGate
        let harness: DirectCaptureHarness
        let codeSet: Set<Int16>
        var random: SeededRandom
        var pauseCodes: [Int16]
        var speechCodes: [Int16]
        var pauseCursor = 0
        var speechCursor = 0
        var carrier = "builtin-mic"
        var carrierRaw = "builtin-mic"
        var changes: [String?] = []
        var failures: [String] = []
        var issues: [String] = []
        var trace: [String] = []
        var builtInAlive = true
        var chosenAlive = true
        var defaultDeviceID: AudioDeviceID
        var chosenEngine: SimpleCaptureEngine?
        var ownSimpleEngine: SimpleCaptureEngine?
        var ownKnownLive = true
        var expected: [(value: Int16, frames: Int)] = []
        var lastAudioAt: TimeInterval
        var lostOwn = 0
        var retries = 0
        var fenceOrders = 0
        var stopDuringMove = false
        var refusals = 0
        var oneShotRefusals = 0
        let refused = PlanRefusals()
        /// The carrier that refused once and has had nothing worse since.
        var refusedOnceCarrier: String?
        var realChanges = 0
        var overlapPending = false
        var pendingEvents = 0
        var pendingOwnReplacement = false
        var lastAccountedFactoryCount = 0
        var pendingCandidateFeeds: [(code: Int16, frames: Int, before: Int)] = []
        var removedDevices: [AudioDeviceID: FakeAudioDevice] = [:]

        init(
            choice: InputChoice,
            scenario: PlanScenario,
            hardware: FakeAudioHardware,
            random: inout SeededRandom
        ) {
            self.choice = choice
            self.scenario = scenario
            self.hasBuiltIn = scenario != .noBuiltIn
            self.random = random
            self.hardware = hardware
            self.hardware.autoEmitFrames = 64
            self.hardware.autoEmitValue = 0
            if scenario == .secondBuiltIn {
                hardware.setDevice(MicrophoneHandoverTests.planBuiltInDevice(
                    id: 3, uid: "builtin-mic-2", stream: 303
                ))
            }
            if scenario == .thirdMic || scenario == .noBuiltIn {
                hardware.setDevice(MicrophoneHandoverTests.planUSBMicDevice())
            }
            if scenario == .noBuiltIn {
                hardware.removeDevice(1)
                hardware.setDefaultDevice(2)
            }
            var cycle: [AudioDeviceID] = []
            if self.hasBuiltIn { cycle.append(1) }
            cycle.append(2)
            if scenario == .secondBuiltIn { cycle.append(3) }
            if scenario == .thirdMic || scenario == .noBuiltIn { cycle.append(4) }
            self.defaultCycleIDs = cycle
            let clock = ManualClock()
            self.clock = clock
            let scheduler = PlanScheduler(clock: clock)
            self.scheduler = scheduler
            let delivery = PlanDelivery()
            self.delivery = delivery
            let factory = PlanFactory()
            factory.onStart = { hardware.trigger(.deviceList) }
            factory.onClose = { hardware.trigger(.deviceList) }
            let refused = self.refused
            // An engine that selected nothing runs on the default device.
            factory.refusesStart = { uid in
                let physical = uid == "engine-device"
                    ? hardware.defaultDeviceIDForTesting
                        .flatMap { hardware.deviceForTesting($0)?.uid }
                    : uid
                return physical.map(refused.contains) ?? false
            }
            factory.environment = {
                let uid = hardware.defaultDeviceIDForTesting
                    .flatMap { hardware.deviceForTesting($0)?.uid }
                return "\(uid ?? "-") \(hardware.deviceForTesting(2)?.alive == true)"
            }
            self.factory = factory
            let fence = AdmissionGate()
            self.fence = fence
            let harness = DirectCaptureHarness(
                hardware: hardware,
                deliver: { delivery.deliver($0) },
                now: clock.now,
                scheduleRecovery: { scheduler.schedule($0, $1) },
                afterHandle: fence.hook,
                makeEngine: { factory.make() }
            )
            self.harness = harness
            self.lastAudioAt = clock.now()
            self.defaultDeviceID = choice == .systemDefault ? 2 : (self.hasBuiltIn ? 1 : 2)
            self.builtInAlive = self.hasBuiltIn
            self.carrier = self.hasBuiltIn ? "builtin-mic" : "airpods"
            self.carrierRaw = self.carrier
            self.codeSet = MicrophoneHandoverTests.planAllCodeValues()
            self.pauseCodes = MicrophoneHandoverTests.planPauseValues()
            self.speechCodes = MicrophoneHandoverTests.planSpeechValues()
            harness.recorder.onDeviceChange = { [weak self] uid in
                guard let self else { return }
                guard let uid else {
                    self.changes.append(nil)
                    return
                }
                let canonical = uid.hasPrefix("builtin-mic") ? "builtin-mic" : "airpods"
                self.changes.append(canonical)
                self.carrier = canonical
                self.carrierRaw = uid
                self.ownSimpleEngine = nil
                self.ownKnownLive = true
                self.refusedOnceCarrier = nil
            }
            harness.recorder.onFailure = { [weak self] message in
                self?.failures.append(message)
            }
            self.pauseCodes = MicrophoneHandoverTests.planShuffle(self.pauseCodes, &self.random)
            self.speechCodes = MicrophoneHandoverTests.planShuffle(self.speechCodes, &self.random)
        }

        func issue(_ message: String) {
            issues.append(message)
        }

        func isBuiltInCarrier(_ uid: String) -> Bool {
            uid.hasPrefix("builtin-mic")
        }

        var carrierInput: PlanInput {
            isBuiltInCarrier(carrier) ? .builtIn : .chosen
        }

        func carrierMatches(_ input: PlanInput) -> Bool {
            input == .builtIn ? isBuiltInCarrier(carrier) : !isBuiltInCarrier(carrier)
        }

        /// Whether audio fed to this role can reach the take now. A lost own
        /// input or a device that is gone has no carrier to feed.
        func carrierAvailable(_ input: PlanInput) -> Bool {
            if input == .builtIn {
                guard hasBuiltIn, builtInAlive, ownKnownLive else { return false }
                if let simple = ownSimpleEngine { return simple.isRunning && simple.hasTap }
                return hardware.runningProcCount > 0
            }
            guard chosenAlive, ownKnownLive else { return false }
            if let engine = chosenEngine, engine.isRunning, engine.hasTap { return true }
            if !isBuiltInCarrier(carrier), let simple = ownSimpleEngine,
               simple.isRunning, simple.hasTap { return true }
            return false
        }

        func chosenCapable() -> Bool {
            if let chosen = chosenEngine, chosen.isRunning, chosen.hasTap { return true }
            if !isBuiltInCarrier(carrier), let simple = ownSimpleEngine,
               simple.isRunning, simple.hasTap { return true }
            return false
        }

        func chosenNotificationIdentity() -> AnyObject? {
            if let chosen = chosenEngine { return chosen.configurationIdentity }
            if !isBuiltInCarrier(carrier) { return ownSimpleEngine?.configurationIdentity }
            return nil
        }

        func nextCode(_ kind: PlanAudioKind) -> Int16 {
            switch kind {
            case .pause:
                let value = pauseCodes[pauseCursor % pauseCodes.count]
                pauseCursor += 1
                return value
            case .speech:
                let value = speechCodes[speechCursor % speechCodes.count]
                speechCursor += 1
                return value
            case .zeros:
                return 0
            }
        }

        func flushMainQueue() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        func waitFor(_ predicate: @escaping @MainActor () -> Bool, timeout: TimeInterval = 10) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            var spins = 0
            while Date() < deadline {
                // What was observed counts: a delivery that lands just after
                // does not turn a wait that succeeded into a failed one.
                if predicate() { return true }
                spins += 1
                if spins % 16 == 0 {
                    await flushMainQueue()
                } else {
                    await Task.yield()
                }
            }
            return predicate()
        }

        func flushStandby() async {
            let standby = harness.standby
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    standby.flush()
                    continuation.resume()
                }
            }
        }

        func settle() async {
            var last: (total: Int, changes: Int, samples: Int, opened: Int)?
            for round in 0..<10 {
                harness.recorder.drainForDirectCaptureTests()
                await flushStandby()
                await flushMainQueue()
                if !(await waitFor({ self.delivery.pending == 0 }, timeout: 10)) {
                    issue("the main actor deliveries did not settle")
                    break
                }
                harness.recorder.drainForDirectCaptureTests()
                await flushStandby()
                await flushMainQueue()
                let now = (
                    total: delivery.total,
                    changes: changes.count,
                    samples: harness.recorder.sampleCount,
                    opened: factory.count
                )
                if round >= 2, let last, last == now,
                   delivery.pending == 0, harness.recorder.state != .starting { break }
                last = now
            }
            if harness.recorder.hasUnarmedLossForTesting {
                issue("a lost input has no deadline")
            }
        }

        func openSetup() async -> Bool {
            harness.warm()
            let box = ReportBox()
            harness.recorder.start(deviceUID: choice.deviceUID) { box.set($0) }
            await settle()
            guard await waitFor({ box.report != nil }, timeout: 10) else {
                issue("the start did not answer")
                return false
            }
            guard case .success? = box.report?.result else {
                issue("the start failed: \(String(describing: box.report))")
                return false
            }
            let expectedBackend: CaptureBackend = hasBuiltIn ? .direct : .engine
            if harness.recorder.lastStartTiming?.backend != expectedBackend {
                issue("the start did not take the \(expectedBackend.rawValue) path")
            }
            guard await waitFor({
                self.factory.count == 1
                    && self.factory.latest?.isRunning == true
                    && self.factory.latest?.hasTap == true
            }, timeout: 10) else {
                issue("the first input did not open")
                return false
            }
            await settle()
            if hasBuiltIn {
                chosenEngine = factory.latest
            } else {
                chosenEngine = nil
                ownSimpleEngine = factory.latest
                ownKnownLive = true
            }
            trace.append("start(\(choice.rawValue))")
            trace.append(hasBuiltIn ? "pause(built-in)" : "pause(chosen)")
            let before = harness.recorder.sampleCount
            let warmupCode = nextCode(.pause)
            expected.append((warmupCode, PlanAudioKind.pause.frames))
            let warmup = [Float](
                repeating: Float(warmupCode) / 32_768.0,
                count: PlanAudioKind.pause.frames
            )
            if hasBuiltIn {
                hardware.emitRunning(warmup)
            } else if let simple = ownSimpleEngine, simple.isRunning, simple.hasTap {
                simple.feed(warmup)
            }
            let delivered = await waitForPlateau(
                code: warmupCode, frames: PlanAudioKind.pause.frames, before: before
            )
            if !delivered {
                issue("the first pause did not arrive (before \(before), now \(harness.recorder.sampleCount), startCount \(hardware.startCount), running \(hardware.runningProcCount), state \(harness.recorder.state))")
                return false
            }
            lastAudioAt = clock.now()
            await settle()
            if hasBuiltIn {
                chosenEngine?.feed([Float](repeating: Float(Int16(30)) / 32_768.0, count: 21_600))
                await settle()
            }
            lastAccountedFactoryCount = factory.count
            return true
        }

        /// The shortest run of one value that counts as a spoken block.
        static let plateauSamples = 2_000

        func requiredSamples(for frames: Int) -> Int {
            max(100, (frames / 4_800) * 1_600 - 1_200)
        }

        func liveSamples(contain code: Int16, run: Int, from start: Int) -> Bool {
            let count = harness.recorder.sampleCount
            guard count > start else { return false }
            let samples = harness.recorder.samples(in: start..<count)
            var length = 0
            for sample in samples {
                if sample == code {
                    length += 1
                    if length >= run { return true }
                } else {
                    length = 0
                }
            }
            return false
        }

        func waitForPlateau(code: Int16, frames: Int, before: Int) async -> Bool {
            let requiredRun = max(Self.plateauSamples, frames / 6)
            let start = max(0, before - 100)
            return await waitFor(
                {
                    self.harness.recorder.state != .recording
                        || self.liveSamples(contain: code, run: requiredRun, from: start)
                },
                timeout: 10
            )
        }

        func waitForAudioDelivery(before: Int, frames: Int, code: Int16?) async -> Bool {
            if let code {
                return await waitForPlateau(code: code, frames: frames, before: before)
            }
            let required = requiredSamples(for: frames)
            return await waitFor(
                {
                    self.harness.recorder.sampleCount >= before + required
                        || self.harness.recorder.state != .recording
                },
                timeout: 10
            )
        }

        func feedAudio(
            _ kind: PlanAudioKind,
            input: PlanInput,
            frames overrideFrames: Int? = nil,
            code overrideCode: Int16? = nil
        ) async {
            let frames = overrideFrames ?? kind.frames
            let code = kind == .zeros ? nil : (overrideCode ?? nextCode(kind))
            let samples: [Float]
            if let code {
                samples = [Float](repeating: Float(code) / 32_768.0, count: frames)
            } else {
                samples = [Float](repeating: 0, count: frames)
            }
            if input == .builtIn, !hasBuiltIn { return }
            let onCarrier = carrierMatches(input) && carrierAvailable(input)
            let before = harness.recorder.sampleCount
            var delivered = false
            if input == .builtIn {
                guard carrierMatches(.builtIn), carrierAvailable(.builtIn) else { return }
                if let simple = ownSimpleEngine {
                    simple.feed(samples)
                } else {
                    hardware.emitRunning(samples)
                }
                delivered = true
            } else if let engine = chosenEngine, engine.isRunning, engine.hasTap {
                engine.feed(samples)
                delivered = true
            } else if !isBuiltInCarrier(carrier), let simple = ownSimpleEngine,
                      simple.isRunning, simple.hasTap {
                simple.feed(samples)
                delivered = true
            }
            guard delivered else { return }
            if onCarrier {
                if let code { expected.append((code, frames)) }
                let arrived = await waitForAudioDelivery(before: before, frames: frames, code: code)
                if !arrived {
                    // A move or stop that lands while the block is being fed can
                    // drop it by the handover's own rule; only a block lost while
                    // the same input still carries the take is an issue.
                    if harness.recorder.state != .recording
                        || !carrierMatches(input)
                        || !carrierAvailable(input) {
                        if let code, expected.last?.value == code {
                            expected.removeLast()
                            // A block the move cut still counts when the take
                            // holds a plateau of it.
                            let held = liveSamples(
                                contain: code, run: Self.plateauSamples, from: max(0, before - 100)
                            )
                            if held { expected.append((code, Self.plateauSamples * 6)) }
                        }
                    } else {
                        issue("a \(kind.rawValue) block on the carrier was not delivered")
                    }
                }
                lastAudioAt = clock.now()
            } else if let code {
                // A block fed to a candidate input before the move can still
                // enter the take if the move lands while it is being fed.
                pendingCandidateFeeds.append((code: code, frames: frames, before: before))
            }
        }

        /// Records candidate blocks that actually reached the take, so a
        /// move that completes during a feed is not mistaken for extra audio.
        func absorbCandidateFeeds() {
            guard !pendingCandidateFeeds.isEmpty else { return }
            let count = harness.recorder.sampleCount
            var remaining: [(code: Int16, frames: Int, before: Int)] = []
            for item in pendingCandidateFeeds {
                if count > item.before,
                   liveSamples(contain: item.code, run: max(60, item.frames / 6), from: item.before) {
                    expected.append((item.code, item.frames))
                } else {
                    remaining.append(item)
                }
            }
            pendingCandidateFeeds = remaining
        }

        func healthyDuringFence() async {
            guard harness.recorder.state == .recording, failures.isEmpty,
                  carrierRaw == "builtin-mic", ownKnownLive, ownSimpleEngine == nil,
                  builtInAlive, chosenAlive, hardware.runningProcCount > 0,
                  let chosen = chosenEngine, chosen.isRunning, chosen.hasTap
            else { return }
            await repairStep(.healthy(.chosen))
            clock.advance(5)
            lostOwn += 1
            ownKnownLive = false
            builtInAlive = false
            hardware.updateDevice(1) { $0.alive = false }
            hardware.trigger(.deviceAlive(1))
            await settle()
            guard harness.recorder.state == .recording, failures.isEmpty else { return }
            hardware.updateDevice(1) { $0.alive = true }
            builtInAlive = true
            delivery.setHolding(true)
            NotificationCenter.default.post(
                name: .AVAudioEngineConfigurationChange, object: nil
            )
            guard await waitFor({ self.delivery.heldCount >= 1 }, timeout: 3) else {
                delivery.setHolding(false)
                await settle()
                return
            }
            let beforeFence = hardware.stopAttempts
            fence.arm()
            hardware.emitRunning([Float](repeating: 0, count: 4_800))
            guard await waitFor({ self.fence.didEnter }, timeout: 3) else {
                fence.disarm()
                delivery.releaseHeld()
                delivery.setHolding(false)
                await settle()
                return
            }
            fenceOrders += 1
            chosen.feed([Float](repeating: Float(Int16(30)) / 32_768.0, count: 4_800))
            let reached = await waitFor(
                { self.hardware.stopAttempts > beforeFence }, timeout: 2
            )
            delivery.releaseHeld()
            delivery.setHolding(false)
            fence.allow()
            if reached {
                let beforeChange = changes.count
                let moved = await waitFor(
                    { self.changes.count > beforeChange && self.changes.last == "airpods" },
                    timeout: 3
                )
                if !moved {
                    issue("the move did not finish when a healthy answer arrived at its fence")
                }
            }
            await settle()
        }

        func postNotification(_ input: PlanInput, count: Int) {
            let center = NotificationCenter.default
            if input == .builtIn {
                guard hasBuiltIn, carrierMatches(.builtIn) else { return }
                for _ in 0..<count {
                    center.post(name: .AVAudioEngineConfigurationChange, object: nil)
                }
                realChanges += count
            } else {
                guard let identity = chosenNotificationIdentity() else { return }
                for _ in 0..<count {
                    center.post(name: .AVAudioEngineConfigurationChange, object: identity)
                }
                realChanges += count
            }
        }

        func apply(_ step: PlanStep) async {
            switch step {
            case .speech(let input):
                await feedAudio(.speech, input: input)
            case .pause(let input):
                await feedAudio(.pause, input: input)
            case .zeros(let input):
                await feedAudio(.zeros, input: input)
            case .notify(let input, let count):
                postNotification(input, count: count)
            case .remove(let input):
                await removeInput(input)
            case .bringBack(let input):
                await returnInput(input)
            case .rejected(let input):
                await rejectInput(input, once: false)
            case .rejectedOnce(let input):
                await rejectInput(input, once: true)
            case .healthy(let input):
                await healthyInput(input)
            case .defaultChange:
                let listed = defaultCycleIDs.filter { hardware.deviceForTesting($0) != nil }
                let others = listed.filter { $0 != defaultDeviceID }
                guard let nextID = others.isEmpty ? nil : others[random.int(others.count)] else {
                    return
                }
                defaultDeviceID = nextID
                hardware.setDefaultDevice(nextID)
                hardware.trigger(.defaultInputDevice)
                realChanges += 1
            case .healthyDuringFence:
                await healthyDuringFence()
            case .stop, .cancel, .quit:
                break
            }
        }

        func removeInput(_ input: PlanInput) async {
            if input == .builtIn {
                guard hasBuiltIn else { return }
                let targetID: AudioDeviceID
                if isBuiltInCarrier(carrier) {
                    targetID = carrierRaw == "builtin-mic-2" ? 3 : 1
                } else if hardware.deviceForTesting(1) != nil {
                    targetID = 1
                } else if hardware.deviceForTesting(3) != nil {
                    targetID = 3
                } else {
                    return
                }
                guard let device = hardware.deviceForTesting(targetID), device.alive else { return }
                realChanges += 1
                removedDevices[targetID] = device
                let carrierID: AudioDeviceID = carrierRaw == "builtin-mic-2" ? 3 : 1
                let wasCarrier = isBuiltInCarrier(carrier) && targetID == carrierID
                let wasLive = ownKnownLive
                let wasDefault = defaultDeviceID == targetID
                if wasCarrier {
                    refusedOnceCarrier = nil
                    if let simple = ownSimpleEngine {
                        simple.setNoInput(true)
                        NotificationCenter.default.post(
                            name: .AVAudioEngineConfigurationChange, object: nil
                        )
                    } else {
                        hardware.trigger(.deviceAlive(targetID))
                    }
                    if wasLive {
                        lostOwn += 1
                        ownKnownLive = false
                    }
                }
                hardware.removeDevice(targetID)
                builtInAlive = hardware.hasBuiltInInputForTesting()
                if wasDefault { defaultDeviceID = hardware.defaultDeviceIDForTesting ?? defaultDeviceID }
                hardware.trigger(.defaultInputDevice)
                if random.chance(1, of: 2) {
                    var restored = device
                    restored.alive = true
                    liftRefusal(device: targetID, uid: restored.uid)
                    // Coming back at once is a second event.
                    pendingEvents += 1
                    hardware.setDevice(restored)
                    removedDevices.removeValue(forKey: targetID)
                    builtInAlive = hardware.hasBuiltInInputForTesting()
                    if wasCarrier {
                        ownSimpleEngine?.setNoInput(false)
                        ownKnownLive = true
                    }
                }
                hardware.trigger(.deviceList)
                return
            }

            guard chosenAlive else { return }
            realChanges += 1
            let wasCarrier = carrierMatches(.chosen)
            let wasLive = ownKnownLive
            let wasDefault = defaultDeviceID == 2
            let device = hardware.deviceForTesting(2) ?? MicrophoneHandoverTests.planAirPodsDevice()
            removedDevices[2] = device
            if let engine = chosenEngine {
                engine.setNoInput(true)
                postChange(engine)
            } else if let simple = ownSimpleEngine {
                simple.setNoInput(true)
                postChange(simple)
            }
            if wasCarrier { refusedOnceCarrier = nil }
            if wasCarrier, wasLive {
                lostOwn += 1
                ownKnownLive = false
            }
            hardware.removeDevice(2)
            chosenAlive = false
            if wasDefault { defaultDeviceID = hardware.defaultDeviceIDForTesting ?? defaultDeviceID }
            hardware.trigger(.defaultInputDevice)
            if random.chance(1, of: 2) {
                var restored = device
                restored.alive = true
                liftRefusal(device: 2, uid: restored.uid)
                // Coming back at once is a second event.
                pendingEvents += 1
                hardware.setDevice(restored)
                removedDevices.removeValue(forKey: 2)
                chosenAlive = true
                chosenEngine?.setNoInput(false)
                ownSimpleEngine?.setNoInput(false)
                if wasCarrier { ownKnownLive = true }
            }
            hardware.trigger(.deviceList)
        }

        func returnInput(_ input: PlanInput) async {
            if input == .builtIn {
                guard hasBuiltIn else { return }
                let candidates: [AudioDeviceID] = [1, 3].filter { hardware.deviceForTesting($0) == nil }
                guard let targetID = candidates.first(where: { removedDevices[$0] != nil }) ?? candidates.first
                else { return }
                var device = removedDevices[targetID]
                    ?? MicrophoneHandoverTests.planBuiltInDevice(
                        id: targetID,
                        uid: targetID == 3 ? "builtin-mic-2" : "builtin-mic",
                        stream: targetID == 3 ? 303 : 101
                    )
                device.alive = true
                liftRefusal(device: targetID, uid: device.uid)
                hardware.setDevice(device)
                removedDevices.removeValue(forKey: targetID)
                realChanges += 1
                builtInAlive = hardware.hasBuiltInInputForTesting()
                if isBuiltInCarrier(carrier), let simple = ownSimpleEngine {
                    simple.setNoInput(false)
                }
                hardware.trigger(.deviceList)
                return
            }

            guard !chosenAlive || hardware.deviceForTesting(2) == nil else { return }
            if hardware.deviceForTesting(2) != nil, chosenAlive { return }
            var device = removedDevices[2] ?? MicrophoneHandoverTests.planAirPodsDevice()
            device.alive = true
            liftRefusal(device: 2, uid: device.uid)
            hardware.setDevice(device)
            removedDevices.removeValue(forKey: 2)
            realChanges += 1
            chosenAlive = true
            chosenEngine?.setNoInput(false)
            ownSimpleEngine?.setNoInput(false)
            hardware.trigger(.deviceList)
        }

        /// `once` refuses one restart. Otherwise the device refuses every
        /// restart until `healthy` or until it is plugged in again.
        func rejectInput(_ input: PlanInput, once: Bool) async {
            if input == .builtIn {
                let wasCarrier = carrierMatches(.builtIn)
                guard wasCarrier, hasBuiltIn, builtInAlive else { return }
                countRejection(once: once)
                if ownKnownLive {
                    lostOwn += 1
                    ownKnownLive = false
                }
                let targetID: AudioDeviceID = carrierRaw == "builtin-mic-2" ? 3 : 1
                if once {
                    refusedOnceCarrier = carrierRaw
                } else {
                    refusedOnceCarrier = nil
                    refused.insert(carrierRaw, role: .builtIn)
                    hardware.setStartRefused(true, device: targetID)
                }
                if let simple = ownSimpleEngine {
                    simple.stop()
                    if once { simple.failNextStart() }
                    NotificationCenter.default.post(
                        name: .AVAudioEngineConfigurationChange, object: nil
                    )
                } else {
                    if once {
                        hardware.failStart = AudioHALError(
                            operation: "AudioDeviceStart", status: -50
                        )
                        factory.requestFailNext()
                    }
                    hardware.trigger(.deviceAlive(targetID))
                }
                return
            }

            let wasCarrier = carrierMatches(.chosen)
            guard let engine = chosenEngine ?? (wasCarrier ? ownSimpleEngine : nil),
                  wasCarrier || engine.isRunning else { return }
            countRejection(once: once)
            if wasCarrier, ownKnownLive {
                lostOwn += 1
                ownKnownLive = false
            }
            if once {
                if wasCarrier { refusedOnceCarrier = carrierRaw }
            } else if let uid = physicalUID(of: engine) {
                if wasCarrier { refusedOnceCarrier = nil }
                refused.insert(uid, role: .chosen)
            }
            engine.stop()
            if once { engine.failNextStart() }
            postChange(engine)
        }

        func countRejection(once: Bool) {
            realChanges += 1
            if once {
                oneShotRefusals += 1
            } else {
                refusals += 1
            }
        }

        func physicalUID(of engine: SimpleCaptureEngine) -> String? {
            let uid = engine.currentDeviceUID()
            guard uid == "engine-device" else { return uid }
            return hardware.defaultDeviceIDForTesting
                .flatMap { hardware.deviceForTesting($0)?.uid }
        }

        func isOnBuiltIn(_ engine: SimpleCaptureEngine) -> Bool {
            physicalUID(of: engine)?.hasPrefix("builtin-mic") == true
        }

        /// A replugged device starts again.
        func liftRefusal(device id: AudioDeviceID, uid: String) {
            refused.remove(uid)
            hardware.setStartRefused(false, device: id)
        }

        func healthyInput(_ input: PlanInput) async {
            refused.removeAll(role: input)
            if input == .builtIn {
                hardware.setStartRefused(false, device: 1)
                hardware.setStartRefused(false, device: 3)
                guard hasBuiltIn, carrierMatches(.builtIn) else { return }
                NotificationCenter.default.post(
                    name: .AVAudioEngineConfigurationChange, object: nil
                )
                realChanges += 1
                if builtInAlive {
                    ownKnownLive = true
                }
            } else {
                guard let identity = chosenNotificationIdentity() else { return }
                NotificationCenter.default.post(
                    name: .AVAudioEngineConfigurationChange,
                    object: identity
                )
                realChanges += 1
                if carrierMatches(.chosen), chosenAlive {
                    ownKnownLive = true
                }
            }
        }

        func isControlEvent(_ step: PlanStep) -> Bool {
            switch step {
            case .notify, .remove, .bringBack, .rejected, .rejectedOnce, .healthy, .defaultChange:
                return true
            default:
                return false
            }
        }

        /// Waits for every queued delivery and accounts for the engines the
        /// events since the last accounting opened.
        func accountSettled() async {
            await settle()
            absorbCandidateFeeds()
            if hardware.failStart != nil {
                hardware.failStart = nil
            }
            let opened = factory.count - lastAccountedFactoryCount
            let new = Array(factory.all.suffix(opened))
            var chosenOpened = opened
            var own: SimpleCaptureEngine?
            if scenario == .noBuiltIn {
                // On a Mac without a built-in microphone the take's own session
                // runs on the engine; its openings are not chosen openings.
                if opened > 0 { ownSimpleEngine = factory.latest }
                chosenOpened = 0
            } else if pendingOwnReplacement, ownSimpleEngine == nil,
                      carrier == "builtin-mic", hardware.runningProcCount == 0 {
                // Rejecting the built-in microphone while it owns a direct
                // engine replaces that engine and can also retry a failed
                // chosen input once on the same configuration change. The
                // retry is the one the once-per-event rule limits. An input
                // borrowed over HAL has no engine to adopt.
                own = new.first { isOnBuiltIn($0) }
                if let own {
                    ownSimpleEngine = own
                    chosenOpened = opened - 1
                }
            }
            if chosenOpened > 0 {
                if let engine = new.last(where: { $0 !== own && !isOnBuiltIn($0) }) {
                    chosenEngine = engine
                }
                retries += chosenOpened
            }
            if chosenOpened > pendingEvents {
                issue("\(pendingEvents) events opened \(chosenOpened) chosen inputs")
            }
            pendingEvents = 0
            pendingOwnReplacement = false
            lastAccountedFactoryCount = factory.count
            overlapPending = false
        }

        /// A rejected chosen input that expires is asked once more when the
        /// environment changed since its attempt started. That change was
        /// counted at its own step, where it opened nothing.
        func accountExpiry() async {
            guard factory.count > lastAccountedFactoryCount else { return }
            if let chosen = chosenEngine,
               factory.environmentSeen(by: chosen) != factory.environment?() {
                pendingEvents += 1
            }
            await accountSettled()
        }

        func finishEvent(_ step: PlanStep) async {
            if step.createsOwnReplacement { pendingOwnReplacement = true }
            pendingEvents += 1
            if isControlEvent(step), random.chance(1, of: 2) {
                // Half the events run into the next one before the take has
                // answered the first.
                overlapPending = true
                return
            }
            await accountSettled()
        }

        func checkOpeningBound() {
            let chosenOpenings = (hasBuiltIn ? 1 : 0) + retries
            if chosenOpenings > realChanges + 1 {
                issue("\(chosenOpenings) chosen openings for \(realChanges) real changes")
            }
        }

        func checkEarlyEnd() {
            let elapsed = clock.now() - lastAudioAt
            let chosenCapable = chosenAlive
                && chosenEngine?.isRunning == true
                && chosenEngine?.hasTap == true
            // A built-in microphone that refuses every restart is not working.
            let builtInWorking = builtInAlive && [AudioDeviceID(1), 3].contains {
                hardware.deviceForTesting($0)?.alive == true
                    && !hardware.refusesStarts(device: $0)
            }
            checkRefusedOnce()
            // Every early end with a working input breaks the invariant, whether
            // or not the take reported a reason.
            if builtInWorking || chosenCapable, elapsed < 1.99 {
                issue(
                    "the take ended early (\(failures)) with a working input after \(String(format: "%.2f", elapsed)) s (carrier \(carrierRaw), builtInAlive \(builtInAlive), chosenAlive \(chosenAlive), state \(harness.recorder.state))"
                )
            }
        }

        /// One refusal never ends a take, however long ago it was.
        func checkRefusedOnce() {
            guard harness.recorder.state != .recording || !failures.isEmpty,
                  let uid = refusedOnceCarrier, !refused.contains(uid) else { return }
            let alive = isBuiltInCarrier(uid)
                ? hardware.deviceForTesting(uid == "builtin-mic-2" ? 3 : 1)?.alive == true
                : chosenAlive
            guard alive else { return }
            issue("the take ended (\(failures)) although \(uid) had refused only once")
        }

        /// With everything settled, a take still recording has no lost input
        /// whose deadline has passed.
        func checkNoOverdueLoss() {
            if harness.recorder.hasOverdueLossForTesting {
                issue("the take records on with a lost input past its deadline")
            }
        }

        func repairStep(_ step: PlanStep) async {
            guard harness.recorder.state == .recording, failures.isEmpty else { return }
            trace.append(step.description)
            if overlapPending { await accountSettled() }
            await apply(step)
            await finishEvent(step)
        }

        func prepareHeldStop() async {
            if !builtInAlive {
                await repairStep(.bringBack(.builtIn))
            }
            if carrier == "airpods" {
                await repairStep(.remove(.chosen))
                await repairStep(.bringBack(.chosen))
            }
            if !builtInAlive {
                await repairStep(.bringBack(.builtIn))
            }
            if !chosenAlive {
                await repairStep(.bringBack(.chosen))
            }
            if !ownKnownLive {
                await repairStep(.healthy(.builtIn))
            }
            await repairStep(.healthy(.chosen))
            if !ownKnownLive {
                await repairStep(.healthy(.builtIn))
            }
            await settle()
        }

        func runHeldStop(_ end: PlanStep) async -> [Int16] {
            guard let chosen = chosenEngine else {
                issue("the held move had no chosen engine")
                return await runPlainEnd(end)
            }
            let warmup = [Float](repeating: Float(Int16(30)) / 32_768.0, count: 21_600)
            let stopGate = DispatchSemaphore(value: 0)
            hardware.holdStop(on: stopGate)
            let beforeStop = hardware.stopAttempts
            chosen.feed(warmup)
            let trigger = [Float](repeating: 0, count: 30_000)
            hardware.emitRunning(trigger)
            let reached = await waitFor(
                { self.hardware.stopAttempts > beforeStop }, timeout: 10
            )
            guard reached else {
                issue("the move before the stop did not reach the device stop")
                hardware.clearStopHold()
                stopGate.signal()
                return await runPlainEnd(end)
            }
            stopDuringMove = true
            lastAudioAt = clock.now()
            let count = harness.recorder.sampleCount
            let snapshot = harness.recorder.samples(in: 0..<count)
            var samples = snapshot
            switch end {
            case .stop:
                trace.append("stop")
                let claim = harness.recorder.claimStop()
                hardware.clearStopHold()
                stopGate.signal()
                if let outcome = await claim?.result, case .drained(let drained) = outcome {
                    samples = drained.samples
                }
                await settle()
            case .cancel:
                trace.append("cancel")
                harness.recorder.cancel()
                hardware.clearStopHold()
                stopGate.signal()
                if let cutoff = harness.recorder.takePendingStopCutoff() {
                    await cutoff.value
                }
                await settle()
            case .quit:
                trace.append("quit")
                harness.recorder.shutDown()
                hardware.clearStopHold()
                stopGate.signal()
                if let cutoff = harness.recorder.takePendingStopCutoff() {
                    await cutoff.value
                }
                await settle()
            default:
                hardware.clearStopHold()
                stopGate.signal()
            }
            return samples
        }

        var canHoldStop: Bool {
            carrier == "builtin-mic"
                && ownKnownLive
                && builtInAlive
                && chosenAlive
                && ownSimpleEngine == nil
                && hardware.runningProcCount > 0
                && harness.recorder.state == .recording
                && chosenEngine?.isRunning == true
                && chosenEngine?.hasTap == true
        }

        func runPlainEnd(_ end: PlanStep) async -> [Int16] {
            let count = harness.recorder.sampleCount
            let snapshot = harness.recorder.samples(in: 0..<count)
            var samples = snapshot
            switch end {
            case .stop:
                trace.append("stop")
                let recording = harness.recorder.stop()
                await settle()
                samples = recording.samples
            case .cancel:
                trace.append("cancel")
                harness.recorder.cancel()
                await settle()
                if let cutoff = harness.recorder.takePendingStopCutoff() {
                    await cutoff.value
                }
                await settle()
            case .quit:
                trace.append("quit")
                harness.recorder.shutDown()
                if let cutoff = harness.recorder.takePendingStopCutoff() {
                    await cutoff.value
                }
                await settle()
            default:
                break
            }
            return samples
        }

        func verifyTake(_ samples: [Int16]) {
            var runs: [(value: Int16, length: Int)] = []
            var current: Int16?
            var length = 0
            for sample in samples {
                if let existing = current, sample == existing {
                    length += 1
                    continue
                }
                if let existing = current, length >= Self.plateauSamples, codeSet.contains(existing) {
                    runs.append((existing, length))
                }
                if codeSet.contains(sample) {
                    current = sample
                    length = 1
                } else {
                    current = nil
                    length = 0
                }
            }
            if let existing = current, length >= Self.plateauSamples, codeSet.contains(existing) {
                runs.append((existing, length))
            }
            let observed = runs.map(\.value)
            let wanted = expected.map(\.value)
            if observed != wanted {
                issue("take plateaus \(observed) do not equal expected \(wanted) (samples \(samples.count), expectedRuns \(expected), failures \(failures), state \(harness.recorder.state))")
            }
            for (run, wantedRun) in zip(runs, expected) {
                let minimum = max(Self.plateauSamples, wantedRun.frames / 6)
                let maximum = wantedRun.frames / 2
                if run.length < minimum || run.length > maximum {
                    issue(
                        "plateau \(run.value) has \(run.length) samples, outside \(minimum)...\(maximum)"
                    )
                }
            }
        }

        func cleanup() async {
            if pendingEvents > 0 || overlapPending {
                await accountSettled()
            }
            if harness.recorder.state != .idle {
                harness.recorder.cancel()
                if let cutoff = harness.recorder.takePendingStopCutoff() {
                    await cutoff.value
                }
            }
            await settle()
            if harness.recorder.state != .idle {
                harness.recorder.cancel()
                if let cutoff = harness.recorder.takePendingStopCutoff() {
                    await cutoff.value
                }
                await settle()
            }
            if harness.recorder.state != .idle {
                issue("the take did not settle to idle")
            }
            if harness.recorder.routeObserverCount != 0 {
                issue("a route observer was left behind")
            }
            if hardware.runningProcCount != 0 {
                issue("a direct IOProc was left running")
            }
            for engine in factory.all {
                if engine.isRunning { issue("an engine was left running") }
                if engine.hasTap { issue("an engine was left with its tap") }
            }
            let violations = hardware.violations
            if !violations.isEmpty {
                issue("the fake HAL recorded violations: \(violations)")
            }
            harness.finish()
            if hardware.createCount != hardware.destroyCount {
                issue("created \(hardware.createCount) IOProcs but destroyed \(hardware.destroyCount)")
            }
        }

        func run(plan: InterleavingPlan) async -> PlanOutcome {
            guard await openSetup() else {
                await cleanup()
                return PlanOutcome(
                    moved: false, switchedBack: false, stopDuringMove: false,
                    lostOwn: lostOwn, retries: retries, fenceOrders: fenceOrders,
                    refusals: refusals, oneShotRefusals: oneShotRefusals,
                    issues: issues, trace: trace
                )
            }
            for step in plan.steps {
                let roll = random.int(100)
                let advance: TimeInterval = roll < 12
                    ? 2.5 + random.seconds(1.5)
                    : random.seconds(0.35)
                clock.advance(advance)
                if scheduler.fireDue() {
                    await settle()
                    await accountExpiry()
                }
                checkNoOverdueLoss()
                if harness.recorder.state != .recording || !failures.isEmpty {
                    checkEarlyEnd()
                    break
                }
                trace.append(step.description)
                if !isControlEvent(step) {
                    if pendingEvents > 0 || overlapPending {
                        await accountSettled()
                    } else {
                        await settle()
                    }
                }
                await apply(step)
                await finishEvent(step)
                if harness.recorder.state != .recording || !failures.isEmpty {
                    checkEarlyEnd()
                    break
                }
            }
            if pendingEvents > 0 || overlapPending {
                await accountSettled()
            }
            // Past the deadline the take must still be there.
            if refusedOnceCarrier != nil, harness.recorder.state == .recording, failures.isEmpty {
                clock.advance(2.5)
                if scheduler.fireDue() { await settle() }
                checkRefusedOnce()
            }
            var samples: [Int16] = []
            if harness.recorder.state == .recording {
                if plan.holdStop, carrier == "builtin-mic" {
                    await prepareHeldStop()
                }
                if plan.holdStop, canHoldStop {
                    samples = await runHeldStop(plan.end)
                } else {
                    samples = await runPlainEnd(plan.end)
                }
            } else if harness.recorder.state == .idle {
                let recording = harness.recorder.stop()
                samples = recording.samples
            } else {
                harness.recorder.cancel()
                if let cutoff = harness.recorder.takePendingStopCutoff() {
                    await cutoff.value
                }
                await settle()
                let recording = harness.recorder.stop()
                samples = recording.samples
            }
            absorbCandidateFeeds()
            verifyTake(samples)
            checkOpeningBound()
            await cleanup()
            let moved = changes.contains("airpods")
            let switchedBack = moved && changes.contains("builtin-mic")
            return PlanOutcome(
                moved: moved,
                switchedBack: switchedBack,
                stopDuringMove: stopDuringMove,
                lostOwn: lostOwn,
                retries: retries,
                fenceOrders: fenceOrders,
                refusals: refusals,
                oneShotRefusals: oneShotRefusals,
                issues: issues,
                trace: trace
            )
        }
    }

    private static let requiredMovesIn200Plans = 90

    func testSeededInterleavingsMoveSwitchBackStopAndKeepEveryPlateau() async throws {
        let environment = ProcessInfo.processInfo.environment
        let seed = environment["DOT_RACE_SEED"].flatMap { UInt64($0) } ?? 0x5EED_1224_2026
        let iterations = environment["DOT_RACE_ITERATIONS"].flatMap { Int($0) } ?? 200
        print("handover event interleaving check seed \(seed), plans \(iterations)")
        var random = SeededRandom(seed: seed)
        var moves = 0
        var switchBacks = 0
        var stopsDuringMove = 0
        var lostOwn = 0
        var retries = 0
        var fenceOrders = 0
        var refusals = 0
        var oneShotRefusals = 0
        var failing: [(length: Int, text: String)] = []
        for index in 0..<iterations {
            var plan = makeInterleavingPlan(&random)
            // About a quarter of the rejections refuse only once. They are drawn
            // apart, so that the choice does not reshape the plan.
            var once = SeededRandom(seed: seed &+ UInt64(index) &* 0x2545_F491_4F6C_DD1D)
            plan.steps = plan.steps.map { step in
                guard case .rejected(let input) = step, once.chance(1, of: 4) else { return step }
                return .rejectedOnce(input)
            }
            let scenario = MicrophoneHandoverTests.planScenario(index, &random)
            var choice: InputChoice = random.chance(1, of: 2) ? .explicit : .systemDefault
            // A Mac without a built-in microphone starts directly on the
            // configured input; an explicit choice keeps the plan's roles clear.
            if scenario == .noBuiltIn { choice = .explicit }
            let hardware = airPodsHardware(choice)
            let run = InterleavingRun(
                choice: choice, scenario: scenario, hardware: hardware, random: &random
            )
            let outcome = await run.run(plan: plan)
            if outcome.moved { moves += 1 }
            if outcome.switchedBack { switchBacks += 1 }
            if outcome.stopDuringMove { stopsDuringMove += 1 }
            lostOwn += outcome.lostOwn
            retries += outcome.retries
            fenceOrders += outcome.fenceOrders
            refusals += outcome.refusals
            oneShotRefusals += outcome.oneShotRefusals
            if !outcome.issues.isEmpty {
                let trace = outcome.trace.joined(separator: " ")
                let text = "plan \(index) (\(choice.rawValue), \(scenario.rawValue)): \(trace)\n  issues: \(outcome.issues.joined(separator: "; "))"
                failing.append((outcome.trace.count, text))
            }
        }
        print(
            "handover event interleaving check seed \(seed), plans \(iterations), moves \(moves), switch backs \(switchBacks), stops during a move \(stopsDuringMove), lost own inputs \(lostOwn), retries \(retries), healthy answers at a move fence \(fenceOrders), lasting refusals \(refusals), one-shot refusals \(oneShotRefusals)"
        )
        let requiredMoves = max(1, iterations * Self.requiredMovesIn200Plans / 200)
        let requiredSwitchBacks = max(1, iterations / 10)
        let requiredStops = max(1, iterations / 10)
        if let shortest = failing.min(by: { $0.length < $1.length }) {
            print("shortest failing plan seed \(seed): \(shortest.text)")
            XCTFail("interleaving check failed: \(shortest.text)")
        }
        XCTAssertGreaterThanOrEqual(moves, requiredMoves, "too few moves in the interleaving check")
        XCTAssertGreaterThanOrEqual(switchBacks, requiredSwitchBacks, "too few switch backs in the interleaving check")
        XCTAssertGreaterThanOrEqual(stopsDuringMove, requiredStops, "too few stops during a move in the interleaving check")
        XCTAssertGreaterThanOrEqual(lostOwn, requiredSwitchBacks, "too few lost own inputs in the interleaving check")
        XCTAssertGreaterThanOrEqual(retries, requiredSwitchBacks, "too few retries in the interleaving check")
        XCTAssertGreaterThanOrEqual(refusals, requiredSwitchBacks, "too few lasting refusals in the interleaving check")
        XCTAssertGreaterThanOrEqual(oneShotRefusals, requiredSwitchBacks, "too few one-shot refusals in the interleaving check")
    }

    // MARK: - A route that changes under an AVFAudio call

    /// Makes each engine as the take asks for it and configures it by its
    /// place in the order.
    private final class MadeEngines: @unchecked Sendable {
        private let lock = NSLock()
        private var engines: [SimpleCaptureEngine] = []
        private var configure: @Sendable (Int, SimpleCaptureEngine) -> Void
        private let rate: @Sendable (Int) -> Double

        init(
            rate: @escaping @Sendable (Int) -> Double = { _ in 48_000 },
            configure: @escaping @Sendable (Int, SimpleCaptureEngine) -> Void
        ) {
            self.rate = rate
            self.configure = configure
        }

        /// How the engines made from now on behave.
        func reconfigure(_ next: @escaping @Sendable (Int, SimpleCaptureEngine) -> Void) {
            lock.lock()
            configure = next
            lock.unlock()
        }

        /// Past this many engines they are no longer configured, so a looking
        /// that has lost its limit ends and fails its test instead of hanging.
        private static let deadline = 200

        func next() -> CaptureEngine {
            lock.lock()
            defer { lock.unlock() }
            let engine = SimpleCaptureEngine(rate: rate(engines.count))
            if engines.count < Self.deadline { configure(engines.count, engine) }
            engines.append(engine)
            return engine
        }

        var made: [SimpleCaptureEngine] {
            lock.lock()
            defer { lock.unlock() }
            return engines
        }

        var tapAttempts: Int { made.reduce(0) { $0 + $1.tapAttempts } }
    }

    /// The rate Core Audio names for the device.
    private final class Device: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Double?
        private var source: (@Sendable () -> Double)?

        var rate: Double? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return source?() ?? value
            }
            set {
                lock.lock()
                value = newValue
                source = nil
                lock.unlock()
            }
        }

        init(_ rate: Double? = nil) { value = rate }
        init(_ source: @escaping @Sendable () -> Double) { self.source = source }
    }

    /// AirPods and no other microphone, so the take has one input.
    private func onlyAirPods(
        _ engines: MadeEngines,
        clock: ManualClock? = nil,
        scheduler: RecoveryScheduler? = nil,
        enginePause: @escaping @Sendable () -> Void = {},
        device: Device = Device()
    ) -> (FakeAudioHardware, DirectCaptureHarness) {
        let hardware = airPodsHardware(.explicit)
        hardware.removeDevice(1)
        let clock = clock ?? ManualClock()
        var schedule: (@Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void)?
        if let scheduler { schedule = { scheduler.schedule($0, $1) } }
        let harness = DirectCaptureHarness(
            hardware: hardware, now: clock.now, scheduleRecovery: schedule,
            makeEngine: { engines.next() },
            enginePause: {
                enginePause()
                clock.advance(0.02)
            },
            deviceRate: { _ in device.rate }
        )
        return (hardware, harness)
    }

    private func assertRates(
        _ harness: DirectCaptureHarness, asked: Double, now: Double,
        count: Int, line: UInt = #line
    ) {
        let lines = harness.log.fields(of: "capture.engine.raised")
        XCTAssertEqual(lines.count, count, "one line for each engine that raised", line: line)
        guard case .double(let logged)? = lines.first?["rate_hz"],
              case .double(let read)? = lines.first?["device_hz"]
        else { return XCTFail("the line lacks a rate", line: line) }
        XCTAssertEqual([logged, read], [asked, now], line: line)
    }

    func testATapThatIsRefusedOnceOpensOnANewEngineAtTheRateReadThen() async throws {
        let device = Device(48_000)
        let engines = MadeEngines(rate: { $0 == 0 ? 48_000 : 24_000 }) { index, engine in
            guard index == 0 else { return }
            engine.refuseTaps()
            engine.onRefusedTap = { device.rate = 24_000 }
        }
        let (hardware, harness) = onlyAirPods(engines, device: device)
        harness.warm()
        _ = try await startChosen(harness)
        let made = engines.made
        guard made.count == 2 else { return XCTFail("\(made.count) engines were made") }
        XCTAssertEqual(made[0].tapAttempts, 1, "an engine that raised was used again")
        XCTAssertFalse(made[0].isRunning)
        XCTAssertTrue(made[1].hasTap && made[1].isRunning)
        assertRates(harness, asked: 48_000, now: 24_000, count: 1)
        let word = speech(4_800)
        made[1].feed(word)
        let expected = try pcm16(word, rate: 24_000)
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio arrived")
        XCTAssertEqual(harness.recorder.stop().samples, expected)
        finishTake(harness, hardware: hardware)
    }

    func testAPrepareOrAStartThatRaisesAlsoDropsItsEngine() async throws {
        let engines = MadeEngines { index, engine in
            if index == 0 { engine.raiseOnNextPrepare() }
            if index == 1 { engine.raiseOnNextStart() }
        }
        let (hardware, harness) = onlyAirPods(engines)
        harness.warm()
        _ = try await startChosen(harness)
        let made = engines.made
        guard made.count == 3 else { return XCTFail("\(made.count) engines were made") }
        XCTAssertFalse(made[0].hasTap || made[1].hasTap, "a dropped engine kept its tap")
        XCTAssertTrue(made[2].hasTap && made[2].isRunning)
        XCTAssertEqual(made.map(\.tapAttempts), [1, 1, 1])
        _ = harness.recorder.stop()
        finishTake(harness, hardware: hardware)
    }

    func testATakeWhoseOnlyInputKeepsRefusingTheTapDoesNotStart() async throws {
        let engines = MadeEngines { _, engine in engine.refuseTaps() }
        let (hardware, harness) = onlyAirPods(engines)
        harness.warm()
        let box = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { box.set($0) }
        await assertEventually({ box.report != nil }, "the start did not answer")
        guard case .failure(let error)? = box.report?.result else {
            return XCTFail("the take started without a tap")
        }
        XCTAssertEqual(error, .microphoneUnsettled)
        XCTAssertEqual(
            error.localizedDescription,
            "The microphone kept changing its format. Try again, or choose another microphone."
        )
        XCTAssertGreaterThan(engines.tapAttempts, 3, "the start gave up early")
        XCTAssertEqual(engines.made.count, engines.tapAttempts, "an engine was made after the last one")
        XCTAssertEqual(harness.log.fields(of: "capture.engine.raised").count, engines.tapAttempts)
        XCTAssertFalse(harness.recorder.isRecording)
        finishTake(harness, hardware: hardware)
    }

    func testAChosenInputWhoseFirstTapIsRefusedStillTakesTheTakeOver() async throws {
        let engines = MadeEngines { index, engine in
            if index == 0 { engine.refuseTaps() }
        }
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(hardware: hardware, makeEngine: { engines.next() })
        harness.warm()
        let changed = StringBox()
        harness.recorder.onDeviceChange = { changed.set($0) }
        _ = try await startChosen(harness)
        await assertEventually(
            { engines.made.count == 2 && engines.made[1].startCount == 1 },
            "the chosen input did not open on a second engine"
        )
        guard engines.made.count == 2 else { return XCTFail("no second engine") }
        harness.recorder.drainForDirectCaptureTests()
        let currentSignal = room(4_800) + speech(14_400) + room(14_400)
        hardware.emitRunning(currentSignal)
        engines.made[1].feed(currentSignal)
        hardware.emitRunning(room(4_800))
        await assertEventually({ changed.get == "airpods" }, "the take did not move")
        XCTAssertEqual(engines.made[0].tapAttempts, 1)
        stopAndFinish(on: "airpods", harness, hardware: hardware)
    }

    func testAChosenInputThatKeepsRefusingTheTapLeavesEveryBuiltInSampleInTheTake() async throws {
        let engines = MadeEngines { _, engine in engine.refuseTaps() }
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let clock = ManualClock()
        let harness = DirectCaptureHarness(
            hardware: hardware, now: clock.now, makeEngine: { engines.next() },
            enginePause: { clock.advance(0.02) }
        )
        let pressed = clock.now()
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        let word = tone(frequency: 440, frames: 4_800, amplitude: 0.2)
        hardware.emitRunning(word)
        let expected = try pcm16(zeroingFirst30ms([Float](repeating: 0, count: 64) + word))
        await assertEventually(
            { clock.now() - pressed >= CaptureSession.openSeconds },
            "the chosen input was not looked for until the limit"
        )
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "the take stopped recording")
        harness.recorder.drainForDirectCaptureTests()
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.samples, expected, "the built-in take lost a sample")
        XCTAssertTrue(failures.isEmpty, "a failed handover messaged the person: \(failures)")
        XCTAssertGreaterThan(engines.tapAttempts, 3)
        XCTAssertEqual(engines.made.count, engines.tapAttempts)
        finishTake(harness, hardware: hardware)
    }

    func testAChosenInputWhoseRebuildIsRefusedLeavesTheBuiltInTakeAlone() async throws {
        let engines = MadeEngines { _, _ in }
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        let harness = DirectCaptureHarness(
            hardware: hardware, now: clock.now,
            scheduleRecovery: { scheduler.schedule($0, $1) },
            makeEngine: { engines.next() },
            enginePause: { clock.advance(0.02) }
        )
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await assertEventually(
            { engines.made.first?.startCount == 1 }, "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        engines.reconfigure { _, engine in engine.refuseTaps() }
        let chosen = engines.made[0]
        chosen.refuseTaps()
        chosen.setFormat(rate: 24_000)
        postChange(chosen)
        await assertEventually({ scheduler.count == 1 }, "the refused input got no deadline")
        XCTAssertGreaterThan(engines.tapAttempts, 4, "the rebuild gave up early")
        clock.advance(2.1)
        scheduler.fireNext()
        let word = tone(frequency: 440, frames: 4_800, amplitude: 0.2)
        hardware.emitRunning(word)
        let expected = try pcm16(zeroingFirst30ms([Float](repeating: 0, count: 64) + word))
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "the take stopped recording")
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertEqual(harness.recorder.stop().samples, expected, "the built-in take lost a sample")
        XCTAssertTrue(failures.isEmpty, "a failed handover messaged the person: \(failures)")
        finishTake(harness, hardware: hardware)
    }

    /// Starts on the AirPods alone, records a word, then changes their format
    /// with the running engine refusing the new tap.
    private func rebuildRefused(
        _ engines: MadeEngines,
        clock: ManualClock,
        scheduler: RecoveryScheduler,
        device: Device = Device(),
        then others: @escaping @Sendable (Int, SimpleCaptureEngine) -> Void
    ) async throws -> (FakeAudioHardware, DirectCaptureHarness, [Float]) {
        let (hardware, harness) = onlyAirPods(
            engines, clock: clock, scheduler: scheduler, device: device
        )
        harness.warm()
        _ = try await startChosen(harness)
        let word = speech(4_800)
        engines.made[0].feed(word)
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio arrived")
        engines.reconfigure(others)
        engines.made[0].refuseTaps()
        engines.made[0].setFormat(rate: 32_000)
        if device.rate != nil {
            device.rate = 32_000
            engines.made[0].onRefusedTap = { device.rate = 24_000 }
        }
        postChange(engines.made[0])
        return (hardware, harness, word)
    }

    func testARebuildWhoseTapIsRefusedGoesOnOnANewEngineWithoutLosingASample() async throws {
        let engines = MadeEngines(rate: { $0 == 0 ? 48_000 : 24_000 }) { _, _ in }
        let (hardware, harness, word) = try await rebuildRefused(
            engines, clock: ManualClock(), scheduler: RecoveryScheduler(), device: Device(48_000)
        ) { _, _ in }
        await assertEventually(
            { engines.made.count == 2 && engines.made[1].startCount == 1 },
            "the take did not restart on a new engine"
        )
        guard engines.made.count == 2 else { return XCTFail("no second engine") }
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertEqual(engines.made[0].tapAttempts, 2, "the engine that raised was used again")
        XCTAssertFalse(engines.made[0].isRunning)
        assertRates(harness, asked: 32_000, now: 24_000, count: 1)
        let second = speech(4_800)
        engines.made[1].feed(second)
        let expected = try pcm16(word) + pcm16(second, rate: 24_000)
        await assertEventually(
            { harness.recorder.sampleCount > expected.count - 1_000 }, "no audio after the rebuild"
        )
        XCTAssertEqual(harness.recorder.stop().samples, expected)
        finishTake(harness, hardware: hardware)
    }

    func testARebuildThatKeepsRefusingTheTapEndsTheTakeWithItsWords() async throws {
        let engines = MadeEngines { _, _ in }
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        var failures: [String] = []
        let (hardware, harness, word) = try await rebuildRefused(
            engines, clock: clock, scheduler: scheduler
        ) { _, engine in engine.refuseTaps() }
        harness.recorder.onFailure = { failures.append($0) }
        await assertEventually({ scheduler.count > 0 }, "the refused input got no deadline")
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertTrue(failures.isEmpty, "the take ended before its deadline: \(failures)")
        XCTAssertTrue(engines.made.allSatisfy { $0.tapAttempts <= 2 && !$0.isRunning })
        clock.advance(2.1)
        scheduler.fireNext()
        await assertEventually({ !failures.isEmpty }, "the take did not end at its deadline")
        XCTAssertEqual(failures, ["The chosen microphone is no longer available."])
        XCTAssertEqual(harness.recorder.stop().samples, try pcm16(word))
        finishTake(harness, hardware: hardware)
    }

    func testALaterRouteChangeRecoversAnInputThatRefusedTheTap() async throws {
        let engines = MadeEngines { _, _ in }
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        var failures: [String] = []
        let (hardware, harness, word) = try await rebuildRefused(
            engines, clock: clock, scheduler: scheduler
        ) { _, engine in engine.refuseTaps() }
        harness.recorder.onFailure = { failures.append($0) }
        await assertEventually({ scheduler.count > 0 }, "the refused input got no deadline")
        harness.recorder.drainForDirectCaptureTests()
        // The engine the take now holds has never had a tap.
        let held = try XCTUnwrap(engines.made.last)
        XCTAssertEqual(held.tapAttempts, 0)
        engines.reconfigure { _, _ in }
        held.refuseTaps(0)
        postChange(held)
        await assertEventually({ held.hasTap && held.isRunning }, "the input was not tried again")
        harness.recorder.drainForDirectCaptureTests()
        clock.advance(2.1)
        scheduler.fireNext()
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertTrue(failures.isEmpty, "a recovered take was ended: \(failures)")
        let before = harness.recorder.sampleCount
        XCTAssertEqual(before, try pcm16(word).count)
        held.feed(speech(4_800))
        await assertEventually({ harness.recorder.sampleCount > before }, "no audio after the recovery")
        _ = harness.recorder.stop()
        finishTake(harness, hardware: hardware)
    }

    func testARebuildWhosePrepareOrStartRaisesAlsoDropsItsEngine() async throws {
        let engines = MadeEngines { index, engine in
            if index == 1 { engine.raiseOnNextStart() }
        }
        let (hardware, harness) = onlyAirPods(engines)
        harness.warm()
        _ = try await startChosen(harness)
        let word = speech(4_800)
        engines.made[0].feed(word)
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio arrived")
        engines.made[0].raiseOnNextPrepare()
        engines.made[0].setFormat(rate: 24_000)
        postChange(engines.made[0])
        await assertEventually(
            { engines.made.count == 3 && engines.made[2].startCount == 1 },
            "the take did not restart on a third engine"
        )
        guard engines.made.count == 3 else { return XCTFail("no third engine") }
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertFalse(
            engines.made[0].hasTap || engines.made[1].hasTap, "a dropped engine kept its tap"
        )
        XCTAssertFalse(engines.made[0].isRunning || engines.made[1].isRunning)
        let second = speech(4_800)
        engines.made[2].feed(second)
        let expected = try pcm16(word) + pcm16(second)
        await assertEventually(
            { harness.recorder.sampleCount > expected.count - 1_000 }, "no audio after the rebuild"
        )
        XCTAssertEqual(harness.recorder.stop().samples, expected)
        finishTake(harness, hardware: hardware)
    }

    func testARebuildThatFindsNoInputAfterARefusedTapEndsTheTakeWithItsWords() async throws {
        let engines = MadeEngines { _, _ in }
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        var failures: [String] = []
        let (hardware, harness, word) = try await rebuildRefused(
            engines, clock: clock, scheduler: scheduler
        ) { _, engine in engine.setNoInput(true) }
        harness.recorder.onFailure = { failures.append($0) }
        await assertEventually({ scheduler.count > 0 }, "the lost input got no deadline")
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertEqual(engines.tapAttempts, 2, "a tap was asked of an engine with no input")
        clock.advance(2.1)
        scheduler.fireNext()
        await assertEventually({ !failures.isEmpty }, "the take did not end at its deadline")
        XCTAssertEqual(failures, ["The microphone was disconnected."])
        XCTAssertEqual(harness.recorder.stop().samples, try pcm16(word))
        finishTake(harness, hardware: hardware)
    }

    // MARK: - A headset that changes its rate while it is being opened

    /// Counts the waits between engines, and can hold one of them.
    private final class Pauses: @unchecked Sendable {
        private let lock = NSLock()
        private let release = DispatchSemaphore(value: 0)
        private var taken = 0
        private let held: Int?

        init(holding held: Int? = nil) { self.held = held }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return taken
        }

        func pause() {
            lock.lock()
            taken += 1
            let holds = taken == held
            lock.unlock()
            if holds { _ = release.wait(timeout: .now() + 5) }
        }

        func letGo() { release.signal() }
    }

    /// The order both crashes had: the format is read at 48 kHz and the
    /// headset goes to 24 kHz `after` reads of its rate, before the tap counts.
    private func switching(_ pauses: Pauses, after: Int) -> Device {
        Device({ pauses.count < after ? 48_000 : 24_000 })
    }

    func testOneRefusalCostsOneMoreEngineHoweverSlowTheyAre() async throws {
        let clock = ManualClock()
        let pauses = Pauses()
        let engines = MadeEngines(rate: { $0 == 0 ? 48_000 : 24_000 }) { index, engine in
            engine.onSelect = { clock.advance(1.9) }
            if index == 0 { engine.refuseTaps() }
        }
        let (hardware, harness) = onlyAirPods(
            engines, clock: clock, enginePause: { pauses.pause() },
            device: switching(pauses, after: 9)
        )
        harness.warm()
        _ = try await startChosen(harness)
        XCTAssertEqual(engines.made.count, 2, "an engine was spent on looking at the rate")
        XCTAssertEqual(engines.made.map(\.tapAttempts), [1, 1])
        assertRates(harness, asked: 48_000, now: 24_000, count: 1)
        _ = harness.recorder.stop()
        finishTake(harness, hardware: hardware)
    }

    /// Two new engines still report 48 kHz. The first is refused without a tap;
    /// the second reports the same pair with the rate steady, so it is tapped.
    func testAnOpenOutlastsEnginesThatKeepReportingTheOldRate() async throws {
        let pauses = Pauses()
        let engines = MadeEngines(rate: { $0 < 3 ? 48_000 : 24_000 }) { index, engine in
            if index == 0 || index == 2 { engine.refuseTaps() }
        }
        let (hardware, harness) = onlyAirPods(
            engines, enginePause: { pauses.pause() }, device: switching(pauses, after: 9)
        )
        harness.warm()
        _ = try await startChosen(harness)
        let made = engines.made
        guard made.count == 4 else { return XCTFail("\(made.count) engines were made") }
        XCTAssertEqual(made.map(\.tapAttempts), [1, 0, 1, 1])
        XCTAssertTrue(made[3].hasTap && made[3].isRunning)
        let word = speech(4_800)
        made[3].feed(word)
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio arrived")
        XCTAssertEqual(harness.recorder.stop().samples, try pcm16(word, rate: 24_000))
        finishTake(harness, hardware: hardware)
    }

    func testARebuildOutlastsAnEngineThatKeepsReportingTheOldRate() async throws {
        let device = Device(48_000)
        let engines = MadeEngines(rate: { $0 == 0 ? 48_000 : 24_000 }) { _, _ in }
        let (hardware, harness) = onlyAirPods(engines, device: device)
        harness.warm()
        _ = try await startChosen(harness)
        let word = speech(4_800)
        engines.made[0].feed(word)
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio arrived")
        // The device moves to 24 kHz and the engine stops itself, still
        // reporting the format it had.
        device.rate = 24_000
        engines.made[0].stop()
        postChange(engines.made[0])
        await assertEventually(
            { engines.made.count == 2 && engines.made[1].startCount == 1 },
            "the take did not restart at the new rate"
        )
        guard engines.made.count == 2 else { return XCTFail("\(engines.made.count) engines") }
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertEqual(engines.tapAttempts, 2, "a tap was asked at a rate the device had left")
        let second = speech(4_800)
        engines.made[1].feed(second)
        let expected = try pcm16(word) + pcm16(second, rate: 24_000)
        await assertEventually(
            { harness.recorder.sampleCount > expected.count - 1_000 }, "no audio after the rebuild"
        )
        XCTAssertEqual(harness.recorder.stop().samples, expected)
        finishTake(harness, hardware: hardware)
    }

    func testADeviceWhoseTwoRatesNeverAgreeIsTappedOnTheSecondEngine() async throws {
        let engines = MadeEngines { _, _ in }
        let (hardware, harness) = onlyAirPods(engines, device: Device(24_000))
        harness.warm()
        _ = try await startChosen(harness)
        XCTAssertEqual(engines.made.map(\.tapAttempts), [0, 1])
        XCTAssertTrue(engines.made.last?.hasTap == true)
        _ = harness.recorder.stop()
        finishTake(harness, hardware: hardware)
    }

    private func assertStartFails(_ harness: DirectCaptureHarness, line: UInt = #line) async {
        let box = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { box.set($0) }
        await assertEventually({ box.report != nil }, "the start did not answer", timeout: 10)
        guard case .failure? = box.report?.result else {
            return XCTFail("the take started", line: line)
        }
    }

    func testEnginesThatCostSecondsReachTheTimeLimit() async throws {
        let clock = ManualClock()
        let engines = MadeEngines { _, engine in
            engine.onSelect = { clock.advance(1.9) }
            engine.refuseTaps()
        }
        let (hardware, harness) = onlyAirPods(engines, clock: clock)
        harness.warm()
        let pressed = clock.now()
        await assertStartFails(harness)
        XCTAssertEqual(engines.made.count, 3, "6 s hold three engines of 1.9 s and no fourth")
        XCTAssertEqual(clock.now() - pressed, CaptureSession.openSeconds, accuracy: 0.5)
        finishTake(harness, hardware: hardware)
    }

    func testARateThatNeverHoldsStillIsNotWaitedForPastTheLimit() async throws {
        let clock = ManualClock()
        let pauses = Pauses()
        let engines = MadeEngines { _, engine in engine.refuseTaps() }
        // The engine reports 48 kHz, so the first read agrees and the tap is
        // asked; from the first wait on the rate changes at every read.
        let (hardware, harness) = onlyAirPods(
            engines, clock: clock, enginePause: { pauses.pause() },
            device: Device({
                // It holds still after 2,000 reads, far past the limit, so
                // that a wait without one still returns.
                pauses.count == 0 ? 48_000
                    : (pauses.count > 2_000 || pauses.count % 2 == 0 ? 24_000 : 16_000)
            })
        )
        harness.warm()
        let pressed = clock.now()
        await assertStartFails(harness)
        XCTAssertEqual(engines.made.count, 1, "an engine was made while the rate moved")
        XCTAssertEqual(clock.now() - pressed, CaptureSession.openSeconds, accuracy: 0.1)
        finishTake(harness, hardware: hardware)
    }

    func testARaiseFromTheInputNodeIsLogged() async throws {
        let engines = MadeEngines { _, engine in engine.raiseOnNextFormatRead() }
        let (hardware, harness) = onlyAirPods(engines)
        harness.warm()
        await assertStartFails(harness)
        XCTAssertEqual(harness.log.fields(of: "capture.engine.raised").count, 1)
        finishTake(harness, hardware: hardware)
    }

    func testANewEngineThatCannotSelectTheMicrophoneIsNotTapped() async throws {
        let engines = MadeEngines { _, _ in }
        var failures: [String] = []
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        let (hardware, harness, word) = try await rebuildRefused(
            engines, clock: clock, scheduler: scheduler
        ) { _, engine in engine.refuseSelection() }
        harness.recorder.onFailure = { failures.append($0) }
        await assertEventually({ scheduler.count > 0 }, "the lost input got no deadline")
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertEqual(engines.tapAttempts, 2, "an engine on another device was tapped")
        clock.advance(2.1)
        scheduler.fireNext()
        await assertEventually({ !failures.isEmpty }, "the take did not end at its deadline")
        XCTAssertEqual(failures, ["The chosen microphone is no longer available."])
        XCTAssertEqual(harness.recorder.stop().samples, try pcm16(word))
        finishTake(harness, hardware: hardware)
    }

    func testATakeStoppedWhileItsNewEngineIsMadeTapsNothing() async throws {
        let pauses = Pauses(holding: 1)
        let engines = MadeEngines { _, _ in }
        let (hardware, harness) = onlyAirPods(engines)
        harness.warm()
        _ = try await startChosen(harness)
        let word = speech(4_800)
        engines.made[0].feed(word)
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio arrived")
        engines.reconfigure { _, engine in engine.onSelect = { pauses.pause() } }
        engines.made[0].refuseTaps()
        engines.made[0].setFormat(rate: 24_000)
        postChange(engines.made[0])
        await assertEventually({ pauses.count == 1 }, "no new engine was being made")
        let claim = try XCTUnwrap(harness.recorder.claimStop())
        pauses.letGo()
        guard case .drained(let recording) = await claim.result else {
            return XCTFail("the claimed stop was not drained")
        }
        XCTAssertEqual(recording.samples, try pcm16(word))
        XCTAssertEqual(engines.made.count, 2)
        XCTAssertEqual(engines.made.last?.tapAttempts, 0, "an ended take was tapped")
        finishTake(harness, hardware: hardware)
    }

    func testAnOpenForACancelledTakeAsksNoOtherEngineAndSaysNothing() async throws {
        let pauses = Pauses(holding: 1)
        let engines = MadeEngines { _, engine in engine.refuseTaps() }
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(
            hardware: hardware, makeEngine: { engines.next() }, enginePause: { pauses.pause() }
        )
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        await assertEventually({ pauses.count == 1 }, "the chosen input was not being opened")
        _ = harness.recorder.stop()
        pauses.letGo()
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertEqual(engines.made.count, 1, "an ended take made another engine")
        XCTAssertEqual(pauses.count, 1)
        XCTAssertTrue(harness.log.fields(of: "capture.engine.raised").isEmpty)
        XCTAssertTrue(failures.isEmpty, "an ended take messaged the person: \(failures)")
        finishTake(harness, hardware: hardware)
    }

    func testAStartCancelledWhileItsEngineIsRefusedAsksNoOtherEngine() async throws {
        let pauses = Pauses(holding: 1)
        let engines = MadeEngines { _, engine in engine.refuseTaps() }
        let (hardware, harness) = onlyAirPods(engines, enginePause: { pauses.pause() })
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        let box = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { box.set($0) }
        await assertEventually({ pauses.count == 1 }, "the input was not being opened")
        _ = harness.recorder.stop()
        pauses.letGo()
        await assertEventually({ box.report != nil }, "the start did not answer")
        XCTAssertEqual(engines.made.count, 1, "an ended take made another engine")
        XCTAssertTrue(failures.isEmpty, "an ended take messaged the person: \(failures)")
        finishTake(harness, hardware: hardware)
    }

    func testARebuildForAStoppedTakeAsksNoOtherEngineAndKeepsItsWords() async throws {
        let pauses = Pauses(holding: 1)
        let engines = MadeEngines { _, _ in }
        let (hardware, harness) = onlyAirPods(engines, enginePause: { pauses.pause() })
        harness.warm()
        var failures: [String] = []
        harness.recorder.onFailure = { failures.append($0) }
        _ = try await startChosen(harness)
        let word = speech(4_800)
        engines.made[0].feed(word)
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio arrived")
        engines.made[0].refuseTaps()
        engines.made[0].setFormat(rate: 24_000)
        postChange(engines.made[0])
        await assertEventually({ pauses.count == 1 }, "the input was not being rebuilt")
        let claim = try XCTUnwrap(harness.recorder.claimStop())
        pauses.letGo()
        guard case .drained(let recording) = await claim.result else {
            return XCTFail("the claimed stop was not drained")
        }
        XCTAssertEqual(recording.samples, try pcm16(word))
        XCTAssertEqual(engines.made.count, 1, "an ended take made another engine")
        XCTAssertTrue(failures.isEmpty, "an ended take messaged the person: \(failures)")
        finishTake(harness, hardware: hardware)
    }

    /// The built-in microphone's engine compares formats itself when it starts,
    /// and dropping it for a rate would keep the standby borrowed.
    func testARateThatDisagreesWithTheStandbyEngineKeepsItForThisTakeAndTheNext() async throws {
        let hardware = FakeAudioHardware()
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(hardware: hardware, deviceRate: { _ in 24_000 })
        harness.warm()
        for take in 1...2 {
            let box = ReportBox()
            harness.recorder.start(deviceUID: "builtin-mic") { box.set($0) }
            await assertEventually({ box.report != nil }, "take \(take) did not answer")
            XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct, "take \(take)")
            _ = harness.recorder.stop()
            harness.recorder.drainForDirectCaptureTests()
            harness.standby.flush()
            XCTAssertTrue(harness.standby.debugIsReady, "take \(take) kept the standby")
        }
        XCTAssertEqual(harness.fallback.startCount, 0)
        finishTake(harness, hardware: hardware)
    }

    func testAnEngineThatIsDroppedIsLetGo() async throws {
        let engines = MadeEngines { index, engine in
            if index == 0 { engine.refuseTaps() }
        }
        let (hardware, harness) = onlyAirPods(engines)
        harness.warm()
        _ = try await startChosen(harness)
        guard engines.made.count == 2 else { return XCTFail("\(engines.made.count) engines") }
        XCTAssertEqual(engines.made[0].resetCount, 1, "the engine refused at the open")
        engines.made[1].refuseTaps()
        engines.made[1].setFormat(rate: 24_000)
        postChange(engines.made[1])
        await assertEventually(
            { engines.made.count == 3 && engines.made[2].startCount == 1 },
            "the take did not restart"
        )
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertEqual(engines.made[1].resetCount, 1, "the engine refused in the rebuild")
        _ = harness.recorder.stop()
        finishTake(harness, hardware: hardware)
    }

    /// The rate moves at every read, so the rebuild reaches its limit without a
    /// tap ever being asked. The chosen input still gets its deadline.
    func testAChosenRebuildThatNeverGetsToATapStillExpires() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let clock = ManualClock()
        let scheduler = RecoveryScheduler()
        let pauses = Pauses()
        let moving = BoolBox()
        let engines = MadeEngines { _, _ in }
        let hardware = airPodsHardware(.explicit)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(
            hardware: hardware, now: clock.now,
            scheduleRecovery: { scheduler.schedule($0, $1) },
            makeEngine: { engines.next() },
            enginePause: {
                pauses.pause()
                clock.advance(0.02)
            },
            deviceRate: { uid in
                guard uid == "airpods", moving.get else { return nil }
                return pauses.count % 2 == 0 ? 24_000 : 16_000
            }
        )
        harness.warm()
        _ = try await startChosen(harness)
        await assertEventually(
            { engines.made.first?.startCount == 1 }, "the chosen input did not open"
        )
        harness.recorder.drainForDirectCaptureTests()
        moving.set(true)
        engines.made[0].stop()
        postChange(engines.made[0])
        await assertEventually({ scheduler.count == 1 }, "the chosen input got no deadline")
        XCTAssertEqual(engines.tapAttempts, 1, "only the open asked for a tap")
        clock.advance(2.1)
        scheduler.fireNext()
        await assertEventually(
            { (try? self.handoverLines(at: url))?.isEmpty == false },
            "the chosen input did not expire"
        )
        XCTAssertEqual(try handoverLines(at: url).first?["outcome"] as? String, "failed")
        _ = harness.recorder.stop()
        finishTake(harness, hardware: hardware)
    }
}

import AVFoundation
import AudioToolbox
import CoreAudio
import DotCore
import Foundation
import XCTest
@testable import Dot

/// The two AirPods takes of 2026-12-29, as a fake device and stale engine
/// factory. Selecting the headset moves its device stream format from 48 kHz to
/// 24 kHz; each new `AVAudioEngine` still reports 48 kHz from the default
/// device it was initialised on.
@MainActor
final class AirPodsTakeOverTests: XCTestCase {
    private enum TakeScenario {
        /// Take 1: a stale engine raises, then another engine opens and stays
        /// silent, and the handover ends as `silent`.
        case silentOpen
        /// Take 2: taps keep raising the format mismatch until the 6 s limit.
        case failedAtDeadline
    }

    private final class StaleEngines: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [SimpleCaptureEngine] = []
        private let scenario: TakeScenario
        private let onSelect: @Sendable () -> Void

        init(scenario: TakeScenario, onSelect: @escaping @Sendable () -> Void) {
            self.scenario = scenario
            self.onSelect = onSelect
        }

        func next() -> CaptureEngine {
            lock.lock()
            let index = made.count
            let engine = SimpleCaptureEngine(rate: 48_000)
            engine.onSelect = onSelect
            switch scenario {
            case .silentOpen:
                if index == 1 { engine.refuseTaps() }
            case .failedAtDeadline:
                engine.refuseTaps()
            }
            made.append(engine)
            lock.unlock()
            return engine
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return made.count
        }
    }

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

    private func airPodsHardware() -> FakeAudioHardware {
        let hardware = FakeAudioHardware()
        hardware.setDevice(FakeAudioDevice(
            id: 2,
            uid: "airpods",
            alive: true,
            transport: kAudioDeviceTransportTypeBluetooth,
            streams: [202],
            formats: [202: FakeAudioHardware.floatFormat(rate: 48_000)]
        ))
        hardware.formatOnSelection[2] = FakeAudioHardware.floatFormat(rate: 24_000)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        return hardware
    }

    private func tone(frequency: Double, frames: Int, rate: Double, amplitude: Float) -> [Float] {
        var samples = [Float](repeating: 0, count: frames)
        for frame in 0..<frames {
            samples[frame] = amplitude
                * Float(sin(2 * Double.pi * frequency * Double(frame) / rate))
        }
        return samples
    }

    /// Positive-going zero crossings per second of a 16 kHz decoded segment.
    private func pitch(of samples: [Int16]) -> Double {
        guard samples.count > 100 else { return 0 }
        let mean = Double(samples.reduce(0, +)) / Double(samples.count)
        var crossings = 0
        for index in 1..<samples.count {
            if Double(samples[index - 1]) <= mean, Double(samples[index]) > mean {
                crossings += 1
            }
        }
        return Double(crossings) * Double(WAVSpec.sampleRate) / Double(samples.count)
    }

    private func zeroingFirst30ms(_ samples: [Float], rate: Double = 48_000) -> [Float] {
        var result = samples
        let frames = Int((rate * 0.03).rounded())
        for index in 0..<min(result.count, frames) { result[index] = 0 }
        return result
    }

    private func pcm16(_ samples: [Float], rate: Double) throws -> [Int16] {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false
        ))
        let resampler = try Resampler(inputFormat: format)
        var result = try resampler.convert(monoSamples: samples, sampleRate: rate)
        result.append(contentsOf: try resampler.flush())
        return result
    }

    private func directChosenFactory(_ hardware: FakeAudioHardware)
        -> (@Sendable (String?) -> CaptureEngine?) {
        { uid in
            guard let uid, let target = DirectChosenTarget.resolve(hardware: hardware, uid: uid)
            else { return nil }
            return DirectChosenEngine(hardware: hardware, target: target)
        }
    }

    private func startChosen(_ harness: DirectCaptureHarness) async throws {
        let box = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { box.set($0) }
        await assertEventually({ box.report != nil }, "the start did not answer")
        guard case .success? = box.report?.result else {
            throw RecorderError.engineFailed("the start failed")
        }
    }

    /// Plays both devices until the take has moved, the chosen one with `word`
    /// and a pause again and again: a headset does not fall silent for good
    /// when its start is slow.
    private func pumpUntilMoved(
        _ harness: DirectCaptureHarness,
        _ hardware: FakeAudioHardware,
        _ url: URL,
        repeating word: [Float] = []
    ) async {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if warningLines(at: url, event: "handover").last?["outcome"] as? String == "moved" {
                return
            }
            if !word.isEmpty {
                hardware.emitRunning(word, to: 2)
                hardware.emitRunning([Float](repeating: 0, count: word.count), to: 2)
            }
            hardware.emitRunning([Float](repeating: 0, count: 4_800), to: 1)
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(
            warningLines(at: url, event: "handover").last?["outcome"] as? String,
            "moved", "the take did not move"
        )
    }

    private func finish(_ harness: DirectCaptureHarness, _ hardware: FakeAudioHardware) {
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    func testOnlyBluetoothSingleStreamNativePCMTakesTheDirectPath() throws {
        let hardware = FakeAudioHardware()
        let pcm = FakeAudioHardware.floatFormat(rate: 48_000)
        var bigEndian = pcm
        bigEndian.mFormatFlags |= kAudioFormatFlagIsBigEndian
        func add(
            id: AudioDeviceID,
            uid: String,
            transport: UInt32,
            streams: Int = 1,
            format: AudioStreamBasicDescription = pcm
        ) {
            let ids: [AudioStreamID] = (200..<(200 + streams)).map { AudioStreamID($0) }
            hardware.setDevice(FakeAudioDevice(
                id: id, uid: uid, alive: true, transport: transport,
                streams: ids, formats: Dictionary(uniqueKeysWithValues: ids.map { ($0, format) })
            ))
        }
        add(id: 2, uid: "airpods", transport: kAudioDeviceTransportTypeBluetooth)
        add(id: 3, uid: "airpods-le", transport: kAudioDeviceTransportTypeBluetoothLE)
        add(id: 4, uid: "usb", transport: kAudioDeviceTransportTypeUSB)
        add(id: 5, uid: "iphone", transport: kAudioDeviceTransportTypeAggregate)
        add(id: 6, uid: "multi", transport: kAudioDeviceTransportTypeBluetooth, streams: 2)
        add(id: 7, uid: "big", transport: kAudioDeviceTransportTypeBluetooth, format: bigEndian)

        XCTAssertNotNil(DirectChosenTarget.resolve(hardware: hardware, uid: "airpods"))
        XCTAssertNotNil(DirectChosenTarget.resolve(hardware: hardware, uid: "airpods-le"))
        XCTAssertNil(DirectChosenTarget.resolve(hardware: hardware, uid: "missing"))
        XCTAssertNil(DirectChosenTarget.resolve(hardware: hardware, uid: "usb"))
        XCTAssertNil(DirectChosenTarget.resolve(hardware: hardware, uid: "iphone"))
        XCTAssertNil(DirectChosenTarget.resolve(hardware: hardware, uid: "multi"))
        XCTAssertNil(DirectChosenTarget.resolve(hardware: hardware, uid: "big"))
        XCTAssertNil(DirectChosenEngine.live(uid: nil))
        XCTAssertNil(DirectChosenEngine.live(uid: "usb"))
    }

    func testAirPodsThatSwitchTo24kHzOnSelectionAreOpenedOnTheDirectPath() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        let selected = ReportBoxFlag()
        let stale = StaleEngines(scenario: .silentOpen) { selected.set() }
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeEngine: { stale.next() },
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { uid in
                guard uid == "airpods" else { return 48_000 }
                return hardware.deviceForTesting(2)?.formats[202]?.mSampleRate ?? 48_000
            }
        )
        harness.warm()
        try await startChosen(harness)
        await assertEventually(
            { hardware.startCount >= 2 }, "the chosen input did not start its IOProc"
        )
        harness.recorder.drainForDirectCaptureTests()
        let prefix = tone(frequency: 440, frames: 4_800, rate: 48_000, amplitude: 0.003)
        let builtInWord = tone(frequency: 440, frames: 14_400, rate: 48_000, amplitude: 0.003)
        let tail = [Float](repeating: 0, count: 14_400)
        let chosenWord = tone(frequency: 1_000, frames: 7_200, rate: 24_000, amplitude: 0.03)
        let chosenQuiet = [Float](repeating: 0, count: 7_200)
        hardware.emitRunning(chosenWord, to: 2)
        hardware.emitRunning(chosenQuiet, to: 2)
        hardware.emitRunning(prefix + builtInWord + tail, to: 1)
        await pumpUntilMoved(harness, hardware, url)
        hardware.emitRunning(chosenWord, to: 2)
        harness.recorder.drainForDirectCaptureTests()
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.deviceUID, "airpods")
        let beforeMove = try pcm16(
            zeroingFirst30ms([Float](repeating: 0, count: 64) + prefix + builtInWord),
            rate: 48_000
        )
        XCTAssertTrue(
            recording.samples.starts(with: beforeMove),
            "the built-in samples were not kept"
        )
        let tailSamples = recording.samples.dropFirst(beforeMove.count)
        XCTAssertGreaterThan(
            tailSamples.map { Int(abs(Int($0))) }.max() ?? 0, 500,
            "no sound from the chosen input reached the take"
        )
        XCTAssertEqual(
            pitch(of: Array(recording.deviceSamples.drop(while: { abs(Int($0)) < 50 }))),
            1_000, accuracy: 40
        )
        XCTAssertEqual(stale.count, 0, "the stale AVAudioEngine layer was used")
        let raised = harness.log.fields(of: "capture.engine.raised")
        XCTAssertTrue(raised.allSatisfy { field(in: $0, "exception") != "DotStaleFormat" })
        XCTAssertTrue(raised.allSatisfy {
            !(field(in: $0, "reason") ?? "").contains("format mismatch")
        })
        let handover = warningLines(at: url, event: "handover")
        XCTAssertEqual(handover.last?["outcome"] as? String, "moved")
        finish(harness, hardware)
    }

    /// The opening in the owner's log: 48 kHz at selection, 24 kHz only 0.5 s
    /// and 1.1 s after AudioDeviceStart, first callback after 1.2 s, exact zeros
    /// first, then a 1 kHz tone. The change arrives through the format listener.
    func testAFormatChangeBeforeTheFirstCallbackRebuildsAndKeepsPitch() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        hardware.formatOnIOProcStart[2] = FakeAudioHardware.floatFormat(rate: 24_000)
        hardware.formatOnIOProcStartDelay = 0.5
        hardware.triggerFormatListenersOnChange = true
        hardware.autoEmitFrames = 0
        hardware.autoEmitSamples = [Float](repeating: 0, count: 2_400)
            + tone(frequency: 1_000, frames: 4_800, rate: 24_000, amplitude: 0.03)
        hardware.autoEmitDelay = 1.1
        hardware.autoEmitRepeat = true
        let selected = ReportBoxFlag()
        let stale = StaleEngines(scenario: .silentOpen) { selected.set() }
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeEngine: { stale.next() },
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { uid in
                guard uid == "airpods" else { return 48_000 }
                return hardware.deviceForTesting(2)?.formats[202]?.mSampleRate ?? 48_000
            }
        )
        harness.warm()
        let openedAt = Date()
        try await startChosen(harness)
        let openedAfter = Date().timeIntervalSince(openedAt)
        XCTAssertGreaterThan(openedAfter, 0.9, "the opening did not wait for the slow callback")
        XCTAssertEqual(hardware.deviceForTesting(2)?.formats[202]?.mSampleRate, 24_000)
        let restarts = warningLines(at: url, event: "capture.chosen.restart")
        XCTAssertEqual(restarts.count, 1, "one restart was expected")
        XCTAssertEqual(restarts.first?["reason"] as? String, "format_changed")
        let waited = restarts.first?["waited_ms"] as? Int ?? 0
        XCTAssertGreaterThanOrEqual(waited, 400)
        XCTAssertLessThan(waited, 1_000)
        XCTAssertTrue(harness.log.fields(of: "capture.engine.raised")
            .allSatisfy { field(in: $0, "exception") != "DotChosenNoSamples" })
        await assertEventually(
            { [self] in warningLines(at: url, event: "audio.tap").last?["rate"] as? Int == 24_000 },
            "the converter did not rebuild at 24 kHz"
        )
        let chosenTone = tone(frequency: 1_000, frames: 9_600, rate: 24_000, amplitude: 0.03)
        let chosenQuiet = [Float](repeating: 0, count: 9_600)
        let moveDeadline = Date().addingTimeInterval(8)
        while Date() < moveDeadline,
              warningLines(at: url, event: "handover").last?["outcome"] as? String != "moved" {
            hardware.emitRunning(chosenTone, to: 2)
            hardware.emitRunning([Float](repeating: 0, count: 4_800), to: 1)
            try? await Task.sleep(for: .milliseconds(20))
        }
        hardware.emitRunning(chosenTone, to: 2)
        hardware.emitRunning(chosenQuiet, to: 2)
        harness.recorder.drainForDirectCaptureTests()
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.deviceUID, "airpods")
        XCTAssertGreaterThan(
            recording.deviceSamples.map { Int(abs(Int($0))) }.max() ?? 0, 500,
            "no sound from the chosen input reached the take"
        )
        XCTAssertEqual(pitch(of: recording.deviceSamples), 1_000, accuracy: 40)
        XCTAssertTrue(
            warningLines(at: url, event: "recorder.convert.failed").isEmpty,
            "a block reached the converter at the wrong rate"
        )
        finish(harness, hardware)
    }

    /// The same rate change in the middle of a take, raised by the format
    /// listener and not by a posted AVAudioEngineConfigurationChange.
    func testAFormatChangeMidTakeFromTheListenerRebuildsAndKeepsPitch() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        hardware.removeDevice(1)
        hardware.triggerFormatListenersOnChange = true
        hardware.formatOnIOProcStart[2] = FakeAudioHardware.floatFormat(rate: 24_000)
        hardware.formatOnIOProcStartDelay = 0.5
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { _ in hardware.deviceForTesting(2)?.formats[202]?.mSampleRate ?? 24_000 }
        )
        harness.warm()
        try await startChosen(harness)
        let first = tone(frequency: 1_000, frames: 4_800, rate: 48_000, amplitude: 0.03)
        hardware.emitRunning(first, to: 2)
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no first word")
        // The delayed formatOnIOProcStart fires the format listeners at 0.5 s.
        await assertEventually(
            { hardware.deviceForTesting(2)?.formats[202]?.mSampleRate == 24_000 },
            "the device did not change to 24 kHz",
            timeout: 3
        )
        await assertEventually(
            { [self] in warningLines(at: url, event: "recorder.format.changed")
                .last?["to"] as? Double == 24_000 },
            "the converter did not rebuild at 24 kHz"
        )
        let second = tone(frequency: 1_000, frames: 4_800, rate: 24_000, amplitude: 0.03)
        let firstCount = try pcm16([Float](repeating: 0, count: 64) + first, rate: 48_000).count
        let soundDeadline = Date().addingTimeInterval(5)
        while Date() < soundDeadline, harness.recorder.sampleCount <= firstCount + 1_000 {
            hardware.emitRunning(second, to: 2)
            try? await Task.sleep(for: .milliseconds(20))
        }
        await assertEventually(
            { harness.recorder.sampleCount > firstCount + 1_000 },
            "no sound after the rate change"
        )
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertTrue(
            harness.log.fields(of: "capture.engine.raised")
                .allSatisfy { field(in: $0, "exception") != "DotStaleFormat" }
        )
        let actual = harness.recorder.stop().samples
        let firstOnly = try pcm16([Float](repeating: 0, count: 64) + first, rate: 48_000)
        let secondOnly = try pcm16(second, rate: 24_000)
        XCTAssertTrue(
            actual.starts(with: Array(firstOnly.prefix(1_500))),
            "the samples before the rate change were lost"
        )
        XCTAssertEqual(actual.count, firstOnly.count + secondOnly.count, accuracy: 60)
        XCTAssertEqual(pitch(of: Array(actual.prefix(firstOnly.count))), 1_000, accuracy: 40)
        XCTAssertEqual(pitch(of: Array(actual.suffix(secondOnly.count))), 1_000, accuracy: 40)
        XCTAssertEqual(warningLines(at: url, event: "capture.chosen.restart").count, 1)
        finish(harness, hardware)
    }

    /// Exact zeros are callbacks, not sound: they keep the IOProc alive past
    /// 3 s without a restart, and the handover waits for real sound.
    func testExactZerosAreCallbacksButNotSound() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let selected = ReportBoxFlag()
        let stale = StaleEngines(scenario: .silentOpen) { selected.set() }
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeEngine: { stale.next() },
            makeChosenEngine: directChosenFactory(hardware)
        )
        harness.warm()
        try await startChosen(harness)
        try? await Task.sleep(for: .milliseconds(600))
        _ = harness.recorder.stop()
        let handover = warningLines(at: url, event: "handover").last
        XCTAssertEqual(handover?["outcome"] as? String, "silent")
        XCTAssertEqual(handover?["next_sound_ms"] as? Int, 0)
        XCTAssertEqual(handover?["next_quiet_ms"] as? Int, 0)
        XCTAssertEqual(warningLines(at: url, event: "capture.chosen.restart").count, 0)
        XCTAssertTrue(harness.log.fields(of: "capture.engine.raised").isEmpty)
        XCTAssertGreaterThanOrEqual(hardware.startCount, 2)
        finish(harness, hardware)
    }

    /// A start with no callback at all restarts after 3 s, logged with the time
    /// waited, and the next start is allowed to finish inside the 6 s limit.
    func testThreeSecondsWithoutACallbackRestartsAndLogsTheWaitedTime() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        hardware.silentStarts[2] = 1
        hardware.suppressFirstStarts(1, device: 2)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let selected = ReportBoxFlag()
        let stale = StaleEngines(scenario: .silentOpen) { selected.set() }
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeEngine: { stale.next() },
            makeChosenEngine: directChosenFactory(hardware)
        )
        harness.warm()
        try await startChosen(harness)
        await assertEventually({ hardware.startCount >= 3 }, "the silent opening was not retried")
        let restarts = warningLines(at: url, event: "capture.chosen.restart")
        XCTAssertEqual(restarts.count, 1)
        XCTAssertEqual(restarts.first?["reason"] as? String, "no_callback")
        XCTAssertGreaterThanOrEqual(restarts.first?["waited_ms"] as? Int ?? 0, 2_900)
        await pumpUntilMoved(
            harness, hardware, url,
            repeating: tone(frequency: 1_000, frames: 7_200, rate: 24_000, amplitude: 0.03)
        )
        _ = harness.recorder.stop()
        finish(harness, hardware)
    }

    func testAChosenInputThatNeverDeliversASampleFailsWithinSixSeconds() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.silentStarts[2] = 100
        hardware.suppressFirstStarts(100, device: 2)
        let selected = ReportBoxFlag()
        let stale = StaleEngines(scenario: .failedAtDeadline) { selected.set() }
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeEngine: { stale.next() },
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { uid in
                guard uid == "airpods" else { return 48_000 }
                return hardware.deviceForTesting(2)?.formats[202]?.mSampleRate ?? 48_000
            }
        )
        harness.warm()
        try await startChosen(harness)
        await assertEventually(
            { [self] in warningLines(at: url, event: "handover").last?["outcome"] as? String == "failed" },
            "the silent device did not fail",
            timeout: 10
        )
        let restarts = warningLines(at: url, event: "capture.chosen.restart")
        XCTAssertGreaterThan(restarts.count, 0, "no restart was logged")
        XCTAssertTrue(restarts.allSatisfy { ($0["waited_ms"] as? Int ?? 0) >= 2_900 })
        let word = tone(frequency: 440, frames: 4_800, rate: 48_000, amplitude: 0.03)
        hardware.emitRunning(word, to: 1)
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no built-in audio")
        harness.recorder.drainForDirectCaptureTests()
        let expected = try pcm16(
            zeroingFirst30ms([Float](repeating: 0, count: 64) + word), rate: 48_000
        )
        XCTAssertTrue(harness.recorder.stop().samples == expected, "the taken samples differ")
        finish(harness, hardware)
    }

    func testALostChosenDeviceEndsTheTakeAsALostInput() async throws {
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        hardware.removeDevice(1)
        let failureBox = FailureBox()
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { _ in 24_000 }
        )
        harness.recorder.onFailure = { failureBox.set($0) }
        harness.warm()
        try await startChosen(harness)
        hardware.emitRunning(
            tone(frequency: 1_000, frames: 4_800, rate: 48_000, amplitude: 0.03), to: 2
        )
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no chosen audio")
        hardware.updateDevice(2) { $0.alive = false }
        hardware.trigger(.deviceAlive(2))
        await assertEventually(
            { failureBox.message == "The microphone was disconnected." },
            "the lost device did not end the take as a lost input"
        )
        _ = harness.recorder.stop()
        finish(harness, hardware)
    }

    func testAnIntegerPCMHeadsetIsConvertedBeforeItReachesTheTake() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        hardware.updateDevice(2) {
            $0.formats[202] = FakeAudioHardware.int16Format(rate: 24_000, channels: 1)
        }
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { $0 == "airpods" ? 24_000 : 48_000 }
        )
        harness.warm()
        try await startChosen(harness)
        await assertEventually({ hardware.startCount >= 2 }, "the chosen input did not start")
        let floatWord = tone(frequency: 440, frames: 7_200, rate: 24_000, amplitude: 0.03)
        let intWord = floatWord.map { Int16(clamping: Int(($0 * 32_768).rounded())) }
        hardware.emitInt16(intWord, to: 2)
        hardware.emitRunning([Float](repeating: 0, count: 4_800), to: 1)
        hardware.emitRunning(
            tone(frequency: 440, frames: 14_400, rate: 48_000, amplitude: 0.003), to: 1
        )
        await pumpUntilMoved(harness, hardware, url)
        hardware.emitInt16(intWord, to: 2)
        harness.recorder.drainForDirectCaptureTests()
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.deviceUID, "airpods")
        let expected = try pcm16(floatWord, rate: 24_000)
        let tail = recording.samples.dropFirst(max(0, recording.samples.count - expected.count))
        XCTAssertGreaterThan(tail.map { Int(abs(Int($0))) }.max() ?? 0, 500, "no converted sound reached the take")
        XCTAssertLessThanOrEqual(tail.map { Int(abs(Int($0))) }.max() ?? 0, 1_100, "the integer samples were not scaled")
        XCTAssertEqual(tail.count, expected.count, accuracy: 5)
        finish(harness, hardware)
    }

    func testAnEndedTakeDoesNotOpenTheChosenInputFurther() async throws {
        let hardware = airPodsHardware()
        let gate = DispatchSemaphore(value: 0)
        hardware.holdStart(on: gate)
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { $0 == "airpods" ? 24_000 : 48_000 }
        )
        harness.warm()
        harness.recorder.start(deviceUID: "airpods") { _ in }
        await assertEventually(
            { hardware.startAttempts >= 2 }, "the chosen input did not try to open"
        )
        _ = harness.recorder.stop()
        gate.signal()
        harness.recorder.drainForDirectCaptureTests()
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(hardware.startCount, 2, "an ended take started another IOProc")
        XCTAssertTrue(harness.log.fields(of: "capture.engine.raised").isEmpty)
        harness.standby.flush()
        harness.finish()
    }

    func testAFormatFlipBetweenTheTapAndTheStartDropsThatEngineAndReadsAgain() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { _ in hardware.deviceForTesting(2)?.formats[202]?.mSampleRate ?? 48_000 }
        )
        harness.warm()
        let formatReads = HitCounter()
        hardware.onCall = { call in
            guard call == "deviceStreamFormat" else { return }
            formatReads.increment()
            if formatReads.value == 3 {
                hardware.updateDevice(2) {
                    $0.formats[202] = FakeAudioHardware.floatFormat(rate: 24_000)
                }
                hardware.clearOnCall()
            }
        }
        try await startChosen(harness)
        await assertEventually(
            { harness.log.fields(of: "capture.engine.raised").count == 1 },
            "the stale tap was not logged"
        )
        let raised = harness.log.fields(of: "capture.engine.raised")
        guard let first = raised.first else {
            finish(harness, hardware)
            return XCTFail("no engine was dropped")
        }
        XCTAssertEqual(field(in: first, "exception"), "DotStaleFormat")
        XCTAssertEqual(hardware.deviceForTesting(2)?.formats[202]?.mSampleRate, 24_000)
        await assertEventually({ hardware.startCount >= 2 }, "the engine did not open again")
        let word = tone(frequency: 440, frames: 7_200, rate: 24_000, amplitude: 0.03)
        await pumpUntilMoved(harness, hardware, url, repeating: word)
        hardware.emitRunning(word, to: 2)
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertTrue(
            warningLines(at: url, event: "handover").last?["outcome"] as? String == "moved"
        )
        XCTAssertGreaterThan(
            harness.recorder.stop().samples.map { Int(abs(Int($0))) }.max() ?? 0, 500
        )
        finish(harness, hardware)
    }

    func testChosenDeviceListenersAreRemovedOnEveryWayOut() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: directChosenFactory(hardware)
        )
        harness.warm()
        let baseline = hardware.listenerCount
        try await startChosen(harness)
        await assertEventually(
            { hardware.listenerCount >= baseline + 3 },
            "the chosen device's three listeners were not installed"
        )
        hardware.emitRunning(
            tone(frequency: 1_000, frames: 4_800, rate: 48_000, amplitude: 0.03), to: 2
        )
        await assertEventually(
            { [self] in !warningLines(at: url, event: "audio.tap").isEmpty },
            "the chosen tap did not deliver"
        )
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertEqual(hardware.listenerCount, baseline, "listeners stayed after a stop")
        hardware.trigger(.deviceInputStreamFormat(2))
        hardware.trigger(.deviceNominalSampleRate(2))
        hardware.trigger(.deviceAlive(2))
        XCTAssertEqual(
            warningLines(at: url, event: "capture.chosen.restart").count, 0,
            "a released listener still ran"
        )
        finish(harness, hardware)
    }

    /// 48 -> 16 -> 24 kHz inside one rebuild. A pending format that keeps the
    /// oldest change would stamp the ring 16 kHz while the tap is 24 kHz and
    /// drop every block; the take must use the format the device reports now.
    func testSequence48To16To24InsideOneRebuildKeepsSoundAtRightPitch() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        hardware.removeDevice(1)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { _ in hardware.deviceForTesting(2)?.formats[202]?.mSampleRate ?? 48_000 }
        )
        harness.warm()
        try await startChosen(harness)
        let first = tone(frequency: 1_000, frames: 4_800, rate: 48_000, amplitude: 0.03)
        hardware.emitRunning(first, to: 2)
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no first word")

        // The first listener event seals the ring with 16 kHz. On the first
        // format read of the rebuild the device has moved to 24 kHz and says
        // so through the listener as well, inside the same rebuild.
        let reads = HitCounter()
        hardware.onCall = { call in
            guard call == "deviceStreamFormat" else { return }
            reads.increment()
            guard reads.value == 1 else { return }
            hardware.updateDevice(2) { $0.formats[202] = FakeAudioHardware.floatFormat(rate: 24_000) }
            hardware.fireFormatListeners(2)
            hardware.clearOnCall()
        }
        hardware.updateDevice(2) { $0.formats[202] = FakeAudioHardware.floatFormat(rate: 16_000) }
        hardware.triggerSynchronously(.deviceInputStreamFormat(2))
        await assertEventually(
            { [self] in warningLines(at: url, event: "recorder.format.changed")
                .last?["to"] as? Double == 24_000 },
            "the converter did not rebuild at 24 kHz"
        )
        let second = tone(frequency: 1_000, frames: 4_800, rate: 24_000, amplitude: 0.03)
        let firstCount = try pcm16([Float](repeating: 0, count: 64) + first, rate: 48_000).count
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, harness.recorder.sampleCount <= firstCount + 1_000 {
            hardware.emitRunning(second, to: 2)
            try? await Task.sleep(for: .milliseconds(20))
        }
        await assertEventually(
            { harness.recorder.sampleCount > firstCount + 1_000 },
            "the take went silent after the 48 to 16 to 24 kHz sequence"
        )
        harness.recorder.drainForDirectCaptureTests()
        let actual = harness.recorder.stop().samples
        let tail = Array(actual.suffix(max(0, actual.count - firstCount)))
        XCTAssertGreaterThan(tail.map { Int(abs(Int($0))) }.max() ?? 0, 500)
        XCTAssertEqual(pitch(of: tail), 1_000, accuracy: 40)
        finish(harness, hardware)
    }

    /// 24 -> 48 -> 24 kHz before reconcile runs. The ring is sealed on the
    /// first event, so the engine must not report itself as running and the
    /// rebuild must happen even though the format matches again.
    func testChangeThatReturnsToProcessorFormatBeforeReconcileRebuildsAndKeepsPitch() async throws {
        let (_, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection[2] = FakeAudioHardware.floatFormat(rate: 24_000)
        hardware.removeDevice(1)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { _ in hardware.deviceForTesting(2)?.formats[202]?.mSampleRate ?? 24_000 }
        )
        harness.warm()
        try await startChosen(harness)
        let first = tone(frequency: 1_000, frames: 4_800, rate: 24_000, amplitude: 0.03)
        hardware.emitRunning(first, to: 2)
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no first word")
        let startsBefore = hardware.startCount
        // Both events arrive in one main-actor turn, before the observer's
        // reconcile pass can run.
        hardware.updateDevice(2) { $0.formats[202] = FakeAudioHardware.floatFormat(rate: 48_000) }
        hardware.triggerSynchronously(.deviceInputStreamFormat(2))
        hardware.updateDevice(2) { $0.formats[202] = FakeAudioHardware.floatFormat(rate: 24_000) }
        hardware.triggerSynchronously(.deviceInputStreamFormat(2))
        await assertEventually(
            { hardware.startCount > startsBefore },
            "the sealed ring did not force a rebuild"
        )
        let firstCount = try pcm16([Float](repeating: 0, count: 64) + first, rate: 24_000).count
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, harness.recorder.sampleCount <= firstCount + 1_000 {
            hardware.emitRunning(first, to: 2)
            try? await Task.sleep(for: .milliseconds(20))
        }
        await assertEventually(
            { harness.recorder.sampleCount > firstCount + 1_000 },
            "the take went silent after the change returned to 24 kHz"
        )
        harness.recorder.drainForDirectCaptureTests()
        let actual = harness.recorder.stop().samples
        let tail = Array(actual.suffix(max(0, actual.count - firstCount)))
        XCTAssertGreaterThan(tail.map { Int(abs(Int($0))) }.max() ?? 0, 500)
        XCTAssertEqual(pitch(of: tail), 1_000, accuracy: 40)
        finish(harness, hardware)
    }

    /// A format change while a handover candidate's start() is still running,
    /// with the notification posted before its open() returns.
    func testAFormatChangeDuringAHandoverCandidateStartRebuildsTheTap() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { uid in
                guard uid == "airpods" else { return 48_000 }
                return hardware.deviceForTesting(2)?.formats[202]?.mSampleRate ?? 48_000
            }
        )
        harness.warm()
        let box = ReportBox()
        harness.recorder.start(deviceUID: nil) { box.set($0) }
        await assertEventually({ box.report != nil }, "the default take did not answer")
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        // The headset switches rate 0.5 s into its AudioDeviceStart and its
        // first callback arrives at 1.1 s, after open() has begun.
        hardware.formatOnIOProcStart[2] = FakeAudioHardware.floatFormat(rate: 24_000)
        hardware.formatOnIOProcStartDelay = 0.5
        hardware.triggerFormatListenersOnChange = true
        hardware.autoEmitFrames = 0
        hardware.autoEmitDelay = 1.1
        hardware.autoEmitRepeat = true
        hardware.autoEmitSamples = [Float](repeating: 0, count: 2_400)
            + tone(frequency: 1_000, frames: 7_200, rate: 24_000, amplitude: 0.03)
        hardware.setDefaultDevice(2)
        hardware.trigger(.defaultInputDevice)
        let tone24 = tone(frequency: 1_000, frames: 7_200, rate: 24_000, amplitude: 0.03)
        let quiet = [Float](repeating: 0, count: 4_800)
        let moveDeadline = Date().addingTimeInterval(12)
        while Date() < moveDeadline,
              warningLines(at: url, event: "handover").last?["outcome"] as? String != "moved" {
            hardware.emitRunning(quiet, to: 1)
            if hardware.deviceForTesting(2)?.formats[202]?.mSampleRate == 24_000 {
                hardware.emitRunning(tone24, to: 2)
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        hardware.emitRunning(tone24, to: 2)
        harness.recorder.drainForDirectCaptureTests()
        XCTAssertEqual(
            warningLines(at: url, event: "handover").last?["outcome"] as? String,
            "moved", "the handover with a change during start did not move"
        )
        let recording = harness.recorder.stop()
        XCTAssertEqual(recording.deviceUID, "airpods")
        let samples = recording.samples
        let lastLoud = samples.lastIndex { abs(Int($0)) >= 50 } ?? 0
        let tail = Array(samples[max(0, lastLoud - 3_200)...lastLoud])
        XCTAssertGreaterThan(tail.map { Int(abs(Int($0))) }.max() ?? 0, 500)
        XCTAssertEqual(pitch(of: tail), 1_000, accuracy: 40)
        finish(harness, hardware)
    }

    /// On a format change during opening the new IOProc starts before the old
    /// one is stopped, so the microphone never goes idle between rebuilds and
    /// falls back to its music rate.
    func testAFormatChangeDuringOpeningStartsTheNewIOProcBeforeStoppingTheOld() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        hardware.formatOnIOProcStart[2] = FakeAudioHardware.floatFormat(rate: 24_000)
        hardware.formatOnIOProcStartDelay = 0.2
        hardware.triggerFormatListenersOnChange = true
        hardware.autoEmitFrames = 0
        hardware.autoEmitDelay = 0.6
        // The built-in microphone answers inside its limit of 0.5 s. Without it
        // the take drops this opening for a new one.
        hardware.autoEmitDelayByDevice[1] = 0
        hardware.autoEmitRepeat = true
        hardware.autoEmitSamples = [Float](repeating: 0, count: 64)
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { _ in hardware.deviceForTesting(2)?.formats[202]?.mSampleRate ?? 48_000 }
        )
        harness.warm()
        let runningAtRebuild = HitCounter()
        hardware.onCall = { call in
            // Any device's start gets here, so the highest count is the one at
            // the rebuild.
            guard call == "startIOProc",
                  hardware.deviceForTesting(2)?.formats[202]?.mSampleRate == 24_000
            else { return }
            runningAtRebuild.set(max(runningAtRebuild.value, hardware.runningProcCount(for: 2)))
        }
        try await startChosen(harness)
        await assertEventually(
            { runningAtRebuild.value >= 2 },
            "the old IOProc was stopped before the new one started"
        )
        await assertEventually(
            { [self] in !warningLines(at: url, event: "capture.chosen.restart").isEmpty },
            "the format change did not rebuild"
        )
        XCTAssertEqual(
            warningLines(at: url, event: "capture.chosen.restart").first?["reason"] as? String,
            "format_changed"
        )
        let word = tone(frequency: 1_000, frames: 4_800, rate: 24_000, amplitude: 0.03)
        await pumpUntilMoved(harness, hardware, url, repeating: word)
        let moved = harness.recorder.sampleCount
        await assertEventually({
            hardware.emitRunning(word, to: 2)
            return harness.recorder.sampleCount > moved + 8_000
        }, "no sound after the rebuild")
        harness.recorder.drainForDirectCaptureTests()
        let samples = Array(harness.recorder.stop().samples.suffix(3_200))
        XCTAssertEqual(pitch(of: samples), 1_000, accuracy: 40)
        finish(harness, hardware)
    }

    /// The tap keeps the old stamp until the recorder rebuilds its converter;
    /// blocks written under the new format are dropped and logged once per
    /// episode with their count and duration.
    func testMismatchedStampBlocksAreDroppedAndLoggedOncePerEpisode() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.formatOnSelection.removeValue(forKey: 2)
        hardware.autoEmitFrames = 0
        let target = try XCTUnwrap(DirectChosenTarget.resolve(hardware: hardware, uid: "airpods"))
        let engine = DirectChosenEngine(hardware: hardware, target: target)
        let rates = ReportBoxRates()
        try engine.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            rates.add(buffer.format.sampleRate)
        }
        let zeros = [Float](repeating: 0, count: 64)
        let flipped = ReportBoxFlag()
        hardware.onCall = { call in
            guard call == "startIOProc" else { return }
            if !flipped.get {
                flipped.set()
                hardware.updateDevice(2) {
                    $0.formats[202] = FakeAudioHardware.floatFormat(rate: 24_000)
                }
                hardware.fireFormatListeners(2)
            }
            hardware.emitRunning(zeros, to: 2)
        }
        DispatchQueue.global().async { try? engine.start() }
        await assertEventually({ engine.isRunning }, "the direct engine did not start")
        await assertEventually(
            { [self] in warningLines(at: url, event: "capture.chosen.restart").count == 1 },
            "the listener did not rebuild the direct engine"
        )
        let word = tone(frequency: 1_000, frames: 4_800, rate: 24_000, amplitude: 0.03)
        for _ in 0..<4 { hardware.emitRunning(word, to: 2) }
        engine.stop()
        engine.reset()
        let lines = warningLines(at: url, event: "capture.chosen.stamp_drop")
        XCTAssertEqual(lines.count, 1, "the mismatched blocks were not logged as one episode")
        let episode = lines.first
        XCTAssertGreaterThanOrEqual(episode?["blocks"] as? Int ?? 0, 4)
        XCTAssertGreaterThanOrEqual(episode?["ms"] as? Int ?? -1, 0)
        XCTAssertEqual(episode?["block_hz"] as? Double, 24_000)
        XCTAssertEqual(episode?["tap_hz"] as? Double, 48_000)
        XCTAssertEqual(
            warningLines(at: url, event: "capture.chosen.restart").count, 1,
            "the listener did not rebuild the direct engine"
        )
        XCTAssertTrue(rates.all.allSatisfy { $0 == 48_000 }, "a block reached the tap at the wrong rate")
    }

    func testAnOversizedCallbackIsCountedAsDropped() async throws {
        let (url, restore) = try openTempLog()
        defer { restore() }
        let hardware = airPodsHardware()
        hardware.removeDevice(1)
        let harness = DirectCaptureHarness(
            hardware: hardware,
            makeChosenEngine: directChosenFactory(hardware),
            deviceRate: { _ in 24_000 }
        )
        harness.warm()
        try await startChosen(harness)
        // More than half a second at 24 kHz, past the sink's scratch.
        hardware.emitRunning([Float](repeating: 0.01, count: 16_000), to: 2)
        hardware.emitRunning(
            tone(frequency: 1_000, frames: 4_800, rate: 24_000, amplitude: 0.03), to: 2
        )
        await assertEventually({ harness.recorder.sampleCount > 1_000 }, "no sound after the drop")
        _ = harness.recorder.stop()
        let dropped = warningLines(at: url, event: "capture.chosen.ring.dropped")
        XCTAssertEqual(dropped.count, 1, "the oversized callback was not counted as dropped")
        XCTAssertGreaterThanOrEqual(dropped.first?["blocks"] as? Int ?? 0, 1)
        finish(harness, hardware)
    }

    private final class ReportBoxRates: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Double] = []
        func add(_ rate: Double) { lock.lock(); values.append(rate); lock.unlock() }
        var all: [Double] { lock.lock(); defer { lock.unlock() }; return values }
    }

    private final class FailureBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        func set(_ message: String) { lock.lock(); value = message; lock.unlock() }
        var message: String? { lock.lock(); defer { lock.unlock() }; return value }
    }

    private final class ReportBoxFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var get: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func openTempLog() throws -> (url: URL, restore: () -> Void) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-airpods-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(Log.fileName)
        let previous = Log.shared.url
        XCTAssertTrue(Log.shared.openFile(at: url))
        return (url, {
            if let previous { _ = Log.shared.openFile(at: previous) }
            try? FileManager.default.removeItem(at: directory)
        })
    }

    private func field(in line: [String: LogValue], _ key: String) -> String? {
        guard case .string(let value)? = line[key] else { return nil }
        return value
    }

    private func warningLines(at url: URL, event: String) -> [[String: Any]] {
        Log.shared.flush()
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]).flatMap { $0 }
        }.filter { $0["event"] as? String == event }
    }
}

private extension LogValue {
    var intValue: Int? {
        guard case .int(let value) = self else { return nil }
        return value
    }
}

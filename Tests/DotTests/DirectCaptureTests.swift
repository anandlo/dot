import AVFoundation
import AppKit
import AudioToolbox
import CoreAudio
import Darwin
import DotCore
import Foundation
import QuartzCore
import XCTest
@testable import Dot

/// Acceptance checks for the direct microphone path (A1 to A7).
@MainActor
final class DirectCaptureTests: XCTestCase {
    // MARK: - Helpers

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

    private func stringField(_ fields: [String: LogValue], _ key: String) -> String? {
        if case .string(let value)? = fields[key] { return value }
        return nil
    }

    private func intField(_ fields: [String: LogValue], _ key: String) -> Int? {
        if case .int(let value)? = fields[key] { return value }
        return nil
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

    private final class AuthorizationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) { self.value = value }
        func set(_ value: Bool) {
            lock.lock()
            self.value = value
            lock.unlock()
        }
        func get() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    /// A microphone permission answer that records which thread asked and can
    /// take its time like the system question does.
    private final class AuthorizedProbe: @unchecked Sendable {
        private let lock = NSLock()
        private let delay: TimeInterval
        private var mainThreadCalls = 0
        private var calls = 0

        init(delay: TimeInterval) { self.delay = delay }

        func ask() -> Bool {
            let onMain = Thread.isMainThread
            lock.lock()
            calls += 1
            if onMain { mainThreadCalls += 1 }
            lock.unlock()
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            return true
        }

        var askedOnMainThread: Bool {
            lock.lock()
            defer { lock.unlock() }
            return mainThreadCalls > 0
        }

        var askCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }
    }

    private func start(_ harness: DirectCaptureHarness) -> ReportBox {
        let box = ReportBox()
        harness.recorder.start(deviceUID: nil) { box.set($0) }
        return box
    }

    // MARK: - A1

    func testA1APressWithAValidStandbyMakesNoCreateAndWithoutOneMakesOne() async throws {
        // A valid standby was created ahead: the press creates nothing.
        let valid = DirectCaptureHarness()
        valid.hardware.autoEmitFrames = 64
        valid.hardware.autoEmitValue = 0.25
        valid.warm()
        XCTAssertEqual(valid.hardware.createCount, 1, "warm-up did not create the standby IOProc")
        let validBox = start(valid)
        await assertEventually({ validBox.report != nil }, "the start did not answer")
        guard case .success? = validBox.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: validBox.report))")
        }
        XCTAssertEqual(valid.hardware.createCount, 1, "a press with a valid standby created another IOProc")
        let validTiming = try XCTUnwrap(valid.recorder.lastStartTiming)
        XCTAssertEqual(validTiming.backend, .direct)
        XCTAssertEqual(validTiming.standby, .used)
        _ = valid.recorder.stop()
        valid.standby.flush()
        valid.finish()
        XCTAssertEqual(valid.hardware.createCount, valid.hardware.destroyCount, "a valid standby leaked an IOProc")

        // No standby: the press creates exactly one.
        let cold = DirectCaptureHarness()
        cold.hardware.autoEmitFrames = 64
        cold.hardware.autoEmitValue = 0.25
        XCTAssertEqual(cold.hardware.createCount, 0)
        let coldBox = start(cold)
        await assertEventually({ coldBox.report != nil }, "the cold start did not answer")
        guard case .success? = coldBox.report?.result else {
            return XCTFail("the cold direct start failed: \(String(describing: coldBox.report))")
        }
        XCTAssertEqual(cold.hardware.createCount, 1, "a press without a standby did not create exactly one IOProc")
        let coldTiming = try XCTUnwrap(cold.recorder.lastStartTiming)
        XCTAssertEqual(coldTiming.backend, .direct)
        XCTAssertEqual(coldTiming.standby, .missing)
        _ = cold.recorder.stop()
        cold.standby.flush()
        cold.finish()
        XCTAssertEqual(cold.hardware.createCount, cold.hardware.destroyCount, "the press-created IOProc leaked")
    }

    // MARK: - A2

    func testA2NoStartCallBeforeAPressAcrossLaunchWakeRouteAndStop() async throws {
        let harness = DirectCaptureHarness(observesWake: true)
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm()
        harness.standby.flush()
        XCTAssertEqual(harness.hardware.startCount, 0, "warming started IO")

        harness.hardware.trigger(.deviceList)
        harness.standby.flush()
        XCTAssertEqual(harness.hardware.startCount, 0, "a device list change started IO")

        harness.wakeCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        harness.standby.flush()
        XCTAssertEqual(harness.hardware.startCount, 0, "a wake started IO")

        harness.hardware.trigger(.defaultInputDevice)
        harness.standby.flush()
        harness.hardware.trigger(.deviceAlive(1))
        harness.standby.flush()
        harness.hardware.trigger(.deviceStreams(1))
        harness.standby.flush()
        harness.hardware.trigger(.streamVirtualFormat(101))
        harness.standby.flush()
        harness.hardware.trigger(.serviceRestarted)
        harness.standby.flush()
        XCTAssertEqual(harness.hardware.startCount, 0, "a route event started IO")

        harness.recorder.cancel()
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        XCTAssertEqual(harness.hardware.startCount, 0, "a stop without a take started IO")

        let box = start(harness)
        await assertEventually({ box.report != nil }, "the press did not answer")
        XCTAssertEqual(harness.hardware.startCount, 1, "the press did not start IO exactly once")
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
    }

    // MARK: - A3

    /// A deterministic generator for the property test's block sizes and samples.
    private struct LCG {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    private final class FrameSink: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [Float] = []
        func append(_ buffer: AVAudioPCMBuffer) {
            let count = Int(buffer.frameLength)
            guard count > 0, let data = buffer.floatChannelData else { return }
            let channels = Int(buffer.format.channelCount)
            var values: [Float] = []
            values.reserveCapacity(count * channels)
            if buffer.format.isInterleaved {
                let base = data[0]
                for index in 0..<(count * channels) {
                    values.append(base[index])
                }
            } else {
                for frame in 0..<count {
                    for channel in 0..<channels {
                        values.append(data[channel][frame])
                    }
                }
            }
            lock.lock()
            frames.append(contentsOf: values)
            lock.unlock()
        }
        var snapshot: [Float] {
            lock.lock()
            defer { lock.unlock() }
            return frames
        }
    }

    func testA3EverySamplePutIntoTheFakeDeviceReachesTheTapExactlyAndInOrder() async throws {
        let layouts: [(channels: Int, interleaved: Bool, name: String)] = [
            (1, false, "mono planar"),
            (2, true, "stereo interleaved"),
            (2, false, "stereo planar"),
        ]
        let slotFrames = 512
        let slotsHeld = Int(
            (DirectSampleRing.minimumBufferedSeconds * 48_000 / Double(slotFrames)).rounded(.up)
        )
        let boundarySizes = [1, 2, 7, 33, 128, 511, 1024, 2048, 4096, 5000, 8192]
        for layout in layouts {
            let hardware = FakeAudioHardware(format: FakeAudioHardware.floatFormat(
                channels: layout.channels,
                nonInterleaved: !layout.interleaved
            ))
            hardware.bufferRange = AudioValueRange(mMinimum: Double(slotFrames), mMaximum: 8_192)
            let standby = StandbyMicrophone(hardware: hardware, isAuthorized: { true }, observesWake: false)
            standby.warm(configuredUID: nil)
            standby.flush()
            XCTAssertTrue(standby.debugIsReady, "\(layout.name): the standby was not ready")
            let tapFormat = try XCTUnwrap(AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000,
                channels: AVAudioChannelCount(layout.channels),
                interleaved: layout.interleaved
            ))
            var generator = LCG(state: 20_261_223)
            var expectedStarts = 0
            for iteration in 0..<8 {
                var blocks: [[Float]] = []
                var emitted: [Float] = []
                var slotBudget = 0
                for frames in boundarySizes {
                    let needed = (frames + slotFrames - 1) / slotFrames
                    guard slotBudget + needed <= slotsHeld - 40 else { break }
                    var block = [Float](repeating: 0, count: frames * layout.channels)
                    for index in 0..<block.count {
                        let value = Float(Int((generator.next() >> 33) % 2_000) + 1) / 2_048.0
                        block[index] = value
                    }
                    blocks.append(block)
                    emitted.append(contentsOf: block)
                    slotBudget += needed
                }
                while blocks.count < 18 {
                    let frames = 1 + Int(generator.next() % 8_192)
                    let needed = (frames + slotFrames - 1) / slotFrames
                    guard slotBudget + needed <= slotsHeld - 30 else { break }
                    var block = [Float](repeating: 0, count: frames * layout.channels)
                    for index in 0..<block.count {
                        let value = Float(Int((generator.next() >> 33) % 2_000) + 1) / 2_048.0
                        block[index] = value
                    }
                    blocks.append(block)
                    emitted.append(contentsOf: block)
                    slotBudget += needed
                }

                let attempt = standby.beginTake(requestedDeviceUID: nil)
                guard case .direct(let take) = attempt else {
                    return XCTFail("\(layout.name) iteration \(iteration) was not direct: \(attempt)")
                }
                let engine = take.engine
                let sink = FrameSink()
                engine.installTap(onBus: 0, bufferSize: 1024, format: tapFormat) { buffer, _ in
                    sink.append(buffer)
                }
                let result = StartResultBox()
                Task.detached {
                    do {
                        try engine.start()
                        result.set(.success(()))
                    } catch {
                        result.set(.failure(error))
                    }
                }
                expectedStarts += 1
                let started = await waitForStart(hardware, atLeast: expectedStarts)
                XCTAssertTrue(started, "\(layout.name) iteration \(iteration): the fake IOProc never started")
                for block in blocks {
                    hardware.emitRunning(block, channels: layout.channels, interleaved: layout.interleaved)
                }
                let didStart = await waitUntilAsync { result.report != nil }
                XCTAssertTrue(didStart, "\(layout.name) iteration \(iteration): start did not answer")
                guard case .success? = result.report else {
                    return XCTFail("\(layout.name) iteration \(iteration): start failed: \(String(describing: result.report))")
                }
                // Wait for the complete 100 ms blocks the consumer forms on its
                // own; the partial tail is what finishInput then delivers.
                let blockSamples = 4_800 * layout.channels
                let fullBlockSamples = (emitted.count / blockSamples) * blockSamples
                if fullBlockSamples > 0 {
                    _ = await waitUntilAsync(
                        { sink.snapshot.count >= fullBlockSamples },
                        timeout: 20
                    )
                }
                engine.finishInput()
                engine.stop()
                engine.reset()
                standby.flush()
                let expected = zeroingFirst30ms(emitted, rate: 48_000, channels: layout.channels)
                let actual = sink.snapshot
                if actual.count != expected.count {
                    let limit = min(actual.count, expected.count)
                    let firstDiff = zip(actual.prefix(limit), expected.prefix(limit))
                        .enumerated()
                        .first { $0.element.0 != $0.element.1 }?
                        .offset
                    XCTFail(
                        "\(layout.name) iteration \(iteration): got \(actual.count) frames, expected \(expected.count), "
                            + "first mismatch at \(String(describing: firstDiff))"
                    )
                } else if let firstDiff = zip(actual, expected).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset {
                    XCTFail(
                        "\(layout.name) iteration \(iteration): first mismatch at frame \(firstDiff), "
                            + "got \(actual[firstDiff]) expected \(expected[firstDiff])"
                    )
                }
            }
            standby.shutdown()
            XCTAssertEqual(hardware.createCount, hardware.destroyCount, "\(layout.name): leaked an IOProc")
            XCTAssertTrue(hardware.violations.isEmpty, "\(layout.name): \(hardware.violations)")
        }
    }

    private final class StartResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<Void, Error>?
        func set(_ result: Result<Void, Error>) {
            lock.lock()
            value = result
            lock.unlock()
        }
        var report: Result<Void, Error>? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private func waitForStart(_ hardware: FakeAudioHardware, atLeast count: Int) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async {
                continuation.resume(returning: hardware.waitForStart(atLeast: count))
            }
        }
    }

    private func waitUntilAsync(
        _ predicate: @escaping @Sendable () -> Bool,
        timeout: TimeInterval = 5
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() {
            if Date() >= deadline { return false }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 500_000)
        }
        return true
    }

    private func waitForSignal(_ semaphore: DispatchSemaphore, timeout: TimeInterval = 5) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + timeout) == .success)
            }
        }
    }

    /// A synchronous semaphore wait, outside the async context that forbids `wait`.
    private nonisolated static func waitBlocking(
        _ semaphore: DispatchSemaphore,
        timeout: DispatchTime
    ) -> DispatchTimeoutResult {
        semaphore.wait(timeout: timeout)
    }

    private func zeroingFirst30ms(_ samples: [Float], rate: Double, channels: Int = 1) -> [Float] {
        var result = samples
        let frames = Int((rate * 0.03).rounded())
        let count = min(result.count, frames * channels)
        for index in 0..<count { result[index] = 0 }
        return result
    }

    // MARK: - A4

    func testA4EachDirectFailureRunsOnTheFallbackWithOneLogLine() async throws {
        // Unsupported format: built-in, one stream, but not native Float32.
        let formatHarness = DirectCaptureHarness(
            hardware: FakeAudioHardware(format: FakeAudioHardware.int16Format())
        )
        formatHarness.warm()
        XCTAssertEqual(formatHarness.hardware.createCount, 0, "an unsupported format created an IOProc")
        let formatBox = start(formatHarness)
        await assertEventually({ formatBox.report != nil }, "the fallback start did not answer")
        guard case .success? = formatBox.report?.result else {
            return XCTFail("the fallback start failed: \(String(describing: formatBox.report))")
        }
        XCTAssertEqual(formatBox.report?.generation, 1, "the fallback started a second take")
        XCTAssertEqual(formatHarness.recorder.lastStartTiming?.backend, .engine)
        XCTAssertEqual(formatHarness.log.fallbackLines.count, 1, "the unsupported format did not log once")
        if let line = formatHarness.log.fallbackLines.first {
            XCTAssertEqual(stringField(line, "reason"), "unsupported_format")
        }
        XCTAssertEqual(formatHarness.fallback.startCount, 1)
        _ = formatHarness.recorder.stop()
        formatHarness.standby.flush()
        formatHarness.finish()
        XCTAssertEqual(formatHarness.hardware.createCount, formatHarness.hardware.destroyCount)

        // A HAL error from the start.
        let halHarness = DirectCaptureHarness()
        halHarness.hardware.autoEmitFrames = 64
        halHarness.hardware.autoEmitValue = 0.25
        halHarness.hardware.failStart = AudioHALError(operation: "AudioDeviceStart", status: -50)
        halHarness.warm()
        XCTAssertEqual(halHarness.hardware.createCount, 1)
        let halBox = start(halHarness)
        await assertEventually({ halBox.report != nil }, "the HAL error fallback did not answer")
        guard case .success? = halBox.report?.result else {
            return XCTFail("the HAL error fallback failed: \(String(describing: halBox.report))")
        }
        XCTAssertEqual(halBox.report?.generation, 1)
        XCTAssertEqual(halHarness.recorder.lastStartTiming?.backend, .engine)
        XCTAssertEqual(halHarness.log.fallbackLines.count, 1)
        if let line = halHarness.log.fallbackLines.first {
            XCTAssertEqual(stringField(line, "reason"), "hal_error")
            XCTAssertEqual(intField(line, "status"), -50)
        }
        XCTAssertEqual(halHarness.fallback.startCount, 1)
        _ = halHarness.recorder.stop()
        halHarness.standby.flush()
        halHarness.finish()
        XCTAssertEqual(halHarness.hardware.createCount, halHarness.hardware.destroyCount, "the failed IOProc was not destroyed")

        // No callback within 500 ms.
        let silentHarness = DirectCaptureHarness()
        silentHarness.warm()
        let silentBox = start(silentHarness)
        await assertEventually({ silentBox.report != nil }, "the no-callback fallback did not answer")
        guard case .success? = silentBox.report?.result else {
            return XCTFail("the no-callback fallback failed: \(String(describing: silentBox.report))")
        }
        XCTAssertEqual(silentBox.report?.generation, 1)
        XCTAssertEqual(silentHarness.recorder.lastStartTiming?.backend, .engine)
        XCTAssertEqual(silentHarness.log.fallbackLines.count, 1)
        if let line = silentHarness.log.fallbackLines.first {
            XCTAssertEqual(stringField(line, "reason"), "no_callback")
        }
        XCTAssertEqual(silentHarness.fallback.startCount, 1)
        _ = silentHarness.recorder.stop()
        silentHarness.standby.flush()
        silentHarness.finish()
        XCTAssertEqual(silentHarness.hardware.createCount, silentHarness.hardware.destroyCount, "the dead IOProc was not destroyed")
    }

    // MARK: - A5

    private struct TapReading: Equatable {
        let level: Double
        let spectrum: AudioSpectrumFrame
        let bins: [WaveRmsBin]
        let completed: Int
    }

    private final class ReadingBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [TapReading] = []
        func append(_ reading: TapReading) {
            lock.lock()
            items.append(reading)
            lock.unlock()
        }
        var snapshot: [TapReading] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    func testA5SameSignalOnBothEnginesGivesTheSameMeterAndBinsBlockForBlock() async throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let framesPerBlock = 4_800
        let blockCount = 3
        let total = framesPerBlock * blockCount
        var signal = [Float](repeating: 0, count: total)
        for index in 0..<total {
            let time = Double(index) / 48_000.0
            signal[index] = 0.3 * Float(sin(2 * Double.pi * 440 * time))
                + 0.1 * Float(sin(2 * Double.pi * 1_320 * time))
        }
        signal = zeroingFirst30ms(signal, rate: 48_000)

        // The live path: the same 100 ms blocks an AVAudioEngine tap gives.
        var liveReadings: [TapReading] = []
        do {
            let store = AudioSampleStore()
            let processor = AudioTapProcessor(
                resampler: try Resampler(inputFormat: format),
                store: store,
                generation: store.currentGeneration,
                formatLog: TapFormatLog()
            )
            for block in 0..<blockCount {
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(
                    pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(framesPerBlock)
                ))
                buffer.frameLength = AVAudioFrameCount(framesPerBlock)
                let channel = try XCTUnwrap(buffer.floatChannelData?[0])
                let offset = block * framesPerBlock
                for frame in 0..<framesPerBlock { channel[frame] = signal[offset + frame] }
                processor.handle(buffer)
                let bins = processor.takeWaveBins(stream: nil, after: nil)
                liveReadings.append(TapReading(
                    level: processor.level,
                    spectrum: processor.spectrum,
                    bins: bins.bins,
                    completed: bins.completedCount
                ))
            }
        }

        // The direct path: the same signal emitted in uneven device blocks.
        let hardware = FakeAudioHardware()
        let standby = StandbyMicrophone(hardware: hardware, isAuthorized: { true }, observesWake: false)
        standby.warm(configuredUID: nil)
        standby.flush()
        guard case .direct(let take) = standby.beginTake(requestedDeviceUID: nil) else {
            return XCTFail("the direct take was not created")
        }
        let engine = take.engine
        let directReadings = ReadingBox()
        let store = AudioSampleStore()
        let directProcessor = AudioTapProcessor(
            resampler: try Resampler(inputFormat: format),
            store: store,
            generation: store.currentGeneration,
            formatLog: TapFormatLog()
        )
        engine.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            directProcessor.handle(buffer)
            let bins = directProcessor.takeWaveBins(stream: nil, after: nil)
            directReadings.append(TapReading(
                level: directProcessor.level,
                spectrum: directProcessor.spectrum,
                bins: bins.bins,
                completed: bins.completedCount
            ))
        }
        let result = StartResultBox()
        Task.detached {
            do {
                try engine.start()
                result.set(.success(()))
            } catch {
                result.set(.failure(error))
            }
        }
        let started = await waitForStart(hardware, atLeast: 1)
        XCTAssertTrue(started, "the direct IOProc never started")
        // First the frames that make start return, then the rest in uneven blocks.
        var offset = 0
        let chunks = [4_096, 704, 1_000, 3_800, 4_800]
        for chunk in chunks {
            let count = min(chunk, total - offset)
            guard count > 0 else { break }
            hardware.emitRunning(Array(signal[offset..<(offset + count)]), channels: 1, interleaved: false)
            offset += count
        }
        XCTAssertEqual(offset, total)
        let didStart = await waitUntilAsync { result.report != nil }
        XCTAssertTrue(didStart, "the direct start did not answer")
        engine.finishInput()
        engine.stop()
        engine.reset()
        standby.shutdown()
        XCTAssertTrue(hardware.violations.isEmpty, "the fake HAL recorded violations: \(hardware.violations)")

        let directSnapshot = directReadings.snapshot
        XCTAssertEqual(directSnapshot.count, liveReadings.count, "the direct consumer did not deliver one block per 100 ms")
        for index in 0..<min(directSnapshot.count, liveReadings.count) {
            XCTAssertEqual(directSnapshot[index].level, liveReadings[index].level, accuracy: 0, "level block \(index)")
            XCTAssertEqual(directSnapshot[index].spectrum, liveReadings[index].spectrum, "spectrum block \(index)")
            XCTAssertEqual(directSnapshot[index].bins, liveReadings[index].bins, "bins block \(index)")
            XCTAssertEqual(directSnapshot[index].completed, liveReadings[index].completed, "bin count block \(index)")
        }
    }

    // MARK: - A6

    func testA6DirectRouteRestartReinstallsTheTakeOnTheSameFormat() async throws {
        let harness = DirectCaptureHarness()
        harness.warm()
        let box = ReportBox()
        harness.recorder.start(deviceUID: nil) { box.set($0) }
        await assertEventually({ harness.hardware.startCount == 1 }, "the direct IOProc never started")
        let segmentA = tone(frequency: 440, frames: 4_800, rate: 48_000)
        let partial = tone(frequency: 330, frames: 1_000, rate: 48_000)
        let segmentB = tone(frequency: 660, frames: 4_800, rate: 48_000)
        // A sub-block wake lets the start answer before the converter is admitted,
        // so segment A is not split across the pending and accepted converters.
        let wake = 480
        harness.hardware.emitRunning(Array(segmentA[..<wake]))
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        harness.hardware.emitRunning(Array(segmentA[wake...]))
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio arrived before the route change")
        // The first converter receives segment A and the partial block together
        // before the restart flushes its tail; the restarted converter receives
        // segment B alone and delivers it unchanged, since only the first start
        // of a take zeroes its first 30 ms.
        let expectedBeforeRestart = try pcm16(
            zeroingFirst30ms(segmentA, rate: 48_000) + partial,
            rate: 48_000
        )
        let expectedAfterRestart = try pcm16(segmentB, rate: 48_000)
        harness.hardware.emitRunning(partial)

        harness.hardware.trigger(.ioStoppedAbnormally(1))
        await assertEventually({ harness.hardware.startCount >= 2 }, "the route change did not restart the IOProc")
        await assertEventually({ harness.recorder.reconcilePassCount >= 1 }, "the route change was not reconciled")
        harness.hardware.emitRunning(segmentB)
        let recording = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        XCTAssertEqual(
            recording.samples,
            expectedBeforeRestart + expectedAfterRestart,
            "a restart lost, duplicated or reordered the partial block"
        )
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    func testA6DirectRouteFormatChangeMovesTheTakeToTheEngineWithExactSamples() async throws {
        let harness = DirectCaptureHarness()
        harness.warm()
        let box = ReportBox()
        harness.recorder.start(deviceUID: nil) { box.set($0) }
        await assertEventually({ harness.hardware.startCount == 1 }, "the direct IOProc never started")
        let segmentA = tone(frequency: 440, frames: 4_800, rate: 48_000)
        let partial = tone(frequency: 330, frames: 1_000, rate: 48_000)
        let segmentB = tone(frequency: 880, frames: 4_410, rate: 44_100)
        let expectedA = try pcm16(
            zeroingFirst30ms(segmentA, rate: 48_000) + partial,
            rate: 48_000
        )
        let expectedB = try pcm16(segmentB, rate: 44_100)
        let wake = 480
        harness.hardware.emitRunning(Array(segmentA[..<wake]))
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        harness.hardware.emitRunning(Array(segmentA[wake...]))
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio arrived before the format change")
        harness.hardware.emitRunning(partial)
        // A new rate is another target: the take moves to the ordinary engine.
        harness.hardware.setFormat(
            FakeAudioHardware.floatFormat(rate: 44_100),
            forStream: 101
        )
        harness.fallback.setFormat(rate: 44_100)
        harness.hardware.trigger(.streamVirtualFormat(101))
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.recorder.isRecording },
            "the format change did not move the take to the engine"
        )
        XCTAssertEqual(harness.hardware.runningProcCount, 0, "the direct IOProc was left running after the move")
        await assertEventually(
            { harness.recorder.sampleCount >= expectedA.count },
            "segment A or its partial tail was lost at the move"
        )
        harness.fallback.feed(segmentB)
        await assertEventually(
            { harness.recorder.sampleCount > expectedA.count },
            "segment B did not arrive on the engine"
        )
        let recording = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        XCTAssertEqual(
            recording.samples,
            expectedA + expectedB,
            "a format change lost, duplicated or reordered the partial block"
        )
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    // MARK: - A7

    func testA7200FastStartCancelAndStopCyclesLeaveNoCrashOrLateCallback() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm()

        for cycle in 0..<200 {
            switch cycle % 3 {
            case 0:
                let box = start(harness)
                await assertEventually({ box.report != nil }, "cycle \(cycle): start did not answer")
                XCTAssertTrue(harness.recorder.isRecording, "cycle \(cycle): the take is not recording")
                harness.recorder.cancel()
            case 1:
                let box = start(harness)
                await assertEventually({ box.report != nil }, "cycle \(cycle): start did not answer")
                XCTAssertTrue(harness.recorder.isRecording, "cycle \(cycle): the take is not recording")
                _ = harness.recorder.stop()
            default:
                _ = start(harness)
                harness.recorder.cancel()
            }
            harness.recorder.drainForDirectCaptureTests()
            harness.standby.flush()
            await assertEventually({
                harness.recorder.state == .idle
                    && harness.hardware.runningProcCount == 0
                    && harness.standby.debugIsReady
            }, "cycle \(cycle): the take did not settle")
            // A callback that arrives after the hand-back must not reach the tap.
            let before = harness.handledBuffers
            if let serial = harness.hardware.lastCreatedSerial {
                harness.hardware.forceEmit(
                    handleSerial: serial,
                    samples: [Float](repeating: 0.5, count: 128)
                )
            }
            harness.recorder.drainForDirectCaptureTests()
            XCTAssertEqual(
                harness.handledBuffers,
                before,
                "cycle \(cycle): a late callback reached the take"
            )
        }
        XCTAssertEqual(harness.fallback.startCount, 0, "a cycle fell back to the engine")
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount, "a cycle leaked an IOProc")
    }

    // MARK: - Ring slots, reset and allocation rules

    func testRingHoldsTwoSecondsOfTheSmallestBufferDropsWhenFullResetsAndReleasesFilledStorage() throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let slotFrames = 512
        let block = [Float](repeating: 0.25, count: slotFrames)
        var ring: DirectSampleRing? = DirectSampleRing(format: format, slotFrames: slotFrames)
        let slotCount = try XCTUnwrap(ring?.slotCount)
        XCTAssertEqual(ring?.slotFrames, slotFrames)
        XCTAssertEqual(slotCount, 188, "512-frame slots at 48 kHz did not size two seconds")
        XCTAssertGreaterThanOrEqual(
            Double(slotCount * slotFrames) / format.sampleRate,
            DirectSampleRing.minimumBufferedSeconds,
            "the ring holds less than two seconds"
        )
        // The stated memory: 188 slots * 512 frames * 4 bytes for mono at 48 kHz.
        XCTAssertEqual(slotCount * slotFrames * MemoryLayout<Float>.size, 385_024)
        for _ in 0..<slotCount {
            FakeAudioHardware.deliver(
                ring!,
                samples: block,
                channels: 1,
                interleaved: false
            )
        }
        XCTAssertEqual(ring?.droppedBlocks, 0, "a block was dropped before the slots were full")
        XCTAssertGreaterThan(ring?.firstCallbackAt ?? 0, 0)
        FakeAudioHardware.deliver(ring!, samples: block, channels: 1, interleaved: false)
        XCTAssertEqual(ring?.droppedBlocks, 1, "a full ring did not drop the extra block")
        XCTAssertEqual(ring?.droppedFrames, slotFrames)

        var frames = 0
        while ring!.takeAvailableBlock() {
            ring!.processNextBlock { _, count in frames += count }
        }
        XCTAssertEqual(
            frames,
            slotCount * slotFrames,
            "one slot did not hold one whole block"
        )
        ring!.resetStartTimes()
        XCTAssertEqual(ring?.firstCallbackAt, 0, "the start time survived into the next start")
        XCTAssertEqual(ring?.droppedBlocks, 1, "a start reset dropped blocks within the same take")
        XCTAssertEqual(ring?.droppedFrames, slotFrames)
        ring!.resetDropsForTake()
        XCTAssertEqual(ring?.droppedBlocks, 0, "the dropped count survived into the next take")
        XCTAssertEqual(ring?.droppedFrames, 0)
        ring = nil

        // A block larger than one slot is split over several slots in order.
        var split: DirectSampleRing? = DirectSampleRing(format: format, slotFrames: slotFrames)
        let big = (0..<8_192).map { Float($0 % 100) / 100.0 }
        FakeAudioHardware.deliver(split!, samples: big, channels: 1, interleaved: false)
        var collected: [Float] = []
        while split!.takeAvailableBlock() {
            split!.processNextBlock { pointer, count in
                collected.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
            }
        }
        XCTAssertEqual(collected, big, "a block larger than one slot was split wrongly")
        split = nil

        // A larger smallest buffer still holds at least two seconds.
        let large = DirectSampleRing(format: format, slotFrames: 4_096)
        XCTAssertEqual(large.slotCount, 24)
        XCTAssertGreaterThanOrEqual(
            Double(large.slotCount * large.slotFrames) / format.sampleRate,
            DirectSampleRing.minimumBufferedSeconds
        )

        // A ring that dies with undelivered blocks must not release a semaphore
        // below its initial value.
        var filled: DirectSampleRing? = DirectSampleRing(format: format, slotFrames: slotFrames)
        for _ in 0..<slotCount {
            FakeAudioHardware.deliver(
                filled!,
                samples: block,
                channels: 1,
                interleaved: false
            )
        }
        XCTAssertEqual(filled?.droppedBlocks, 0)
        filled = nil
    }

    func testRingDropIsLoggedAsAnErrorWithTheTakeIdentity() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-ring-drop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(Log.fileName)
        let previous = Log.shared.url
        XCTAssertTrue(Log.shared.openFile(at: url))
        defer { if let previous { _ = Log.shared.openFile(at: previous) } }

        let hardware = FakeAudioHardware()
        hardware.bufferRange = AudioValueRange(mMinimum: 4_096, mMaximum: 8_192)
        let harness = DirectCaptureHarness(hardware: hardware)
        harness.warm()
        let box = start(harness)
        await assertEventually({ hardware.startCount == 1 }, "the direct IOProc never started")
        hardware.emitRunning([Float](repeating: 0.25, count: 4_096))
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        let take = box.report?.generation
        // 25 slots at 4096 frames do not fit the 24-slot ring and are dropped whole.
        let droppedFrames = 24 * 4_096 + 1
        hardware.emitRunning([Float](repeating: 0.25, count: droppedFrames))
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        Log.shared.flush()

        let text = try String(contentsOf: url, encoding: .utf8)
        let lines = text.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]).flatMap { $0 }
        }.filter { $0["event"] as? String == "capture.ring.dropped" }
        XCTAssertEqual(lines.count, 1, "the dropped ring block did not write one log line")
        XCTAssertEqual(lines.first?["level"] as? String, "error", "a dropped ring block was not logged as an error")
        XCTAssertEqual(lines.first?["take"] as? Int, take, "the drop line did not name the take")
        XCTAssertEqual(lines.first?["blocks"] as? Int, 1)
        XCTAssertEqual(lines.first?["frames"] as? Int, droppedFrames)
    }

    // MARK: - Slow start, wake centre

    func testDirectStartReturnsAtTheFirstCallbackEvenWhenSilent() async throws {
        let hardware = FakeAudioHardware()
        hardware.autoEmitFrames = 4_800
        hardware.autoEmitValue = 0
        let standby = StandbyMicrophone(
            hardware: hardware,
            isAuthorized: { true },
            observesWake: false
        )
        standby.warm(configuredUID: nil)
        standby.flush()
        XCTAssertTrue(standby.debugIsReady, "the standby was not ready")
        guard case .direct(let take) = standby.beginTake(requestedDeviceUID: nil) else {
            standby.shutdown()
            return XCTFail("the take was not direct")
        }
        let engine = take.engine
        let result = StartResultBox()
        let began = CACurrentMediaTime()
        Task.detached {
            do {
                try engine.start()
                result.set(.success(()))
            } catch {
                result.set(.failure(error))
            }
        }
        let answered = await waitUntilAsync({ result.report != nil }, timeout: 1)
        let elapsed = CACurrentMediaTime() - began
        XCTAssertTrue(answered, "the silent direct start did not answer")
        guard case .success? = result.report else {
            engine.abandon()
            standby.flush()
            standby.shutdown()
            return XCTFail("the silent direct start failed: \(String(describing: result.report))")
        }
        XCTAssertLessThan(
            elapsed,
            0.28,
            "a silent direct start waited for a non-zero sample"
        )
        engine.finishInput()
        engine.stop()
        engine.reset()
        standby.flush()
        standby.shutdown()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount, "leaked an IOProc")
        XCTAssertTrue(hardware.violations.isEmpty, "the fake HAL recorded violations: \(hardware.violations)")
    }

    func testFirstThirtyMillisecondsOfTheFirstStartAreZeroedAndTheFirstBlockIsDeliveredAtOnce() async throws {
        let rate = 48_000.0
        let hardware = FakeAudioHardware()
        hardware.bufferRange = AudioValueRange(mMinimum: 512, mMaximum: 8_192)
        let standby = StandbyMicrophone(hardware: hardware, isAuthorized: { true }, observesWake: false)
        standby.warm(configuredUID: nil)
        standby.flush()
        XCTAssertTrue(standby.debugIsReady, "the standby was not ready")
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: rate,
            channels: 1,
            interleaved: false
        ))
        guard case .direct(let take) = standby.beginTake(requestedDeviceUID: nil) else {
            standby.shutdown()
            return XCTFail("the take was not direct")
        }
        let engine = take.engine
        let sink = FrameSink()
        engine.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            sink.append(buffer)
        }
        let result = StartResultBox()
        Task.detached {
            do {
                try engine.start()
                result.set(.success(()))
            } catch {
                result.set(.failure(error))
            }
        }
        let started = await waitForStart(hardware, atLeast: 1)
        XCTAssertTrue(started, "the fake IOProc never started")
        let firstBlock = tone(frequency: 440, frames: 1_440, rate: rate)
            + tone(frequency: 880, frames: 3_360, rate: rate)
        hardware.emitRunning(firstBlock)
        await assertEventually({ result.report != nil }, "the direct start did not answer")
        guard case .success? = result.report else {
            engine.abandon()
            standby.shutdown()
            return XCTFail("the direct start failed: \(String(describing: result.report))")
        }
        await assertEventually(
            { sink.snapshot.count >= 4_800 },
            "the first 100 ms block waited for a second callback",
            timeout: 2
        )
        let secondBlock = tone(frequency: 1_320, frames: 4_800, rate: rate)
        hardware.emitRunning(secondBlock)
        engine.finishInput()
        engine.stop()
        engine.reset()
        standby.flush()
        standby.shutdown()
        let expected = zeroingFirst30ms(firstBlock, rate: rate) + secondBlock
        XCTAssertEqual(sink.snapshot.count, firstBlock.count + secondBlock.count)
        XCTAssertEqual(sink.snapshot, expected, "the first 30 ms were not zeroed or later samples changed")
        XCTAssertEqual(hardware.createCount, hardware.destroyCount, "leaked an IOProc")
        XCTAssertTrue(hardware.violations.isEmpty, "the fake HAL recorded violations: \(hardware.violations)")
    }

    func testA6SlowDeviceStartIsNotFailedByTheFiveHundredMillisecondLimit() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.hardware.startDelay = 0.6
        harness.hardware.autoEmitDelay = 0.05
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the slow start did not answer", timeout: 8)
        guard case .success? = box.report?.result else {
            return XCTFail("a slow start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        XCTAssertEqual(harness.log.fallbackLines.count, 0, "a slow start fell back to the engine")
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
    }

    func testNoStandbyIOProcIsCreatedWithoutMicrophonePermission() async throws {
        let harness = DirectCaptureHarness(authorized: { false })
        harness.standby.warm(configuredUID: nil)
        harness.standby.flush()
        harness.hardware.trigger(.deviceList)
        harness.standby.flush()
        XCTAssertEqual(harness.hardware.createCount, 0, "an IOProc was created without microphone permission")
        XCTAssertFalse(harness.standby.debugIsReady)
        harness.finish()
    }

    func testStandbyInitAndWarmLeaveEveryHALCallAndPermissionQuestionOffTheMainThread() throws {
        XCTAssertTrue(Thread.isMainThread, "the test did not run on the main thread")
        let hardware = FakeAudioHardware()
        hardware.recordsCalls = true
        hardware.addListenerDelay = 0.3
        let authorized = AuthorizedProbe(delay: 0.3)
        let started = CACurrentMediaTime()
        let standby = StandbyMicrophone(
            hardware: hardware,
            isAuthorized: { authorized.ask() },
            observesWake: false
        )
        standby.warm(configuredUID: nil)
        let elapsed = CACurrentMediaTime() - started
        XCTAssertLessThan(elapsed, 0.02, "init or warm held the caller thread")
        XCTAssertTrue(
            hardware.recordedMainThreadCalls.isEmpty,
            "HAL calls ran on the main thread: \(hardware.recordedMainThreadCalls)"
        )
        XCTAssertFalse(authorized.askedOnMainThread, "isAuthorized was asked on the main thread")
        standby.flush()
        XCTAssertTrue(standby.debugIsReady, "the warm did not create the standby")
        XCTAssertEqual(hardware.createCount, 1)
        XCTAssertFalse(authorized.askedOnMainThread, "isAuthorized was asked on the main thread")
        let calls = hardware.recordedCalls
        XCTAssertEqual(
            calls.firstIndex(of: "defaultInputDevice") ?? -1,
            3,
            "a device was read before the system listeners were registered: \(calls)"
        )
        XCTAssertEqual(
            calls.prefix(3).filter { $0.hasPrefix("addListener:") }.count,
            3,
            "the system listeners were not registered first: \(calls)"
        )
        standby.shutdown()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
        XCTAssertTrue(hardware.violations.isEmpty, "the fake HAL recorded violations: \(hardware.violations)")
    }

    func testRefusedPermissionClearsAReadyStandby() throws {
        let hardware = FakeAudioHardware()
        let box = AuthorizationBox(true)
        let standby = StandbyMicrophone(
            hardware: hardware,
            isAuthorized: { box.get() },
            observesWake: false
        )
        standby.warm(configuredUID: nil)
        standby.flush()
        XCTAssertTrue(standby.debugIsReady, "the authorized warm did not create the standby")
        XCTAssertEqual(hardware.createCount, 1)
        box.set(false)
        standby.warm(configuredUID: nil)
        standby.flush()
        XCTAssertFalse(standby.debugIsReady, "a refused permission kept the ready standby")
        XCTAssertEqual(hardware.destroyCount, 1, "the ready IOProc was not destroyed when permission was refused")
        standby.shutdown()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
        XCTAssertTrue(hardware.violations.isEmpty, "the fake HAL recorded violations: \(hardware.violations)")
    }

    func testGiveBackAsksPermissionOnTheStandbyQueueNotTheCaller() throws {
        let hardware = FakeAudioHardware()
        let authorized = AuthorizedProbe(delay: 0.25)
        let standby = StandbyMicrophone(
            hardware: hardware,
            isAuthorized: { authorized.ask() },
            observesWake: false
        )
        standby.warm(configuredUID: nil)
        standby.flush()
        XCTAssertTrue(standby.debugIsReady)
        let asksBefore = authorized.askCount
        guard case .direct(let take) = standby.beginTake(requestedDeviceUID: nil) else {
            return XCTFail("the take was not direct")
        }
        let engine = take.engine
        // beginTake reads the device on its caller (the recorder's audio
        // control queue in the app); from here on only the hand-back runs.
        hardware.recordsCalls = true
        let started = CACurrentMediaTime()
        engine.reset()
        let elapsed = CACurrentMediaTime() - started
        XCTAssertLessThan(elapsed, 0.02, "reset waited for the permission question")
        XCTAssertFalse(authorized.askedOnMainThread, "the permission was asked on the caller thread")
        standby.flush()
        XCTAssertGreaterThan(authorized.askCount, asksBefore)
        XCTAssertTrue(standby.debugIsReady, "the stopped IOProc did not become the standby")
        XCTAssertTrue(hardware.recordedMainThreadCalls.isEmpty, "HAL calls ran on the main thread")
        standby.shutdown()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
        XCTAssertTrue(hardware.violations.isEmpty, "the fake HAL recorded violations: \(hardware.violations)")
    }

    func testStopDeliversThePartialBlockThroughTheOpenGate() async throws {
        let harness = DirectCaptureHarness()
        harness.warm()
        _ = start(harness)
        await assertEventually({ harness.hardware.startCount == 1 }, "the direct IOProc never started")
        let segment = tone(frequency: 440, frames: 3_000, rate: 48_000)
        let expected = try pcm16(zeroingFirst30ms(segment, rate: 48_000), rate: 48_000)
        harness.hardware.emitRunning(segment)
        await assertEventually({ harness.recorder.isRecording }, "the take did not start")
        let recording = harness.recorder.stop()
        XCTAssertEqual(
            recording.samples,
            expected,
            "the partial block at stop was not delivered through the open gate"
        )
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
    }

    func testWakeOnTheWorkspaceCentreDiscardsAndRewarmsTheStandby() async throws {
        let harness = DirectCaptureHarness(observesWake: true)
        harness.warm()
        XCTAssertEqual(harness.hardware.createCount, 1)
        harness.wakeCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await assertEventually(
            { harness.hardware.createCount == 2 && harness.standby.debugIsReady },
            "the wake did not discard and re-create the standby"
        )
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    // MARK: - Listeners after a service restart

    func testDefaultInputChangeAfterAServiceRestartReachesTheRunningTake() async throws {
        let hardware = FakeAudioHardware()
        hardware.setDevice(FakeAudioDevice(
            id: 2,
            uid: "airpods",
            alive: true,
            transport: kAudioDeviceTransportTypeBluetooth,
            streams: [202],
            formats: [202: FakeAudioHardware.floatFormat()]
        ))
        let harness = DirectCaptureHarness(hardware: hardware)
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0.25
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        // The audio service restarts: the HAL forgets every listener and the
        // standby has to register its system listeners again.
        hardware.trigger(.serviceRestarted)
        await assertEventually(
            { hardware.startCount == 2 && harness.recorder.isRecording },
            "the take was not started again after the service restart"
        )
        harness.standby.flush()
        hardware.setDefaultDevice(2)
        hardware.trigger(.defaultInputDevice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.recorder.isRecording },
            "the running take did not hear the default input change after the service restart"
        )
        XCTAssertEqual(hardware.runningProcCount, 0, "the direct IOProc was left running after the move")
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    func testARunningTakeWhoseIOProcDiedInAServiceRestartMovesToTheEngine() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        harness.hardware.failStart = AudioHALError(operation: "AudioDeviceStart", status: -50)
        harness.hardware.trigger(.serviceRestarted)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.recorder.isRecording },
            "the take stayed on an IOProc the audio service had forgotten"
        )
        let before = harness.recorder.sampleCount
        harness.fallback.feed([Float](repeating: 0.25, count: 4_800))
        await assertEventually({ harness.recorder.sampleCount > before }, "no audio arrived on the engine")
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    func testATakeThatSurvivesAServiceRestartStillHearsItsDevice() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        harness.hardware.trigger(.serviceRestarted)
        await assertEventually(
            { harness.hardware.startCount == 2 && harness.recorder.isRecording },
            "the take was not started again after the service restart"
        )
        harness.standby.flush()
        harness.hardware.failStart = AudioHALError(operation: "AudioDeviceStart", status: -50)
        harness.hardware.trigger(.ioStoppedAbnormally(1))
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.recorder.isRecording },
            "the take no longer heard its device after the service restart"
        )
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    func testAListenerThatFailsOnceAtLaunchIsRegisteredAtTheNextPress() async throws {
        let hardware = FakeAudioHardware()
        hardware.recordsCalls = true
        hardware.failAddListener = AudioHALError(
            operation: "AudioObjectAddPropertyListenerBlock",
            status: -50
        )
        hardware.failAddListenerOnce = true
        hardware.failAddListenerProperty = .defaultInputDevice
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0.25
        let harness = DirectCaptureHarness(hardware: hardware)
        harness.standby.flush()
        XCTAssertEqual(
            hardware.recordedCalls.filter { $0 == "addListener:defaultInputDevice" }.count,
            1,
            "the launch listener did not fail once"
        )
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        XCTAssertEqual(harness.log.fallbackLines.count, 0, "a listener retried at the press fell back")
        XCTAssertEqual(
            hardware.recordedCalls.filter { $0 == "addListener:defaultInputDevice" }.count,
            2,
            "the listener that failed at launch was not registered at the press"
        )
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    func testAListenerThatKeepsFailingGivesTheOrdinaryEngine() async throws {
        let hardware = FakeAudioHardware()
        hardware.failAddListener = AudioHALError(
            operation: "AudioObjectAddPropertyListenerBlock",
            status: -50
        )
        hardware.failAddListenerProperty = .defaultInputDevice
        let harness = DirectCaptureHarness(hardware: hardware)
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the fallback start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the fallback start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .engine)
        XCTAssertEqual(harness.log.fallbackLines.count, 1)
        if let line = harness.log.fallbackLines.first {
            XCTAssertEqual(stringField(line, "reason"), "listener_failed")
            XCTAssertEqual(intField(line, "status"), 0)
        }
        XCTAssertEqual(harness.fallback.startCount, 1)
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    // MARK: - Explicit microphones and route moves

    func testExplicitNonBuiltInMicrophoneNeverReachesTheDirectPath() async throws {
        let hardware = FakeAudioHardware()
        hardware.setDevice(FakeAudioDevice(
            id: 2,
            uid: "airpods",
            alive: true,
            transport: kAudioDeviceTransportTypeBluetooth,
            streams: [202],
            formats: [202: FakeAudioHardware.floatFormat()]
        ))
        let harness = DirectCaptureHarness(hardware: hardware)
        harness.warm(configuredUID: nil)
        let createsBefore = hardware.createCount
        let box = ReportBox()
        harness.recorder.start(deviceUID: "airpods") { box.set($0) }
        await assertEventually({ box.report != nil }, "the non-built-in start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the non-built-in start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .engine)
        XCTAssertEqual(harness.recorder.lastStartTiming?.standby, .missing)
        XCTAssertEqual(harness.fallback.startCount, 1)
        XCTAssertEqual(harness.fallback.currentDeviceUID(), "airpods")
        XCTAssertEqual(harness.log.fallbackLines.count, 0, "a non-built-in microphone logged a fallback")
        XCTAssertEqual(hardware.createCount, createsBefore, "a non-built-in microphone created a direct IOProc")
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    func testExplicitMicrophoneThatDisappearsDuringTheTakeBehavesLikeMain() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm(configuredUID: "builtin-mic")
        let box = ReportBox()
        harness.recorder.start(deviceUID: "builtin-mic") { box.set($0) }
        await assertEventually({ box.report != nil }, "the explicit start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the explicit start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        harness.hardware.emitRunning([Float](repeating: 0.25, count: 4_800))
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio before the microphone went away")
        var failure: String?
        harness.recorder.onFailure = { failure = $0 }
        harness.hardware.updateDevice(1) { $0.alive = false }
        harness.hardware.trigger(.deviceAlive(1))
        await assertEventually({ failure != nil }, "the disappearing explicit microphone did not end the take")
        XCTAssertEqual(failure, "The chosen microphone is no longer available.")
        let recording = harness.recorder.stop()
        XCTAssertGreaterThan(recording.sampleCount, 0, "the audio collected before the microphone went away was lost")
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
    }

    private func tone(
        frequency: Double,
        frames: Int,
        rate: Double,
        amplitude: Float = 0.3
    ) -> [Float] {
        var samples = [Float](repeating: 0, count: frames)
        for frame in 0..<frames {
            samples[frame] = amplitude
                * Float(sin(2 * Double.pi * frequency * Double(frame) / rate))
        }
        return samples
    }

    private func pcm16(_ samples: [Float], rate: Double) throws -> [Int16] {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: rate,
            channels: 1,
            interleaved: false
        ))
        let resampler = try Resampler(inputFormat: format)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        channel.update(from: samples, count: samples.count)
        var result = try resampler.convert(buffer)
        result.append(contentsOf: try resampler.flush())
        return result
    }

    func testDefaultRouteTakeMovesToTheEngineAndKeepsItsSamplesInOrderThroughASecondMove() async throws {
        let hardware = FakeAudioHardware()
        hardware.setDevice(FakeAudioDevice(
            id: 2,
            uid: "airpods",
            alive: true,
            transport: kAudioDeviceTransportTypeBluetooth,
            streams: [202],
            formats: [202: FakeAudioHardware.floatFormat()]
        ))
        let harness = DirectCaptureHarness(hardware: hardware)
        harness.warm()
        let box = ReportBox()
        harness.recorder.start(deviceUID: nil) { box.set($0) }
        await assertEventually({ hardware.startCount == 1 }, "the direct IOProc never started")
        let segmentA = tone(frequency: 440, frames: 4_800, rate: 48_000)
        let wake = 480
        hardware.emitRunning(Array(segmentA[..<wake]))
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        hardware.emitRunning(Array(segmentA[wake...]))
        await assertEventually({ harness.recorder.sampleCount > 0 }, "segment A did not arrive")
        // A partial block in the direct engine's consumer must be delivered
        // through the open gate at the move, not discarded by a rebuild.
        let partial = tone(frequency: 330, frames: 1_000, rate: 48_000)
        hardware.emitRunning(partial)
        // The direct converter receives both segments in one stream, so its
        // output is the conversion of the two together, not of each alone.
        let expectedBeforeMove = try pcm16(
            zeroingFirst30ms(segmentA, rate: 48_000) + partial,
            rate: 48_000
        )

        // The default input moves to a device the direct path cannot use.
        hardware.setDefaultDevice(2)
        hardware.trigger(.defaultInputDevice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.recorder.isRecording },
            "the route change did not move the take to the engine"
        )
        XCTAssertEqual(harness.hardware.runningProcCount, 0, "the direct IOProc was left running after the move")
        await assertEventually(
            { harness.recorder.sampleCount >= expectedBeforeMove.count },
            "segment A or its partial tail was lost at the move"
        )

        let segmentB = tone(frequency: 880, frames: 4_800, rate: 48_000)
        let expectedB = try pcm16(segmentB, rate: 48_000)
        harness.fallback.feed(segmentB)
        await assertEventually(
            { harness.recorder.sampleCount > expectedBeforeMove.count },
            "segment B did not arrive on the engine"
        )

        // The take moves once more, on the engine it now uses.
        harness.fallback.setDevice("engine-device-2")
        harness.fallback.setFormat(rate: 44_100)
        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: harness.fallback.configurationIdentity
        )
        await assertEventually(
            { harness.recorder.reconcilePassCount >= 2 },
            "the second move was not reconciled"
        )
        await assertEventually(
            { harness.recorder.sampleCount >= expectedBeforeMove.count + expectedB.count },
            "segment B lost its tail at the second move"
        )
        let segmentC = tone(frequency: 1_320, frames: 4_410, rate: 44_100)
        let expectedC = try pcm16(segmentC, rate: 44_100)
        harness.fallback.feed(segmentC)
        await assertEventually(
            { harness.recorder.sampleCount > expectedBeforeMove.count + expectedB.count },
            "segment C did not arrive after the second move"
        )
        let recording = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        XCTAssertEqual(
            recording.samples,
            expectedBeforeMove + expectedB + expectedC,
            "the take lost, duplicated or reordered a block across its two moves"
        )
        XCTAssertTrue(recording.spannedDevices, "a take on two devices was not marked as spanning them")
        XCTAssertEqual(recording.deviceUID, "engine-device-2", "the take identity did not follow the last device")
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    func testDefaultRouteTakeEndsWhenTheBuiltInMicrophoneGoesAway() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        harness.hardware.emitRunning([Float](repeating: 0.25, count: 4_800))
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio before the microphone went away")
        var failure: String?
        harness.recorder.onFailure = { failure = $0 }
        // The replacement engine has no input either: its format read is the
        // one place that decides the take cannot continue.
        harness.fallback.setNoInput(true)
        harness.hardware.updateDevice(1) { $0.alive = false }
        harness.hardware.trigger(.deviceAlive(1))
        await assertEventually({ failure != nil }, "no input left did not end the take")
        XCTAssertEqual(failure, "The microphone was disconnected.")
        XCTAssertGreaterThan(harness.fallback.inputFormatReads, 0, "the replacement's format was never read")
        XCTAssertEqual(harness.fallback.startCount, 0, "a take with no input left opened the ordinary engine")
        let recording = harness.recorder.stop()
        XCTAssertGreaterThan(recording.sampleCount, 0, "the audio collected before the loss was lost")
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
    }

    func testDefaultRouteNoInputSwapsToTheEngineWhenTheReplacementHasInput() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        harness.hardware.emitRunning([Float](repeating: 0.25, count: 4_800))
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio before the microphone went away")
        var failure: String?
        harness.recorder.onFailure = { failure = $0 }
        // The alive listener fires before macOS has named the next default
        // input, so the route resolves to no input, yet the replacement engine
        // the ordinary take path builds still has one.
        harness.hardware.updateDevice(1) { $0.alive = false }
        harness.hardware.trigger(.deviceAlive(1))
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.recorder.isRecording },
            "the no-input route did not move the take to the engine"
        )
        XCTAssertNil(failure, "the take ended although the replacement had input")
        XCTAssertEqual(harness.hardware.runningProcCount, 0, "the direct IOProc was left running after the move")
        let segment = tone(frequency: 440, frames: 4_800, rate: 48_000)
        let expected = try pcm16(segment, rate: 48_000)
        let before = harness.recorder.sampleCount
        harness.fallback.feed(segment)
        await assertEventually({ harness.recorder.sampleCount > before }, "no audio arrived on the replacement")
        let recording = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        XCTAssertNil(failure)
        XCTAssertGreaterThanOrEqual(recording.sampleCount, expected.count)
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }
    // MARK: - Fake HAL strictness and failure hooks

    private final class NullSink: AudioInputSink, @unchecked Sendable {
        func write(_ input: UnsafePointer<AudioBufferList>) {}
    }

    private final class StepInjector: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        private var injected = false
        private let step: (name: String, occurrence: Int)

        init(name: String, occurrence: Int) {
            self.step = (name, occurrence)
        }

        /// Counts one call and says whether this is the injected occurrence.
        func isTarget(_ name: String) -> Bool {
            guard name == step.name else { return false }
            lock.lock()
            defer { lock.unlock() }
            let count = (counts[name] ?? 0) + 1
            counts[name] = count
            guard count == step.occurrence, !injected else { return false }
            injected = true
            return true
        }

        var didInject: Bool {
            lock.lock()
            defer { lock.unlock() }
            return injected
        }
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        func testAndSet() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if flag { return false }
            flag = true
            return true
        }
        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return flag
        }
    }

    private final class TimeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval?
        func set(_ time: TimeInterval) {
            lock.lock()
            value = time
            lock.unlock()
        }
        var time: TimeInterval? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    func testFakeHALRecordsEveryLifecycleViolation() throws {
        let sink = NullSink()
        let hardware = FakeAudioHardware()
        let proc = try hardware.createIOProc(device: 1, sink: sink)
        XCTAssertThrowsError(try hardware.stopIOProc(proc), "stopping an IOProc that never ran did not fail")
        try hardware.startIOProc(proc)
        _ = try? hardware.destroyIOProc(proc)
        XCTAssertThrowsError(try hardware.startIOProc(proc), "starting a destroyed IOProc did not fail")
        _ = try? hardware.destroyIOProc(proc)
        XCTAssertThrowsError(try hardware.stopIOProc(proc), "stopping a destroyed IOProc did not fail")
        let violations = hardware.violations
        XCTAssertTrue(violations.contains("stop IOProc that never ran"), "\(violations)")
        XCTAssertTrue(violations.contains("destroy running IOProc"), "\(violations)")
        XCTAssertTrue(violations.contains("start destroyed IOProc"), "\(violations)")
        XCTAssertTrue(violations.contains("destroy destroyed IOProc"), "\(violations)")

        let clean = FakeAudioHardware()
        let p = try clean.createIOProc(device: 1, sink: sink)
        try clean.startIOProc(p)
        try clean.stopIOProc(p)
        try clean.destroyIOProc(p)
        XCTAssertTrue(clean.violations.isEmpty, "a clean lifecycle recorded: \(clean.violations)")
    }

    private enum FailureHook: String, CaseIterable {
        case defaultInput
        case translate
        case uid
        case alive
        case transport
        case streams
        case format
        case range
        case create
    }

    func testA4EveryHALReadAndCreateFailureFallsBackOnceWithoutAnIOProc() async throws {
        let status: OSStatus = -50
        for hook in FailureHook.allCases {
            let hardware = FakeAudioHardware()
            let error = AudioHALError(operation: "test", status: status)
            switch hook {
            case .defaultInput: hardware.failDefaultInput = error
            case .translate: hardware.failTranslate = error
            case .uid: hardware.failUID = error
            case .alive: hardware.failAlive = error
            case .transport: hardware.failTransport = error
            case .streams: hardware.failInputStreams = error
            case .format: hardware.failStreamFormat = error
            case .range: hardware.failBufferFrameSize = error
            case .create: hardware.failCreate = error
            }
            let harness = DirectCaptureHarness(hardware: hardware)
            harness.warm(configuredUID: hook == .translate ? "builtin-mic" : nil)
            let box = ReportBox()
            if hook == .translate {
                harness.recorder.start(deviceUID: "builtin-mic") { box.set($0) }
            } else {
                harness.recorder.start(deviceUID: nil) { box.set($0) }
            }
            await assertEventually({ box.report != nil }, "\(hook.rawValue): the start did not answer")
            guard case .success? = box.report?.result else {
                XCTFail("\(hook.rawValue): the fallback start failed: \(String(describing: box.report))")
                _ = harness.recorder.stop()
                harness.recorder.drainForDirectCaptureTests()
                harness.standby.flush()
                harness.finish()
                continue
            }
            XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .engine, "\(hook.rawValue)")
            XCTAssertEqual(harness.log.fallbackLines.count, 1, "\(hook.rawValue): expected one fallback line")
            if let line = harness.log.fallbackLines.first {
                let expected = hook == .create ? "create_failed" : "hal_error"
                XCTAssertEqual(stringField(line, "reason"), expected, "\(hook.rawValue)")
            }
            XCTAssertEqual(harness.fallback.startCount, 1, "\(hook.rawValue): the fallback did not start once")
            XCTAssertEqual(hardware.createCount, 0, "\(hook.rawValue): an IOProc was created")
            _ = harness.recorder.stop()
            harness.recorder.drainForDirectCaptureTests()
            harness.standby.flush()
            harness.finish()
        }
    }

    // MARK: - Route changes during start

    func testDefaultChangeInjectedAtEachStepOfStartIsNeverLost() async throws {
        for warm in [true, false] {
            let baseline = DirectCaptureHarness()
            baseline.hardware.autoEmitFrames = 64
            baseline.hardware.autoEmitValue = 0.25
            if warm { baseline.warm() }
            // Let the standby queue install its own system listeners before
            // recording, so the baseline names only the press's steps.
            baseline.standby.flush()
            baseline.hardware.recordsCalls = true
            let baseBox = start(baseline)
            await assertEventually({ baseBox.report != nil }, "warm=\(warm): baseline start did not answer")
            guard case .success? = baseBox.report?.result else {
                XCTFail("warm=\(warm): baseline start failed: \(String(describing: baseBox.report))")
                _ = baseline.recorder.stop()
                baseline.recorder.drainForDirectCaptureTests()
                baseline.standby.flush()
                baseline.finish()
                continue
            }
            let calls = baseline.hardware.recordedCalls
            _ = baseline.recorder.stop()
            baseline.recorder.drainForDirectCaptureTests()
            baseline.standby.flush()
            baseline.finish()
            var seen: [String: Int] = [:]
            var steps: [(name: String, occurrence: Int)] = []
            for call in calls {
                let occurrence = (seen[call] ?? 0) + 1
                seen[call] = occurrence
                steps.append((call, occurrence))
            }
            XCTAssertFalse(steps.isEmpty, "warm=\(warm): no HAL call was recorded")

            for step in steps {
                let harness = DirectCaptureHarness()
                let hardware = harness.hardware
                hardware.setDevice(FakeAudioDevice(
                    id: 2,
                    uid: "usb-mic",
                    alive: true,
                    transport: kAudioDeviceTransportTypeUSB,
                    streams: [202],
                    formats: [202: FakeAudioHardware.floatFormat()]
                ))
                hardware.autoEmitFrames = 64
                hardware.autoEmitValue = 0.25
                if warm { harness.warm() }
                harness.standby.flush()
                let injector = StepInjector(name: step.name, occurrence: step.occurrence)
                hardware.onCall = { call in
                    guard injector.isTarget(call) else { return }
                    hardware.setDefaultDevice(2)
                    hardware.triggerSynchronously(.defaultInputDevice)
                }
                let box = start(harness)
                let label = "warm=\(warm) step \(step.name)#\(step.occurrence)"
                await assertEventually(
                    { box.report != nil },
                    "\(label): the start did not answer"
                )
                guard case .success? = box.report?.result else {
                    XCTFail("\(label): the start failed: \(String(describing: box.report))")
                    _ = harness.recorder.stop()
                    harness.recorder.drainForDirectCaptureTests()
                    harness.standby.flush()
                    harness.finish()
                    continue
                }
                XCTAssertTrue(injector.didInject, "\(label): the step never ran")
                XCTAssertEqual(
                    harness.recorder.lastStartTiming?.backend,
                    .engine,
                    "\(label): the default change was lost and the take stayed direct"
                )
                XCTAssertNil(
                    harness.recorder.lastStartTiming?.firstCallbackMilliseconds,
                    "\(label): the timing line kept the direct engine's callback time"
                )
                XCTAssertEqual(harness.fallback.startCount, 1, "\(label)")
                XCTAssertEqual(hardware.runningProcCount, 0, "\(label): the direct IOProc stayed running")
                _ = harness.recorder.stop()
                harness.recorder.drainForDirectCaptureTests()
                harness.standby.flush()
                harness.finish()
                XCTAssertEqual(
                    hardware.createCount,
                    hardware.destroyCount,
                    "\(label): leaked an IOProc"
                )
            }
        }
    }

    func testReconcileForStartReplacesTheDirectEngineWhenTheCatalogSaysTheDeviceChangedToAnIneligibleOne() async throws {
        let harness = DirectCaptureHarness()
        let hardware = harness.hardware
        hardware.setDevice(FakeAudioDevice(
            id: 2,
            uid: "usb-mic",
            alive: true,
            transport: kAudioDeviceTransportTypeUSB,
            streams: [202],
            formats: [202: FakeAudioHardware.floatFormat()]
        ))
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0.25
        harness.warm()
        let injected = LockedFlag()
        hardware.onCall = { call in
            guard call == "startIOProc", injected.testAndSet() else { return }
            hardware.setDefaultDevice(2)
            MicrophoneCatalog.cache.debugSetSnapshot(CatalogCache.Snapshot(
                devices: hardware.deviceSnapshots,
                defaultInputUID: "usb-mic"
            ))
        }
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the start failed: \(String(describing: box.report))")
        }
        XCTAssertTrue(injected.value)
        XCTAssertEqual(
            harness.recorder.lastStartTiming?.backend,
            .engine,
            "the catalog's moved route rebuilt on the direct engine instead of replacing it"
        )
        XCTAssertNil(harness.recorder.lastStartTiming?.firstCallbackMilliseconds)
        XCTAssertEqual(harness.fallback.startCount, 1)
        XCTAssertEqual(hardware.runningProcCount, 0)
        let recording = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        XCTAssertGreaterThan(
            recording.sampleCount,
            0,
            "the direct frames were discarded by a rebuild instead of delivered by the replacement path"
        )
        harness.finish()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    // MARK: - Failed restart, stop and destroy failures

    func testFailedDirectRestartMovesTheTakeToTheEngineWithoutWaitingForTheDeadline() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        var failure: String?
        harness.recorder.onFailure = { failure = $0 }
        harness.hardware.failStart = AudioHALError(operation: "AudioDeviceStart", status: -50)
        harness.hardware.trigger(.ioStoppedAbnormally(1))
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.recorder.isRecording },
            "a failed direct restart waited for the two second recovery deadline",
            timeout: 1.0
        )
        XCTAssertNil(failure, "a failed direct restart ended the take instead of moving it to the engine")
        XCTAssertEqual(harness.hardware.runningProcCount, 0, "the direct IOProc was left running")
        let before = harness.recorder.sampleCount
        harness.fallback.feed([Float](repeating: 0.25, count: 4_800))
        await assertEventually(
            { harness.recorder.sampleCount > before },
            "no audio arrived on the engine after the failed restart"
        )
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    func testFailedStopDestroysTheIOProcAndNeverHandsItBack() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        let abandonedBefore = AbandonedAudioStorage.count
        let createsBefore = harness.hardware.createCount
        harness.hardware.failStop = AudioHALError(operation: "AudioDeviceStop", status: -50)
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        XCTAssertEqual(harness.hardware.stopAttempts, 1, "the stop was not attempted once")
        XCTAssertEqual(harness.hardware.stopCount, 0, "a failed stop was counted as stopped")
        XCTAssertEqual(harness.hardware.destroyAttempts, 1, "the IOProc whose stop failed was not destroyed")
        XCTAssertEqual(harness.hardware.destroyCount, 1)
        XCTAssertEqual(AbandonedAudioStorage.count, abandonedBefore, "a successful destroy retained the ring")
        XCTAssertEqual(harness.hardware.createCount, createsBefore + 1, "no fresh standby replaced the failed IOProc")
        XCTAssertTrue(harness.standby.debugIsReady, "the standby was not re-warmed")
        XCTAssertEqual(harness.hardware.lastCreatedSerial, 2, "the fresh standby did not get a new IOProc")

        harness.hardware.failStop = nil
        let secondBox = start(harness)
        await assertEventually({ secondBox.report != nil }, "the next press did not answer")
        guard case .success? = secondBox.report?.result else {
            return XCTFail("the next press failed: \(String(describing: secondBox.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        XCTAssertEqual(harness.hardware.lastCreatedSerial, 2, "the next press used the failed IOProc")
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    func testAFailedStopDuringARestartLeavesNoHandleAndMovesTheTakeToTheEngine() async throws {
        let harness = DirectCaptureHarness()
        harness.warm()
        let box = ReportBox()
        harness.recorder.start(deviceUID: nil) { box.set($0) }
        await assertEventually({ harness.hardware.startCount == 1 }, "the direct IOProc never started")
        let segmentA = tone(frequency: 440, frames: 4_800, rate: 48_000)
        let partial = tone(frequency: 330, frames: 1_000, rate: 48_000)
        let expectedA = try pcm16(
            zeroingFirst30ms(segmentA, rate: 48_000) + partial,
            rate: 48_000
        )
        let wake = 480
        harness.hardware.emitRunning(Array(segmentA[..<wake]))
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        harness.hardware.emitRunning(Array(segmentA[wake...]))
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio arrived before the failed stop")
        harness.hardware.emitRunning(partial)
        var failure: String?
        harness.recorder.onFailure = { failure = $0 }
        harness.hardware.failStop = AudioHALError(operation: "AudioDeviceStop", status: -50)
        harness.hardware.trigger(.ioStoppedAbnormally(1))
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.recorder.isRecording },
            "a failed stop during a restart did not move the take to the engine"
        )
        XCTAssertNil(failure, "the failed stop ended the take instead of moving it to the engine")
        XCTAssertEqual(harness.hardware.runningProcCount, 0, "the direct IOProc was left running")
        await assertEventually(
            { harness.recorder.sampleCount >= expectedA.count },
            "segment A or its partial tail was lost at the move"
        )
        let segmentB = tone(frequency: 880, frames: 4_800, rate: 48_000)
        let expectedB = try pcm16(segmentB, rate: 48_000)
        harness.fallback.feed(segmentB)
        await assertEventually(
            { harness.recorder.sampleCount > expectedA.count },
            "segment B did not arrive on the engine"
        )
        let recording = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        XCTAssertEqual(
            recording.samples,
            expectedA + expectedB,
            "the failed stop lost, duplicated or reordered a block"
        )
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    func testFailedDestroyAfterAFailedStopKeepsTheRingAliveAndNeverHandsTheOldIOProcOut() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        let abandonedBefore = AbandonedAudioStorage.count
        harness.hardware.failStop = AudioHALError(operation: "AudioDeviceStop", status: -50)
        harness.hardware.failDestroy = AudioHALError(operation: "AudioDeviceDestroyIOProcID", status: -50)
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        XCTAssertEqual(harness.hardware.destroyAttempts, 1)
        XCTAssertEqual(harness.hardware.destroyCount, 0)
        XCTAssertEqual(
            AbandonedAudioStorage.count,
            abandonedBefore + 1,
            "the ring whose destroy failed was freed"
        )
        XCTAssertTrue(harness.standby.debugIsReady, "no fresh standby was warmed")
        XCTAssertEqual(harness.hardware.createCount, 2)
        XCTAssertEqual(harness.hardware.lastCreatedSerial, 2, "the old handle was handed out again")

        harness.hardware.failStop = nil
        harness.hardware.failDestroy = nil
        let secondBox = start(harness)
        await assertEventually({ secondBox.report != nil }, "the next press did not answer")
        guard case .success? = secondBox.report?.result else {
            return XCTFail("the next press failed: \(String(describing: secondBox.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        XCTAssertEqual(harness.hardware.lastCreatedSerial, 2, "the next press used the old handle")
        XCTAssertEqual(harness.hardware.startCount, 2, "the old IOProc was started again")
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount + 1)
    }

    // MARK: - Cancel during a direct start

    func testCancelDuringANoCallbackDirectStartNeverOpensTheOrdinaryEngineAndAnswersAtOnce() async throws {
        let harness = DirectCaptureHarness()
        harness.warm()
        let box = ReportBox()
        let answeredAt = TimeBox()
        harness.recorder.start(deviceUID: nil) { report in
            answeredAt.set(CACurrentMediaTime())
            box.set(report)
        }
        await assertEventually({ harness.hardware.startCount == 1 }, "the direct IOProc never started")
        let cancelledAt = CACurrentMediaTime()
        harness.recorder.cancel()
        await assertEventually({ box.report != nil }, "the cancelled start did not answer", timeout: 1)
        let elapsed = (answeredAt.time ?? .infinity) - cancelledAt
        XCTAssertLessThan(elapsed, 0.1, "the cancel waited for the 500 ms callback limit")
        guard case .failure(let error)? = box.report?.result else {
            return XCTFail("the cancelled start did not fail: \(String(describing: box.report))")
        }
        XCTAssertEqual(error, .cancelled)
        XCTAssertEqual(harness.fallback.installCount, 0, "the ordinary engine was opened after the cancel")
        XCTAssertEqual(harness.fallback.startCount, 0, "the ordinary engine was started after the cancel")
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    // MARK: - Moves to the engine, borrow end and stale ready entries

    func testAnotherBuiltInMicrophoneMovesTheTakeToTheEngineWithExactSamples() async throws {
        let hardware = FakeAudioHardware()
        hardware.setDevice(FakeAudioDevice(
            id: 3,
            uid: "builtin-mic-2",
            alive: true,
            transport: kAudioDeviceTransportTypeBuiltIn,
            streams: [303],
            formats: [303: FakeAudioHardware.floatFormat()]
        ))
        let harness = DirectCaptureHarness(hardware: hardware)
        harness.warm()
        let box = ReportBox()
        harness.recorder.start(deviceUID: nil) { box.set($0) }
        await assertEventually({ hardware.startCount == 1 }, "the direct IOProc never started")
        let segmentA = tone(frequency: 440, frames: 4_800, rate: 48_000)
        let partial = tone(frequency: 330, frames: 1_000, rate: 48_000)
        let segmentB = tone(frequency: 880, frames: 4_800, rate: 48_000)
        let expectedA = try pcm16(
            zeroingFirst30ms(segmentA, rate: 48_000) + partial,
            rate: 48_000
        )
        let expectedB = try pcm16(segmentB, rate: 48_000)
        let wake = 480
        hardware.emitRunning(Array(segmentA[..<wake]))
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        hardware.emitRunning(Array(segmentA[wake...]))
        await assertEventually({ harness.recorder.sampleCount > 0 }, "no audio arrived before the move")
        hardware.emitRunning(partial)
        // A second built-in microphone is another target: the take moves to the
        // ordinary engine instead of keeping the borrowed IOProc.
        hardware.setDefaultDevice(3)
        hardware.trigger(.defaultInputDevice)
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.recorder.isRecording },
            "the other built-in microphone did not move the take to the engine"
        )
        XCTAssertEqual(hardware.runningProcCount, 0, "the direct IOProc was left running after the move")
        XCTAssertEqual(
            hardware.startCount,
            1,
            "the other built-in microphone restarted the direct IOProc instead of moving the take to the engine"
        )
        await assertEventually(
            { harness.recorder.sampleCount >= expectedA.count },
            "segment A or its partial tail was lost at the move"
        )
        harness.fallback.feed(segmentB)
        await assertEventually(
            { harness.recorder.sampleCount > expectedA.count },
            "segment B did not arrive on the engine"
        )
        let recording = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        XCTAssertEqual(
            recording.samples,
            expectedA + expectedB,
            "the other built-in microphone lost, duplicated or reordered a block at the move"
        )
        harness.finish()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    func testBorrowEndsWhenAFormatChangeAndAFailedCreateLeaveNoHandleForTheNextPress() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        harness.hardware.failCreate = AudioHALError(operation: "AudioDeviceCreateIOProcIDWithBlock", status: -50)
        harness.hardware.setFormat(FakeAudioHardware.floatFormat(rate: 44_100), forStream: 101)
        harness.hardware.trigger(.streamVirtualFormat(101))
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.recorder.isRecording },
            "the failed create during the rate change did not move the take to the engine"
        )
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.hardware.failCreate = nil
        let secondBox = start(harness)
        await assertEventually({ secondBox.report != nil }, "the next press did not answer")
        guard case .success? = secondBox.report?.result else {
            return XCTFail("the next press failed: \(String(describing: secondBox.report))")
        }
        XCTAssertEqual(
            harness.recorder.lastStartTiming?.backend,
            .direct,
            "the next press fell back because the borrow never ended"
        )
        XCTAssertEqual(harness.fallback.startCount, 1, "the next press opened the ordinary engine")
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    func testWarmDropsAndClearsStaleReadyEntriesOnBothBranches() throws {
        let hardware = FakeAudioHardware()
        hardware.setDevice(FakeAudioDevice(
            id: 2,
            uid: "usb-mic",
            alive: true,
            transport: kAudioDeviceTransportTypeUSB,
            streams: [202],
            formats: [202: FakeAudioHardware.floatFormat()]
        ))
        let standby = StandbyMicrophone(hardware: hardware, isAuthorized: { true }, observesWake: false)
        standby.warm(configuredUID: nil)
        standby.flush()
        XCTAssertTrue(standby.debugIsReady)
        XCTAssertEqual(hardware.createCount, 1)

        // Branch 1: the chosen microphone is now a USB one (ineligible).
        standby.warm(configuredUID: "usb-mic")
        standby.flush()
        XCTAssertFalse(standby.debugIsReady, "the built-in standby survived an ineligible choice")
        XCTAssertEqual(hardware.destroyCount, 1, "the dropped standby was not destroyed")
        standby.warm(configuredUID: nil)
        standby.flush()
        XCTAssertTrue(standby.debugIsReady, "the built-in standby was not recreated")
        XCTAssertEqual(hardware.createCount, 2, "the stale standby was handed out again")
        XCTAssertEqual(hardware.destroyCount, 1)
        guard case .direct(let first) = standby.beginTake(requestedDeviceUID: nil) else {
            return XCTFail("the press was not direct after the stale drop")
        }
        first.engine.reset()
        standby.flush()
        XCTAssertTrue(standby.debugIsReady, "the stopped IOProc did not become ready again")

        // Branch 2: the ready target no longer matches the device's format.
        hardware.setFormat(FakeAudioHardware.floatFormat(rate: 44_100), forStream: 101)
        standby.warm(configuredUID: nil)
        standby.flush()
        XCTAssertTrue(standby.debugIsReady, "the mismatched standby was not recreated")
        XCTAssertEqual(hardware.createCount, 3, "the mismatched standby was kept")
        XCTAssertEqual(hardware.destroyCount, 2, "the mismatched standby was not destroyed")
        guard case .direct(let second) = standby.beginTake(requestedDeviceUID: nil) else {
            return XCTFail("the press was not direct after the format change")
        }
        second.engine.reset()
        standby.flush()
        standby.shutdown()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
        XCTAssertTrue(hardware.violations.isEmpty, "the fake HAL recorded violations: \(hardware.violations)")
    }

    // MARK: - Cancel during a restart, no-callback IOProc, bounded waits

    func testCancelDuringASecondDirectStartNeverOpensTheEngine() async throws {
        let harness = DirectCaptureHarness()
        let hardware = harness.hardware
        hardware.autoEmitFrames = 64
        hardware.autoEmitValue = 0.25
        harness.warm()
        let injected = LockedFlag()
        hardware.onCall = { call in
            guard call == "startIOProc", injected.testAndSet() else { return }
            hardware.autoEmitFrames = 0
            hardware.triggerSynchronously(.ioStoppedAbnormally(1))
        }
        let box = ReportBox()
        harness.recorder.start(deviceUID: nil) { box.set($0) }
        await assertEventually(
            { hardware.startCount >= 2 },
            "the direct engine did not restart during the start",
            timeout: 3
        )
        harness.recorder.cancel()
        await assertEventually({ box.report != nil }, "the cancelled restart did not answer", timeout: 1)
        guard case .failure(let error)? = box.report?.result else {
            return XCTFail("the cancelled restart did not fail: \(String(describing: box.report))")
        }
        XCTAssertEqual(error, .cancelled)
        XCTAssertEqual(harness.fallback.installCount, 0, "the ordinary engine was opened for a cancelled restart")
        XCTAssertEqual(harness.fallback.startCount, 0, "the ordinary engine was started for a cancelled restart")
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
    }

    func testAnIOProcThatGaveNoCallbackOnARestartIsNeverHandedBack() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        let firstSerial = harness.hardware.lastCreatedSerial
        XCTAssertEqual(firstSerial, 1)
        harness.hardware.autoEmitFrames = 0
        harness.hardware.trigger(.ioStoppedAbnormally(1))
        await assertEventually(
            { harness.fallback.startCount == 1 && harness.recorder.isRecording },
            "the no-callback restart did not move the take to the engine",
            timeout: 3
        )
        harness.standby.flush()
        XCTAssertEqual(
            harness.hardware.createCount,
            2,
            "the dead IOProc was handed back instead of being destroyed and replaced"
        )
        XCTAssertEqual(harness.hardware.lastCreatedSerial, 2, "the next standby was not a new IOProc")
        XCTAssertTrue(harness.standby.debugIsReady, "no fresh standby replaced the dead IOProc")
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()

        harness.hardware.autoEmitFrames = 64
        let secondBox = start(harness)
        await assertEventually({ secondBox.report != nil }, "the next press did not answer")
        guard case .success? = secondBox.report?.result else {
            return XCTFail("the next press failed: \(String(describing: secondBox.report))")
        }
        XCTAssertEqual(harness.recorder.lastStartTiming?.backend, .direct)
        XCTAssertEqual(harness.hardware.lastCreatedSerial, 2, "the next press reused the dead IOProc")
        XCTAssertEqual(harness.hardware.createCount, 2, "the next press created an extra IOProc")
        _ = harness.recorder.stop()
        harness.recorder.drainForDirectCaptureTests()
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
    }

    func testAFakeStopThatBlocksIsBoundedAndTheIOProcIsDestroyedAfterItReturns() async throws {
        let harness = DirectCaptureHarness()
        harness.hardware.autoEmitFrames = 64
        harness.hardware.autoEmitValue = 0.25
        harness.warm()
        let box = start(harness)
        await assertEventually({ box.report != nil }, "the direct start did not answer")
        guard case .success? = box.report?.result else {
            return XCTFail("the direct start failed: \(String(describing: box.report))")
        }
        let gate = DispatchSemaphore(value: 0)
        harness.hardware.holdStop(on: gate)
        var released = false
        defer { if !released { gate.signal() } }
        let stopBegan = CACurrentMediaTime()
        _ = harness.recorder.stop()
        let stopElapsed = CACurrentMediaTime() - stopBegan
        XCTAssertGreaterThanOrEqual(stopElapsed, 0.04, "the stop returned before its 50 ms bound")
        XCTAssertLessThan(stopElapsed, 0.4, "the stop waited indefinitely for a blocked AudioDeviceStop")
        XCTAssertEqual(harness.hardware.stopAttempts, 1)
        XCTAssertEqual(harness.hardware.destroyAttempts, 0, "the IOProc was destroyed before its stop call returned")
        gate.signal()
        released = true
        await assertEventually(
            { harness.hardware.destroyAttempts == 1 && harness.hardware.destroyCount == 1 },
            "the IOProc was not destroyed after its stop call returned",
            timeout: 3
        )
        await assertEventually({ harness.standby.debugIsReady }, "no fresh standby replaced the unusable IOProc", timeout: 3)
        XCTAssertEqual(harness.hardware.createCount, 2)
        XCTAssertEqual(harness.hardware.lastCreatedSerial, 2)
        harness.standby.flush()
        harness.finish()
        XCTAssertEqual(harness.hardware.createCount, harness.hardware.destroyCount)
        XCTAssertTrue(harness.hardware.violations.isEmpty, "the fake HAL recorded violations: \(harness.hardware.violations)")
    }

    func testConsumerStopIsBoundedWhileATapBlockIsBlockedAndKeepsTheRingAlive() async throws {
        let hardware = FakeAudioHardware()
        let standby = StandbyMicrophone(hardware: hardware, isAuthorized: { true }, observesWake: false)
        standby.warm(configuredUID: nil)
        standby.flush()
        guard case .direct(let take) = standby.beginTake(requestedDeviceUID: nil) else {
            standby.shutdown()
            return XCTFail("the direct take was not created")
        }
        let engine = take.engine
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let blocked = LockedFlag()
        let release = DispatchSemaphore(value: 0)
        let afterBlock = DispatchSemaphore(value: 0)
        engine.installTap(onBus: 0, bufferSize: 1024, format: format) { _, _ in
            if blocked.testAndSet() {
                release.wait()
                afterBlock.signal()
            }
        }
        let result = StartResultBox()
        Task.detached {
            do {
                try engine.start()
                result.set(.success(()))
            } catch {
                result.set(.failure(error))
            }
        }
        let started = await waitForStart(hardware, atLeast: 1)
        XCTAssertTrue(started, "the direct IOProc never started")
        hardware.emitRunning(tone(frequency: 440, frames: 4_800, rate: 48_000))
        let didStart = await waitUntilAsync { result.report != nil }
        XCTAssertTrue(didStart, "the direct start did not answer while its tap was free")
        let reachedTap = await waitUntilAsync { blocked.value }
        XCTAssertTrue(reachedTap, "the full 100 ms block never reached the tap block")
        var released = false
        defer { if !released { release.signal() } }
        let abandonedBefore = AbandonedAudioStorage.count
        let waitBegan = CACurrentMediaTime()
        engine.finishInput()
        let waitElapsed = CACurrentMediaTime() - waitBegan
        XCTAssertGreaterThanOrEqual(waitElapsed, 0.4, "the consumer stop returned before its 500 ms bound")
        XCTAssertLessThan(waitElapsed, 1.5, "the consumer stop waited indefinitely for a blocked tap block")
        XCTAssertEqual(
            AbandonedAudioStorage.count,
            abandonedBefore,
            "the timed-out consumer stop retained the ring instead of the consumer block holding it"
        )
        let resetBegan = CACurrentMediaTime()
        engine.reset()
        let resetElapsed = CACurrentMediaTime() - resetBegan
        XCTAssertLessThan(resetElapsed, 0.2, "reset waited again for a consumer that had already timed out")
        release.signal()
        released = true
        let unblocked = await waitForSignal(afterBlock)
        XCTAssertTrue(unblocked, "the tap block did not return after release")
        standby.shutdown()
        XCTAssertEqual(hardware.createCount, hardware.destroyCount)
        XCTAssertTrue(hardware.violations.isEmpty, "the fake HAL recorded violations: \(hardware.violations)")
    }

    // MARK: - Real HAL listener delivery thread

    private final class ListenerProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var flags: [Int32] = []
        func record(_ flag: Int32) {
            lock.lock()
            flags.append(flag)
            lock.unlock()
        }
        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return flags.count
        }
        var mainFlags: [Int32] {
            lock.lock()
            defer { lock.unlock() }
            return flags
        }
    }

    private final class MadeDevice: @unchecked Sendable {
        private let lock = NSLock()
        private var device: AudioDeviceID?
        private var failure: String?
        func set(device: AudioDeviceID) {
            lock.lock()
            self.device = device
            lock.unlock()
        }
        func set(failure: String) {
            lock.lock()
            self.failure = failure
            lock.unlock()
        }
        var result: (device: AudioDeviceID?, failure: String?) {
            lock.lock()
            defer { lock.unlock() }
            return (device, failure)
        }
    }

    private nonisolated static func makePrivateAggregateDevice() throws -> AudioDeviceID {
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "DotTestAggregate-\(UUID().uuidString)",
            kAudioAggregateDeviceUIDKey as String: "com.anandlo.dot.test.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey as String: 1,
            kAudioAggregateDeviceSubDeviceListKey as String: [],
        ]
        var device = AudioDeviceID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &device)
        guard status == noErr, device != AudioDeviceID(kAudioObjectUnknown) else {
            throw NSError(
                domain: "DirectCaptureTests",
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "AudioHardwareCreateAggregateDevice failed with \(status)"]
            )
        }
        return device
    }

    func testRealHALPropertyListenerFiresOnANewAggregateOffTheMainThreadEvenWithTheMainThreadBlocked() async throws {
        let hardware = LiveAudioHardware()
        let probe = ListenerProbe()
        let fired = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "com.anandlo.dot.test.hal-listener")
        try hardware.addListener(property: .deviceList, queue: queue) {
            probe.record(pthread_main_np())
            fired.signal()
        }
        var created: [AudioDeviceID] = []
        defer {
            for device in created {
                _ = AudioHardwareDestroyAggregateDevice(device)
            }
        }
        created.append(try Self.makePrivateAggregateDevice())
        await assertEventually(
            { probe.count >= 1 },
            "the device-list listener did not fire for a new private aggregate device",
            timeout: 3
        )
        XCTAssertEqual(
            probe.mainFlags.first,
            0,
            "the HAL delivered the property listener on the main thread"
        )
        // Drain the signal of the first event, then repeat the event from
        // another thread while the main thread waits on this semaphore and
        // cannot run its run loop.
        while Self.waitBlocking(fired, timeout: .now()) == .success {}
        let before = probe.count
        let deviceMade = DispatchSemaphore(value: 0)
        let made = MadeDevice()
        DispatchQueue.global().async {
            do {
                made.set(device: try Self.makePrivateAggregateDevice())
            } catch {
                made.set(failure: String(describing: error))
            }
            deviceMade.signal()
        }
        let firedWhileBlocked = Self.waitBlocking(fired, timeout: .now() + 2)
        let creationFinished = Self.waitBlocking(deviceMade, timeout: .now() + 2)
        let result = made.result
        if let device = result.device { created.append(device) }
        XCTAssertNil(result.failure, "the second private aggregate device failed: \(String(describing: result.failure))")
        XCTAssertEqual(creationFinished, .success)
        XCTAssertEqual(
            firedWhileBlocked,
            .success,
            "the property listener did not fire while the main thread was blocked"
        )
        XCTAssertEqual(probe.count, before + 1, "the blocked-main event did not fire once")
        XCTAssertEqual(
            probe.mainFlags.last,
            0,
            "the HAL delivered the blocked-main property listener on the main thread"
        )
        XCTAssertEqual(probe.mainFlags.filter { $0 != 0 }.count, 0, "every callback must run off the main thread")
    }

}

import AppKit
import AVFoundation
import DotCore
import XCTest
@testable import Dot

/// What a network provider is sent for the first take of a microphone.
///
/// The take teaches the microphone its room floor, and the request is trimmed
/// with that floor, so the quiet lead-in is not sent.
@MainActor
final class FirstTakeCalibrationTests: XCTestCase {
    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func get() -> Value { lock.withLock { value } }
        func set(_ newValue: Value) { lock.withLock { value = newValue } }
    }

    private struct RecordingProvider: Provider {
        let id: String = ProviderIdentifier.openAI
        let displayName: String = "OpenAI"
        let stopped = Box(false)
        /// The samples of every request sent once the take has stopped.
        let sent = Box<[Int]>([])

        func isAvailable() async -> Bool { true }

        func transcribe(wav: Data, model: String?, language: String?) async throws -> String {
            // A live partial gets no words, so the stop owes the whole take.
            guard stopped.get() else { return "" }
            sent.set(sent.get() + [try WAVWriter.samples(in: wav).count])
            return "words"
        }
    }

    private final class Capture: CaptureEngine, @unchecked Sendable {
        private typealias Tap = (AVAudioPCMBuffer, AVAudioTime) -> Void
        private let format: AVAudioFormat
        private let tapBox = Box<Tap?>(nil)
        private let runningBox = Box(false)
        private let identity = NSObject()
        private let device = "first-take-\(UUID().uuidString)"

        init() throws {
            format = try XCTUnwrap(AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false
            ))
        }

        var configurationIdentity: AnyObject? { identity }
        func selectInputDevice(uid: String) throws {}
        func inputFormat(forBus bus: AVAudioNodeBus) -> AVAudioFormat { format }
        func installTap(
            onBus bus: AVAudioNodeBus,
            bufferSize: AVAudioFrameCount,
            format: AVAudioFormat?,
            block: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
        ) {
            tapBox.set(block)
        }
        func removeTap(onBus bus: AVAudioNodeBus) { tapBox.set(nil) }
        func prepare() {}
        func start() throws { runningBox.set(true) }
        func stop() { runningBox.set(false) }
        func reset() { runningBox.set(false) }
        var isRunning: Bool { runningBox.get() }
        func currentDeviceUID() -> String? { device }

        /// A tenth of a second of a 440 Hz tone.
        func push(amplitude: Float) {
            guard let tap = tapBox.get(),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800),
                  let channel = buffer.floatChannelData?[0]
            else { return }
            buffer.frameLength = 4_800
            for frame in 0..<4_800 {
                channel[frame] = amplitude * Float(sin(2 * Double.pi * 440 * Double(frame) / 48_000))
            }
            tap(buffer, AVAudioTime(sampleTime: 0, atRate: 48_000))
        }
    }

    private func waitUntil(_ message: String, predicate: @escaping @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail("timed out: \(message)")
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func testTheFirstTakeOfAMicrophoneIsSentWithoutItsQuietLeadIn() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-first-take-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let hud = HUD(offscreen: true)
        defer {
            hud.hide()
            try? FileManager.default.removeItem(at: folder)
        }
        let capture = try Capture()
        let recorder = Recorder(environment: Recorder.Environment(
            makeEngine: { capture },
            isAuthorized: { true },
            deliver: { MainThreadTick.run($0) }
        ))
        let delegate = AppDelegate(
            hud: hud, recorder: recorder, historyURL: folder.appendingPathComponent("history.json")
        )
        delegate.suppressMenuRefreshForTesting(true)
        delegate.setConfigurationForTesting(provider: ProviderIdentifier.openAI)
        delegate.updateConfigurationForTesting { $0.microphoneCalibration = [:] }
        let provider = RecordingProvider()
        delegate.setProviderForTesting(provider)
        delegate.microphoneAccess = AppDelegate.MicrophoneAccess(status: { .authorized }, request: { true })

        delegate.beginRecordingForTesting()
        await waitUntil("recording") { delegate.state == .recording }
        // A second of room tone, then a second of voice.
        for _ in 0..<10 { capture.push(amplitude: 0.001) }
        for _ in 0..<10 { capture.push(amplitude: 0.3) }
        await waitUntil("audio published") { recorder.sampleCount > 30_000 }
        let published = recorder.sampleCount
        provider.stopped.set(true)
        delegate.stopRecordingForTesting()
        await waitUntil("the request") { !provider.sent.get().isEmpty }
        await waitUntil("idle") { delegate.state == .idle }

        let sent = try XCTUnwrap(provider.sent.get().first)
        print("FIRST_TAKE published=\(published) sent=\(sent)")
        XCTAssertLessThan(sent, published - 8_000, "the quiet lead-in was sent: no floor was known yet")
        XCTAssertGreaterThan(sent, 16_000, "the voice was cut")
    }
}

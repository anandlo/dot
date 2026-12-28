import AppKit
import AVFoundation
import XCTest
import DotCore
@testable import Dot

@MainActor
final class AppleLivePreviewAppTests: XCTestCase {
    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ value: Value) { self.value = value }

        func get() -> Value {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set(_ newValue: Value) {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }

    private final class ExpectationSignal: @unchecked Sendable {
        let expectation: XCTestExpectation
        private let lock = NSLock()
        private var fulfilled = false

        init(_ expectation: XCTestExpectation) {
            self.expectation = expectation
        }

        func fulfill() {
            lock.lock()
            guard !fulfilled else {
                lock.unlock()
                return
            }
            fulfilled = true
            lock.unlock()
            expectation.fulfill()
        }
    }

    private struct FixedProvider: Provider {
        let id: String = ProviderIdentifier.apple
        let displayName: String = "Apple Speech"
        let finalText: String
        /// The samples of every request that was sent.
        let sent = Box<[Int]>([])

        func isAvailable() async -> Bool { true }

        func transcribe(wav: Data, model: String?, language: String?) async throws -> String {
            sent.set(sent.get() + [try WAVWriter.samples(in: wav).count])
            return finalText
        }
    }

    private final class ScriptedEngine: AppleLiveSpeechEngine, @unchecked Sendable {
        private let handlerBox = Box<(@Sendable (AppleLiveSpeechResult) -> Void)?>(nil)
        private let fedBox = Box<[Int16]>([])
        private let startCountBox = Box(0)
        private let startErrorBox = Box<Error?>(nil)
        private let continuationBox = Box<CheckedContinuation<Void, Never>?>(nil)
        private let failureBox = Box<(@Sendable (Error) -> Void)?>(nil)
        private let suspendsStart: Bool
        let clearsHandlerOnCancel: Bool
        /// What the engine does between the closed input and its last result.
        let onFinish = Box<(@Sendable () async -> Void)?>(nil)
        let finishes = Box(0)
        let cancels = Box(0)

        init(
            startError: Error? = nil,
            clearsHandlerOnCancel: Bool = false,
            suspendsStart: Bool = false
        ) {
            startErrorBox.set(startError)
            self.clearsHandlerOnCancel = clearsHandlerOnCancel
            self.suspendsStart = suspendsStart
        }

        func start(
            locale: Locale,
            onResult: @escaping @Sendable (AppleLiveSpeechResult) -> Void,
            onFailure: @escaping @Sendable (Error) -> Void
        ) async throws {
            failureBox.set(onFailure)
            startCountBox.set(startCountBox.get() + 1)
            if let error = startErrorBox.get() { throw error }
            if suspendsStart {
                await withCheckedContinuation { continuationBox.set($0) }
            }
            handlerBox.set(onResult)
        }

        func resumeStart() {
            let continuation = continuationBox.get()
            continuationBox.set(nil)
            continuation?.resume()
        }

        func fail(_ error: Error) {
            failureBox.get()?(error)
        }

        func feed(_ samples: [Int16]) async throws {
            fedBox.set(fedBox.get() + samples)
        }

        func finishInput() {}

        func finishAndWait() async throws {
            finishes.set(finishes.get() + 1)
            await onFinish.get()?()
        }

        func cancelAndFinishNow() async {
            cancels.set(cancels.get() + 1)
            if clearsHandlerOnCancel { handlerBox.set(nil) }
        }

        func emit(_ text: String, start: Double = 0, duration: Double = 1, isFinal: Bool = false) {
            handlerBox.get()?(AppleLiveSpeechResult(
                text: text,
                isFinal: isFinal,
                range: AppleLiveAudioRange(start: start, duration: duration),
                finalizedThrough: isFinal ? start + duration : start
            ))
        }

        var fed: [Int16] { fedBox.get() }
        var startCount: Int { startCountBox.get() }
    }

    private final class Capture: CaptureEngine, @unchecked Sendable {
        private typealias Tap = (AVAudioPCMBuffer, AVAudioTime) -> Void
        private let format: AVAudioFormat
        private let tapBox = Box<Tap?>(nil)
        private let runningBox = Box(false)
        private let identity = NSObject()

        init() throws {
            format = try XCTUnwrap(AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000,
                channels: 1,
                interleaved: false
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

        func currentDeviceUID() -> String? { "test-device" }

        func push(frames: Int = 4_800, amplitude: Float = 0.3) {
            guard let tap = tapBox.get() else { return }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                  let channel = buffer.floatChannelData?[0] else { return }
            buffer.frameLength = AVAudioFrameCount(frames)
            for frame in 0..<frames {
                channel[frame] = amplitude * Float(sin(2 * Double.pi * 440 * Double(frame) / format.sampleRate))
            }
            tap(buffer, AVAudioTime(sampleTime: 0, atRate: format.sampleRate))
        }
    }

    private final class SuspendGate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if open {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        func openGate() {
            lock.lock()
            guard !open else {
                lock.unlock()
                return
            }
            open = true
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in pending { waiter.resume() }
        }
    }

    private final class AssetCounters: @unchecked Sendable {
        private let reserveBox = Box(0)
        private let releaseBox = Box(0)

        var reserveCount: Int { reserveBox.get() }
        var releaseCount: Int { releaseBox.get() }

        func makeAssets() -> AppleSpeechAssets {
            AppleSpeechAssets(inventory: AppleSpeechAssets.Inventory(
                reserve: { _ in
                    _ = self.reserveBox.get()
                    self.reserveBox.set(self.reserveBox.get() + 1)
                    return self.reserveBox.get() == 1
                },
                release: { _ in
                    self.releaseBox.set(self.releaseBox.get() + 1)
                    return true
                }
            ))
        }
    }

    /// The engines of a rig's takes. Each take opens one of its own, and the
    /// last one is the one a test pushes audio into.
    private final class Captures: @unchecked Sendable {
        private let last: Box<Capture>

        init() throws { last = Box(try Capture()) }

        var latest: Capture { last.get() }

        func open() throws -> Capture {
            let capture = try Capture()
            last.set(capture)
            return capture
        }
    }

    private struct Rig {
        let delegate: AppDelegate
        let hud: HUD
        let captures: Captures
        var capture: Capture { captures.latest }
        let recorder: Recorder
        let historyURL: URL
        let folder: URL
        let engine: ScriptedEngine
        let provider: FixedProvider
    }

    private func makeRig(
        finalText: String = "the one-shot result",
        engine: ScriptedEngine? = nil,
        assets: AppleSpeechAssets? = nil,
        beforeDrain: (@Sendable () -> Void)? = nil
    ) throws -> Rig {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-apple-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let historyURL = folder.appendingPathComponent("history.json")
        let hud = HUD(offscreen: true)
        let captures = try Captures()
        var environment = Recorder.Environment(
            makeEngine: { try! captures.open() },
            isAuthorized: { true },
            deliver: { MainThreadTick.run($0) }
        )
        environment.beforeDrain = beforeDrain
        let recorder = Recorder(environment: environment)
        let delegate = AppDelegate(hud: hud, recorder: recorder, historyURL: historyURL)
        delegate.suppressMenuRefreshForTesting(true)
        delegate.setConfigurationForTesting(provider: ProviderIdentifier.apple)
        let provider = FixedProvider(finalText: finalText)
        delegate.setProviderForTesting(provider)
        delegate.microphoneAccess = AppDelegate.MicrophoneAccess(status: { .authorized }, request: { true })
        let engine = engine ?? ScriptedEngine()
        delegate.applePreviewEngineFactoryForTesting = { engine }
        delegate.setApplePreviewLocaleForTesting(Locale(identifier: "en_US"))
        delegate.setApplePreviewAssetsForTesting(assets ?? AppleSpeechAssets(inventory: AppleSpeechAssets.Inventory(
            reserve: { _ in true },
            release: { _ in true }
        )))
        return Rig(
            delegate: delegate,
            hud: hud,
            captures: captures,
            recorder: recorder,
            historyURL: historyURL,
            folder: folder,
            engine: engine,
            provider: provider
        )
    }

    private func clean(_ rig: Rig) {
        rig.hud.hide()
        try? FileManager.default.removeItem(at: rig.folder)
    }

    private func drainMainActor() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func waitUntil(
        _ message: String,
        timeout: TimeInterval = 5,
        predicate: @escaping @MainActor () -> Bool
    ) async {
        let signal = ExpectationSignal(expectation(description: message))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        timer.setEventHandler {
            guard MainActor.assumeIsolated({ predicate() }) else { return }
            signal.fulfill()
            timer.cancel()
        }
        timer.resume()
        defer { timer.cancel() }
        await fulfillment(of: [signal.expectation], timeout: timeout)
    }

    private func startTake(_ rig: Rig) async {
        rig.delegate.beginRecordingForTesting()
        await waitUntil("recording state") { rig.delegate.state == .recording }
        rig.capture.push()
        await waitUntil("published samples") { rig.recorder.sampleCount > 0 }
        await waitUntil("preview engine start") { rig.engine.startCount == 1 }
    }

    private func waitForHistory(_ rig: Rig, text: String) async {
        await waitUntil("history text \(text)") {
            HistoryStore.loadEntries(from: rig.historyURL).first?.text == text
        }
    }

    func testLiveTextReachesTheCardUntilStopAndTheStopDeliversTheSessionsWords() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        rig.engine.emit("preview words")
        await drainMainActor()
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "preview words")

        // The transcript replaces the live words, so the card is read while the
        // engine is still finishing and nothing can have been delivered.
        let gate = holdFinish(rig.engine)
        rig.delegate.stopRecordingForTesting()
        rig.engine.emit("late words", start: 1)
        await waitUntil("the engine is finishing") { rig.engine.finishes.get() == 1 }
        await drainMainActor()
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.mode, .working)
        XCTAssertEqual(rig.hud.debugModel.liveText, "preview words", "the words left the card at Stop")
        // Later partials change only the frame model, which the card draws.
        XCTAssertEqual(rig.hud.debugFrameModel.liveText, "preview words", "the card was redrawn after Stop")

        gate.openGate()
        await waitForHistory(rig, text: "preview words late words")
    }

    /// A take writes only the menu bar glyph; the menu that opens after it
    /// rebuilds and lists the words the take delivered.
    func testTheMenuOpenedAfterATakeListsTheNewTranscript() async throws {
        _ = NSApplication.shared
        let words = "words the menu must list"
        let rig = try makeRig(finalText: words)
        defer {
            rig.delegate.removeStatusItemForTesting()
            clean(rig)
        }
        rig.delegate.suppressMenuRefreshForTesting(false)
        rig.delegate.installStatusItemForTesting()
        let rebuilds = rig.delegate.menuRebuildCount

        await startTake(rig)
        XCTAssertEqual(rig.delegate.statusMenuStateForTesting?.isRecording, true, "the glyph missed the recording")
        rig.delegate.stopRecordingForTesting()
        await waitForHistory(rig, text: words)
        await waitUntil("the take finished") { rig.delegate.state == .idle }

        XCTAssertEqual(rig.delegate.statusMenuStateForTesting?.isRecording, false, "the glyph still shows a recording")
        XCTAssertEqual(rig.delegate.menuRebuildCount, rebuilds, "the take rebuilt the whole menu")
        let menu = try XCTUnwrap(rig.delegate.openedStatusMenuForTesting())
        XCTAssertEqual(rig.delegate.menuRebuildCount, rebuilds + 1, "opening the menu did not rebuild it")
        XCTAssertTrue(
            Self.titles(in: menu).contains(words),
            "the opened menu does not list the new transcript: \(Self.titles(in: menu))"
        )
    }

    private static func titles(in menu: NSMenu) -> [String] {
        menu.items.flatMap { item in
            [item.title] + (item.submenu.map { titles(in: $0) } ?? [])
        }
    }

    func testLateScriptedResultDoesNotReachTheCardAfterStop() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        rig.engine.emit("before stop")
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "before stop")

        rig.delegate.stopRecordingForTesting()
        rig.hud.showRecording(elapsed: "0:00")
        await drainMainActor()
        rig.engine.emit("after stop")
        await drainMainActor()
        await drainMainActor()
        XCTAssertNotEqual(rig.hud.debugModel.liveText, "after stop")
    }

    func testLateScriptedResultDoesNotReachTheCardAfterEscape() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        rig.engine.emit("before escape")
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "before escape")

        rig.delegate.cancelRecordingForTesting()
        rig.hud.showRecording(elapsed: "0:00")
        rig.engine.emit("after escape")
        await drainMainActor()
        await drainMainActor()
        XCTAssertNotEqual(rig.hud.debugModel.liveText, "after escape")
    }

    func testLateScriptedResultDoesNotReachTheCardAfterQuit() async throws {
        _ = NSApplication.shared
        let rig = try makeRig(engine: ScriptedEngine(clearsHandlerOnCancel: true))
        defer { clean(rig) }

        await startTake(rig)
        rig.engine.emit("before quit")
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "before quit")

        rig.delegate.beginQuit()
        rig.engine.emit("after quit")
        await drainMainActor()
        await drainMainActor()
        XCTAssertNotEqual(rig.hud.debugModel.liveText, "after quit")
    }

    func testLateResultFromAnEndedTakeDoesNotReachAnImmediateRestart() async throws {
        _ = NSApplication.shared
        let oldEngine = ScriptedEngine(clearsHandlerOnCancel: false)
        let rig = try makeRig(engine: oldEngine)
        defer { clean(rig) }

        await startTake(rig)
        rig.delegate.stopRecordingForTesting()
        await waitUntil("idle after stop") { rig.delegate.state == .idle }

        let nextEngine = ScriptedEngine()
        rig.delegate.applePreviewEngineFactoryForTesting = { nextEngine }
        rig.delegate.beginRecordingForTesting()
        await waitUntil("restarted recording state") { rig.delegate.state == .recording }
        oldEngine.emit("stale preview")
        await drainMainActor()
        await drainMainActor()
        XCTAssertNotEqual(rig.hud.debugModel.liveText, "stale preview")
        XCTAssertEqual(rig.hud.debugModel.liveText, "")
    }

    func testPreviewSetupFailureLeavesTheOneShotTextIntact() async throws {
        _ = NSApplication.shared
        let failing = ScriptedEngine(startError: ProviderError.unsupported("no asset"))
        let rig = try makeRig(engine: failing)
        defer { clean(rig) }

        await startTake(rig)
        await waitUntil("failing engine start") { failing.startCount == 1 }
        rig.capture.push()
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "")

        rig.delegate.stopRecordingForTesting()
        await waitForHistory(rig, text: "the one-shot result")
    }

    func testAStaleStartupCannotCancelTheNextTake() async throws {
        _ = NSApplication.shared
        let counters = AssetCounters()
        let assets = counters.makeAssets()
        let first = ScriptedEngine(suspendsStart: true)
        let rig = try makeRig(engine: first, assets: assets)
        defer { clean(rig) }

        rig.delegate.beginRecordingForTesting()
        await waitUntil("first recording state") { rig.delegate.state == .recording }
        rig.capture.push()
        await waitUntil("first preview engine start") { first.startCount == 1 }

        // The first stop waits for its session to start; here it gives up at once.
        rig.delegate.appleLiveDeadlineForTesting = {}
        rig.delegate.stopRecordingForTesting()
        await waitUntil("idle after first stop") { rig.delegate.state == .idle }

        let second = ScriptedEngine()
        rig.delegate.applePreviewEngineFactoryForTesting = { second }
        rig.delegate.beginRecordingForTesting()
        await waitUntil("second recording state") { rig.delegate.state == .recording }
        rig.capture.push()
        await waitUntil("second preview engine start") { second.startCount == 1 }

        first.resumeStart()
        await drainMainActor()
        await drainMainActor()
        second.emit("second words")
        await drainMainActor()
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "second words")
        let users = await assets.userCount(for: Locale(identifier: "en_US"))
        XCTAssertEqual(users, 1, "the stale startup did not leave only the next take as a user")
        XCTAssertEqual(counters.releaseCount, 1, "the stale startup did not release its own user")
    }

    func testStopDoesNotWaitForAssetRelease() async throws {
        _ = NSApplication.shared
        let gate = SuspendGate()
        let assets = AppleSpeechAssets(inventory: AppleSpeechAssets.Inventory(
            reserve: { _ in true },
            release: { _ in
                await gate.wait()
                return true
            }
        ))
        let rig = try makeRig(assets: assets)
        defer { clean(rig) }

        await startTake(rig)
        rig.engine.emit("live words")
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "live words")

        rig.delegate.stopRecordingForTesting()
        await waitUntil("stop completed while release was held") {
            rig.delegate.state == .idle
                && HistoryStore.loadEntries(from: rig.historyURL).first?.text == "live words"
        }
        gate.openGate()
    }

    func testPublishGateRejectsStaleTokenWhileStillRecording() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        guard let flag = rig.delegate.applePreviewFlagForTesting() else {
            XCTFail("the preview flag was not installed")
            return
        }
        XCTAssertEqual(rig.delegate.state, .recording)
        XCTAssertFalse(
            rig.delegate.canPublishApplePreviewForTesting(
                token: rig.delegate.staleApplePreviewTokenForTesting(),
                flag: flag
            ),
            "a stale token passed while the take was still recording"
        )
    }

    func testPublishGateRejectsNonRecordingState() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        guard let flag = rig.delegate.applePreviewFlagForTesting() else {
            XCTFail("the preview flag was not installed")
            return
        }
        rig.delegate.setRecordingStateForTesting(.working)
        XCTAssertFalse(
            rig.delegate.canPublishApplePreviewForTesting(
                token: rig.delegate.staleApplePreviewTokenForTesting() - 1,
                flag: flag
            ),
            "a result passed after the card left recording"
        )
    }

    func testPublishGateRejectsWhileQuitIsPending() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        guard let flag = rig.delegate.applePreviewFlagForTesting() else {
            XCTFail("the preview flag was not installed")
            return
        }
        rig.delegate.setQuitPendingForTesting(true)
        XCTAssertFalse(
            rig.delegate.canPublishApplePreviewForTesting(
                token: rig.delegate.staleApplePreviewTokenForTesting() - 1,
                flag: flag
            ),
            "a result passed while quit was pending"
        )
    }

    // MARK: - The stop delivers what the live session heard

    /// Starts a take and records `seconds` of it, all of it fed to the engine.
    private func record(_ rig: Rig, seconds: Double, amplitude: Float = 0.3) async {
        if rig.delegate.state != .recording {
            rig.delegate.beginRecordingForTesting()
            await waitUntil("recording state") { rig.delegate.state == .recording }
            await waitUntil("preview engine start") { rig.engine.startCount == 1 }
        }
        await push(rig, seconds: seconds, amplitude: amplitude)
    }

    private func push(_ rig: Rig, seconds: Double, amplitude: Float = 0.3, engine: ScriptedEngine? = nil) async {
        let engine = engine ?? rig.engine
        let target = rig.recorder.sampleCount + Int(seconds * 16_000) - 1_600
        for _ in 0..<Int((seconds * 10).rounded()) { rig.capture.push(amplitude: amplitude) }
        await waitUntil("\(seconds) s published") { rig.recorder.sampleCount >= target }
        let published = rig.recorder.sampleCount
        await waitUntil("the engine was fed") { engine.fed.count >= published }
    }

    private func history(_ rig: Rig) -> [String] {
        HistoryStore.loadEntries(from: rig.historyURL).map(\.text)
    }

    /// Stops and waits until the stop has put the app back to idle.
    private func stopAndFinish(_ rig: Rig) async {
        rig.delegate.stopRecordingForTesting()
        await waitUntil("the take finished") { rig.delegate.state == .idle }
    }

    func testAStopDeliversTheLiveWordsAndSendsNothing() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await record(rig, seconds: 2)
        rig.engine.emit("one", start: 0, duration: 1, isFinal: true)
        rig.engine.emit("two", start: 1, duration: 1)
        await stopAndFinish(rig)

        await waitForHistory(rig, text: "one two")
        XCTAssertEqual(rig.provider.sent.get(), [], "the take was sent again")
    }

    func testARecognizerThatDiesSendsOnlyTheRestAndJoinsItOnce() async throws {
        _ = NSApplication.shared
        let rig = try makeRig(finalText: "and the rest")
        defer { clean(rig) }

        await record(rig, seconds: 2)
        rig.engine.emit("the start", start: 0, duration: 1, isFinal: true)
        await drainMainActor()
        rig.engine.fail(ProviderError.transport("analyzer failed"))
        await waitUntil("the dead engine was cancelled") { rig.engine.cancels.get() == 1 }
        for _ in 0..<10 { rig.capture.push() }
        await waitUntil("audio after the fault") { rig.recorder.sampleCount >= 46_000 }
        await stopAndFinish(rig)

        await waitForHistory(rig, text: "the start and the rest")
        let total = rig.provider.sent.get()
        XCTAssertEqual(total.count, 1)
        let sent = try XCTUnwrap(total.first)
        XCTAssertLessThan(sent, 34_000, "audio that had words already was sent again")
        XCTAssertGreaterThan(sent, 28_000, "the rest of the take was not sent")
    }

    func testAResultThatArrivesAfterThePressIsDelivered() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }
        let engine = rig.engine
        engine.onFinish.set { engine.emit("after the press", start: 0, duration: 1, isFinal: true) }

        await record(rig, seconds: 1)
        await stopAndFinish(rig)

        await waitForHistory(rig, text: "after the press")
        XCTAssertEqual(rig.provider.sent.get(), [])
    }

    func testTwoTakesInQuickSuccessionKeepTheirOwnWords() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await record(rig, seconds: 1)
        rig.engine.emit("the first take", start: 0, duration: 1)
        await stopAndFinish(rig)
        await waitForHistory(rig, text: "the first take")

        let second = ScriptedEngine()
        rig.delegate.applePreviewEngineFactoryForTesting = { second }
        rig.delegate.beginRecordingForTesting()
        await waitUntil("second recording") { rig.delegate.state == .recording }
        await waitUntil("second engine start") { second.startCount == 1 }
        await push(rig, seconds: 1, engine: second)
        rig.engine.emit("a stray word of the first", start: 1, duration: 0.5)
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "")
        second.emit("the second take", start: 0, duration: 1)
        await drainMainActor()
        await stopAndFinish(rig)

        await waitForHistory(rig, text: "the second take")
        XCTAssertEqual(history(rig), ["the second take", "the first take"])
    }

    /// Holds the engine inside its finish until `release` is called.
    private func holdFinish(_ engine: ScriptedEngine) -> SuspendGate {
        let gate = SuspendGate()
        engine.onFinish.set { await gate.wait() }
        return gate
    }

    func testCancelWhileTheWordsAreFinishingDeliversNothing() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }
        let gate = holdFinish(rig.engine)

        await record(rig, seconds: 1)
        rig.engine.emit("never wanted", start: 0, duration: 1)
        rig.delegate.stopRecordingForTesting()
        await waitUntil("the engine is finishing") { rig.engine.finishes.get() == 1 }
        XCTAssertTrue(rig.delegate.isHearingEscapeForTesting, "Escape was given up before the words were in")

        rig.delegate.cancelRecordingForTesting()

        XCTAssertEqual(rig.delegate.state, .idle)
        XCTAssertFalse(rig.delegate.isHearingEscapeForTesting)
        await waitUntil("the session was ended") { rig.engine.cancels.get() == 1 }
        gate.openGate()
        await drainMainActor()
        await drainMainActor()
        XCTAssertEqual(history(rig), [])
        XCTAssertEqual(rig.provider.sent.get(), [])
    }

    func testAPressRightAfterCancellingTheWordsStartsANewTake() async throws {
        _ = NSApplication.shared
        // The audio queue is held inside the first drain, as a slow device
        // restart holds it.
        let held = DispatchSemaphore(value: 0)
        let holds = Box(true)
        let rig = try makeRig(beforeDrain: {
            guard holds.get() else { return }
            holds.set(false)
            held.wait()
        })
        defer {
            held.signal()
            clean(rig)
        }

        await record(rig, seconds: 1)
        rig.engine.emit("cancelled words", start: 0, duration: 1)
        rig.delegate.stopRecordingForTesting()
        rig.delegate.cancelRecordingForTesting()
        XCTAssertEqual(rig.delegate.state, .idle)

        let second = ScriptedEngine()
        rig.delegate.applePreviewEngineFactoryForTesting = { second }
        rig.delegate.beginRecordingForTesting()
        await drainMainActor()
        XCTAssertNotEqual(rig.delegate.state, .idle, "the press after a cancel was refused")
        held.signal()
        await waitUntil("second recording") { rig.delegate.state == .recording }
        await waitUntil("second engine start") { second.startCount == 1 }
        rig.engine.emit("cancelled words again", start: 0, duration: 1)
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "", "the cancelled take reached the new card")

        await push(rig, seconds: 1, engine: second)
        second.emit("new words", start: 0, duration: 1)
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "new words")
        await stopAndFinish(rig)

        await waitForHistory(rig, text: "new words")
        XCTAssertEqual(history(rig), ["new words"])
        XCTAssertEqual(rig.provider.sent.get(), [])
    }

    func testQuitWhileTheWordsAreFinishingDeliversNothingAndEndsTheSession() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }
        let gate = holdFinish(rig.engine)

        await record(rig, seconds: 1)
        rig.engine.emit("never wanted", start: 0, duration: 1)
        rig.delegate.stopRecordingForTesting()
        await waitUntil("the engine is finishing") { rig.engine.finishes.get() == 1 }

        rig.delegate.beginQuit()

        await waitUntil("the session was ended") { rig.engine.cancels.get() == 1 }
        gate.openGate()
        await drainMainActor()
        await drainMainActor()
        XCTAssertEqual(history(rig), [])
        XCTAssertEqual(rig.provider.sent.get(), [])
    }

    func testAMicrophoneThatDiesKeepsTheConfirmedWordsAndSendsTheRest() async throws {
        _ = NSApplication.shared
        let rig = try makeRig(finalText: "and the rest")
        defer { clean(rig) }

        await record(rig, seconds: 2)
        rig.engine.emit("kept words", start: 0, duration: 1, isFinal: true)
        rig.engine.emit("open words", start: 1, duration: 1)
        await drainMainActor()
        rig.delegate.failRecordingForTesting("The microphone went away.")
        await waitUntil("the take finished") { rig.delegate.state == .idle }

        await waitForHistory(rig, text: "kept words and the rest")
        let sent = try XCTUnwrap(rig.provider.sent.get().first)
        XCTAssertLessThan(sent, 18_000, "audio that had words already was sent again")
        await waitUntil("the session was ended") { rig.engine.cancels.get() == 1 }
    }

    func testAStopWhileTheSessionIsStartingStillDeliversItsWords() async throws {
        _ = NSApplication.shared
        let engine = ScriptedEngine(suspendsStart: true)
        let rig = try makeRig(engine: engine)
        defer { clean(rig) }
        engine.onFinish.set { engine.emit("yes", start: 0, duration: 1, isFinal: true) }

        rig.delegate.beginRecordingForTesting()
        await waitUntil("recording state") { rig.delegate.state == .recording }
        await waitUntil("engine start") { engine.startCount == 1 }
        for _ in 0..<10 { rig.capture.push() }
        await waitUntil("published samples") { rig.recorder.sampleCount > 12_000 }
        rig.delegate.stopRecordingForTesting()
        await drainMainActor()
        engine.resumeStart()

        await waitForHistory(rig, text: "yes")
        XCTAssertEqual(rig.provider.sent.get(), [])
        XCTAssertGreaterThan(engine.fed.count, 12_000)
    }

    func testAHungRecognizerHandsTheRestToTheOldPathAtTheDeadline() async throws {
        _ = NSApplication.shared
        let rig = try makeRig(finalText: "and the rest")
        defer { clean(rig) }
        let finishGate = holdFinish(rig.engine)
        let deadlineGate = SuspendGate()
        rig.delegate.appleLiveDeadlineForTesting = { await deadlineGate.wait() }

        await record(rig, seconds: 2)
        rig.engine.emit("in time", start: 0, duration: 1, isFinal: true)
        rig.delegate.stopRecordingForTesting()
        await waitUntil("the engine is finishing") { rig.engine.finishes.get() == 1 }
        XCTAssertEqual(history(rig), [], "the stop did not wait for the session")
        deadlineGate.openGate()

        await waitForHistory(rig, text: "in time and the rest")
        let sent = try XCTUnwrap(rig.provider.sent.get().first)
        XCTAssertLessThan(sent, 18_000)
        await waitUntil("the hung engine was cancelled") { rig.engine.cancels.get() == 1 }
        finishGate.openGate()
    }

    func testASilentTakeSaysNothingWasHeardAndSendsNothing() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await record(rig, seconds: 1, amplitude: 0)
        await stopAndFinish(rig)

        XCTAssertEqual(rig.hud.debugMode, .message(
            text: "No speech was recognised in the recording.", symbol: "info.circle"
        ))
        XCTAssertEqual(rig.provider.sent.get(), [])
        XCTAssertEqual(history(rig), [])
    }

    func testSoundTheLiveSessionMadeNoWordsOfIsSentTheOldWay() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await record(rig, seconds: 1)
        await stopAndFinish(rig)

        await waitForHistory(rig, text: "the one-shot result")
        XCTAssertGreaterThan(try XCTUnwrap(rig.provider.sent.get().first), 14_000)
    }

    func testABurstOfResultsRedrawsTheCardOnce() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await record(rig, seconds: 1)
        let before = rig.delegate.livePublishCountForTesting
        for word in 0..<20 { rig.engine.emit("word \(word)") }
        await drainMainActor()
        await drainMainActor()

        XCTAssertEqual(rig.delegate.livePublishCountForTesting - before, 1)
        XCTAssertEqual(rig.hud.debugModel.liveText, "word 19")
    }

    func testTheStopLogsHowTheLiveSessionEndedAndNoWords() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }
        let url = rig.folder.appendingPathComponent(Log.fileName)
        let previous = Log.shared.url
        XCTAssertTrue(Log.shared.openFile(at: url))
        defer { if let previous { _ = Log.shared.openFile(at: previous) } }

        await record(rig, seconds: 2)
        rig.engine.emit("zanzibar", start: 0.5, duration: 1, isFinal: true)
        await stopAndFinish(rig)
        await waitForHistory(rig, text: "zanzibar")
        Log.shared.flush()

        let text = try String(contentsOf: url, encoding: .utf8)
        let lines = text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }.filter { $0["event"] as? String == "transcription.live.finished" }
        XCTAssertEqual(lines.count, 1)
        let line = try XCTUnwrap(lines.first)
        XCTAssertEqual(line["outcome"] as? String, "finished")
        XCTAssertEqual(line["finals"] as? Int, 1)
        XCTAssertGreaterThan(line["samples"] as? Int ?? 0, 30_000)
        XCTAssertEqual(line["uncovered_samples"] as? Int, 0)
        XCTAssertEqual(line["longest_gap_ms"] as? Int, 500)
        XCTAssertNotNil(line["wait_ms"] as? Int)
        XCTAssertFalse(text.contains("zanzibar"), "the log holds words of the take")
    }

    func testAnalyzerFailureKeepsTheWordsOnTheCard() async throws {
        _ = NSApplication.shared
        let rig = try makeRig()
        defer { clean(rig) }

        await startTake(rig)
        rig.engine.emit("visible words")
        await drainMainActor()
        XCTAssertEqual(rig.hud.debugModel.liveText, "visible words")

        rig.engine.fail(ProviderError.transport("analyzer failed"))
        await waitUntil("the dead engine was cancelled") { rig.engine.cancels.get() == 1 }
        await drainMainActor()
        XCTAssertEqual(rig.delegate.state, .recording)
        XCTAssertEqual(rig.hud.debugModel.liveText, "visible words", "a dead recognizer took the words off the card")
    }
}

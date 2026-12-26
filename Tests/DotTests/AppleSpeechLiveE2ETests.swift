import Foundation
import XCTest
@testable import DotCore
@testable import Dot
import Speech

final class AppleSpeechLiveE2ETests: XCTestCase {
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

        func append(_ element: Value.Element) where Value: RangeReplaceableCollection {
            lock.lock()
            value.append(element)
            lock.unlock()
        }
    }

    private struct Update: Encodable {
        let ms: Int
        let samples_fed: Int
        let text: String
    }

    private struct Summary: Encodable {
        let variant: String
        let clip_samples: Int
        let first_preview_ms: Int?
        let first_preview_samples_fed: Int?
        let last_feed_ms: Int?
        let update_count: Int
        let live_update_count: Int
        let live_distinct_texts: Int
        let live_spread_ms: Int
        let updates: [Update]
        let preview_text: String
        let final_text: String
        let final_duration_ms: Int
        let preview_before_final_ms: Int?
        let resemblance: Double
    }

    private func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let error = Pipe()
        process.standardError = error
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(data: error.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw XCTSkip("\(executable) could not prepare the fixture: \(detail)")
        }
    }

    private func words(_ text: String) -> Set<String> {
        Set(
            text.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count > 2 }
        )
    }

    private func resemblance(_ preview: String, _ final: String) -> Double {
        let previewWords = words(preview)
        let finalWords = words(final)
        guard !previewWords.isEmpty, !finalWords.isEmpty else { return 0 }
        return Double(previewWords.intersection(finalWords).count) / Double(finalWords.count)
    }

    func testRealSpeechUpdatesThePreviewBeforeTheOneShotFinalText() async throws {
        guard let directory = ProcessInfo.processInfo.environment["DOT_APPLE_LIVE_E2E_DIR"] else {
            throw XCTSkip("DOT_APPLE_LIVE_E2E_DIR is not set")
        }
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("the streaming transcriber needs macOS 26")
        }
        let installed = await SpeechTranscriber.installedLocales
        let wanted = AppleSpeechProvider.modelIdentifier("en_US")
        guard installed.contains(where: {
            AppleSpeechProvider.modelIdentifier($0.identifier(.bcp47)) == wanted
        }) else {
            throw XCTSkip("the en_US speech asset is not installed")
        }

        let variant = ProcessInfo.processInfo.environment["DOT_APPLE_LIVE_E2E_VARIANT"] ?? "fast"

        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("speech.aiff")
        let wavURL = folder.appendingPathComponent("speech-16k.wav")
        try run("/usr/bin/say", [
            "-v", "Alex", "-o", source.path,
            "Dot live preview test. The quick brown fox jumps over the lazy dog.",
        ])
        try run("/usr/bin/afconvert", [
            "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", source.path, wavURL.path,
        ])
        let samples = try WAVWriter.samples(in: Data(contentsOf: wavURL))
        guard !samples.isEmpty else {
            throw XCTSkip("the generated speech fixture has no samples")
        }

        let store = AudioSampleStore()
        let updates = Box<[Update]>([])
        let fedSamples = Box(0)
        let startedAt = Date()
        let session = AppleSpeechLiveSession(
            engine: AppleSpeechStreamingEngine(),
            source: store,
            isCurrent: { true },
            onResult: { result in
                let ms = Int((Date().timeIntervalSince(startedAt) * 1000).rounded())
                updates.append(Update(
                    ms: ms,
                    samples_fed: fedSamples.get(),
                    text: result.text
                ))
            },
            onTermination: { _ in }
        )
        try await session.start(localeIdentifier: "en_US")

        let slice = WAVSpec.sampleRate / 10
        var offset = 0
        var lastFeedMs: Int?
        while offset < samples.count {
            let upper = min(offset + slice, samples.count)
            store.append(contentsOf: Array(samples[offset..<upper]))
            offset = upper
            fedSamples.set(offset)
            lastFeedMs = Int((Date().timeIntervalSince(startedAt) * 1000).rounded())
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .seconds(1))

        let finalStartedAt = Date()
        let finalText = try await AppleSpeechProvider().transcribe(
            wav: WAVWriter.encode(samples: samples),
            model: nil,
            language: nil
        )
        let finalDuration = Int((Date().timeIntervalSince(finalStartedAt) * 1000).rounded())
        await session.cancelAndFinishNow()

        let recorded = updates.get()
        let live = recorded.filter { $0.samples_fed < samples.count }
        let previewText = recorded.last?.text ?? ""
        let first = recorded.first
        let firstLive = live.first
        let lastLive = live.last
        let spread = (firstLive.map { lastLive?.ms ?? $0.ms } ?? 0) - (firstLive?.ms ?? 0)
        let distinct = Set(live.map(\.text)).count
        let beforeFinal = first.map { Int((Date().timeIntervalSince(startedAt) * 1000).rounded()) - $0.ms }
        let summary = Summary(
            variant: variant,
            clip_samples: samples.count,
            first_preview_ms: first?.ms,
            first_preview_samples_fed: first?.samples_fed,
            last_feed_ms: lastFeedMs,
            update_count: recorded.count,
            live_update_count: live.count,
            live_distinct_texts: distinct,
            live_spread_ms: spread,
            updates: recorded,
            preview_text: previewText,
            final_text: finalText,
            final_duration_ms: finalDuration,
            preview_before_final_ms: beforeFinal,
            resemblance: resemblance(previewText, finalText)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(summary)
        try data.write(to: folder.appendingPathComponent("summary.json"))
        let stamp = Int(Date().timeIntervalSince1970)
        try data.write(to: folder.appendingPathComponent("summary-\(variant)-\(stamp).json"))

        XCTAssertGreaterThan(recorded.count, 0, "the real transcriber produced no live preview")
        guard let first else {
            XCTFail("no preview update was recorded")
            return
        }
        XCTAssertLessThan(
            first.samples_fed,
            Int(Double(samples.count) * 0.6),
            "the first preview arrived after 60 percent of the clip had been fed"
        )
        XCTAssertGreaterThanOrEqual(
            distinct,
            3,
            "fewer than three distinct live texts arrived before the last sample was fed"
        )
        XCTAssertGreaterThanOrEqual(
            spread,
            1_000,
            "live updates before the last sample were spread over less than one second"
        )
        XCTAssertLessThan(
            first.ms,
            Int(finalStartedAt.timeIntervalSince(startedAt) * 1000),
            "the preview text arrived after the one-shot result"
        )
        XCTAssertGreaterThan(
            resemblance(previewText, finalText),
            0.5,
            "the final preview did not resemble the one-shot result"
        )
    }

    private struct Differential: Encodable {
        let file: String
        let seconds: Double
        let outcome: String
        let wait_ms: Int
        let finals: Int
        let finals_taken: Int
        let results: Int
        let longest_gap_ms: Int
        let delivered_words: Int
        let final_words: Int
        let delivered_equals_finals: Bool
        let delivered: String
        let finals_joined: String
    }

    /// A take from a file, in real time and with no sound played: the text the
    /// stop would deliver is the recognizer's own finals, joined.
    func testARealTakeIsDeliveredAsTheRecognizersOwnFinals() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let list = environment["DOT_APPLE_LIVE_WAVS"], let directory = environment["DOT_APPLE_LIVE_E2E_DIR"] else {
            throw XCTSkip("DOT_APPLE_LIVE_WAVS and DOT_APPLE_LIVE_E2E_DIR are not set")
        }
        guard #available(macOS 26.0, *) else { throw XCTSkip("the streaming transcriber needs macOS 26") }
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        for path in list.split(separator: ",").map(String.init) {
            let samples = try WAVWriter.samples(in: Data(contentsOf: URL(fileURLWithPath: path)))
            let store = AudioSampleStore()
            let results = Box<[AppleLiveSpeechResult]>([])
            let session = AppleSpeechLiveSession(
                engine: AppleSpeechStreamingEngine(),
                source: store,
                isCurrent: { true },
                onResult: { results.append($0) },
                onTermination: { _ in }
            )
            try await session.start(localeIdentifier: "en_US")

            let slice = WAVSpec.sampleRate / 10
            let began = ContinuousClock.now
            var offset = 0
            while offset < samples.count {
                let upper = min(offset + slice, samples.count)
                try await Task.sleep(until: began.advanced(by: .seconds(Double(upper) / 16_000)), clock: .continuous)
                store.append(contentsOf: Array(samples[offset..<upper]))
                offset = upper
            }

            let stopped = ContinuousClock.now
            let finish = await session.finish(sampleCount: samples.count) {
                try? await Task.sleep(for: .seconds(6))
            }
            let wait = ContinuousClock.now - stopped
            let ledger = await StopResponse.ledger(
                after: finish, from: TranscriptLedger(commitSeconds: 30), sampleCount: samples.count
            )
            let delivered = await StopResponse.completeReuse(ledger: ledger, sampleCount: samples.count) ?? ""
            let finals = TranscriptLedger.join(results.get().filter(\.isFinal).map(\.text))
            let count = results.get().filter(\.isFinal).count
            let row = Differential(
                file: path,
                seconds: Double(samples.count) / 16_000,
                outcome: finish.outcome.rawValue,
                wait_ms: Int(wait.components.seconds * 1000 + wait.components.attoseconds / 1_000_000_000_000_000),
                finals: count,
                finals_taken: finish.finals,
                results: results.get().count,
                longest_gap_ms: finish.longestGapSamples / 16,
                delivered_words: delivered.split(separator: " ").count,
                final_words: finals.split(separator: " ").count,
                delivered_equals_finals: delivered == finals,
                delivered: delivered,
                finals_joined: finals
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let name = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent
                + "-" + URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            try encoder.encode(row).write(to: folder.appendingPathComponent("differential-\(name).json"))
            print("DIFFERENTIAL \(name) outcome=\(row.outcome) wait_ms=\(row.wait_ms) finals=\(row.finals) delivered_words=\(row.delivered_words) final_words=\(row.final_words) equal=\(row.delivered_equals_finals)")

            XCTAssertEqual(finish.outcome, .finished, path)
            XCTAssertEqual(delivered, finals, path)
        }
    }
}

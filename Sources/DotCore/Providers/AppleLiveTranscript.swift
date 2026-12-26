import Foundation

/// The words of one live take: what is confirmed, up to which sample, and the
/// newest phrase that is not confirmed yet.
///
/// The results task writes it and the stop reads it, so a result that arrives
/// between the press and the end of the session is counted. Neither goes through
/// the main actor. The lock guards every stored property, which is why it is
/// `@unchecked Sendable`.
///
/// A final result confirms its words. A phrase whose final the recognizer
/// leaves out, because it would equal the last volatile result, is confirmed by
/// what comes after it: a volatile result that starts later, a final that
/// starts after its end, a finalization time that reaches its end, or a session
/// that finishes without an error. The range of a volatile result can run past
/// its words, so a later result also says where they end.
///
/// A final that would confirm words from before the confirmed end, that runs
/// backwards, or that covers the open phrase without one of its words stops the
/// confirming for the rest of the take: the words up to the boundary stay, and
/// the audio after it is transcribed again.
public final class AppleLiveTranscript: @unchecked Sendable {
    /// What the take holds at one moment.
    public struct Snapshot: Equatable, Sendable {
        /// The confirmed words.
        public let text: String
        /// The samples from the start of the take the confirmed words cover.
        public let samples: Int
        /// How many final results were taken.
        public let finals: Int
        /// The longest stretch between two confirmed phrases, in samples.
        public let longestGapSamples: Int
        /// Whether a result broke the order of the take.
        public let isIrregular: Bool
    }

    /// How far before the end of the words ahead of it a result may start and
    /// still follow them: a tenth of a second.
    private static let tolerance = WAVSpec.sampleRate / 10

    private struct Phrase {
        let text: String
        let start: Int
        let end: Int
    }

    private let lock = NSLock()
    private var confirmed: [String] = []
    private var confirmedEnd = 0
    private var open: Phrase?
    /// Finals that arrived after the order broke. The card still shows them;
    /// they are not delivered.
    private var unordered: [String] = []
    private var given = 0
    private var irregular = false
    private var finals = 0
    private var results = 0
    private var longestGap = 0
    private var publishClaimed = false

    public init() {}

    /// Notes how much of the take the recognizer has been handed. No result
    /// confirms audio past it.
    public func willFeed(upTo sampleCount: Int) {
        lock.withLock { given = max(given, sampleCount) }
    }

    /// Applies one result.
    public func record(_ result: AppleLiveSpeechResult) {
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let start = Self.sample(result.range.start)
        let end = Self.sample(result.range.start + result.range.duration)
        let through = Self.sample(result.finalizedThrough) ?? 0
        lock.lock()
        defer { lock.unlock() }
        results += 1
        guard let start, let end else {
            if result.isFinal { irregular = true }
            return
        }
        if let phrase = open {
            let startsAfter = start >= phrase.end - Self.tolerance && start > phrase.start
            // A volatile result only starts later once what is ahead of it is settled.
            let movedOn = !result.isFinal && start > phrase.start + Self.tolerance
            if startsAfter || movedOn {
                confirm(phrase, upTo: start)
                open = nil
            } else if abs(start - phrase.start) <= Self.tolerance
                        || (start < phrase.end && end > phrase.start + Self.tolerance) {
                if result.isFinal, !Self.mayRevise(text, phrase.text) {
                    // It cannot be told from a final that skipped the phrase.
                    irregular = true
                    unordered.append(phrase.text)
                }
                open = nil
            }
        }
        if result.isFinal {
            guard !irregular, end >= start, start >= confirmedEnd - Self.tolerance else {
                irregular = true
                if !text.isEmpty { unordered.append(text) }
                return
            }
            finals += 1
            extend(with: text, from: start, to: end)
            return
        }
        if !text.isEmpty { open = Phrase(text: text, start: start, end: end) }
        if let phrase = open, phrase.end > phrase.start, through >= phrase.end {
            confirm(phrase)
            open = nil
        }
    }

    /// Confirms the phrase still open: the session finished without an error, so
    /// what it last said about that phrase stands.
    public func finishedWithoutError() {
        lock.lock()
        defer { lock.unlock() }
        guard let phrase = open else { return }
        confirm(phrase)
        open = nil
    }

    /// The confirmed words and what they cover.
    public func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            text: TranscriptLedger.join(confirmed),
            samples: confirmedEnd,
            finals: finals,
            longestGapSamples: longestGap,
            isIrregular: irregular
        )
    }

    /// The text for the card: the confirmed words and the open phrase.
    public var displayText: String {
        lock.withLock { display }
    }

    /// How many results have arrived.
    public var resultCount: Int {
        lock.withLock { results }
    }

    /// Asks for one redraw of the card. `false` while one is already waiting:
    /// that one reads the newest text when it runs.
    public func claimPublish() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !publishClaimed else { return false }
        publishClaimed = true
        return true
    }

    /// The text the waiting redraw shows. The next result asks again.
    public func textToPublish() -> String {
        lock.lock()
        defer { lock.unlock() }
        publishClaimed = false
        return display
    }

    private var display: String {
        TranscriptLedger.join(confirmed + unordered + (open.map { [$0.text] } ?? []))
    }

    /// Confirms a phrase that got no final, up to the start of the result after
    /// it. The caller holds the lock.
    private func confirm(_ phrase: Phrase, upTo next: Int = .max) {
        if !irregular, phrase.start >= confirmedEnd - Self.tolerance {
            extend(with: phrase.text, from: phrase.start, to: min(phrase.end, next))
        } else {
            irregular = true
            unordered.append(phrase.text)
        }
    }

    /// Whether a final can be the last word on a phrase: they share a word,
    /// their first words begin with the same letter, or one of them has none.
    private static func mayRevise(_ final: String, _ phrase: String) -> Bool {
        let after = words(final)
        let before = words(phrase)
        guard let new = after.first?.first, let old = before.first?.first else { return true }
        return new == old || !Set(after).isDisjoint(with: before)
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Adds words and moves the boundary over them. The caller holds the lock.
    private func extend(with text: String, from start: Int, to end: Int) {
        longestGap = max(longestGap, start - confirmedEnd)
        if !text.isEmpty { confirmed.append(text) }
        confirmedEnd = max(confirmedEnd, min(end, given))
    }

    /// A time of a result as an offset in the take, or `nil` for a time that is
    /// not a number.
    private static func sample(_ seconds: Double) -> Int? {
        guard seconds.isFinite, abs(seconds) < 1_000_000 else { return nil }
        return Int((seconds * Double(WAVSpec.sampleRate)).rounded())
    }
}

/// What a live session left for a stop.
public struct AppleLiveFinish: Equatable, Sendable {
    /// How the session ended.
    public enum Outcome: String, Equatable, Sendable {
        /// Every sample went in and the last result came out.
        case finished
        /// The session did not finish in the time a stop gives it.
        case deadline
        /// The recognizer or its input failed.
        case failed
        /// A result broke the order of the take.
        case irregular
    }

    public let outcome: Outcome
    /// The confirmed words.
    public let text: String
    /// The samples from the start of the take the words account for. Every one
    /// of them when the session finished.
    public let coveredSamples: Int
    public let finals: Int
    public let longestGapSamples: Int

    public init(
        outcome: Outcome,
        text: String,
        coveredSamples: Int,
        finals: Int = 0,
        longestGapSamples: Int = 0
    ) {
        self.outcome = outcome
        self.text = text
        self.coveredSamples = coveredSamples
        self.finals = finals
        self.longestGapSamples = longestGapSamples
    }
}

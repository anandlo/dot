import DotCore
import XCTest
@testable import Dot

/// Random takes through the live transcript and the stop's own plan.
///
/// The recognizer in the model is right: what it says about a stretch of audio
/// is what was spoken there. It revises, mishears a phrase before its final,
/// leaves finals out, pauses for a long time, dies or never finishes, and in
/// some takes restates words it had already made final. Its volatile ranges end
/// up to 1.2 s after the words, as the real recognizer's do, and a final starts
/// where the words do, long after its volatile results after a pause. Phrases
/// share their first word at times, and the start of an open phrase can move.
/// Whatever it does, the stop must deliver every spoken word once, taking the audio it
/// cannot vouch for from the old path.
@MainActor
final class LiveStopPropertyTests: XCTestCase {
    private struct Random: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private struct Word {
        let text: String
        let middle: Double
    }

    private struct Phrase {
        let words: [Word]
        let start: Double
        let end: Double
        var text: String { words.map(\.text).joined(separator: " ") }
    }

    private enum Ending { case finishes, dies, hangs }

    private struct Take {
        var phrases: [Phrase] = []
        var results: [AppleLiveSpeechResult] = []
        var sampleCount = 0
    }

    private struct Counts {
        var sequences = 0, volatile = 0, finals = 0, empty = 0
        var silent = 0, silentThenFinal = 0, silentAtEnd = 0, respelled = 0
        var common = 0, moved = 0
        var gaps = 0, contiguous = 0, pauses = 0, lateFinals = 0
        var finished = 0, died = 0, hung = 0, restated = 0, irregular = 0
        var deliveredWithoutRequest = 0, sentTheRest = 0, sentEverything = 0
    }

    private static func samples(_ seconds: Double) -> Int { Int((seconds * 16_000).rounded()) }

    private static func result(
        _ text: String, final: Bool, _ start: Double, _ end: Double, through: Double
    ) -> AppleLiveSpeechResult {
        AppleLiveSpeechResult(
            text: text,
            isFinal: final,
            range: AppleLiveAudioRange(start: start, duration: end - start),
            finalizedThrough: through
        )
    }

    private static func take(_ random: inout Random, counts: inout Counts) -> Take {
        var take = Take()
        var time = Double.random(in: 0...0.8, using: &random)
        let count = Int.random(in: 1...7, using: &random)
        for index in 0..<count {
            var gap = 0.0
            if index > 0 {
                switch Int.random(in: 0..<4, using: &random) {
                case 0: counts.contiguous += 1
                case 1: gap = Double.random(in: 0.01...0.09, using: &random)
                case 2:
                    gap = Double.random(in: 0.1...1.5, using: &random)
                    counts.gaps += 1
                default:
                    gap = Double.random(in: 2...26, using: &random)
                    counts.pauses += 1
                }
            }
            let start = time + gap
            let length = Double.random(in: 0.5...4, using: &random)
            let number = Int.random(in: 1...4, using: &random)
            // Each phrase has a first letter of its own, or opens with a word
            // that others open with too.
            let letter = ["a", "b", "c", "d", "e", "f", "g"][index]
            let common = number > 1 && Int.random(in: 0..<3, using: &random) == 0
            if common { counts.common += 1 }
            let words = (0..<number).map { word in
                Word(
                    text: common && word == 0 ? "the" : "\(letter)\(index)w\(word)",
                    middle: start + length * (Double(word) + 0.5) / Double(number)
                )
            }
            take.phrases.append(Phrase(words: words, start: start, end: start + length))
            time = start + length
        }
        take.sampleCount = samples(time + Double.random(in: 0...2, using: &random))

        var finalized = 0.0
        var leftOpen = false
        for phrase in take.phrases {
            let silent = Int.random(in: 0..<10, using: &random) < 3
            // Now and then a result starts a hair before the words ahead of it end.
            let from = max(0, finalized - (Int.random(in: 0..<5, using: &random) == 0
                ? Double.random(in: 0...0.05, using: &random) : 0))
            var revisions = Int.random(in: 0...3, using: &random)
            if silent { revisions = max(1, revisions) }
            if leftOpen, revisions == 0 { counts.silentThenFinal += 1 }
            // Misheard: other words that begin with the same letter.
            let misheard = !silent && revisions > 0 && Int.random(in: 0..<7, using: &random) == 0
            if misheard { counts.respelled += 1 }
            if Int.random(in: 0..<8, using: &random) == 0 {
                take.results.append(result(" ", final: false, from, phrase.start + 0.05, through: finalized))
                counts.empty += 1
            }
            let moves = revisions > 1 && Int.random(in: 0..<8, using: &random) == 0
            if moves { counts.moved += 1 }
            let moved = from + (moves ? Double.random(in: 0.15...0.6, using: &random) : 0)
            for revision in 0..<revisions {
                let full = silent && revision == revisions - 1
                let shown = full ? phrase.words.count : Int.random(in: 1...phrase.words.count, using: &random)
                let heard = phrase.start + (phrase.end - phrase.start) * Double(revision + 1) / Double(revisions)
                let text = phrase.words.prefix(shown).map { misheard ? $0.text + "x" : $0.text }
                take.results.append(result(
                    text.joined(separator: " "),
                    final: false,
                    revision == revisions - 1 ? moved : from,
                    max(moved, heard) + Double.random(in: 0...1.2, using: &random),
                    through: finalized
                ))
                counts.volatile += 1
            }
            if silent {
                counts.silent += 1
            } else {
                let low = max(from, finalized)
                let begins = low < phrase.start && Bool.random(using: &random)
                    ? Double.random(in: low...phrase.start, using: &random) : max(low, phrase.start)
                if begins - from > 2 { counts.lateFinals += 1 }
                take.results.append(result(phrase.text, final: true, begins, phrase.end, through: phrase.end))
                counts.finals += 1
            }
            leftOpen = silent
            finalized = phrase.end
        }
        if leftOpen { counts.silentAtEnd += 1 }
        return take
    }

    func testEverySpokenWordIsDeliveredOnceWhateverTheRecognizerDoes() {
        var random = Random(state: 20_261_226)
        var counts = Counts()
        var failures: [String] = []
        let tolerance = Self.samples(0.1)

        for sequence in 0..<6_000 {
            var take = Self.take(&random, counts: &counts)
            counts.sequences += 1

            // A recognizer that says something final twice.
            var restated = false
            if Int.random(in: 0..<10, using: &random) == 0,
               let index = take.results.indices.filter({ take.results[$0].isFinal }).randomElement(using: &random) {
                let original = take.results[index]
                let end = original.range.start + original.range.duration
                take.results.insert(Self.result(
                    original.text, final: true, original.range.start, end, through: end
                ), at: index + 1)
                restated = true
                counts.restated += 1
            }

            let ending: Ending
            switch Int.random(in: 0..<10, using: &random) {
            case 0, 1: ending = .dies
            case 2, 3: ending = .hangs
            default: ending = .finishes
            }
            let received = ending == .finishes
                ? take.results.count
                : Int.random(in: 0...take.results.count, using: &random)

            let transcript = AppleLiveTranscript()
            var given = 0
            for result in take.results.prefix(received) {
                let heard = result.range.start + result.range.duration + Double.random(in: 0...0.5, using: &random)
                given = max(given, min(Self.samples(heard), take.sampleCount))
                transcript.willFeed(upTo: given)
                transcript.record(result)
            }
            if ending == .finishes {
                transcript.willFeed(upTo: take.sampleCount)
                transcript.finishedWithoutError()
            }
            let held = transcript.snapshot()
            let outcome: AppleLiveFinish.Outcome = held.isIrregular ? .irregular
                : ending == .finishes ? .finished
                : ending == .dies ? .failed : .deadline
            switch outcome {
            case .finished: counts.finished += 1
            case .failed: counts.died += 1
            case .deadline: counts.hung += 1
            case .irregular: counts.irregular += 1
            }
            let live = AppleLiveFinish(
                outcome: outcome,
                text: held.text,
                coveredSamples: outcome == .finished ? take.sampleCount : min(held.samples, take.sampleCount)
            )

            // The stop's own decision, and an old path that transcribes what
            // was spoken in the range it is sent.
            let ledger = StopResponse.ledger(
                after: live, from: TranscriptLedger(commitSeconds: 30), sampleCount: take.sampleCount
            )
            let spoken = take.phrases.flatMap(\.words).map(\.text)
            var delivered = ""
            var sentFrom: Int?
            if let text = StopResponse.completeReuse(ledger: ledger, sampleCount: take.sampleCount) {
                delivered = text
            } else {
                switch StopResponse.tailPlan(ledger: ledger, sampleCount: take.sampleCount, uncoveredHasSpeech: true) {
                case .alreadyFinal(let text):
                    delivered = text
                case .send(let range, let prefix):
                    sentFrom = range.lowerBound
                    let rest = take.phrases.flatMap(\.words)
                        .filter { Self.samples($0.middle) >= range.lowerBound }
                        .map(\.text)
                    delivered = TranscriptLedger.join([prefix, rest.joined(separator: " ")])
                }
            }
            switch sentFrom {
            case nil: counts.deliveredWithoutRequest += 1
            case 0: counts.sentEverything += 1
            default: counts.sentTheRest += 1
            }

            let words = delivered.split(separator: " ").map(String.init)
            if words != spoken {
                failures.append("\(sequence) \(outcome) restated=\(restated): \(words) is not \(spoken)")
            }
            if outcome == .finished, sentFrom != nil {
                failures.append("\(sequence): a session that finished sent audio from \(sentFrom ?? -1)")
            }
            // A final the recognizer gave and the stop took is not sent again.
            if outcome == .failed || outcome == .deadline {
                let lastFinal = take.results.prefix(received).filter(\.isFinal).last
                if let lastFinal, let sentFrom {
                    let end = Self.samples(lastFinal.range.start + lastFinal.range.duration)
                    if sentFrom < end - tolerance {
                        failures.append("\(sequence): sent from \(sentFrom) although words were final to \(end)")
                    }
                }
            }
        }

        print("LIVE_STOP_PROPERTY seed=20261226 \(counts)")
        XCTAssertTrue(failures.isEmpty, "\(failures.count) sequences failed, first: \(failures.prefix(3))")
        XCTAssertGreaterThanOrEqual(counts.sequences, 2_000)
        for (name, value) in [
            ("volatile", counts.volatile), ("finals", counts.finals), ("empty", counts.empty),
            ("silent", counts.silent), ("silent, then a final at once", counts.silentThenFinal),
            ("silent at the end", counts.silentAtEnd), ("misheard", counts.respelled),
            ("a word in common", counts.common), ("a start that moved", counts.moved),
            ("gaps", counts.gaps), ("long pauses", counts.pauses), ("late finals", counts.lateFinals),
            ("died", counts.died),
            ("hung", counts.hung), ("irregular", counts.irregular), ("finished", counts.finished),
            ("sent the rest", counts.sentTheRest),
        ] {
            XCTAssertGreaterThan(value, 100, "too few sequences of the kind: \(name)")
        }
    }
}

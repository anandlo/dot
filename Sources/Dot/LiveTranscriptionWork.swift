import DotCore
import Foundation

/// The analysis and WAV preparation of one live-transcription attempt.
///
/// Everything it reads is a value or a locked store, so the same work can run
/// away from the main actor without changing what is sent to the provider.
struct LiveTranscriptionWork: Sendable {
    /// The audio and the commit decision of one attempt.
    struct Request: Sendable {
        let range: Range<Int>
        let isCommit: Bool
        let commitUpTo: Int
        let wav: Data
    }

    /// The segmenter's decision, before a WAV was made.
    let plan: TranscriptLedger.VADPlan?
    /// The request to send, when there was audio to encode.
    let request: Request?

    /// Copies the open audio, asks the ledger what to send and encodes it.
    ///
    /// - Parameters:
    ///   - ledger: the ledger state at the start of the attempt.
    ///   - sampleCount: how many samples the take held at that moment.
    ///   - store: the take's sample store.
    ///   - noiseFloorDBFS: the measured room floor, when one is known.
    /// - Returns: the decision and, when audio was available, the WAV.
    static func prepare(
        ledger: TranscriptLedger,
        sampleCount: Int,
        store: (any AppleLiveSampleSource)?,
        noiseFloorDBFS: Double?
    ) -> LiveTranscriptionWork {
        let committed = ledger.committedSamples
        let openSamples = sampleCount > committed
            ? store?.samples(in: committed..<sampleCount) ?? []
            : []
        let plan = ledger.evaluateVAD(in: openSamples)
        guard let plan else {
            return LiveTranscriptionWork(plan: nil, request: nil)
        }

        let reqRange: Range<Int>
        let isCommit: Bool
        let commitUpTo: Int
        switch plan {
        case .sendSegment(let segRange, let upTo):
            reqRange = segRange
            isCommit = true
            commitUpTo = upTo
        case .sendProvisional(let provRange):
            reqRange = provRange
            isCommit = false
            commitUpTo = provRange.upperBound
        }

        guard let wav = encodedWAV(range: reqRange, store: store, floor: noiseFloorDBFS) else {
            return LiveTranscriptionWork(plan: plan, request: nil)
        }
        return LiveTranscriptionWork(
            plan: plan,
            request: Request(range: reqRange, isCommit: isCommit, commitUpTo: commitUpTo, wav: wav)
        )
    }

    /// A WAV of one range of the take, with the room tone at its edges cut.
    private static func encodedWAV(
        range: Range<Int>,
        store: (any AppleLiveSampleSource)?,
        floor: Double?
    ) -> Data? {
        let samples = store?.samples(in: range) ?? []
        guard !samples.isEmpty else { return nil }
        guard let floor else { return WAVWriter.encode(samples: samples) }
        let trim = SilenceTrim.trim(samples, noiseFloorDBFS: floor)
        guard trim.range != 0..<samples.count else { return WAVWriter.encode(samples: samples) }
        return WAVWriter.encode(samples: Array(samples[trim.range]))
    }
}

/// What a failed live attempt does to the take.
///
/// An empty answer is not proof of silence: providers report `noSpeech` for
/// any empty parse, and Xiaomi also after stripping text in English mode. The
/// range therefore stays open, so the stop can still transcribe it.
enum LiveFailureOutcome: Equatable {
    /// The provider returned no text. Nothing changes and nothing is counted.
    case noText
    /// A real failure, counted against the provider.
    case count

    init(error: Error) {
        guard let error = error as? ProviderError, case .noSpeech = error else {
            self = .count
            return
        }
        self = .noText
    }
}

/// How long the live loop waits before it looks at the recording again.
///
/// The loop sends one request at a time, so the round trip already spaces the
/// requests; no wait is added on top of a reply that moved the transcript
/// forward. The ledger's thresholds decide whether enough new audio has
/// arrived to send again, and until they do the loop rechecks every ``poll``.
/// A recheck with samples copies the open audio and runs the VAD over it off
/// the main actor; in an optimised benchmark the copy and VAD pass took a
/// median of about 0.2 ms for 10 s of audio and 1.5 to 2 ms for 59 s.
///
/// A reply that did not move the ledger, an empty partial, a no-speech answer
/// or a failure, leaves the same audio due, so an immediate recheck would send
/// it again at once. Those wait ``backoff`` first, which also keeps a
/// rate-limited provider from being retried back to back. An empty answer to a
/// commit still moves the ledger past the committed audio.
enum LivePacing {
    /// What the loop did on its last pass.
    enum Step: Equatable {
        /// No request was due yet, or the recording has no samples.
        case nothingDue
        /// A commit was answered, or a partial came back with text: the ledger
        /// now covers the audio the request carried.
        case advanced
        /// A partial came back empty, the provider reported no speech, or the
        /// request failed.
        case stalled

        /// The step after a provider answered a request with `text`, trimmed.
        init(isCommit: Bool, text: String) {
            self = isCommit || !text.isEmpty ? .advanced : .stalled
        }
    }

    static let poll: Duration = .milliseconds(100)
    static let backoff: Duration = .milliseconds(350)

    static func delay(after step: Step) -> Duration {
        switch step {
        case .nothingDue: poll
        case .advanced: .zero
        case .stalled: backoff
        }
    }
}

/// The executor that does one live attempt's CPU work.
///
/// One actor serialises the attempts, so a slow analysis cannot overlap another
/// one, and none of the copying, VAD or WAV encoding occupies the main actor.
actor LiveTranscriptionAnalyzer {
    static let shared = LiveTranscriptionAnalyzer()

    /// Copies the open audio, decides what to send and encodes it.
    func prepare(
        ledger: TranscriptLedger,
        sampleCount: Int,
        store: (any AppleLiveSampleSource)?,
        noiseFloorDBFS: Double?
    ) -> LiveTranscriptionWork {
        LiveTranscriptionWork.prepare(
            ledger: ledger,
            sampleCount: sampleCount,
            store: store,
            noiseFloorDBFS: noiseFloorDBFS
        )
    }
}

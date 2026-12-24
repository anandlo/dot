import Foundation

/// How long an input has been quiet, judged only from what it delivered in this
/// take.
///
/// A stored room floor is wrong as soon as a fan starts, so the floor here is
/// the lowest 100 ms mean heard so far.
public struct QuietRun: Sendable {
    /// 10 ms at 16 kHz.
    static let frameSamples = WAVSpec.sampleRate / 100
    static let floorFrames = 10
    /// How far over the floor a frame may lie and still be quiet.
    static let marginDB = 6.0
    /// The lowest floor assumed. A headset that gates its pauses would
    /// otherwise set a floor under every room's noise.
    static let lowestFloorDBFS = -65.0
    /// The mean square under which a frame is digital silence: a microphone that
    /// is powering up, gating or dead. Such a frame is quiet but teaches no floor.
    static let zeroPower = 2.5e-9

    /// Whether the input has delivered anything but digital silence.
    public private(set) var hasSound = false
    /// Quiet frames in a row up to now.
    public private(set) var quietFrames = 0
    /// Frames of digital silence in a row up to now.
    public private(set) var zeroFrames = 0

    private var floorPower = Double.infinity
    private var recent: [Double] = []
    private var partialPower = 0.0
    private var partialCount = 0

    public init() {}

    public mutating func add(_ samples: some Sequence<Int16>) {
        for sample in samples {
            let value = Double(sample) / 32_768
            partialPower += value * value
            partialCount += 1
            if partialCount == Self.frameSamples {
                addFrame(power: partialPower / Double(partialCount))
                partialPower = 0
                partialCount = 0
            }
        }
    }

    private mutating func addFrame(power: Double) {
        guard power > Self.zeroPower else {
            zeroFrames += 1
            quietFrames += 1
            return
        }
        hasSound = true
        zeroFrames = 0
        recent.append(power)
        if recent.count > Self.floorFrames { recent.removeFirst() }
        if recent.count == Self.floorFrames {
            floorPower = min(floorPower, recent.reduce(0, +) / Double(recent.count))
        }
        let floor = max(floorPower, pow(10, Self.lowestFloorDBFS / 10))
        let isQuiet = floorPower.isFinite && power < floor * pow(10, Self.marginDB / 10)
        quietFrames = isQuiet ? quietFrames + 1 : 0
    }
}

/// When a take may leave the microphone it started on for the chosen one.
///
/// The take can only grow, so it stops appending one input and goes on with the
/// next sample of the other. The two hear the same voice a few hundred
/// milliseconds apart. If both have been quiet for longer than that, the stretch
/// that is repeated or skipped is a piece of the pause and no word is touched.
///
/// The lengths and the margin were chosen on 2,703 utterances of LibriSpeech
/// dev-clean with simulated devices, for lags from -100 to 500 ms.
public enum InputHandover {
    /// Covers a chosen input that runs behind.
    static let currentQuietFrames = 30
    /// Covers a chosen input that runs ahead.
    static let nextQuietFrames = 15
    /// A live microphone is never digitally silent for this long, a closed lid is.
    static let deadFrames = 50

    public static func isDue(current: QuietRun, next: QuietRun) -> Bool {
        guard next.hasSound else { return false }
        if current.zeroFrames >= deadFrames { return next.zeroFrames == 0 }
        return current.quietFrames >= currentQuietFrames && next.quietFrames >= nextQuietFrames
    }
}

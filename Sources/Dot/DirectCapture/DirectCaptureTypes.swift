import AVFoundation
import CoreAudio
import DotCore
import Foundation

/// The device, stream and format a direct take can run on.
struct DirectDeviceTarget: Sendable {
    let deviceID: AudioDeviceID
    let uid: String
    let stream: AudioStreamID
    let format: AVAudioFormat
    /// The smallest buffer the device reports, in frames. The ring is sized so
    /// this many frames per callback still holds at least two seconds.
    let bufferFrames: Int

    /// Whether another resolution names the same device, stream, format and buffer size.
    func matches(_ other: DirectDeviceTarget) -> Bool {
        deviceID == other.deviceID
            && uid == other.uid
            && stream == other.stream
            && bufferFrames == other.bufferFrames
            && format.sampleRate == other.format.sampleRate
            && format.channelCount == other.format.channelCount
            && format.isInterleaved == other.format.isInterleaved
    }

    /// The format of a stream that is native Float32 linear PCM, or nil.
    static func nativeFloat32Format(from description: AudioStreamBasicDescription) -> AVAudioFormat? {
        guard description.mFormatID == kAudioFormatLinearPCM,
              description.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              description.mFormatFlags & kAudioFormatFlagIsSignedInteger == 0,
              description.mBitsPerChannel == 32,
              description.mChannelsPerFrame > 0,
              description.mSampleRate > 0
        else { return nil }
        let nonInterleaved = description.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let channels = AVAudioChannelCount(description.mChannelsPerFrame)
        let expectedBytesPerFrame = UInt32(nonInterleaved ? 4 : 4 * Int(description.mChannelsPerFrame))
        if description.mBytesPerFrame != 0, description.mBytesPerFrame != expectedBytesPerFrame {
            return nil
        }
        if description.mFramesPerPacket != 0, description.mFramesPerPacket != 1 {
            return nil
        }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: description.mSampleRate,
            channels: channels,
            interleaved: !nonInterleaved
        )
    }
}

/// What the HAL said about a device a direct take would use.
enum DirectDeviceEligibility: Sendable {
    /// Built-in, one input stream, native Float32 linear PCM.
    case eligible(DirectDeviceTarget)
    /// No device for the UID (or default), or the device is no longer alive.
    case noInput
    /// Another transport or another stream count.
    case ineligible
    /// Built-in with one stream, but not a format the direct path can place.
    case unsupportedFormat
    /// The HAL refused a read.
    case hardwareError(AudioHALError)

    /// The built-in microphone: a listed, alive device on the built-in
    /// transport with exactly one input stream.
    ///
    /// A preferred device is tried first, so a chosen input the direct path can
    /// serve is the one the search finds. The other built-in devices are tried
    /// only when it is not eligible. A HAL error on one device skips that device
    /// and is reported only when nothing is found.
    static func resolveBuiltIn(
        hardware: AudioHardware,
        preferring deviceID: AudioDeviceID? = nil,
        excluding excludedUIDs: Set<String> = []
    ) -> DirectDeviceEligibility {
        var firstError: AudioHALError?
        var unsupported = false
        func consider(_ id: AudioDeviceID) -> DirectDeviceEligibility? {
            switch target(hardware: hardware, deviceID: id) {
            case .eligible(let target):
                return excludedUIDs.contains(target.uid) ? nil : .eligible(target)
            case .unsupportedFormat:
                unsupported = true
                return nil
            case .hardwareError(let error):
                if firstError == nil { firstError = error }
                return nil
            case .noInput, .ineligible:
                return nil
            }
        }
        if let deviceID, let found = consider(deviceID) { return found }
        let devices: [AudioDeviceID]
        do {
            devices = try hardware.deviceList().sorted()
        } catch let error {
            if let firstError { return .hardwareError(firstError) }
            return .hardwareError(error)
        }
        for id in devices where id != deviceID {
            if let found = consider(id) { return found }
        }
        if let firstError { return .hardwareError(firstError) }
        return unsupported ? .unsupportedFormat : .noInput
    }

    /// Resolves the device `targetUID` names, or the system default when nil.
    static func resolve(hardware: AudioHardware, targetUID: String?) -> DirectDeviceEligibility {
        do {
            let deviceID: AudioDeviceID
            if let targetUID {
                guard let found = try hardware.deviceID(forUID: targetUID) else { return .noInput }
                deviceID = found
            } else {
                guard let found = try hardware.defaultInputDevice() else { return .noInput }
                deviceID = found
            }
            return target(hardware: hardware, deviceID: deviceID)
        } catch let error {
            return .hardwareError(error)
        }
    }

    /// The direct target one device ID names, when it is a built-in microphone
    /// with one native Float32 input stream.
    private static func target(
        hardware: AudioHardware,
        deviceID: AudioDeviceID
    ) -> DirectDeviceEligibility {
        do {
            guard try hardware.isAlive(deviceID) else { return .noInput }
            guard let uid = try hardware.deviceUID(deviceID) else { return .noInput }
            guard try hardware.transportType(deviceID) == kAudioDeviceTransportTypeBuiltIn else {
                return .ineligible
            }
            let streams = try hardware.inputStreams(deviceID)
            guard streams.count == 1, let stream = streams.first else { return .ineligible }
            let description = try hardware.streamVirtualFormat(stream)
            guard let format = DirectDeviceTarget.nativeFloat32Format(from: description) else {
                return .unsupportedFormat
            }
            let range = try hardware.bufferFrameSizeRange(deviceID)
            let minimum = range.mMinimum > 0 ? range.mMinimum : 512
            return .eligible(DirectDeviceTarget(
                deviceID: deviceID,
                uid: uid,
                stream: stream,
                format: format,
                bufferFrames: max(1, Int(minimum.rounded(.up)))
            ))
        } catch let error {
            return .hardwareError(error)
        }
    }
}

/// What a route change leaves for a running direct take.
enum DirectRouteState: Sendable {
    /// The device is still one the direct path can open.
    case usable
    /// The device moved to another transport or an unsupported format.
    case ineligible
    /// No input is left.
    case noInput
}

/// How the press found the standby IOProc.
enum StandbyOutcome: String, Sendable {
    case used
    case missing
    case stale
}

/// Which engine the running take ended up on.
enum CaptureBackend: String, Sendable {
    case direct
    case engine
}

/// What the direct start measured, for the timing line.
struct DirectStartTimings: Equatable, Sendable {
    let firstCallbackAt: TimeInterval?
}

/// A direct start that failed and has to retry on `LiveCaptureEngine`.
struct DirectCaptureFailure: Error, Equatable {
    let reason: String
    let status: Int32
}

extension Error {
    /// The fallback line's reason and status for a failed direct start.
    var directFallback: (reason: String, status: Int32) {
        if let failure = self as? DirectCaptureFailure {
            return (failure.reason, failure.status)
        }
        guard let recorder = self as? RecorderError else {
            return ("engine_error", 0)
        }
        switch recorder {
        case .unsupportedFormat:
            return ("unsupported_format", 0)
        case .noInputDevice:
            return ("no_input_device", 0)
        default:
            return ("engine_error", 0)
        }
    }
}

/// What a press was given for a direct take.
struct DirectCaptureTake {
    let engine: DirectCaptureEngine
    let standby: StandbyOutcome
    /// Whether this microphone is the input the press asked for, explicitly or
    /// as the system default.
    let isChosenInput: Bool
    /// The catalog's transport name of the input the press asked for, never its
    /// UID or name.
    let chosenTransport: String
    /// The built-in microphone the engine runs on.
    let uid: String
    /// The UID of the chosen input the press resolved, or `nil`.
    let chosenUID: String?
}

/// What the recorder should do for one press.
enum DirectCaptureAttempt {
    /// The device is not a built-in microphone; use `LiveCaptureEngine`.
    case notApplicable
    /// The direct path could not even be prepared; log and use the engine.
    case fallback(reason: String, status: Int32, standby: StandbyOutcome)
    /// Run on the direct engine.
    case direct(DirectCaptureTake)
}

struct HandoverContext: Sendable {
    let pressedAt: TimeInterval
    /// The catalog's transport name, never the UID or name, for the log line.
    let deviceName: String
}

enum HandoverOutcome: String, Sendable {
    case moved
    /// The chosen input had sound but the take ended before the move.
    case stopped
    case failed
    /// The chosen input delivered only silence or nothing at all.
    case silent
}

struct HandoverReport: Sendable {
    let outcome: HandoverOutcome
    let context: HandoverContext
    let currentQuietMilliseconds: Int
    let nextQuietMilliseconds: Int
    let nextSoundMilliseconds: Int
    let movedMilliseconds: Int
    let deviceUID: String?

    init(
        outcome: HandoverOutcome,
        context: HandoverContext,
        current: QuietReading,
        next: QuietReading,
        movedAt: TimeInterval? = nil,
        deviceUID: String? = nil
    ) {
        self.outcome = outcome
        self.context = context
        self.deviceUID = deviceUID
        currentQuietMilliseconds = current.quietMilliseconds
        nextQuietMilliseconds = next.quietMilliseconds
        nextSoundMilliseconds = Self.milliseconds(context.pressedAt, next.soundAt)
        movedMilliseconds = movedAt.map { Self.milliseconds(context.pressedAt, $0) } ?? 0
    }

    private static func milliseconds(_ from: TimeInterval, _ to: TimeInterval?) -> Int {
        guard let to else { return 0 }
        return max(0, Int(((to - from) * 1000).rounded()))
    }
}

/// How quiet one input is right now, and when it first had sound.
struct QuietReading: Sendable {
    let run: QuietRun
    let soundAt: TimeInterval?
    /// When this input last delivered a block, and how long that block was in
    /// seconds. A move needs a recent block from the chosen input.
    let lastBlockAt: TimeInterval?
    let lastBlockSeconds: TimeInterval

    static let empty = QuietReading(
        run: QuietRun(), soundAt: nil, lastBlockAt: nil, lastBlockSeconds: 0
    )
    /// The unbroken quiet run in milliseconds; one frame is 10 ms at 16 kHz.
    var quietMilliseconds: Int { run.quietFrames * 10 }
    var hasSound: Bool { run.hasSound }

    /// Whether the last block is no more than two of the input's own block
    /// lengths plus 50 ms old. The engine check is separate, on the queue that
    /// owns the engine.
    func hasRecentBlock(now: TimeInterval) -> Bool {
        guard let lastBlockAt else { return false }
        return now - lastBlockAt <= 2 * lastBlockSeconds + 0.05
    }
}

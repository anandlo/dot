import AVFoundation
import CoreAudio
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
            guard try hardware.isAlive(deviceID) else { return .noInput }
            guard let uid = try hardware.deviceUID(deviceID) else { return .noInput }
            let transport = try hardware.transportType(deviceID)
            guard transport == kAudioDeviceTransportTypeBuiltIn else { return .ineligible }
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

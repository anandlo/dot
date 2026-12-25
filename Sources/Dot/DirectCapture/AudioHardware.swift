import AudioToolbox
import CoreAudio
import Foundation

struct AudioHALError: Error, Equatable, Sendable {
    let operation: String
    let status: OSStatus
}

enum AudioHardwareProperty: Hashable, Sendable {
    case deviceList
    case defaultInputDevice
    case serviceRestarted
    case deviceAlive(AudioDeviceID)
    case deviceStreams(AudioDeviceID)
    case streamVirtualFormat(AudioStreamID)
    case ioStoppedAbnormally(AudioDeviceID)
}

/// Receives input blocks on the device's IO thread.
///
/// The implementation must copy only into storage that already exists: no lock,
/// allocation, log, actor or Objective-C call runs on that thread.
protocol AudioInputSink: AnyObject, Sendable {
    func write(_ input: UnsafePointer<AudioBufferList>)
}

/// One IOProc registered with the HAL.
///
/// `@unchecked Sendable` because the handle travels from the standby queue to
/// the take queue and back. The HAL's IOProc identity is a C pointer with no
/// shared mutable state; the HAL serialises start, stop and destroy itself.
final class AudioIOProcHandle: @unchecked Sendable {
    let device: AudioDeviceID
    let serial: Int
    /// The CoreAudio identity. Nil in a fake harness.
    let identifier: AudioDeviceIOProcID?

    init(device: AudioDeviceID, serial: Int, identifier: AudioDeviceIOProcID?) {
        self.device = device
        self.serial = serial
        self.identifier = identifier
    }
}

/// Every HAL call the direct path makes.
///
/// One protocol so a test can play the device: errors, silence, late callbacks,
/// a stale IOProc, a rate change, a removal, a stop during a start. The live
/// implementation is ``LiveAudioHardware``; no other type in the direct path
/// touches CoreAudio.
protocol AudioHardware: AnyObject, Sendable {
    func defaultInputDevice() throws(AudioHALError) -> AudioDeviceID?
    func deviceList() throws(AudioHALError) -> [AudioDeviceID]
    func deviceID(forUID uid: String) throws(AudioHALError) -> AudioDeviceID?
    func deviceUID(_ device: AudioDeviceID) throws(AudioHALError) -> String?
    func isAlive(_ device: AudioDeviceID) throws(AudioHALError) -> Bool
    func transportType(_ device: AudioDeviceID) throws(AudioHALError) -> UInt32
    func inputStreams(_ device: AudioDeviceID) throws(AudioHALError) -> [AudioStreamID]
    func streamVirtualFormat(_ stream: AudioStreamID) throws(AudioHALError) -> AudioStreamBasicDescription
    func bufferFrameSizeRange(_ device: AudioDeviceID) throws(AudioHALError) -> AudioValueRange
    /// The IOProc exists but is not started: creating one opens no microphone.
    func createIOProc(device: AudioDeviceID, sink: AudioInputSink) throws(AudioHALError) -> AudioIOProcHandle
    func destroyIOProc(_ proc: AudioIOProcHandle) throws(AudioHALError)
    func startIOProc(_ proc: AudioIOProcHandle) throws(AudioHALError)
    func stopIOProc(_ proc: AudioIOProcHandle) throws(AudioHALError)
    /// Listeners live for the process: the standby owns them and never removes
    /// one.
    func addListener(
        property: AudioHardwareProperty,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) throws(AudioHALError)
}

/// Every property read goes through ``CoreAudioInput`` in `MicrophoneCatalog.swift`.
final class LiveAudioHardware: AudioHardware, @unchecked Sendable {
    private let serialLock = NSLock()
    private var serial = 0

    func defaultInputDevice() throws(AudioHALError) -> AudioDeviceID? {
        try CoreAudioInput.halDefaultInputDevice()
    }

    func deviceList() throws(AudioHALError) -> [AudioDeviceID] {
        try CoreAudioInput.halDeviceList()
    }

    func deviceID(forUID uid: String) throws(AudioHALError) -> AudioDeviceID? {
        try CoreAudioInput.halDeviceID(forUID: uid)
    }

    func deviceUID(_ device: AudioDeviceID) throws(AudioHALError) -> String? {
        try CoreAudioInput.halUID(of: device)
    }

    func isAlive(_ device: AudioDeviceID) throws(AudioHALError) -> Bool {
        try CoreAudioInput.halIsAlive(device)
    }

    func transportType(_ device: AudioDeviceID) throws(AudioHALError) -> UInt32 {
        try CoreAudioInput.halTransportType(device)
    }

    func inputStreams(_ device: AudioDeviceID) throws(AudioHALError) -> [AudioStreamID] {
        try CoreAudioInput.halInputStreams(device)
    }

    func streamVirtualFormat(_ stream: AudioStreamID) throws(AudioHALError) -> AudioStreamBasicDescription {
        try CoreAudioInput.halStreamVirtualFormat(stream)
    }

    func bufferFrameSizeRange(_ device: AudioDeviceID) throws(AudioHALError) -> AudioValueRange {
        try CoreAudioInput.halBufferFrameSizeRange(device)
    }

    func createIOProc(device: AudioDeviceID, sink: AudioInputSink) throws(AudioHALError) -> AudioIOProcHandle {
        var identifier: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(
            &identifier,
            device,
            nil
        ) { _, inputData, _, _, _ in
            sink.write(inputData)
        }
        guard status == noErr, let identifier else {
            throw AudioHALError(
                operation: "AudioDeviceCreateIOProcIDWithBlock",
                status: status == noErr ? OSStatus(kAudioHardwareIllegalOperationError) : status
            )
        }
        return AudioIOProcHandle(device: device, serial: nextSerial(), identifier: identifier)
    }

    func destroyIOProc(_ proc: AudioIOProcHandle) throws(AudioHALError) {
        guard let identifier = proc.identifier else { return }
        let status = AudioDeviceDestroyIOProcID(proc.device, identifier)
        guard status == noErr else {
            throw AudioHALError(operation: "AudioDeviceDestroyIOProcID", status: status)
        }
    }

    func startIOProc(_ proc: AudioIOProcHandle) throws(AudioHALError) {
        guard let identifier = proc.identifier else { return }
        let status = AudioDeviceStart(proc.device, identifier)
        guard status == noErr else {
            throw AudioHALError(operation: "AudioDeviceStart", status: status)
        }
    }

    func stopIOProc(_ proc: AudioIOProcHandle) throws(AudioHALError) {
        guard let identifier = proc.identifier else { return }
        let status = AudioDeviceStop(proc.device, identifier)
        guard status == noErr else {
            throw AudioHALError(operation: "AudioDeviceStop", status: status)
        }
    }

    func addListener(
        property: AudioHardwareProperty,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) throws(AudioHALError) {
        let target = Self.target(property: property)
        var address = target.address
        let status = AudioObjectAddPropertyListenerBlock(
            target.object,
            &address,
            queue
        ) { _, _ in
            handler()
        }
        guard status == noErr else {
            throw AudioHALError(operation: "AudioObjectAddPropertyListenerBlock", status: status)
        }
    }

    private func nextSerial() -> Int {
        serialLock.lock()
        defer { serialLock.unlock() }
        serial += 1
        return serial
    }

    private static func target(
        property: AudioHardwareProperty
    ) -> (object: AudioObjectID, address: AudioObjectPropertyAddress) {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let global = kAudioObjectPropertyScopeGlobal
        let (object, selector, scope): (AudioObjectID, AudioObjectPropertySelector, AudioObjectPropertyScope) = switch property {
        case .deviceList: (system, kAudioHardwarePropertyDevices, global)
        case .defaultInputDevice: (system, kAudioHardwarePropertyDefaultInputDevice, global)
        case .serviceRestarted: (system, kAudioHardwarePropertyServiceRestarted, global)
        case .deviceAlive(let id): (AudioObjectID(id), kAudioDevicePropertyDeviceIsAlive, global)
        case .deviceStreams(let id): (AudioObjectID(id), kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
        case .streamVirtualFormat(let stream): (AudioObjectID(stream), kAudioStreamPropertyVirtualFormat, global)
        case .ioStoppedAbnormally(let id): (AudioObjectID(id), kAudioDevicePropertyIOStoppedAbnormally, global)
        }
        return (
            object,
            AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
        )
    }
}

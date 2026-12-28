import AVFoundation
import AudioToolbox
import CoreAudio
import DotCore
import Foundation
import XCTest
@testable import Dot

/// A device the fake HAL plays.
struct FakeAudioDevice {
    var id: AudioDeviceID
    var uid: String
    var alive = true
    var transport: UInt32 = kAudioDeviceTransportTypeBuiltIn
    var streams: [AudioStreamID]
    var formats: [AudioStreamID: AudioStreamBasicDescription]
}

/// The HAL a test plays: no microphone is opened and no IOProc touches hardware.
final class FakeAudioHardware: AudioHardware, @unchecked Sendable {
    private struct Proc {
        let handle: AudioIOProcHandle
        let sink: AudioInputSink
        var running: Bool
        var hasRun: Bool
    }

    private struct Listener {
        let property: AudioHardwareProperty
        let queue: DispatchQueue
        let handler: @Sendable () -> Void
    }

    private let lock = NSLock()
    private let startCondition = NSCondition()
    private var devices: [AudioDeviceID: FakeAudioDevice]
    private var defaultDevice: AudioDeviceID?
    private var procs: [Int: Proc] = [:]
    private var listeners: [Int: Listener] = [:]
    private var nextIOProcSerial = 0
    private var nextListenerSerial = 0

    // Call recording, for tests that check which thread touches the HAL.
    var recordsCalls = false
    /// How long `addListener` takes to return, standing in for a slow HAL.
    var addListenerDelay: TimeInterval = 0
    private var callLog: [String] = []
    private var mainThreadCalls: [String] = []

    // Counters and the handles they belong to.
    private var createCountStorage = 0
    private var createAttemptsStorage = 0
    private var destroyCountStorage = 0
    private var destroyAttemptsStorage = 0
    private var startCountStorage = 0
    private var stopCountStorage = 0
    private var stopAttemptsStorage = 0
    private var lastCreatedSerialStorage: Int?
    private var runningSerials: Set<Int> = []
    private var violationsStorage: [String] = []

    var createCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return createCountStorage
    }

    var createAttempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return createAttemptsStorage
    }

    var destroyCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return destroyCountStorage
    }

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return startCountStorage
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopCountStorage
    }

    var destroyAttempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return destroyAttemptsStorage
    }

    var stopAttempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopAttemptsStorage
    }

    var lastCreatedSerial: Int? {
        lock.lock()
        defer { lock.unlock() }
        return lastCreatedSerialStorage
    }

    /// HAL misuse the fake recorded: destroying a running IOProc, starting or
    /// destroying a destroyed one, stopping one that never ran.
    var violations: [String] {
        lock.lock()
        defer { lock.unlock() }
        return violationsStorage
    }

    private func recordViolation(_ name: String) {
        lock.lock()
        violationsStorage.append(name)
        lock.unlock()
    }

    /// Queue that plays the device's IO thread: every sink write runs here, so
    /// two test threads can never call into the ring as two producers.
    private let ioQueue = DispatchQueue(label: "com.anandlo.dot.fake-audio-io")

    // Injected failures.
    var failCreate: AudioHALError?
    var failStart: AudioHALError?
    /// Fails the start of one device only, for a microphone that refuses.
    var failStartByDevice: [AudioDeviceID: AudioHALError] = [:]
    var failStop: AudioHALError?
    var failDestroy: AudioHALError?
    var failDefaultInput: AudioHALError?
    var failDeviceList: AudioHALError?
    var failTranslate: AudioHALError?
    var failUID: AudioHALError?
    var failAlive: AudioHALError?
    var failTransport: AudioHALError?
    /// Fails a transport read for one device only, for a search that must skip it.
    var failTransportByDevice: [AudioDeviceID: AudioHALError] = [:]
    var failInputStreams: AudioHALError?
    var failStreamFormat: AudioHALError?
    var failBufferFrameSize: AudioHALError?
    /// Makes `addListener` fail for one property, once or on every call.
    var failAddListener: AudioHALError?
    var failAddListenerOnce = false
    var failAddListenerProperty: AudioHardwareProperty?

    /// The buffer frame size range the fake device reports.
    var bufferRange = AudioValueRange(mMinimum: 512, mMaximum: 4_096)

    /// Called after a HAL call returns, outside the fake's lock. A test uses it
    /// to inject a route change at one exact step of a start.
    var onCall: (@Sendable (String) -> Void)?

    // What a start does by itself, the way a device delivers a first block.
    var autoEmitFrames = 0
    var autoEmitValue: Float = 0
    /// How long `AudioDeviceStart` takes to return.
    var startDelay: TimeInterval = 0
    /// How long after that return the first block arrives.
    var autoEmitDelay: TimeInterval = 0
    /// When set, `AudioDeviceStop` blocks on this gate until the test signals it.
    private var stopGate: DispatchSemaphore?
    func holdStop(on gate: DispatchSemaphore) {
        lock.lock()
        stopGate = gate
        lock.unlock()
    }
    /// Lets later stops pass without waiting for the gate a test held earlier.
    func clearStopHold() {
        lock.lock()
        stopGate = nil
        lock.unlock()
    }
    /// When set, the next `AudioDeviceStart` blocks on this gate until the test
    /// signals it. `startAttempts` counts starts that reached the gate.
    private var startGate: DispatchSemaphore?
    private var startAttemptsStorage = 0
    func holdStart(on gate: DispatchSemaphore) {
        lock.lock()
        startGate = gate
        lock.unlock()
    }
    func clearStartHold() {
        lock.lock()
        startGate = nil
        lock.unlock()
    }
    var startAttempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return startAttemptsStorage
    }

    init(
        uid: String = "builtin-mic",
        deviceID: AudioDeviceID = 1,
        stream: AudioStreamID = 101,
        format: AudioStreamBasicDescription = FakeAudioHardware.floatFormat()
    ) {
        let device = FakeAudioDevice(
            id: deviceID,
            uid: uid,
            streams: [stream],
            formats: [stream: format]
        )
        devices = [deviceID: device]
        defaultDevice = deviceID
    }

    static func floatFormat(
        rate: Double = 48_000,
        channels: Int = 1,
        nonInterleaved: Bool = true
    ) -> AudioStreamBasicDescription {
        var flags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        if nonInterleaved { flags |= kAudioFormatFlagIsNonInterleaved }
        return AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: flags,
            mBytesPerPacket: UInt32(channels * 4),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(nonInterleaved ? 4 : channels * 4),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    static func int16Format(rate: Double = 48_000, channels: Int = 1) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels * 2),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels * 2),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 16,
            mReserved: 0
        )
    }

    // MARK: - Call recording

    private func noteCall(_ name: String) {
        guard recordsCalls else { return }
        let onMain = Thread.isMainThread
        lock.lock()
        callLog.append(name)
        if onMain { mainThreadCalls.append(name) }
        lock.unlock()
    }

    private func fireHook(_ name: String) {
        lock.lock()
        let hook = onCall
        lock.unlock()
        hook?(name)
    }

    /// The HAL calls made while `recordsCalls` was on, in order.
    var recordedCalls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return callLog
    }

    /// The HAL calls that were made on the main thread.
    var recordedMainThreadCalls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return mainThreadCalls
    }

    // MARK: - Test controls

    func deviceIDForTesting(uid: String) -> AudioDeviceID? {
        lock.lock()
        defer { lock.unlock() }
        return devices.values.first { $0.uid == uid }?.id
    }

    var defaultDeviceUIDForTesting: String? {
        lock.lock()
        defer { lock.unlock() }
        guard let defaultDevice else { return nil }
        return devices[defaultDevice]?.uid
    }

    var defaultDeviceIDForTesting: AudioDeviceID? {
        lock.lock()
        defer { lock.unlock() }
        return defaultDevice
    }

    var deviceSnapshots: [MicrophoneDevice] {
        lock.lock()
        defer { lock.unlock() }
        return devices.values.map {
            MicrophoneDevice(
                uid: $0.uid,
                name: $0.uid,
                isAggregate: $0.transport == kAudioDeviceTransportTypeAggregate
            )
        }
    }

    func setDevice(_ device: FakeAudioDevice) {
        lock.lock()
        devices[device.id] = device
        lock.unlock()
    }

    /// Takes a device out of the HAL's list; a default that named it moves to
    /// the lowest ID still listed.
    func removeDevice(_ id: AudioDeviceID) {
        lock.lock()
        devices.removeValue(forKey: id)
        if defaultDevice == id {
            defaultDevice = devices.keys.sorted().first
        }
        lock.unlock()
    }

    func deviceForTesting(_ id: AudioDeviceID) -> FakeAudioDevice? {
        lock.lock()
        defer { lock.unlock() }
        return devices[id]
    }

    func hasBuiltInInputForTesting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return devices.values.contains {
            $0.alive && $0.transport == kAudioDeviceTransportTypeBuiltIn && !$0.streams.isEmpty
        }
    }

    func updateDevice(_ id: AudioDeviceID, _ change: (inout FakeAudioDevice) -> Void) {
        lock.lock()
        if var device = devices[id] {
            change(&device)
            devices[id] = device
        }
        lock.unlock()
    }

    func setDefaultDevice(_ id: AudioDeviceID?) {
        lock.lock()
        defaultDevice = id
        lock.unlock()
    }

    func setFormat(_ format: AudioStreamBasicDescription, forStream stream: AudioStreamID) {
        lock.lock()
        for (id, var device) in devices where device.streams.contains(stream) {
            device.formats[stream] = format
            devices[id] = device
        }
        lock.unlock()
    }

    /// Waits until at least `count` IOProc starts have happened.
    func waitForStart(atLeast count: Int, timeout: TimeInterval = 5) -> Bool {
        startCondition.lock()
        defer { startCondition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            lock.lock()
            let current = startCountStorage
            lock.unlock()
            if current >= count { return true }
            if !startCondition.wait(until: deadline) { return false }
        }
    }

    var runningProcCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return runningSerials.count
    }

    var liveProcCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return procs.count
    }

    func stopSnapshot() -> (create: Int, destroy: Int, start: Int, stop: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (createCountStorage, destroyCountStorage, startCountStorage, stopCountStorage)
    }

    /// Signs a listener event for a property, delivered on the queue it asked for.
    ///
    /// A service restart forgets every listener, and a device's death forgets
    /// the listeners of that device and its streams, as the HAL does.
    func trigger(_ property: AudioHardwareProperty) {
        let matching = takeListeners(for: property)
        for listener in matching {
            listener.queue.async { listener.handler() }
        }
    }

    /// Signs a listener event and waits for each handler to return, so a test
    /// can inject a route change at one exact step of a start.
    func triggerSynchronously(_ property: AudioHardwareProperty) {
        let matching = takeListeners(for: property)
        for listener in matching {
            listener.queue.sync { listener.handler() }
        }
    }

    private func takeListeners(for property: AudioHardwareProperty) -> [Listener] {
        lock.lock()
        defer { lock.unlock() }
        let matching = listeners.values.filter { $0.property == property }
        switch property {
        case .serviceRestarted:
            listeners.removeAll()
        case .deviceAlive(let id):
            if !(devices[id]?.alive ?? false) {
                let streams = Set(devices[id]?.streams ?? [])
                listeners = listeners.filter { _, listener in
                    !Self.property(listener.property, belongsTo: id, streams: streams)
                }
            }
        default:
            break
        }
        return matching
    }

    private static func property(
        _ property: AudioHardwareProperty,
        belongsTo id: AudioDeviceID,
        streams: Set<AudioStreamID>
    ) -> Bool {
        switch property {
        case .deviceAlive(let other), .deviceStreams(let other), .ioStoppedAbnormally(let other):
            return other == id
        case .streamVirtualFormat(let stream):
            return streams.contains(stream)
        case .deviceList, .defaultInputDevice, .serviceRestarted:
            return false
        }
    }

    /// Puts samples into the device as the next IO callbacks would.
    ///
    /// Only a running IOProc receives them; a test that wants a late callback
    /// calls ``forceEmit(handleSerial:samples:channels:interleaved:)``.
    func emitRunning(
        _ samples: [Float],
        channels: Int = 1,
        interleaved: Bool = false
    ) {
        lock.lock()
        let sinks = runningSerials.compactMap { procs[$0]?.sink }
        lock.unlock()
        for sink in sinks {
            ioQueue.sync {
                Self.deliver(sink, samples: samples, channels: channels, interleaved: interleaved)
            }
        }
    }

    /// Calls a proc's sink whether or not it is still running.
    func forceEmit(
        handleSerial: Int,
        samples: [Float],
        channels: Int = 1,
        interleaved: Bool = false
    ) {
        lock.lock()
        let sink = procs[handleSerial]?.sink
        lock.unlock()
        guard let sink else { return }
        ioQueue.sync {
            Self.deliver(sink, samples: samples, channels: channels, interleaved: interleaved)
        }
    }

    static func deliver(
        _ sink: AudioInputSink,
        samples: [Float],
        channels: Int,
        interleaved: Bool
    ) {
        let channelCount = max(1, channels)
        let frames = samples.count / channelCount
        guard frames > 0 else { return }
        if interleaved || channelCount == 1 {
            let data = UnsafeMutablePointer<Float>.allocate(capacity: samples.count)
            data.initialize(from: samples, count: samples.count)
            let list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channelCount),
                    mDataByteSize: UInt32(samples.count * MemoryLayout<Float>.size),
                    mData: data
                )
            )
            withUnsafePointer(to: list) { sink.write($0) }
            data.deallocate()
        } else {
            let byteCount = MemoryLayout<AudioBufferList>.size
                + (channelCount - 1) * MemoryLayout<AudioBuffer>.size
            let raw = UnsafeMutableRawPointer.allocate(
                byteCount: byteCount,
                alignment: MemoryLayout<AudioBufferList>.alignment
            )
            raw.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
            let listPointer = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
            listPointer.pointee.mNumberBuffers = UInt32(channelCount)
            let list = UnsafeMutableAudioBufferListPointer(listPointer)
            var pointers: [UnsafeMutablePointer<Float>] = []
            for channel in 0..<channelCount {
                let data = UnsafeMutablePointer<Float>.allocate(capacity: frames)
                for frame in 0..<frames {
                    data[frame] = samples[frame * channelCount + channel]
                }
                pointers.append(data)
                list[channel] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
                    mData: data
                )
            }
            sink.write(UnsafePointer(list.unsafeMutablePointer))
            for pointer in pointers { pointer.deallocate() }
            raw.deallocate()
        }
    }

    // MARK: - AudioHardware

    func defaultInputDevice() throws(AudioHALError) -> AudioDeviceID? {
        noteCall("defaultInputDevice")
        lock.lock()
        let error = failDefaultInput
        let device = defaultDevice
        lock.unlock()
        if let error { throw error }
        fireHook("defaultInputDevice")
        return device
    }

    func deviceList() throws(AudioHALError) -> [AudioDeviceID] {
        noteCall("deviceList")
        lock.lock()
        let error = failDeviceList
        let devices = self.devices.keys.sorted()
        lock.unlock()
        if let error { throw error }
        fireHook("deviceList")
        return devices
    }

    func deviceID(forUID uid: String) throws(AudioHALError) -> AudioDeviceID? {
        noteCall("deviceID")
        lock.lock()
        let error = failTranslate
        let found = devices.values.first { $0.uid == uid }?.id
        lock.unlock()
        if let error { throw error }
        fireHook("deviceID")
        return found
    }

    func deviceUID(_ device: AudioDeviceID) throws(AudioHALError) -> String? {
        noteCall("deviceUID")
        lock.lock()
        let error = failUID
        let uid = devices[device]?.uid
        lock.unlock()
        if let error { throw error }
        fireHook("deviceUID")
        return uid
    }

    func isAlive(_ device: AudioDeviceID) throws(AudioHALError) -> Bool {
        noteCall("isAlive")
        lock.lock()
        let error = failAlive
        let alive = devices[device]?.alive
        lock.unlock()
        if let error { throw error }
        fireHook("isAlive")
        return alive ?? false
    }

    func transportType(_ device: AudioDeviceID) throws(AudioHALError) -> UInt32 {
        noteCall("transportType")
        lock.lock()
        let error = failTransportByDevice[device] ?? failTransport
        let transport = devices[device]?.transport
        lock.unlock()
        if let error { throw error }
        fireHook("transportType")
        return transport ?? kAudioDeviceTransportTypeUnknown
    }

    func inputStreams(_ device: AudioDeviceID) throws(AudioHALError) -> [AudioStreamID] {
        noteCall("inputStreams")
        lock.lock()
        let error = failInputStreams
        let streams = devices[device]?.streams
        lock.unlock()
        if let error { throw error }
        fireHook("inputStreams")
        return streams ?? []
    }

    func streamVirtualFormat(_ stream: AudioStreamID) throws(AudioHALError) -> AudioStreamBasicDescription {
        noteCall("streamVirtualFormat")
        lock.lock()
        let error = failStreamFormat
        var found: AudioStreamBasicDescription?
        for device in devices.values where device.formats[stream] != nil {
            found = device.formats[stream]
            break
        }
        lock.unlock()
        if let error { throw error }
        fireHook("streamVirtualFormat")
        return found ?? AudioStreamBasicDescription()
    }

    func bufferFrameSizeRange(_ device: AudioDeviceID) throws(AudioHALError) -> AudioValueRange {
        noteCall("bufferFrameSizeRange")
        lock.lock()
        let error = failBufferFrameSize
        let range = bufferRange
        lock.unlock()
        if let error { throw error }
        fireHook("bufferFrameSizeRange")
        return range
    }

    func createIOProc(device: AudioDeviceID, sink: AudioInputSink) throws(AudioHALError) -> AudioIOProcHandle {
        noteCall("createIOProc")
        lock.lock()
        createAttemptsStorage += 1
        let error = failCreate
        lock.unlock()
        if let error { throw error }
        lock.lock()
        nextIOProcSerial += 1
        let serial = nextIOProcSerial
        let handle = AudioIOProcHandle(device: device, serial: serial, identifier: nil)
        procs[serial] = Proc(handle: handle, sink: sink, running: false, hasRun: false)
        createCountStorage += 1
        lastCreatedSerialStorage = serial
        lock.unlock()
        fireHook("createIOProc")
        return handle
    }

    func destroyIOProc(_ proc: AudioIOProcHandle) throws(AudioHALError) {
        noteCall("destroyIOProc")
        lock.lock()
        destroyAttemptsStorage += 1
        let error = failDestroy
        let record = procs[proc.serial]
        let running = record?.running ?? false
        if record == nil {
            violationsStorage.append("destroy destroyed IOProc")
        }
        if running {
            violationsStorage.append("destroy running IOProc")
        }
        lock.unlock()
        if let error { throw error }
        lock.lock()
        if procs.removeValue(forKey: proc.serial) != nil {
            runningSerials.remove(proc.serial)
            destroyCountStorage += 1
        }
        lock.unlock()
    }

    /// Makes every start of one device fail until lifted, while takes run.
    func setStartRefused(_ refused: Bool, device: AudioDeviceID) {
        lock.lock()
        failStartByDevice[device] = refused
            ? AudioHALError(operation: "AudioDeviceStart", status: -50)
            : nil
        lock.unlock()
    }

    func refusesStarts(device: AudioDeviceID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return failStartByDevice[device] != nil
    }

    func startIOProc(_ proc: AudioIOProcHandle) throws(AudioHALError) {
        noteCall("startIOProc")
        fireHook("startAttempt")
        lock.lock()
        let error = failStartByDevice[proc.device] ?? failStart
        let delay = startDelay
        let gate = startGate
        startGate = nil
        startAttemptsStorage += 1
        let exists = procs[proc.serial] != nil
        if !exists {
            violationsStorage.append("start destroyed IOProc")
        }
        lock.unlock()
        if !exists {
            throw AudioHALError(operation: "start destroyed IOProc", status: -50)
        }
        if let error { throw error }
        if delay > 0 {
            // The stand-in for a device that takes its time before the call
            // returns, the way a waking device does.
            Thread.sleep(forTimeInterval: delay)
        }
        gate?.wait()
        lock.lock()
        guard var record = procs[proc.serial] else {
            lock.unlock()
            throw AudioHALError(operation: "start missing IOProc", status: -50)
        }
        record.running = true
        record.hasRun = true
        procs[proc.serial] = record
        runningSerials.insert(proc.serial)
        startCountStorage += 1
        let frames = autoEmitFrames
        let value = autoEmitValue
        let emitDelay = autoEmitDelay
        let sink = record.sink
        lock.unlock()
        // Broadcast after `lock` is released: a waiter holds the condition and
        // reads the count under `lock`, so nesting them the other way deadlocks.
        startCondition.lock()
        startCondition.broadcast()
        startCondition.unlock()
        fireHook("startIOProc")
        guard frames > 0 else { return }
        let samples = [Float](repeating: value, count: frames)
        if emitDelay > 0 {
            ioQueue.asyncAfter(deadline: .now() + emitDelay) {
                Self.deliver(sink, samples: samples, channels: 1, interleaved: false)
            }
        } else {
            ioQueue.sync {
                Self.deliver(sink, samples: samples, channels: 1, interleaved: false)
            }
        }
    }

    func stopIOProc(_ proc: AudioIOProcHandle) throws(AudioHALError) {
        noteCall("stopIOProc")
        lock.lock()
        stopAttemptsStorage += 1
        let error = failStop
        let gate = stopGate
        let record = procs[proc.serial]
        if record == nil {
            violationsStorage.append("stop destroyed IOProc")
        } else if !(record?.hasRun ?? false) {
            violationsStorage.append("stop IOProc that never ran")
        }
        lock.unlock()
        if record == nil {
            throw AudioHALError(operation: "stop destroyed IOProc", status: -50)
        }
        if !(record?.hasRun ?? false) {
            throw AudioHALError(operation: "stop IOProc that never ran", status: -50)
        }
        gate?.wait()
        if let error {
            // A failed stop still leaves the fake device stopped, so the
            // product's required destroy is not a destroy of a running IOProc.
            lock.lock()
            if var record = procs[proc.serial] {
                record.running = false
                procs[proc.serial] = record
            }
            runningSerials.remove(proc.serial)
            lock.unlock()
            throw error
        }
        lock.lock()
        if var record = procs[proc.serial] {
            record.running = false
            procs[proc.serial] = record
        }
        runningSerials.remove(proc.serial)
        stopCountStorage += 1
        lock.unlock()
    }

    func addListener(
        property: AudioHardwareProperty,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) throws(AudioHALError) {
        noteCall("addListener:\(property)")
        lock.lock()
        let delay = addListenerDelay
        lock.unlock()
        if delay > 0 {
            Thread.sleep(forTimeInterval: delay)
        }
        lock.lock()
        let failure = failAddListener
        let matches = failAddListenerProperty == nil || failAddListenerProperty == property
        if let failure, matches {
            if failAddListenerOnce { failAddListener = nil }
            lock.unlock()
            throw failure
        }
        nextListenerSerial += 1
        let serial = nextListenerSerial
        listeners[serial] = Listener(property: property, queue: queue, handler: handler)
        lock.unlock()
        fireHook("addListener:\(property)")
    }
}

/// The engine a fallback opens, without a microphone.
final class SimpleCaptureEngine: CaptureEngine, @unchecked Sendable {
    struct Refused: Error {}
    private typealias Tap = (AVAudioPCMBuffer, AVAudioTime) -> Void

    private let lock = NSLock()
    private var format: AVAudioFormat
    private var noInput = false
    private var formatReads = 0
    private var tapBlock: Tap?
    private var running = false
    private var startCountStorage = 0
    private var stopCountStorage = 0
    private var installCountStorage = 0
    private var resetCountStorage = 0
    private var tapAttemptsStorage = 0
    private var tapsRefused = 0
    private var raisesNextPrepare = false
    private var raisesNextStart = false
    private var refusesSelection = false
    private var raisesNextFormatRead = false
    /// Called when a selection is asked, standing in for what an engine costs.
    var onSelect: (@Sendable () -> Void)?
    /// Called after a tap was refused.
    var onRefusedTap: (@Sendable () -> Void)?
    private var startDelay: TimeInterval = 0
    private var startGate: DispatchSemaphore?
    private var failStartAlways = false
    private var failStartOnce = false
    private var followsSelection = true
    private var isRunningDelay: TimeInterval = 0
    private var isRunningCalls = 0
    /// Called after a successful start, for the fake aggregate device events.
    var onStart: (@Sendable () -> Void)?
    /// Called when a running engine stops or resets.
    var onClose: (@Sendable () -> Void)?
    /// Asked at each start whether the device behind this UID refuses it.
    var refusesStart: (@Sendable (String?) -> Bool)?
    /// Called when the take fences this engine, before it reads the last frames.
    var onFinishInput: (@Sendable () -> Void)?

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return startCountStorage
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopCountStorage
    }

    /// How many times the engine was let go.
    var resetCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return resetCountStorage
    }

    var installCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return installCountStorage
    }

    /// How many times a tap was asked for, refused ones included.
    var tapAttempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return tapAttemptsStorage
    }

    /// What AVFAudio raises when the route changes under a call.
    static let raised = AudioEngineException(
        name: "com.apple.coreaudio.avfaudio",
        reason: "Failed to create tap due to format mismatch"
    )

    /// Refuses this many taps from now on, every one by default.
    func refuseTaps(_ count: Int = .max) {
        lock.lock()
        tapsRefused = count
        lock.unlock()
    }

    func raiseOnNextPrepare() {
        lock.lock()
        raisesNextPrepare = true
        lock.unlock()
    }

    func raiseOnNextStart() {
        lock.lock()
        raisesNextStart = true
        lock.unlock()
    }

    /// Every selection fails, as for a device that went away.
    func refuseSelection() {
        lock.lock()
        refusesSelection = true
        lock.unlock()
    }

    func raiseOnNextFormatRead() {
        lock.lock()
        raisesNextFormatRead = true
        lock.unlock()
    }

    var hasTap: Bool {
        lock.lock()
        defer { lock.unlock() }
        return tapBlock != nil
    }

    private var deviceUID: String? = "engine-device"
    private let identity = NSObject()

    init(rate: Double = 48_000, channels: Int = 1) {
        format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: rate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        )!
    }

    var configurationIdentity: AnyObject? { identity }

    func setDevice(_ uid: String) {
        lock.lock()
        deviceUID = uid
        lock.unlock()
    }

    /// Keeps the engine on one device regardless of what a start selects.
    func holdDevice(_ uid: String?) {
        lock.lock()
        deviceUID = uid
        followsSelection = false
        lock.unlock()
    }

    func resumeSelection() {
        lock.lock()
        followsSelection = true
        lock.unlock()
    }

    func setStartDelay(_ delay: TimeInterval) {
        lock.lock()
        startDelay = delay
        lock.unlock()
    }

    /// Holds the next start on its caller's queue until the gate is opened.
    func holdNextStart(on gate: DispatchSemaphore) {
        lock.lock()
        startGate = gate
        lock.unlock()
    }

    /// Every start fails from now on, for a restart that is not one rejection.
    func failEveryStart() {
        lock.lock()
        failStartAlways = true
        lock.unlock()
    }

    func failNextStart() {
        lock.lock()
        failStartOnce = true
        lock.unlock()
    }

    func setFormat(rate: Double) {
        lock.lock()
        format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: rate,
            channels: AVAudioChannelCount(format.channelCount),
            interleaved: false
        ) ?? format
        lock.unlock()
    }

    func selectInputDevice(uid: String) throws {
        lock.lock()
        let refuses = refusesSelection
        if followsSelection, !refuses { deviceUID = uid }
        lock.unlock()
        onSelect?()
        if refuses { throw Refused() }
    }

    /// Makes the engine report a format with no input, as a Mac does when its
    /// last microphone is gone.
    func setNoInput(_ value: Bool) {
        lock.lock()
        noInput = value
        lock.unlock()
    }

    /// How many times a route asked this engine for its input format.
    var inputFormatReads: Int {
        lock.lock()
        defer { lock.unlock() }
        return formatReads
    }

    func inputFormat(forBus bus: AVAudioNodeBus) throws -> AVAudioFormat {
        lock.lock()
        let raises = raisesNextFormatRead
        raisesNextFormatRead = false
        lock.unlock()
        if raises { throw Self.raised }
        lock.lock()
        formatReads += 1
        let noInput = self.noInput
        let current = format
        lock.unlock()
        if noInput, let empty = Self.noInputFormat() {
            return empty
        }
        return current
    }

    private static func noInputFormat() -> AVAudioFormat? {
        if let zero = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 0,
            channels: 1,
            interleaved: false
        ) {
            return zero
        }
        var description = AudioStreamBasicDescription(
            mSampleRate: 0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        if let zero = AVAudioFormat(streamDescription: &description) {
            return zero
        }
        var channelZero = description
        channelZero.mSampleRate = 48_000
        channelZero.mChannelsPerFrame = 0
        return AVAudioFormat(streamDescription: &channelZero)
    }

    func installTap(
        onBus bus: AVAudioNodeBus,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        block: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        tapAttemptsStorage += 1
        if tapsRefused > 0 {
            tapsRefused -= 1
            onRefusedTap?()
            throw Self.raised
        }
        installCountStorage += 1
        tapBlock = block
        if let format { self.format = format }
    }

    func removeTap(onBus bus: AVAudioNodeBus) {
        lock.lock()
        tapBlock = nil
        lock.unlock()
    }

    func prepare() throws {
        lock.lock()
        let raises = raisesNextPrepare
        raisesNextPrepare = false
        lock.unlock()
        if raises { throw Self.raised }
    }

    func start() throws {
        lock.lock()
        let raisesNow = raisesNextStart
        raisesNextStart = false
        lock.unlock()
        if raisesNow { throw Self.raised }
        lock.lock()
        let delay = startDelay
        let gate = startGate
        startGate = nil
        let fails = failStartOnce || failStartAlways
        failStartOnce = false
        let uid = deviceUID
        lock.unlock()
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        _ = gate?.wait(timeout: .now() + 5)
        if fails || refusesStart?(uid) == true { throw Refused() }
        lock.lock()
        startCountStorage += 1
        running = true
        lock.unlock()
        onStart?()
    }

    func finishInput() {
        onFinishInput?()
    }

    func stop() {
        lock.lock()
        stopCountStorage += 1
        let wasRunning = running
        running = false
        lock.unlock()
        if wasRunning { onClose?() }
    }

    func reset() {
        lock.lock()
        resetCountStorage += 1
        let wasRunning = running
        running = false
        lock.unlock()
        if wasRunning { onClose?() }
    }

    /// Makes `isRunning` block for one rebuild, standing in for `AVAudioEngine`
    /// asking its graph while the device changes.
    func setIsRunningDelay(_ delay: TimeInterval) {
        lock.lock()
        isRunningDelay = delay
        lock.unlock()
    }

    /// How many times an engine asked whether it was running.
    var isRunningCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return isRunningCalls
    }

    var isRunning: Bool {
        lock.lock()
        let delay = isRunningDelay
        isRunningCalls += 1
        lock.unlock()
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    func currentDeviceUID() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return deviceUID
    }

    func feed(_ samples: [Float], channels: Int = 1) {
        lock.lock()
        let tap = tapBlock
        let format = self.format
        lock.unlock()
        guard let tap, let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count / max(1, channels))
        ) else { return }
        let frames = samples.count / max(1, channels)
        buffer.frameLength = AVAudioFrameCount(frames)
        if let data = buffer.floatChannelData {
            if format.isInterleaved {
                for index in 0..<samples.count { data[0][index] = samples[index] }
            } else {
                for channel in 0..<min(channels, Int(format.channelCount)) {
                    for frame in 0..<frames {
                        data[channel][frame] = samples[frame * channels + channel]
                    }
                }
            }
        }
        tap(buffer, AVAudioTime(sampleTime: 0, atRate: format.sampleRate))
    }
}

/// Records every warning line the recorder writes.
final class WarningLogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [(String, [String: LogValue])] = []

    func record(_ event: String, _ fields: [String: LogValue]) {
        lock.lock()
        lines.append((event, fields))
        lock.unlock()
    }

    func fields(of event: String) -> [[String: LogValue]] {
        lock.lock()
        defer { lock.unlock() }
        return lines.filter { $0.0 == event }.map(\.1)
    }

    var fallbackLines: [[String: LogValue]] {
        lock.lock()
        defer { lock.unlock() }
        return lines.filter { $0.0 == "capture.fallback" }.map(\.1)
    }

    var allEvents: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines.map(\.0)
    }
}

/// A test recorder wired to a fake HAL and its standby microphone.
@MainActor
final class DirectCaptureHarness {
    let hardware: FakeAudioHardware
    let standby: StandbyMicrophone
    let fallback: SimpleCaptureEngine
    let log: WarningLogBox
    let recorder: Recorder
    let wakeCenter: NotificationCenter
    private let counter: HitCounter
    private let previousCatalog: CatalogCache

    init(
        hardware: FakeAudioHardware = FakeAudioHardware(),
        observesWake: Bool = false,
        authorized: @escaping @Sendable () -> Bool = { true },
        deliver: @escaping @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void = {
            MainThreadTick.run($0)
        },
        now: @escaping @Sendable () -> TimeInterval = { CACurrentMediaTime() },
        scheduleRecovery: (@Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void)? = nil,
        afterAdmission: (@Sendable () -> Void)? = nil,
        afterHandle: (@Sendable () -> Void)? = nil,
        beforeMove: (@Sendable () -> Void)? = nil,
        makeEngine: (@Sendable () -> CaptureEngine)? = nil,
        enginePause: @escaping @Sendable () -> Void = { Thread.sleep(forTimeInterval: 0.02) },
        deviceRate: @escaping @Sendable (String?) -> Double? = { _ in nil }
    ) {
        let wakeCenter = NotificationCenter()
        let previousCatalog = MicrophoneCatalog.cache
        MicrophoneCatalog.cache = CatalogCache(discovery: {
            CatalogCache.Snapshot(
                devices: hardware.deviceSnapshots,
                defaultInputUID: hardware.defaultDeviceUIDForTesting
            )
        })
        let standby = StandbyMicrophone(
            hardware: hardware,
            isAuthorized: authorized,
            observesWake: observesWake,
            wakeCenter: wakeCenter
        )
        let fallback = SimpleCaptureEngine()
        let log = WarningLogBox()
        let counter = HitCounter()
        self.hardware = hardware
        self.standby = standby
        self.fallback = fallback
        self.log = log
        self.wakeCenter = wakeCenter
        self.counter = counter
        self.previousCatalog = previousCatalog
        self.recorder = Recorder(environment: Recorder.Environment(
            makeEngine: makeEngine ?? { fallback },
            isAuthorized: authorized,
            deliver: deliver,
            logWarning: { event, fields in log.record(event, fields) },
            now: now,
            scheduleRecovery: scheduleRecovery,
            afterAdmission: afterAdmission,
            afterHandle: {
                counter.increment()
                afterHandle?()
            },
            beforeMove: beforeMove,
            directCapture: standby,
            enginePause: enginePause,
            deviceRate: deviceRate
        ))
    }

    var handledBuffers: Int { counter.value }

    /// Warms the standby and waits for the queue to settle.
    func warm() {
        standby.warm()
        standby.flush()
    }

    func finish() {
        standby.shutdown()
        XCTAssertTrue(
            hardware.violations.isEmpty,
            "the fake HAL recorded violations: \(hardware.violations)"
        )
        hardware.setDefaultDevice(nil)
        MicrophoneCatalog.cache = previousCatalog
    }
}

final class HitCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func reset() {
        lock.lock()
        count = 0
        lock.unlock()
    }
}

#if DEBUG
extension Recorder {
    /// Blocks until the audio queue has run every block before this call.
    func drainForDirectCaptureTests() {
        drainAudioQueueForTesting()
    }
}
#endif

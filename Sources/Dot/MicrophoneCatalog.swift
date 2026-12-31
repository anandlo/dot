import AudioToolbox
import CoreAudio
import Foundation
import DotCore

/// The microphones the menu can switch to.
enum MicrophoneCatalog {
    /// The transport name of a HAL device, for log lines that may not carry a
    /// device's UID or name.
    static func transportName(_ transport: UInt32) -> String {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "built_in"
        case kAudioDeviceTransportTypeBluetooth: return "bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "bluetooth_le"
        case kAudioDeviceTransportTypeUSB: return "usb"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        default: return "other"
        }
    }

    /// Posted once, on the main thread, when the first load of the cache finishes.
    ///
    /// The menu and the settings window are both on screen by then: they read the
    /// cache at launch, while it is still empty, and this is what asks them to
    /// read it again.
    static let didLoadNotification = Notification.Name("dot.microphone.catalog.loaded")

    /// The cache the app reads.
    ///
    /// It is replaceable so a test can install a cache whose first load is slow
    /// and prove the readers do not wait for it. The app installs the live cache
    /// once and never replaces it.
    static var cache: CatalogCache {
        get { installed.value }
        set { installed.install(newValue) }
    }

    private static let installed = InstalledCache()

    /// The device list and the default input as far as they are known right now.
    ///
    /// It never waits. Before the first load finishes it is
    /// ``CatalogCache/Snapshot/loading``: no devices and no default input, which
    /// the picker already draws as the system default row alone.
    static func snapshot() -> CatalogCache.Snapshot {
        cache.snapshot()
    }

    /// Waits for the first load of the cache.
    ///
    /// Only for a caller that is not the main thread. The press is the one that
    /// uses it, because opening a microphone for a device the cache has not
    /// listed yet would refuse a device that is there.
    ///
    /// - Parameter timeout: how long to wait, in seconds.
    /// - Returns: the filled snapshot, or `nil` when the timeout expired.
    static func awaitSnapshot(timeout: TimeInterval) -> CatalogCache.Snapshot? {
        cache.awaitSnapshot(timeout: timeout)
    }

    /// Every input device the system knows about, annotated with whether
    /// CoreAudio built it as an aggregate.
    ///
    /// The answer comes from ``CatalogCache``: enumerating the machine's audio
    /// devices is a HAL round trip, and neither a menu refresh nor the press that
    /// starts a recording may pay one. The cache is filled once and re-read
    /// whenever the system reports a device or the default input changed, so a
    /// headset plugged in after launch still shows up.
    static func devices() -> [MicrophoneDevice] {
        snapshot().devices
    }

    /// Whether the system lists the input `uid` right now.
    ///
    /// It is the same list ``devices()`` offers, read from the same cache, so a
    /// configured device is accepted exactly when the picker would show it.
    static func isConnected(_ uid: String) -> Bool {
        snapshot().devices.contains { $0.uid == uid }
    }

    /// The UID of the microphone a recording would use right now.
    ///
    /// A configured device is used as it is. The system default is resolved to
    /// the device the HAL says would record, because a calibration belongs to the
    /// microphone that produced the take and "system default" is a choice, not a
    /// device. The HAL is read by the cache, not here: the value is the one the
    /// default-input listener last reported, and it is `nil` until the first load
    /// finishes, which only means nothing is learned or applied for that take.
    ///
    /// - Parameter configured: the device the configuration names, or `nil`.
    static func recordingDeviceUID(configured: String?) -> String? {
        let trimmed = configured?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { return trimmed }
        return snapshot().defaultInputUID
    }

    /// Starts filling the device cache.
    ///
    /// Called at launch. The enumeration runs on the catalog's own queue, so the
    /// first press and the first menu refresh read a cache that is already being
    /// filled instead of asking the audio server themselves.
    static func warm() {
        cache.begin()
    }

    /// The inputs a person can pick.
    static func microphones() -> [MenuMicrophone] {
        MicrophoneDirectory.offered(devices()).map {
            MenuMicrophone(id: $0.uid, name: $0.name)
        }
    }

    /// Holds the cache the app reads, so a test can put another one in its place.
    private final class InstalledCache: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: CatalogCache

        init() {
            stored = CatalogCache()
        }

        var value: CatalogCache {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func install(_ cache: CatalogCache) {
            lock.lock()
            stored = cache
            lock.unlock()
        }
    }
}

/// The device list and the default input, read once and refreshed off the main
/// thread.
///
/// The HAL reads are synchronous questions to the audio server, so they are asked
/// on a private queue, and a reader never blocks on them: ``snapshot()`` gives
/// the last known answer in place, and only a caller off the main thread may wait
/// for the first one with ``awaitSnapshot(timeout:)``.
final class CatalogCache: @unchecked Sendable {
    /// One answer: the inputs the system lists and the one that would record.
    struct Snapshot: Sendable, Equatable {
        var devices: [MicrophoneDevice] = []
        var defaultInputUID: String?
        /// Whether the first load has finished.
        var isLoaded = true
        /// Whether every input could be identified.
        var isComplete = true

        /// What a cache answers before its first load finishes.
        static let loading = Snapshot(devices: [], defaultInputUID: nil, isLoaded: false)
    }

    static let shared = CatalogCache()

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.anandlo.dot.microphone-catalog", qos: .userInitiated)
    /// Signalled when a load finishes, so a caller off the main thread can wait.
    private let ready = NSCondition()
    /// The question itself, injectable so a test can make it slow. `nil` is a
    /// read the HAL refused, which is not the same as a machine with no inputs.
    private let discovery: @Sendable () -> Snapshot?
    private let retryDelay: TimeInterval
    /// Whether a failed read is already waiting to be asked again. Only touched
    /// on `queue`, like the count.
    private var retryPending = false
    /// The reads in a row that failed or left out an input.
    private var failedReads = 0
    private var cached: Snapshot?
    private var announced = false
    private var observing = false
    private var readOnMainThread = true
    private var reads = 0

    /// Creates a cache. The first load starts here, on the cache's own queue.
    ///
    /// - Parameters:
    ///   - discovery: makes the snapshot. The live cache enumerates the
    ///     machine; a test supplies one that takes as long as an audio server
    ///     that is busy.
    ///   - retryDelay: how long a failed read waits before it is asked again.
    init(
        retryDelay: TimeInterval = 1,
        discovery: @escaping @Sendable () -> Snapshot? = { CatalogCache.read() }
    ) {
        self.retryDelay = retryDelay
        self.discovery = discovery
        begin()
    }

    /// The last known snapshot. It never waits, on any thread.
    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return cached ?? .loading
    }

    /// Waits for the first load of the cache.
    ///
    /// It blocks the caller, which is why the main thread never calls it: a menu,
    /// a key press and a settings read all go through ``snapshot()``. The press
    /// waits off the main thread, so that opening a microphone for a device the
    /// cache has not listed yet does not refuse a device that is there.
    ///
    /// - Parameter timeout: how long to wait, in seconds.
    /// - Returns: the filled snapshot, or `nil` when the timeout expired.
    func awaitSnapshot(timeout: TimeInterval) -> Snapshot? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        ready.lock()
        defer { ready.unlock() }
        while true {
            lock.lock()
            let answer = cached
            lock.unlock()
            if let answer { return answer }
            if Date() >= deadline { return nil }
            ready.wait(until: deadline)
        }
    }

    /// Starts the first load on `queue`, without waiting for it.
    func begin() {
        queue.async { [weak self] in
            self?.fillIfNeeded()
        }
    }

    /// Whether the last discovery ran on the main thread, and how many ran.
    ///
    /// The app never asks; the test that proves a reader cannot run a discovery
    /// on the main thread does.
    var didReadOnMainThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return readOnMainThread
    }

    var readCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }

    #if DEBUG
    /// Replaces the answer without a first-load notification. A test uses this
    /// to change what a reopen reads after the one notification has fired.
    func debugSetSnapshot(_ snapshot: Snapshot) {
        store(snapshot)
    }

    /// What a HAL event does.
    func debugRefresh() {
        queue.async { [weak self] in self?.refresh() }
    }
    #endif

    /// Fills the cache on `queue`, once.
    private func fillIfNeeded() {
        lock.lock()
        let filled = cached != nil
        lock.unlock()
        guard !filled else { return }
        // The observers are installed before the first read, so a device that
        // arrives while the first list is being built is never missed.
        startObserving()
        refresh()
    }

    /// Reads the devices and the default input. Runs on `queue`.
    ///
    /// A failed read keeps the last good answer, because a recording refuses a
    /// configured microphone the cache does not list. It is asked again after a
    /// delay that doubles up to a minute. An input that still has no readable UID
    /// at the third read is left out, so one broken device cannot freeze the list.
    private func refresh() {
        let snapshot = discovery()
        if let snapshot, snapshot.isComplete || failedReads >= 2 {
            failedReads = 0
            store(snapshot)
            return
        }
        failedReads += 1
        guard !retryPending else { return }
        retryPending = true
        Log.shared.warn("microphone.catalog.read_failed", [
            "partial": .bool(snapshot != nil),
            "failed_reads": .int(failedReads),
        ])
        let delay = min(60, retryDelay * pow(2, Double(min(failedReads - 1, 6))))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.retryPending = false
            self.refresh()
        }
    }

    /// Records one discovery and its thread, and wakes whoever is waiting.
    private func store(_ snapshot: Snapshot) {
        lock.lock()
        cached = snapshot
        reads += 1
        readOnMainThread = Thread.isMainThread
        let announce = !announced
        announced = true
        lock.unlock()
        ready.lock()
        ready.broadcast()
        ready.unlock()
        if announce {
            // One notification, on the main thread, for the two surfaces that
            // read the cache while it was still empty.
            DispatchQueue.main.async { [weak self] in
                NotificationCenter.default.post(
                    name: MicrophoneCatalog.didLoadNotification,
                    object: self
                )
            }
        }
    }

    /// Watches for the two things that change the answer.
    private func startObserving() {
        lock.lock()
        guard !observing else {
            lock.unlock()
            return
        }
        observing = true
        lock.unlock()

        for selector in [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultInputDevice,
        ] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            // The block is delivered on `queue`, so the HAL reads behind it never
            // run on the thread that changed the input.
            let status = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                queue
            ) { [weak self] _, _ in
                self?.refresh()
            }
            if status != noErr {
                Log.shared.warn("microphone.catalog.listener_failed", ["status": .int(Int(status))])
            }
        }
    }

    /// The question itself: everything that must not run on the main thread.
    ///
    /// The HAL answers it, never an `AVCaptureDevice` discovery session: every
    /// device object such a session creates listens on the main queue and reads
    /// its formats there again whenever the microphone changes state, which
    /// blocks the main thread at the start of a recording.
    private static func read() -> Snapshot? {
        guard let inputs = CoreAudioInput.inputDevices() else { return nil }
        let defaultInputUID = CoreAudioInput.defaultInputUID()
        return Snapshot(
            devices: defaultFirst(inputs.devices, defaultUID: defaultInputUID),
            defaultInputUID: defaultInputUID,
            isComplete: inputs.isComplete
        )
    }

    /// The devices with the default input in front and the rest in HAL order,
    /// which is the order the system's own discovery session lists them in.
    static func defaultFirst(
        _ devices: [MicrophoneDevice],
        defaultUID: String?
    ) -> [MicrophoneDevice] {
        devices.filter { $0.uid == defaultUID } + devices.filter { $0.uid != defaultUID }
    }
}

/// The microphone a take is filed under, from what the engine opened.
///
/// When the default input and the default output are different devices, the
/// engine runs its input on an aggregate the system builds for this process,
/// `CADefaultDeviceAggregate-<pid>-<n>`. Its UID changes with every launch and
/// every rebuild of the engine, so a calibration filed under it is never found
/// again and a rebuild looks like a move to another device. The microphone
/// behind it is the one member that records.
///
/// Only that wrapper is looked through. Any other device, including an
/// aggregate a person made in Audio MIDI Setup, is its own identity.
enum RecordingInputIdentity {
    /// The HAL's answer for one opened device.
    struct Readback: Equatable, Sendable {
        /// The UID of the device the input unit is running on.
        var uid: String
        /// Whether that device is an aggregate.
        var isAggregate: Bool
        /// The UIDs of its active members that have input streams. Read only
        /// for the default-route wrapper.
        var inputMemberUIDs: [String] = []
    }

    /// What the HAL answered for one active member of the wrapper. `nil` is a
    /// read that failed.
    struct MemberRead: Equatable, Sendable {
        var hasInputStreams: Bool?
        var uid: String?
    }

    /// The UIDs of the wrapper's members that record.
    ///
    /// A member the HAL could not read might be the second microphone, so one
    /// failed read leaves the wrapper with no members rather than letting the
    /// other one pass as the only microphone.
    ///
    /// - Parameter reads: one answer per active member.
    /// - Returns: the recording members' UIDs, or none when any read failed.
    static func inputMemberUIDs(from reads: [MemberRead]) -> [String] {
        var uids: [String] = []
        for read in reads {
            guard let hasInput = read.hasInputStreams else { return [] }
            guard hasInput else { continue }
            guard let uid = read.uid else { return [] }
            uids.append(uid)
        }
        return uids
    }

    /// Whether a device is the system's default-route wrapper.
    static func isDefaultWrapper(uid: String, isAggregate: Bool) -> Bool {
        isAggregate && DefaultRouteWrapper.matches(uid)
    }

    /// The microphone a readback names.
    ///
    /// A wrapper with one recording member is that member. With several, the
    /// tap can carry channels from all of them, mixed into one, so no single
    /// microphone is the take's source and it has no identity. Filing it under
    /// the wrapper's per-process UID would teach a calibration nothing can read
    /// again; filing it under one member would teach that member a mix.
    ///
    /// - Parameter readback: what the HAL reported after the start.
    /// - Returns: the UID the take is filed under, or `nil`.
    static func microphoneUID(for readback: Readback) -> String? {
        guard isDefaultWrapper(uid: readback.uid, isAggregate: readback.isAggregate) else {
            return readback.uid
        }
        var seen = Set<String>()
        let members = readback.inputMemberUIDs.filter { seen.insert($0).inserted }
        return members.count == 1 ? members[0] : nil
    }
}

/// What the HAL says about the machine's inputs.
///
/// An aggregate that CoreAudio built to route audio between devices is an input
/// too. The HAL tells it from a microphone: it is an `AudioAggregateDevice`
/// (`kAudioAggregateDeviceClassID`) rather than an `AudioDevice`, and it carries
/// the aggregate transport.
enum CoreAudioInput {
    /// Every device that has input streams and is not hidden by its driver.
    ///
    /// The aggregate `AVAudioEngine` creates is named
    /// `CADefaultDeviceAggregate-<pid>-0`. It is a routing graph, not an input a
    /// person speaks into, so an aggregate is marked and the picker leaves it out.
    /// This hides a user-made aggregate from Audio MIDI Setup as well; one that
    /// was chosen in the picker is still offered as
    /// ``MicrophoneDirectory/unavailableName``, so the trade-off is visible.
    ///
    /// A device whose streams cannot be read is kept. One whose UID cannot be read
    /// has no identity to list, so the answer is marked incomplete.
    ///
    /// - Returns: the devices, or `nil` when the HAL did not give the list.
    static func inputDevices() -> (devices: [MicrophoneDevice], isComplete: Bool)? {
        guard let ids = deviceIDs() else { return nil }
        var devices: [MicrophoneDevice] = []
        var isComplete = true
        for device in ids {
            guard inputStreamsPresent(device) ?? true,
                  value(device, kAudioDevicePropertyIsHidden) != 1
            else { continue }
            guard let uid = string(device, kAudioDevicePropertyDeviceUID) else {
                isComplete = false
                continue
            }
            devices.append(MicrophoneDevice(
                uid: uid,
                name: string(device, kAudioObjectPropertyName) ?? "",
                isAggregate: isAggregate(device)
            ))
        }
        return (devices, isComplete)
    }

    /// The UID of the input the system would record from, or `nil`.
    static func defaultInputUID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &device
        ) == noErr, device != 0 else { return nil }
        return string(device, kAudioDevicePropertyDeviceUID)
    }

    /// What the HAL says about the device an input audio unit is running on.
    ///
    /// The members are read only for the system's own default-route aggregate,
    /// the one wrapper ``RecordingInputIdentity`` looks through.
    ///
    /// - Parameter unit: the audio unit of the engine's input node.
    /// - Returns: the readback, or `nil` when the unit names no readable device.
    static func readback(of unit: AudioUnit) -> RecordingInputIdentity.Readback? {
        guard let device = currentDeviceID(of: unit),
              let uid = string(device, kAudioDevicePropertyDeviceUID)
        else { return nil }
        let aggregate = isAggregate(device)
        guard RecordingInputIdentity.isDefaultWrapper(uid: uid, isAggregate: aggregate) else {
            return RecordingInputIdentity.Readback(uid: uid, isAggregate: aggregate)
        }
        let members = RecordingInputIdentity.inputMemberUIDs(
            from: activeSubDevices(of: device).map { member in
                RecordingInputIdentity.MemberRead(
                    hasInputStreams: inputStreamsPresent(member),
                    uid: string(member, kAudioDevicePropertyDeviceUID)
                )
            }
        )
        return RecordingInputIdentity.Readback(
            uid: uid,
            isAggregate: true,
            inputMemberUIDs: members
        )
    }

    /// The active members of an aggregate device, or none when the HAL cannot say.
    private static func activeSubDevices(of device: AudioDeviceID) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyActiveSubDeviceList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size > 0
        else { return [] }
        var members = [AudioObjectID](
            repeating: 0,
            count: Int(size) / MemoryLayout<AudioObjectID>.size
        )
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &members) == noErr else {
            return []
        }
        return members
    }

    /// The UID of the device an input audio unit is running on, or `nil`.
    ///
    /// The engine is the only witness of what it opened: this reads
    /// `kAudioOutputUnitProperty_CurrentDevice` from the unit, then the HAL's own
    /// UID for that device. Nothing here guesses from the configuration, the
    /// cache or the system default, which can all have moved while the engine was
    /// opening.
    ///
    /// - Parameter unit: the audio unit of the engine's input node.
    /// - Returns: the device the input is running on, or `nil` when it cannot be
    ///   read.
    static func deviceUID(of unit: AudioUnit) -> String? {
        guard let device = currentDeviceID(of: unit) else { return nil }
        return string(device, kAudioDevicePropertyDeviceUID)
    }

    /// The device an input audio unit is currently pointed at, or `nil`.
    ///
    /// This is the readback a selection needs: a write is only justified when
    /// the unit does not already name the device the take asked for.
    static func currentDeviceID(of unit: AudioUnit) -> AudioDeviceID? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &device,
            &size
        ) == noErr, device != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return device
    }

    /// The rate of the device with this UID, or of the default input for `nil`.
    static func nominalSampleRate(forUID uid: String?) -> Double? {
        (uid ?? defaultInputUID()).flatMap(deviceID(forUID:)).flatMap(nominalSampleRate(of:))
    }

    /// The rate a device says it runs at now, or `nil` when the HAL cannot say.
    static func nominalSampleRate(of device: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate = 0.0
        var size = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr,
              rate > 0
        else { return nil }
        return rate
    }

    /// The HAL device whose UID is `uid`, when it can record.
    ///
    /// The translation is a HAL question, not a name match: a picker offers a
    /// device UID, and CoreAudio answers with the device an
    /// audio unit has to be pointed at. A device with no input streams cannot be
    /// used as a microphone even when the HAL knows its UID.
    ///
    /// - Parameter uid: the device UID written by the microphone picker.
    /// - Returns: the device ID, or `nil` when the UID is unknown, has no input
    ///   streams, or the HAL cannot answer.
    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let cfUID = uid as CFString
        let status = withUnsafePointer(to: cfUID) { pointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                UnsafeRawPointer(pointer),
                &size,
                &device
            )
        }
        guard status == noErr, device != AudioDeviceID(kAudioObjectUnknown),
              hasInputStreams(device) else { return nil }
        return device
    }

    /// Whether a device has input streams, or `nil` when the HAL cannot say.
    private static func inputStreamsPresent(_ device: AudioDeviceID) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else {
            return nil
        }
        return size > 0
    }

    /// Whether a HAL device exposes input streams. A failed read counts as none.
    private static func hasInputStreams(_ device: AudioDeviceID) -> Bool {
        inputStreamsPresent(device) ?? false
    }

    /// The devices the HAL lists right now, or `nil` when it cannot say.
    private static func deviceIDs() -> [AudioDeviceID]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr else { return nil }
        var devices = [AudioDeviceID](
            repeating: 0,
            count: Int(size) / MemoryLayout<AudioDeviceID>.size
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &devices
        ) == noErr else { return nil }
        return devices
    }

    /// Whether one HAL device is an aggregate.
    ///
    /// The class is the fact: an aggregate carries
    /// `kAudioAggregateDeviceClassID`. The transport is checked as well, for a
    /// device that reports the aggregate transport without the aggregate class.
    /// Both are read from the HAL; no name, UID prefix or UID shape is guessed
    /// at. Nothing else is dropped here — a device that the HAL does not list
    /// is left to the name rule, so a real input is never hidden because the
    /// HAL could not answer.
    private static func isAggregate(_ device: AudioDeviceID) -> Bool {
        if let objectClass = value(device, kAudioObjectPropertyClass),
           objectClass == kAudioAggregateDeviceClassID {
            return true
        }
        guard let transport = value(device, kAudioDevicePropertyTransportType) else {
            return false
        }
        return transport == kAudioDeviceTransportTypeAggregate
            || transport == kAudioDeviceTransportTypeAutoAggregate
    }

    /// Reads a `UInt32` property.
    private static func value(
        _ device: AudioDeviceID,
        _ selector: AudioObjectPropertySelector
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(
            device,
            &address,
            0,
            nil,
            &size,
            &value
        ) == noErr else { return nil }
        return value
    }

    /// Reads a `CFString` property.
    private static func string(
        _ device: AudioDeviceID,
        _ selector: AudioObjectPropertySelector
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(
            device,
            &address,
            0,
            nil,
            &size,
            &value
        ) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    // MARK: - Direct capture reads

    private static func halScalar<T>(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        initial: T
    ) throws(AudioHALError) -> T {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutableBytes(of: &value) { bytes in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!)
        }
        guard status == noErr else {
            throw AudioHALError(operation: "AudioObjectGetPropertyData", status: status)
        }
        return value
    }

    static func halDefaultInputDevice() throws(AudioHALError) -> AudioDeviceID? {
        let unknown = AudioDeviceID(kAudioObjectUnknown)
        let device = try halScalar(
            AudioObjectID(kAudioObjectSystemObject),
            kAudioHardwarePropertyDefaultInputDevice,
            initial: unknown
        )
        return device == unknown ? nil : device
    }

    static func halDeviceList() throws(AudioHALError) -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        )
        guard sizeStatus == noErr else {
            throw AudioHALError(operation: "deviceListSize", status: sizeStatus)
        }
        guard size > 0 else { return [] }
        var devices = [AudioDeviceID](
            repeating: 0,
            count: Int(size) / MemoryLayout<AudioDeviceID>.size
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &devices
        )
        guard status == noErr else {
            throw AudioHALError(operation: "deviceList", status: status)
        }
        return devices
    }

    static func halDeviceID(forUID uid: String) throws(AudioHALError) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let cfUID = uid as CFString
        let status = withUnsafePointer(to: cfUID) { pointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), UnsafeRawPointer(pointer), &size, &device
            )
        }
        guard status == noErr else { throw AudioHALError(operation: "translateUIDToDevice", status: status) }
        return device == AudioDeviceID(kAudioObjectUnknown) ? nil : device
    }

    static func halUID(of device: AudioDeviceID) throws(AudioHALError) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
        guard status == noErr else { throw AudioHALError(operation: "deviceUID", status: status) }
        guard let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func halIsAlive(_ device: AudioDeviceID) throws(AudioHALError) -> Bool {
        try halScalar(device, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0)) != 0
    }

    static func halTransportType(_ device: AudioDeviceID) throws(AudioHALError) -> UInt32 {
        try halScalar(device, kAudioDevicePropertyTransportType, initial: UInt32(0))
    }

    static func halInputStreams(_ device: AudioDeviceID) throws(AudioHALError) -> [AudioStreamID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size)
        guard sizeStatus == noErr else { throw AudioHALError(operation: "inputStreamsSize", status: sizeStatus) }
        guard size > 0 else { return [] }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &streams)
        guard status == noErr else { throw AudioHALError(operation: "inputStreams", status: status) }
        return streams
    }

    static func halStreamVirtualFormat(
        _ stream: AudioStreamID
    ) throws(AudioHALError) -> AudioStreamBasicDescription {
        try halScalar(
            stream,
            kAudioStreamPropertyVirtualFormat,
            initial: AudioStreamBasicDescription()
        )
    }

    /// The device's own input stream format, on stream element 1 with the main
    /// element as a fallback.
    static func halDeviceStreamFormat(
        _ device: AudioDeviceID
    ) throws(AudioHALError) -> AudioStreamBasicDescription {
        let elements: [AudioObjectPropertyElement] = [1, kAudioObjectPropertyElementMain]
        var lastStatus: OSStatus = noErr
        for element in elements {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamFormat,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: element
            )
            var description = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let status = AudioObjectGetPropertyData(
                AudioObjectID(device), &address, 0, nil, &size, &description
            )
            if status == noErr, description.mSampleRate > 0, description.mChannelsPerFrame > 0 {
                return description
            }
            lastStatus = status
        }
        throw AudioHALError(
            operation: "AudioObjectGetPropertyData:kAudioDevicePropertyStreamFormat",
            status: lastStatus
        )
    }

    static func halBufferFrameSizeRange(
        _ device: AudioDeviceID
    ) throws(AudioHALError) -> AudioValueRange {
        try halScalar(
            device,
            kAudioDevicePropertyBufferFrameSizeRange,
            initial: AudioValueRange()
        )
    }
}

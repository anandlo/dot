import AppKit
import AVFoundation
import CoreAudio
import Foundation
import DotCore

/// The process-wide owner of the one IOProc kept ready on the built-in microphone.
///
/// Creating an IOProc costs a permission round trip from coreaudiod to tccd, so
/// one is kept while permission is granted; it is never started before a press.
/// `@unchecked Sendable` because the recorder's audio control queue borrows the
/// IOProc while this object's serial queue creates and destroys it.
final class StandbyMicrophone: @unchecked Sendable {
    private struct Entry {
        let target: DirectDeviceTarget
        let handle: AudioIOProcHandle
        let ring: DirectSampleRing
        let epoch: Int
    }

    private let hardware: AudioHardware
    private let isAuthorized: @Sendable () -> Bool
    private let wakeCenter: NotificationCenter
    private let queue: DispatchQueue
    private let lock = NSLock()
    private static let systemProperties: [AudioHardwareProperty] = [
        .deviceList,
        .defaultInputDevice,
        .serviceRestarted,
    ]

    private var ready: Entry?
    private var borrowed: Entry?
    private var epoch = 0
    private var warmToken = 0
    private var closed = false
    private var wakeObserver: NSObjectProtocol?
    /// Once per object ID and never removed.
    private var registeredProperties: Set<AudioHardwareProperty> = []
    private var routeHandler: (@Sendable () -> Void)?
    private var systemEventHandler: (@Sendable (TakeInputs.SystemEvent) -> Void)?
    private var borrowIsDefaultRoute = false

    init(
        hardware: AudioHardware,
        isAuthorized: @escaping @Sendable () -> Bool,
        observesWake: Bool = true,
        wakeCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.hardware = hardware
        self.isAuthorized = isAuthorized
        self.wakeCenter = wakeCenter
        self.queue = DispatchQueue(
            label: "com.anandlo.dot.standby-microphone",
            qos: .userInitiated
        )
        // The caller may be the main thread at launch; the queue installs the
        // listeners before any warm block runs, so no change between them is missed.
        queue.async { [weak self] in
            self?.installOnQueue(observesWake: observesWake)
        }
    }

    private func installOnQueue(observesWake: Bool) {
        guard !lock.withLock({ closed }) else { return }
        for property in Self.systemProperties {
            ensureListener(property)
        }
        guard observesWake else { return }
        let observer = wakeCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.discardAndRewarm() }
        }
        let shutNow = lock.withLock { () -> Bool in
            let shut = closed
            if !shut { wakeObserver = observer }
            return shut
        }
        if shutNow { wakeCenter.removeObserver(observer) }
    }

    // MARK: - Route listeners

    @discardableResult
    private func ensureListener(_ property: AudioHardwareProperty) -> Bool {
        let inserted = lock.withLock { () -> Bool in
            guard !closed else { return false }
            return registeredProperties.insert(property).inserted
        }
        guard inserted else {
            return lock.withLock { !closed && registeredProperties.contains(property) }
        }
        do {
            try hardware.addListener(property: property, queue: queue) { [weak self] in
                self?.routeEvent(property)
            }
            return true
        } catch let error {
            Log.shared.error("capture.listener.add_failed", ["status": .int(Int(error.status))])
            lock.withLock { _ = registeredProperties.remove(property) }
            return false
        }
    }

    /// Makes sure every listener the target's route needs is registered.
    ///
    /// - Returns: whether all of them are there.
    @discardableResult
    private func listen(for target: DirectDeviceTarget) -> Bool {
        var properties = Self.systemProperties
        properties.append(contentsOf: [
            .deviceAlive(target.deviceID),
            .deviceStreams(target.deviceID),
            .streamVirtualFormat(target.stream),
            .ioStoppedAbnormally(target.deviceID),
        ])
        var all = true
        for property in properties {
            if !ensureListener(property) { all = false }
        }
        return all
    }

    /// Forgets the listeners of a device and its stream after the device died,
    /// so an ID that comes back is registered again.
    private func forgetListeners(forDevice id: AudioDeviceID) {
        lock.withLock {
            let streams = [ready?.target, borrowed?.target].compactMap { target -> AudioStreamID? in
                guard let target, target.deviceID == id else { return nil }
                return target.stream
            }
            registeredProperties.remove(.deviceAlive(id))
            registeredProperties.remove(.deviceStreams(id))
            registeredProperties.remove(.ioStoppedAbnormally(id))
            for stream in streams {
                registeredProperties.remove(.streamVirtualFormat(stream))
            }
        }
    }

    /// The borrowed engine hears only events its route depends on; other events
    /// discard and warm again. The recorder hears every default or device list
    /// change, whatever the borrow's route is.
    private func routeEvent(_ property: AudioHardwareProperty) {
        let (shut, handler, borrowedTarget, onDefaultRoute, systemHandler) = lock.withLock {
            (closed, routeHandler, borrowed?.target, borrowIsDefaultRoute, systemEventHandler)
        }
        guard !shut else { return }
        if let systemHandler {
            switch property {
            case .defaultInputDevice:
                systemHandler(.defaultInputChanged)
            case .deviceList:
                systemHandler(.deviceListChanged)
            default:
                break
            }
        }
        if let handler {
            let concernsEngine: Bool
            switch property {
            case .defaultInputDevice:
                concernsEngine = onDefaultRoute
            case .deviceAlive(let id), .deviceStreams(let id), .ioStoppedAbnormally(let id):
                concernsEngine = borrowedTarget?.deviceID == id
            case .streamVirtualFormat(let stream):
                concernsEngine = borrowedTarget?.stream == stream
            case .serviceRestarted:
                concernsEngine = true
            case .deviceList:
                concernsEngine = false
            }
            if concernsEngine { handler() }
        }
        switch property {
        case .ioStoppedAbnormally:
            break
        case .serviceRestarted:
            // A service restart drops every listener the process had.
            lock.withLock { registeredProperties.removeAll() }
            if let borrowedTarget {
                listen(for: borrowedTarget)
            } else {
                for property in Self.systemProperties {
                    ensureListener(property)
                }
            }
            discardAndRewarm()
        case .deviceAlive(let id):
            forgetListeners(forDevice: id)
            discardAndRewarm()
        default:
            discardAndRewarm()
        }
    }

    // MARK: - Warm-up

    /// Keeps the built-in microphone's IOProc ready whatever input is chosen.
    func warm() {
        let (token, shut) = lock.withLock { () -> (Int, Bool) in
            warmToken += 1
            return (warmToken, closed)
        }
        guard !shut else { return }
        queue.async { [weak self] in
            self?.performWarm(token: token)
        }
    }

    func flush() {
        queue.sync {}
    }

    var debugIsReady: Bool {
        lock.withLock { ready != nil && borrowed == nil }
    }

    /// Tests call it to prove every created IOProc was destroyed; the process
    /// exit releases them in the app.
    func shutdown() {
        let (entries, wake) = lock.withLock { () -> ([Entry], NSObjectProtocol?) in
            closed = true
            epoch += 1
            warmToken += 1
            let entries = [ready, clearBorrow()].compactMap { $0 }
            ready = nil
            let wake = wakeObserver
            wakeObserver = nil
            return (entries, wake)
        }
        if let wake {
            wakeCenter.removeObserver(wake)
        }
        queue.async { [weak self] in
            guard let self else { return }
            for entry in entries {
                self.destroy(entry)
            }
        }
        queue.sync {}
    }

    private func performWarm(token: Int) {
        let (stale, shut, busy) = lock.withLock {
            (token != warmToken, closed, borrowed != nil)
        }
        guard !stale, !shut, !busy else { return }
        guard isAuthorized() else {
            dropReady()
            return
        }

        let resolution = DirectDeviceEligibility.resolveBuiltIn(
            hardware: hardware,
            preferring: try? hardware.defaultInputDevice()
        )
        guard case .eligible(let target) = resolution else {
            if case .hardwareError(let error) = resolution {
                Log.shared.error("capture.standby.resolve_failed", ["status": .int(Int(error.status))])
            }
            dropReady()
            return
        }
        listen(for: target)
        // A take may borrow the entry while the device is resolved.
        let (existing, currentEpoch) = lock.withLock { (ready, epoch) }
        if let existing, existing.epoch == currentEpoch, existing.target.matches(target) {
            return
        }
        dropReady()

        let ring = DirectSampleRing(format: target.format, slotFrames: target.bufferFrames)
        let handle: AudioIOProcHandle
        do {
            handle = try hardware.createIOProc(device: target.deviceID, sink: ring)
        } catch let error {
            Log.shared.error("capture.standby.create_failed", ["status": .int(Int(error.status))])
            return
        }

        let (stillValid, entryEpoch) = lock.withLock { () -> (Bool, Int) in
            let valid = token == warmToken && !closed && borrowed == nil && ready == nil
            let epoch = self.epoch
            if valid {
                ready = Entry(target: target, handle: handle, ring: ring, epoch: epoch)
            }
            return (valid, epoch)
        }
        if !stillValid {
            destroy(Entry(target: target, handle: handle, ring: ring, epoch: entryEpoch))
        }
    }

    /// Returns the ready entry for the caller to destroy.
    private func clearReady() -> Entry? {
        lock.withLock {
            let entry = ready
            ready = nil
            return entry
        }
    }

    private func dropReady() {
        if let dropped = clearReady() { destroy(dropped) }
    }

    private func dropReadyOnQueue() {
        guard let dropped = clearReady() else { return }
        queue.async { [weak self] in self?.destroy(dropped) }
    }

    private func clearBorrow() -> Entry? {
        let entry = borrowed
        borrowed = nil
        routeHandler = nil
        borrowIsDefaultRoute = false
        return entry
    }

    private func borrow(_ entry: Entry, isDefaultRoute: Bool) -> DirectCaptureEngine {
        borrowed = entry
        let engine = makeEngine(entry: entry, isDefaultRoute: isDefaultRoute)
        routeHandler = { [weak engine] in engine?.routeDidChange() }
        borrowIsDefaultRoute = isDefaultRoute
        return engine
    }

    private func discardAndRewarm() {
        let (token, dropped, borrowedRunning, shut) = lock.withLock {
            () -> (Int, Entry?, Bool, Bool) in
            epoch += 1
            warmToken += 1
            let dropped = ready
            ready = nil
            return (warmToken, dropped, borrowed != nil, closed)
        }
        if let dropped { destroy(dropped) }
        guard !borrowedRunning, !shut else { return }
        performWarm(token: token)
    }

    // MARK: - A press

    func beginTake(requestedDeviceUID: String?) -> DirectCaptureAttempt {
        let chosenDeviceID: AudioDeviceID?
        do {
            if let requestedDeviceUID {
                chosenDeviceID = try hardware.deviceID(forUID: requestedDeviceUID)
            } else {
                chosenDeviceID = try hardware.defaultInputDevice()
            }
        } catch let error {
            Log.shared.error("capture.standby.resolve_failed", ["status": .int(Int(error.status))])
            return .fallback(reason: "hal_error", status: error.status, standby: currentOutcome())
        }
        let resolution = DirectDeviceEligibility.resolveBuiltIn(
            hardware: hardware,
            preferring: chosenDeviceID
        )
        switch resolution {
        case .hardwareError(let error):
            Log.shared.error("capture.standby.resolve_failed", ["status": .int(Int(error.status))])
            return .fallback(reason: "hal_error", status: error.status, standby: currentOutcome())
        case .unsupportedFormat:
            let chosenIsBuiltIn = chosenDeviceID.map { id in
                (try? hardware.transportType(id)) == kAudioDeviceTransportTypeBuiltIn
            } ?? false
            guard chosenIsBuiltIn else { return .notApplicable }
            let outcome = currentOutcome()
            dropReadyOnQueue()
            return .fallback(reason: "unsupported_format", status: 0, standby: outcome)
        case .noInput, .ineligible:
            return .notApplicable
        case .eligible(let target):
            let isChosenInput = chosenDeviceID == target.deviceID
            let chosenTransport: String
            if isChosenInput {
                chosenTransport = MicrophoneCatalog.transportName(kAudioDeviceTransportTypeBuiltIn)
            } else if let chosenDeviceID, let transport = try? hardware.transportType(chosenDeviceID) {
                chosenTransport = MicrophoneCatalog.transportName(transport)
            } else {
                chosenTransport = MicrophoneCatalog.transportName(kAudioDeviceTransportTypeUnknown)
            }
            let chosenUID = chosenDeviceID.flatMap { try? hardware.deviceUID($0) } ?? requestedDeviceUID
            return take(
                target: target,
                isDefaultRoute: isChosenInput && requestedDeviceUID == nil,
                isChosenInput: isChosenInput,
                chosenTransport: chosenTransport,
                chosenUID: chosenUID
            )
        }
    }

    private func take(
        target: DirectDeviceTarget,
        isDefaultRoute: Bool,
        isChosenInput: Bool,
        chosenTransport: String,
        chosenUID: String?
    ) -> DirectCaptureAttempt {
        guard listen(for: target) else {
            let outcome = currentOutcome()
            dropReadyOnQueue()
            return .fallback(reason: "listener_failed", status: 0, standby: outcome)
        }
        if let engine = lock.withLock({ () -> DirectCaptureEngine? in
            guard let current = ready, current.epoch == epoch, !closed,
                  current.target.matches(target)
            else { return nil }
            ready = nil
            return borrow(current, isDefaultRoute: isDefaultRoute)
        }) {
            return .direct(DirectCaptureTake(
                engine: engine,
                standby: .used,
                isChosenInput: isChosenInput,
                chosenTransport: chosenTransport,
                uid: target.uid,
                chosenUID: chosenUID
            ))
        }
        let (staleEntry, outcome, busy) = lock.withLock {
            () -> (Entry?, StandbyOutcome, Bool) in
            var stale: Entry?
            var outcome: StandbyOutcome = .missing
            if let current = ready {
                ready = nil
                stale = current
                outcome = .stale
            }
            return (stale, outcome, borrowed != nil)
        }
        if let staleEntry {
            queue.async { [weak self] in self?.destroy(staleEntry) }
        }
        if busy {
            return .fallback(reason: "standby_busy", status: 0, standby: outcome)
        }
        let ring = DirectSampleRing(format: target.format, slotFrames: target.bufferFrames)
        let handle: AudioIOProcHandle
        do {
            handle = try hardware.createIOProc(device: target.deviceID, sink: ring)
        } catch let error {
            Log.shared.error("capture.create.failed", ["status": .int(Int(error.status))])
            return .fallback(reason: "create_failed", status: error.status, standby: outcome)
        }
        let (engine, entryEpoch) = lock.withLock { () -> (DirectCaptureEngine?, Int) in
            let entryEpoch = epoch
            guard !closed, borrowed == nil else { return (nil, entryEpoch) }
            let entry = Entry(target: target, handle: handle, ring: ring, epoch: entryEpoch)
            return (borrow(entry, isDefaultRoute: isDefaultRoute), entryEpoch)
        }
        guard let engine else {
            let entry = Entry(target: target, handle: handle, ring: ring, epoch: entryEpoch)
            queue.async { [weak self] in self?.destroy(entry) }
            return .fallback(reason: "standby_unavailable", status: 0, standby: outcome)
        }
        return .direct(DirectCaptureTake(
            engine: engine,
            standby: outcome,
            isChosenInput: isChosenInput,
            chosenTransport: chosenTransport,
            uid: target.uid,
            chosenUID: chosenUID
        ))
    }

    /// Borrows the built-in microphone whatever input is chosen, for a take
    /// whose own input disappeared while the built-in microphone is alive.
    func borrowBuiltIn() -> DirectCaptureEngine? {
        guard case .eligible(let target) = DirectDeviceEligibility.resolveBuiltIn(hardware: hardware),
              case .direct(let take) = take(
                  target: target,
                  isDefaultRoute: false,
                  isChosenInput: false,
                  chosenTransport: MicrophoneCatalog.transportName(kAudioDeviceTransportTypeBuiltIn),
                  chosenUID: nil
              )
        else { return nil }
        return take.engine
    }

    /// Tells the recorder which system route events happen, regardless of the
    /// borrowed engine's route.
    func setSystemEventHandler(
        _ handler: (@Sendable (TakeInputs.SystemEvent) -> Void)?
    ) {
        lock.withLock { systemEventHandler = handler }
    }

    /// The device `uid` names, or the system default when nil.
    private func device(uid: String?) -> AudioDeviceID? {
        do {
            if let uid { return try hardware.deviceID(forUID: uid) }
            return try hardware.defaultInputDevice()
        } catch {
            return nil
        }
    }

    /// Whether the device `uid` names, or the system default when nil, is in
    /// the HAL device list and alive.
    func isListedAndAlive(uid: String?) -> Bool {
        guard let device = device(uid: uid) else { return false }
        do {
            guard try hardware.deviceList().contains(device) else { return false }
            return try hardware.isAlive(device)
        } catch {
            return false
        }
    }

    /// Whether a listed, alive built-in microphone other than `excludedUID`
    /// exists, read on the caller's queue and never the main actor.
    func hasBuiltInFallback(excludingUID excludedUID: String?) -> Bool {
        guard let devices = try? hardware.deviceList() else { return false }
        for id in devices {
            if let excludedUID, (try? hardware.deviceUID(id)) == excludedUID { continue }
            guard (try? hardware.isAlive(id)) == true,
                  (try? hardware.transportType(id)) == kAudioDeviceTransportTypeBuiltIn,
                  let streams = try? hardware.inputStreams(id), !streams.isEmpty
            else { continue }
            return true
        }
        return false
    }

    /// What a chosen attempt saw when it started, for the retry rule.
    func chosenEnvironment(uid: String?) -> ChosenEnvironment {
        ChosenEnvironment(
            defaultInputUID: defaultInputUID(),
            listedAndAlive: isListedAndAlive(uid: uid)
        )
    }

    /// The catalog's transport name of a device, read off the main thread.
    func transportName(uid: String?) -> String {
        guard let device = device(uid: uid),
              let transport = try? hardware.transportType(device)
        else {
            return MicrophoneCatalog.transportName(kAudioDeviceTransportTypeUnknown)
        }
        return MicrophoneCatalog.transportName(transport)
    }

    /// The UID of the device the HAL reports as the system default input.
    func defaultInputUID() -> String? {
        guard let id = try? hardware.defaultInputDevice() else { return nil }
        return try? hardware.deviceUID(id)
    }

    /// The catalog's transport name of the system's default input, read on the
    /// caller's queue for a handover that starts mid-take.
    func defaultInputTransportName() -> String {
        transportName(uid: nil)
    }

    private func makeEngine(entry: Entry, isDefaultRoute: Bool) -> DirectCaptureEngine {
        DirectCaptureEngine(
            hardware: hardware,
            handback: self,
            target: entry.target,
            isDefaultRoute: isDefaultRoute,
            proc: entry.handle,
            ring: entry.ring
        )
    }

    private func currentOutcome() -> StandbyOutcome {
        lock.withLock { ready != nil || borrowed != nil ? .stale : .missing }
    }

    // MARK: - Hand-back

    /// A reusable IOProc becomes the next standby when the cache was not
    /// invalidated since the borrow and permission is still granted. Permission
    /// is asked on the standby queue, not on the audio control queue that calls
    /// this: a stop must not wait on another process before samples return.
    func giveBack(
        handle: AudioIOProcHandle,
        ring: DirectSampleRing,
        target: DirectDeviceTarget,
        reusable: Bool
    ) {
        let borrowedEpoch = lock.withLock { clearBorrow()?.epoch }
        queue.async { [weak self] in
            guard let self else { return }
            let authorized = self.isAuthorized()
            let (oldReady, stored) = self.lock.withLock { () -> (Entry?, Bool) in
                let currentEpoch = self.epoch
                let canKeep = reusable
                    && !self.closed
                    && authorized
                    && borrowedEpoch != nil
                    && borrowedEpoch == currentEpoch
                guard canKeep else { return (nil, false) }
                let old = self.ready
                self.ready = Entry(target: target, handle: handle, ring: ring, epoch: currentEpoch)
                return (old, true)
            }
            if let oldReady {
                self.destroy(oldReady)
            }
            if stored {
                self.listen(for: target)
                return
            }
            self.destroyHandles(handle: handle, ring: ring)
            self.warmAfterReturn()
        }
    }

    /// A failed stop can leave no handle while the take still counts as
    /// borrowed; clearing it lets the next press create its own.
    func endBorrow() {
        let shut = lock.withLock { () -> Bool in
            _ = clearBorrow()
            return closed
        }
        guard !shut else { return }
        queue.async { [weak self] in self?.warmAfterReturn() }
    }

    private func warmAfterReturn() {
        let (shut, busy, alreadyReady, token) = lock.withLock {
            () -> (Bool, Bool, Bool, Int) in
            let shut = closed
            let busy = borrowed != nil
            let alreadyReady = ready != nil
            warmToken += 1
            return (shut, busy, alreadyReady, warmToken)
        }
        guard !shut, !busy, !alreadyReady else { return }
        performWarm(token: token)
    }

    // MARK: - Destruction

    private func destroy(_ entry: Entry) {
        destroyHandles(handle: entry.handle, ring: entry.ring)
    }

    private func destroyHandles(handle: AudioIOProcHandle, ring: DirectSampleRing) {
        do {
            try hardware.destroyIOProc(handle)
        } catch let error {
            Log.shared.error("capture.ioproc.destroy_failed", ["status": .int(Int(error.status))])
            // A late callback can still write into this ring after a destroy
            // that failed; keep it alive for the process and never hand it out.
            AbandonedAudioStorage.retain(ring)
        }
        // The ring stays alive until the destroy returned: a callback late
        // enough to outlive the stop must not see freed storage.
        withExtendedLifetime(ring) {}
    }
}

/// The app's one standby owner; not built under XCTest with the live HAL,
/// where launching the app would create an IOProc on the owner's microphone.
enum DirectCaptureRuntime {
    static let shared: StandbyMicrophone? = {
        guard !SingleInstance.runsUnderXCTest() else { return nil }
        return StandbyMicrophone(
            hardware: LiveAudioHardware(),
            isAuthorized: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
        )
    }()

    static func warm() {
        shared?.warm()
    }
}

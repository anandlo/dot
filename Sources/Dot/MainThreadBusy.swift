import Darwin
import DotCore
import Foundation

/// What a busy period of the main thread is worth logging, and how often its
/// stack may be taken.
struct MainThreadBusyConfiguration: Sendable {
    /// A busy period at least this long writes a `main.busy` line, and its
    /// stack is taken at this point.
    var thresholdNS: UInt64 = 100_000_000
    /// How long after one stack the next is due.
    var recaptureNS: UInt64 = 300_000_000
    /// Stacks one period may take, failed attempts included.
    var capturesPerPeriod = 2
    /// Stacks one hour may take.
    var capturesPerHour = 60
    /// `main.busy` lines one `lineWindowNS` may write.
    var linesPerWindow = 60
    var lineWindowNS: UInt64 = 60_000_000_000
    /// How often the lengths of all busy periods are summarised.
    var summaryNS: UInt64 = 60_000_000_000
}

/// Names what the main thread was doing when it kept Dot from answering.
///
/// A period runs from the moment the main run loop wakes to the moment it goes
/// back to sleep. The end of a run loop pass does not end it, because AppKit
/// handles an event after the pass that delivered it has returned. A menu or
/// an alert runs a loop of its own, which sleeps while it waits, so the time
/// it is open does not count as busy.
///
/// While a long period lasts, a thread of the tracker's own suspends the main
/// thread, copies the return addresses of its stack and resumes it. The
/// suspended main thread may hold any lock of the process, the allocator's
/// included, so nothing between the two calls may allocate, log or wait.
final class MainThreadBusyTracker: @unchecked Sendable {
    static let schemaVersion = 1
    static let maximumFrames = 256

    /// The period in progress. The main thread writes it and the poller reads
    /// it, both under `lock`.
    private struct Period {
        var id: UInt64 = 0
        var isOpen = false
        var startNS: UInt64 = 0
        var startCPUNS: UInt64 = 0
        /// Whether the poller waits for the next period to open.
        var pollerIsParked = false
        var isStopped = false
    }

    private struct Finished {
        let id: UInt64
        let durationNS: UInt64
        let cpuNS: UInt64
    }

    private struct Capture {
        let offsetNS: UInt64
        let suspendedNS: UInt64
        let addresses: [UInt]
    }

    /// What became of the stack of one period.
    private struct Attempts {
        var id: UInt64 = 0
        var count = 0
        var captures: [Capture] = []
        var failure: String?
        var isRateLimited = false
        var suspendedNS: UInt64 = 0
    }

    private enum CaptureResult {
        case taken(Capture)
        case failed(String, suspendedNS: UInt64)
        case periodEnded
    }

    private let configuration: MainThreadBusyConfiguration
    private let sink: @Sendable (String, [String: LogValue]) -> Void

    // Read while the main thread is suspended, so they are plain memory at a
    // fixed address.
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let period: UnsafeMutablePointer<Period>
    private let frames: UnsafeMutablePointer<UInt>
    private let state: UnsafeMutablePointer<ThreadRegisters.State>

    private let wake = DispatchSemaphore(value: 0)
    /// Finished periods the poller has not written yet; under `lock`.
    private var finished: [Finished] = []

    // The main thread's own.
    @MainActor private var observers: [CFRunLoopObserver] = []
    @MainActor private var buckets = [Int](repeating: 0, count: bucketNames.count)
    @MainActor private var summaryStartNS: UInt64 = 0

    // The poller's own.
    private var attempts = Attempts()
    private var captureTimes: [UInt64] = []
    private var lineTimes: [UInt64] = []
    private var linesDropped = 0

    init(
        configuration: MainThreadBusyConfiguration = MainThreadBusyConfiguration(),
        sink: @escaping @Sendable (String, [String: LogValue]) -> Void = { event, fields in
            event == "main.busy" ? Log.shared.warn(event, fields) : Log.shared.info(event, fields)
        }
    ) {
        self.configuration = configuration
        self.sink = sink
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        period = .allocate(capacity: 1)
        period.initialize(to: Period())
        frames = .allocate(capacity: Self.maximumFrames)
        frames.initialize(repeating: 0, count: Self.maximumFrames)
        state = .allocate(capacity: 1)
        state.initialize(to: ThreadRegisters.State())
    }

    deinit {
        lock.deallocate()
        period.deallocate()
        frames.deallocate()
        state.deallocate()
    }

    // MARK: - The main thread

    @MainActor
    func start() {
        guard observers.isEmpty else { return }
        summaryStartNS = Self.now()
        let main = MainStack(
            port: pthread_mach_thread_np(pthread_self()),
            top: UInt(bitPattern: pthread_get_stackaddr_np(pthread_self())),
            size: UInt(pthread_get_stacksize_np(pthread_self()))
        )
        let thread = Thread { [self] in poll(main) }
        thread.name = "com.anandlo.dot.main-thread-busy"
        thread.qualityOfService = .userInteractive
        thread.start()

        // First to run after a wake and last before a sleep, so that the work
        // of every other observer counts. Core Animation commits in one.
        let opening = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity([.entry, .afterWaiting]).rawValue, true, CFIndex.min
        ) { [unowned self] _, _ in
            MainActor.assumeIsolated { self.open() }
        }
        let closing = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max
        ) { [unowned self] _, _ in
            MainActor.assumeIsolated { self.close() }
        }
        observers = [opening, closing].compactMap { $0 }
        for observer in observers {
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
        open()
    }

    @MainActor
    func stop() {
        guard !observers.isEmpty else { return }
        for observer in observers { CFRunLoopObserverInvalidate(observer) }
        observers = []
        os_unfair_lock_lock(lock)
        period.pointee.isStopped = true
        os_unfair_lock_unlock(lock)
        wake.signal()
    }

    @MainActor
    private func open() {
        let now = Self.now()
        os_unfair_lock_lock(lock)
        guard !period.pointee.isOpen else {
            os_unfair_lock_unlock(lock)
            return
        }
        period.pointee.id += 1
        period.pointee.isOpen = true
        period.pointee.startNS = now
        period.pointee.startCPUNS = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let wakesPoller = period.pointee.pollerIsParked
        period.pointee.pollerIsParked = false
        os_unfair_lock_unlock(lock)
        if wakesPoller { wake.signal() }
    }

    @MainActor
    private func close() {
        let now = Self.now()
        os_unfair_lock_lock(lock)
        let ended = period.pointee
        period.pointee.isOpen = false
        let duration = now - ended.startNS
        let isLong = ended.isOpen && duration >= configuration.thresholdNS
        if isLong {
            let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - ended.startCPUNS
            finished.append(Finished(id: ended.id, durationNS: duration, cpuNS: cpu))
        }
        os_unfair_lock_unlock(lock)
        guard ended.isOpen else { return }
        if isLong { wake.signal() }
        buckets[Self.bucket(of: duration)] += 1
        if now - summaryStartNS >= configuration.summaryNS { writeSummary(at: now) }
    }

    private static let bucketNames = ["0-10", "10-25", "25-50", "50-100", "100-"]

    private static func bucket(of duration: UInt64) -> Int {
        switch duration {
        case ..<10_000_000: 0
        case ..<25_000_000: 1
        case ..<50_000_000: 2
        case ..<100_000_000: 3
        default: 4
        }
    }

    @MainActor
    private func writeSummary(at now: UInt64) {
        sink("main.busy.summary", [
            "schema": .int(Self.schemaVersion),
            "window_s": .double(Double((now - summaryStartNS) / 100_000_000) / 10),
            "periods_by_ms": .string(zip(Self.bucketNames, buckets).map { "\($0):\($1)" }.joined(separator: ",")),
        ])
        buckets = [Int](repeating: 0, count: Self.bucketNames.count)
        summaryStartNS = now
    }

    // MARK: - The poller

    private func poll(_ main: MainStack) {
        // The first use of a function can bind symbols or build metadata,
        // which takes locks, so the whole path runs once on this thread.
        ThreadRegisters.warmUp(state: state, into: frames)
        while true {
            #if DEBUG
            while debugHoldsPoller { usleep(1_000) }
            #endif
            os_unfair_lock_lock(lock)
            let current = period.pointee
            let done = finished
            finished.removeAll()
            let isExhausted = attempts.id == current.id && attempts.count >= configuration.capturesPerPeriod
            let waitsForNext = !current.isOpen || isExhausted
            period.pointee.pollerIsParked = waitsForNext && done.isEmpty
            os_unfair_lock_unlock(lock)

            if !done.isEmpty {
                for period in done { write(period) }
                continue
            }
            if current.isStopped { return }
            if waitsForNext {
                wake.wait()
                continue
            }
            if attempts.id != current.id { attempts = Attempts(id: current.id) }
            let due = current.startNS + configuration.thresholdNS
                + UInt64(attempts.count) * configuration.recaptureNS
            let now = Self.now()
            if now < due {
                _ = wake.wait(timeout: .now() + .nanoseconds(Int(due - now)))
                continue
            }
            attempt(current, main)
        }
    }

    private func attempt(_ current: Period, _ main: MainStack) {
        let now = Self.now()
        attempts.count += 1
        captureTimes.removeAll { now - $0 > 3_600_000_000_000 }
        guard captureTimes.count < configuration.capturesPerHour else {
            attempts.isRateLimited = true
            attempts.count = configuration.capturesPerPeriod
            #if DEBUG
            debugRecord { $0.rateLimited += 1 }
            #endif
            return
        }
        #if DEBUG
        debugLock.withLock { debugBeforeSuspendStorage }?()
        #endif
        switch capture(current, main) {
        case .taken(let capture):
            captureTimes.append(now)
            attempts.captures.append(capture)
            attempts.suspendedNS += capture.suspendedNS
            #if DEBUG
            debugRecord { $0.suspensionsNS.append(capture.suspendedNS) }
            #endif
        case .failed(let reason, let suspendedNS):
            attempts.failure = reason
            attempts.suspendedNS += suspendedNS
            #if DEBUG
            debugRecord { $0.failed += 1 }
            #endif
        case .periodEnded:
            #if DEBUG
            debugRecord { $0.discarded += 1 }
            #endif
        }
    }

    private func capture(_ current: Period, _ main: MainStack) -> CaptureResult {
        let lock = lock, period = period, frames = frames, state = state
        let id = current.id
        var count = 0
        var isLocked = false
        var isCurrent = false

        let start = Self.now()
        guard thread_suspend(main.port) == KERN_SUCCESS else { return .failed("suspend", suspendedNS: 0) }
        // From here to the resume: no allocation, no locks to wait for, no
        // logging. The main thread may own what they need.
        if os_unfair_lock_trylock(lock) {
            isLocked = true
            isCurrent = period.pointee.isOpen && period.pointee.id == id
            os_unfair_lock_unlock(lock)
        }
        if isCurrent, ThreadRegisters.read(main.port, into: state) {
            count = ThreadRegisters.walk(state, main, into: frames)
        }
        thread_resume(main.port)
        let suspended = Self.now() - start

        guard isLocked else { return .failed("lock_held", suspendedNS: suspended) }
        guard isCurrent else { return .periodEnded }
        guard count > 0 else { return .failed("registers", suspendedNS: suspended) }
        var addresses = Array(UnsafeBufferPointer(start: frames, count: count))
        if let caller = ThreadRegisters.callerWithoutARecord(state, above: addresses) {
            addresses.insert(caller, at: 1)
        }
        return .taken(Capture(offsetNS: start - current.startNS, suspendedNS: suspended, addresses: addresses))
    }

    private func write(_ period: Finished) {
        let found = attempts.id == period.id ? attempts : Attempts()
        let now = Self.now()
        lineTimes.removeAll { now - $0 > configuration.lineWindowNS }
        guard lineTimes.count < configuration.linesPerWindow else {
            linesDropped += 1
            return
        }
        lineTimes.append(now)

        func milliseconds(_ nanoseconds: UInt64) -> LogValue {
            .double((Double(nanoseconds) / 100_000).rounded() / 10)
        }
        let busy = period.durationNS > found.suspendedNS ? period.durationNS - found.suspendedNS : 0
        var fields: [String: LogValue] = [
            "schema": .int(Self.schemaVersion),
            "busy_ms": milliseconds(busy),
            "main_cpu_ms": milliseconds(period.cpuNS),
            "suspended_ms": .double((Double(found.suspendedNS) / 1_000).rounded() / 1_000),
            "stacks": .int(found.captures.count),
        ]
        if linesDropped > 0 {
            fields["lines_dropped"] = .int(linesDropped)
            linesDropped = 0
        }
        if found.captures.isEmpty {
            // "missed": the period ended before a stack was taken.
            fields["no_stack"] = .string(found.isRateLimited ? "rate_limited" : found.failure ?? "missed")
        } else {
            var images = StackImages()
            for (index, capture) in found.captures.enumerated() {
                let number = index + 1
                let described = images.describe(capture.addresses)
                fields["at_ms_\(number)"] = milliseconds(capture.offsetNS)
                fields["frames_\(number)"] = .string(described.frames)
                fields["names_\(number)"] = .string(described.names)
            }
            fields["images"] = .string(images.table)
        }
        sink("main.busy", fields)
    }

    private static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    #if DEBUG
    struct DebugCounts {
        var suspensionsNS: [UInt64] = []
        var discarded = 0
        var failed = 0
        var rateLimited = 0
    }

    /// Runs on the poller before it suspends the main thread.
    var debugBeforeSuspend: (@Sendable () -> Void)? {
        get { debugLock.withLock { debugBeforeSuspendStorage } }
        set { debugLock.withLock { debugBeforeSuspendStorage = newValue } }
    }
    private var debugBeforeSuspendStorage: (@Sendable () -> Void)?
    private let debugLock = NSLock()
    private var debugStorage = DebugCounts()

    var debugCounts: DebugCounts { debugLock.withLock { debugStorage } }

    private func debugRecord(_ change: (inout DebugCounts) -> Void) {
        debugLock.withLock { change(&debugStorage) }
    }

    /// Keeps the poller from its next look at the period.
    var debugHoldsPoller: Bool {
        get { debugLock.withLock { debugHoldsPollerStorage } }
        set { debugLock.withLock { debugHoldsPollerStorage = newValue } }
    }
    private var debugHoldsPollerStorage = false

    /// Ends the period in progress, the way a sleeping run loop does, from
    /// any thread and without a line.
    func debugEndPeriod() {
        os_unfair_lock_lock(lock)
        period.pointee.isOpen = false
        os_unfair_lock_unlock(lock)
    }

    /// Holds the lock the poller tries while the main thread is suspended.
    func debugHoldLock() { os_unfair_lock_lock(lock) }
    func debugReleaseLock() { os_unfair_lock_unlock(lock) }
    #endif
}

/// The main thread and the memory its stack lies in.
private struct MainStack {
    let port: thread_act_t
    /// One past the highest address.
    let top: UInt
    let size: UInt
}

/// The registers of a suspended thread, and the return addresses they lead to.
private enum ThreadRegisters {
    #if arch(arm64)
    typealias State = arm_thread_state64_t
    private static let flavor = thread_state_flavor_t(ARM_THREAD_STATE64)
    #else
    typealias State = x86_thread_state64_t
    private static let flavor = thread_state_flavor_t(x86_THREAD_STATE64)
    #endif

    private static func registers(_ state: UnsafeMutablePointer<State>) -> (pc: UInt, sp: UInt, fp: UInt) {
        #if arch(arm64)
        (UInt(state.pointee.__pc), UInt(state.pointee.__sp), UInt(state.pointee.__fp))
        #else
        (UInt(state.pointee.__rip), UInt(state.pointee.__rsp), UInt(state.pointee.__rbp))
        #endif
    }

    static func read(_ thread: thread_act_t, into state: UnsafeMutablePointer<State>) -> Bool {
        let words = MemoryLayout<State>.size / MemoryLayout<natural_t>.size
        var count = mach_msg_type_number_t(words)
        return state.withMemoryRebound(to: natural_t.self, capacity: words) {
            thread_get_state(thread, flavor, $0, &count)
        } == KERN_SUCCESS
    }

    /// Follows the frame records up the stack.
    ///
    /// Every record has to lie above the one before it and inside the live
    /// part of the thread's own stack, which is mapped, so a wrong frame
    /// pointer ends the walk instead of faulting. A return address is moved
    /// back into the call it returns to, so it names the calling line.
    static func walk(
        _ state: UnsafeMutablePointer<State>,
        _ stack: MainStack,
        into frames: UnsafeMutablePointer<UInt>
    ) -> Int {
        let (pc, sp, fp) = registers(state)
        guard pc != 0, sp < stack.top, stack.top &- sp <= stack.size else { return 0 }
        frames[0] = pc & addressMask
        var count = 1
        var record = fp
        var floor = sp
        while count < MainThreadBusyTracker.maximumFrames {
            guard record >= floor, record < stack.top, stack.top &- record >= 16, record & 7 == 0,
                  let pointer = UnsafePointer<UInt>(bitPattern: record)
            else { break }
            let returnAddress = pointer[1] & addressMask
            guard returnAddress > 1 else { break }
            frames[count] = returnAddress &- 1
            count &+= 1
            floor = record &+ 16
            // An async function marks the pointer it saves in the high bits.
            record = pointer[0] & addressMask
        }
        return count
    }

    /// The caller of the innermost function, when that function has not
    /// written a frame record and the walk therefore missed it.
    ///
    /// The link register then holds the way back to the caller. In a function
    /// that has a record it holds what its own last call left there, which
    /// lies in the function itself.
    static func callerWithoutARecord(_ state: UnsafeMutablePointer<State>, above frames: [UInt]) -> UInt? {
        #if arch(arm64)
        let link = UInt(state.pointee.__lr) & addressMask
        guard link > 1, frames.dropFirst().first != link - 1,
              let own = symbol(at: frames[0]), let caller = symbol(at: link - 1), own != caller
        else { return nil }
        return link - 1
        #else
        return nil
        #endif
    }

    private static func symbol(at address: UInt) -> UnsafeMutableRawPointer? {
        var info = Dl_info()
        guard let pointer = UnsafeRawPointer(bitPattern: address), dladdr(pointer, &info) != 0 else { return nil }
        return info.dli_saddr
    }

    /// The bits of a user address, without a pointer signature.
    private static let addressMask: UInt = 0x0000_7FFF_FFFF_FFFF

    /// Walks a stack of the calling thread's own.
    static func warmUp(state: UnsafeMutablePointer<State>, into frames: UnsafeMutablePointer<UInt>) {
        // A thread cannot read its own registers while it runs, so a frame
        // record is laid out by hand.
        let record = UnsafeMutablePointer<UInt>.allocate(capacity: 4)
        defer { record.deallocate() }
        record.initialize(repeating: 0, count: 4)
        record[1] = 0x1000
        let base = UInt(bitPattern: record)
        _ = read(pthread_mach_thread_np(pthread_self()), into: state)
        #if arch(arm64)
        state.pointee.__pc = 0x1000
        state.pointee.__sp = UInt64(base)
        state.pointee.__fp = UInt64(base)
        #else
        state.pointee.__rip = 0x1000
        state.pointee.__rsp = UInt64(base)
        state.pointee.__rbp = UInt64(base)
        #endif
        _ = walk(state, MainStack(port: 0, top: base + 32, size: 32), into: frames)
    }
}

/// The images the frames of one line lie in, by file name and UUID, so a frame
/// can be resolved later against the same build and no path is logged.
struct StackImages {
    private var list: [String] = []
    private var indexes: [UInt: Int] = [:]

    /// `name|UUID` for each image, in the order the frames refer to them.
    var table: String { list.joined(separator: ";") }

    /// Names are written for this many of the innermost frames, and for every
    /// frame of Dot's own.
    private static let innermostNamed = 12

    /// The frames as `image:offset`, innermost first, and as `frame=symbol`
    /// the nearest symbol below the ones worth naming. An image lists only
    /// some of its symbols, so a name outside Dot's own image is a hint.
    mutating func describe(_ addresses: [UInt]) -> (frames: String, names: String) {
        var frames: [String] = []
        var names: [String] = []
        let own = UInt(bitPattern: #dsohandle)
        for (position, address) in addresses.enumerated() {
            var info = Dl_info()
            guard let pointer = UnsafeRawPointer(bitPattern: address),
                  dladdr(pointer, &info) != 0, let base = info.dli_fbase
            else {
                frames.append("?")
                continue
            }
            let start = UInt(bitPattern: base)
            let index = indexes[start] ?? {
                let path = info.dli_fname.map { String(cString: $0) } ?? "?"
                list.append("\((path as NSString).lastPathComponent)|\(Self.uuid(at: base) ?? "?")")
                indexes[start] = list.count - 1
                return list.count - 1
            }()
            frames.append("\(index):0x\(String(address - start, radix: 16))")
            if position < Self.innermostNamed || start == own, let name = info.dli_sname {
                names.append("\(position)=\(String(cString: name))")
            }
        }
        return (frames.joined(separator: ","), names.joined(separator: ","))
    }

    /// The UUID the linker gave the image whose header is at `header`.
    static func uuid(at header: UnsafeRawPointer) -> String? {
        let mach = header.load(as: mach_header_64.self)
        guard mach.magic == MH_MAGIC_64 else { return nil }
        var command = header + MemoryLayout<mach_header_64>.size
        for _ in 0..<mach.ncmds {
            let load = command.load(as: load_command.self)
            if load.cmd == LC_UUID {
                return UUID(uuid: command.loadUnaligned(as: uuid_command.self).uuid).uuidString
            }
            command += Int(load.cmdsize)
        }
        return nil
    }
}

import Darwin
import DotCore

/// The main thread's CPU time and the process's faults, page-ins and time on
/// the run queue, read together so that two readings describe one stretch.
///
/// A frame that arrives late leaves one of four marks. The main thread was
/// working, and its user time grew by about the length of the gap. The kernel
/// was bringing memory back for it, and its system time and the page faults
/// grew, with page-ins when the memory came from disk. The process waited for
/// a core, and its time on the run queue grew faster than its CPU time. Or
/// none of these grew, and the main thread was waiting: on a lock, on a reply
/// from another process, or on the system.
struct ExecutionSample: Equatable, Sendable {
    /// The main thread's user time, in nanoseconds.
    let mainUserNS: UInt64
    /// The main thread's system time, in nanoseconds.
    let mainSystemNS: UInt64
    /// Page faults of the process, soft and hard.
    let faults: Int
    /// Pages the process read back from disk.
    let pageins: UInt64
    /// CPU time of every thread of the process, in nanoseconds.
    let cpuNS: UInt64
    /// Time the process's threads were runnable, running or waiting for a
    /// core, in nanoseconds.
    let runnableNS: UInt64

    /// Reads the counters, or nil when the system refused one of them.
    ///
    /// It costs about two microseconds.
    @MainActor
    static func read() -> ExecutionSample? {
        var thread = thread_basic_info()
        var threadCount = mach_msg_type_number_t(
            MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let main = pthread_mach_thread_np(pthread_self())
        let threadStatus = withUnsafeMutablePointer(to: &thread) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(threadCount)) {
                thread_info(main, thread_flavor_t(THREAD_BASIC_INFO), $0, &threadCount)
            }
        }
        var usage = rusage_info_v4()
        let usageStatus = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        var faults = rusage()
        let faultStatus = getrusage(RUSAGE_SELF, &faults)
        guard threadStatus == KERN_SUCCESS, usageStatus == 0, faultStatus == 0 else { return nil }
        return ExecutionSample(
            mainUserNS: nanoseconds(thread.user_time),
            mainSystemNS: nanoseconds(thread.system_time),
            faults: faults.ru_minflt + faults.ru_majflt,
            pageins: usage.ri_pageins,
            cpuNS: nanoseconds(ticks: usage.ri_user_time + usage.ri_system_time),
            runnableNS: nanoseconds(ticks: usage.ri_runnable_time)
        )
    }

    private static func nanoseconds(_ time: time_value_t) -> UInt64 {
        UInt64(max(0, time.seconds)) * 1_000_000_000 + UInt64(max(0, time.microseconds)) * 1_000
    }

    /// The process times `proc_pid_rusage` reports are in Mach ticks.
    private static func nanoseconds(ticks: UInt64) -> UInt64 {
        UInt64(Double(ticks) * ticksToNanoseconds)
    }

    private static let ticksToNanoseconds: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return timebase.denom == 0 ? 1 : Double(timebase.numer) / Double(timebase.denom)
    }()
}

/// What one stretch of time cost the main thread and the process.
struct ExecutionDelta: Equatable, Sendable {
    /// The main thread's CPU time, user and system, in milliseconds.
    let mainCPUMS: Double
    /// The system part of the main thread's CPU time, in milliseconds.
    let mainSystemMS: Double
    /// Page faults of the process.
    let faults: Int
    /// Pages the process read back from disk.
    let pageins: Int
    /// How long the process's threads waited for a core, in milliseconds.
    let cpuWaitMS: Double

    init(mainCPUMS: Double, mainSystemMS: Double, faults: Int, pageins: Int, cpuWaitMS: Double) {
        self.mainCPUMS = mainCPUMS
        self.mainSystemMS = mainSystemMS
        self.faults = faults
        self.pageins = pageins
        self.cpuWaitMS = cpuWaitMS
    }

    init(from start: ExecutionSample, to end: ExecutionSample) {
        func ms(_ later: UInt64, _ earlier: UInt64) -> Double {
            later > earlier ? Double(later - earlier) / 1_000_000 : 0
        }
        let mainSystem = ms(end.mainSystemNS, start.mainSystemNS)
        mainCPUMS = ms(end.mainUserNS, start.mainUserNS) + mainSystem
        mainSystemMS = mainSystem
        faults = max(0, end.faults - start.faults)
        pageins = end.pageins > start.pageins ? Int(end.pageins - start.pageins) : 0
        // Time on the run queue counts the time spent running as well, so the
        // wait is what is left once the CPU time is taken out.
        cpuWaitMS = max(0, ms(end.runnableNS, start.runnableNS) - ms(end.cpuNS, start.cpuNS))
    }

    /// The fields a log line carries for the stretch.
    var fields: [String: LogValue] {
        [
            "main_cpu_ms": .double((mainCPUMS * 10).rounded() / 10),
            "main_sys_ms": .double((mainSystemMS * 10).rounded() / 10),
            "faults": .int(faults),
            "pageins": .int(pageins),
            "cpu_wait_ms": .double((cpuWaitMS * 10).rounded() / 10),
        ]
    }
}

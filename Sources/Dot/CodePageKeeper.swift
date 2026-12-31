import AppKit
import Darwin
import DotCore

/// Keeps the code Dot draws with in memory while Dot is idle.
///
/// macOS drops the code pages of an idle app when memory is short, and the
/// main thread then waits for the disk in the middle of a card change. Reading
/// one byte of each page now and then marks it as used. The bytes go through a
/// pipe, so an address that is no longer mapped is an error and not a crash.
final class CodePageKeeper: @unchecked Sendable {
    /// The images a cold card change reads from disk, next to Dot itself.
    static let images: Set<String> = [
        "SwiftUI", "SwiftUICore", "AppKit", "vImage", "Gestures", "SkyLight", "CoreGraphics", "QuartzCore",
        "CoreText", "UIFoundation", "CoreUI", "SFSymbols", "ColorSync", "HIToolbox", "UIIntelligenceSupport",
        "CoreSpotlight", "libCGInterfaces.dylib", "WritingToolsUI",
    ]
    static let idleInterval: TimeInterval = 15
    /// While a card is up its next change can come at any moment, and a short
    /// memory takes pages back within ``idleInterval``.
    static let cardInterval: TimeInterval = 5
    /// Far below the capacity of a pipe, so a write never waits for its reader.
    private static let batch = Int(IOV_MAX)
    /// 128 MB of 16 KB pages. A take and Settings leave about 70 MB.
    static let defaultPageLimit = 8_192

    private let queue = DispatchQueue(label: "com.anandlo.dot.code-pages", qos: .utility)
    private let pageSize = Int(getpagesize())
    // Only on `queue`.
    private var pages = Set<UInt>()
    private var timer: DispatchSourceTimer?
    private var readings = 0
    private var isStarted = false
    private var isAsleep = false
    private var cardIsUp = false
    private let pageLimit: Int
    private let workspaceCenter: NotificationCenter
    private var observers: [NSObjectProtocol] = []

    init(
        pageLimit: Int = CodePageKeeper.defaultPageLimit,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.pageLimit = pageLimit
        self.workspaceCenter = workspaceCenter
        for (name, asleep) in [
            (NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false),
        ] {
            observers.append(workspaceCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                queue.async {
                    self.isAsleep = asleep
                    self.reconcileTimer()
                }
            })
        }
    }

    deinit {
        observers.forEach(workspaceCenter.removeObserver)
        timer?.cancel()
    }

    /// Remembers which pages of ``images`` are in memory now. Called when the
    /// cards have just been drawn.
    func learn() {
        queue.async { [self] in
            for range in Self.ranges() {
                pages.formUnion(residentPages(in: range).prefix(pageLimit - pages.count))
            }
            Log.shared.info("code_pages.learned", ["pages": .int(pages.count)])
        }
    }

    /// Reads the pages at once and then on a slow beat while a display is
    /// awake.
    func start() {
        queue.async { [self] in
            isStarted = true
            reconcileTimer()
        }
    }

    func stop() {
        queue.async { [self] in
            isStarted = false
            reconcileTimer()
        }
    }

    /// Reads at once and switches between the two beats.
    func setCardIsUp(_ isUp: Bool) {
        queue.async { [self] in
            guard cardIsUp != isUp else { return }
            cardIsUp = isUp
            timer?.cancel()
            timer = nil
            reconcileTimer()
        }
    }

    private func reconcileTimer() {
        guard isStarted, !isAsleep else {
            timer?.cancel()
            timer = nil
            return
        }
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now(), repeating: cardIsUp ? Self.cardInterval : Self.idleInterval, leeway: .milliseconds(500)
        )
        timer.setEventHandler { [weak self] in self?.read() }
        timer.resume()
        self.timer = timer
    }

    /// Reads one byte of every remembered page and returns how many it read.
    @discardableResult
    private func read() -> Int {
        var ends: [Int32] = [0, 0]
        guard !pages.isEmpty, pipe(&ends) == 0 else { return 0 }
        defer { ends.forEach { close($0) } }
        ends.forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }
        readings += 1
        let vectors = pages.map { iovec(iov_base: UnsafeMutableRawPointer(bitPattern: $0), iov_len: 1) }
        return stride(from: 0, to: vectors.count, by: Self.batch).reduce(0) { count, start in
            count + Self.read(vectors[start ..< min(start + Self.batch, vectors.count)], through: ends)
        }
    }

    /// One unreadable page fails the whole write, so the batch is halved until
    /// that page is alone.
    private static func read(_ batch: ArraySlice<iovec>, through ends: [Int32]) -> Int {
        let written = batch.withUnsafeBufferPointer { writev(ends[1], $0.baseAddress, Int32($0.count)) }
        if written > 0 {
            var sink = [UInt8](repeating: 0, count: written)
            var left = written
            while left > 0 {
                let taken = Darwin.read(ends[0], &sink, left)
                guard taken > 0 else { break }
                left -= taken
            }
        }
        guard written < batch.count, batch.count > 1 else { return max(written, 0) }
        let middle = batch.startIndex + batch.count / 2
        return read(batch[..<middle], through: ends) + read(batch[middle...], through: ends)
    }

    private func residentPages(in range: Range<UInt>) -> [UInt] {
        let first = range.lowerBound & ~UInt(pageSize - 1)
        let count = (Int(range.upperBound - first) + pageSize - 1) / pageSize
        guard count > 0, let start = UnsafeRawPointer(bitPattern: first) else { return [] }
        var states = [CChar](repeating: 0, count: count)
        guard mincore(start, count * pageSize, &states) == 0 else { return [] }
        return states.indices.lazy
            .filter { Int32(states[$0]) & MINCORE_INCORE != 0 }
            .map { first + UInt($0 * self.pageSize) }
    }

    /// The segments of the images to keep, without the link edit data, which
    /// the system's libraries share as one block.
    private static func ranges() -> [Range<UInt>] {
        var ranges: [Range<UInt>] = []
        for index in 0 ..< _dyld_image_count() {
            guard let header = _dyld_get_image_header(index), let path = _dyld_get_image_name(index) else { continue }
            let name = URL(fileURLWithPath: String(cString: path)).lastPathComponent
            guard index == 0 || images.contains(name) else { continue }
            let slide = UInt(bitPattern: _dyld_get_image_vmaddr_slide(index))
            var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
            for _ in 0 ..< header.pointee.ncmds {
                let load = command.loadUnaligned(as: load_command.self)
                if load.cmd == UInt32(LC_SEGMENT_64) {
                    let segment = command.loadUnaligned(as: segment_command_64.self)
                    let label = withUnsafeBytes(of: segment.segname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                    if label != SEG_LINKEDIT, segment.initprot & VM_PROT_READ != 0, segment.vmsize > 0 {
                        let start = UInt(segment.vmaddr) &+ slide
                        ranges.append(start ..< start + UInt(segment.vmsize))
                    }
                }
                command = command.advanced(by: Int(load.cmdsize))
            }
        }
        return ranges
    }

    #if DEBUG
    func debugResidentPages(in range: Range<UInt>) -> [UInt] { residentPages(in: range) }
    func debugRead() -> Int { queue.sync { read() } }
    var debugPages: Set<UInt> { queue.sync { pages } }
    func debugReplacePages(_ replacement: Set<UInt>) { queue.sync { pages = replacement } }
    var debugIsRunning: Bool { queue.sync { timer != nil } }
    var debugReadings: Int { queue.sync { readings } }
    var debugCardIsUp: Bool { queue.sync { cardIsUp } }
    #endif
}

import AppKit
import XCTest
@testable import Dot

final class CodePageKeeperTests: XCTestCase {
    private let pageSize = Int(getpagesize())

    private func isResident(_ page: UInt) -> Bool {
        var state: CChar = 0
        guard let address = UnsafeRawPointer(bitPattern: page), mincore(address, pageSize, &state) == 0 else { return false }
        return Int32(state) & MINCORE_INCORE != 0
    }

    /// A mapped file whose pages are on disk only.
    private func mappedFile(pages: Int) throws -> UnsafeMutableRawPointer {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("code-pages-\(UUID().uuidString)")
        let descriptor = open(url.path, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor); try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(fcntl(descriptor, F_NOCACHE, 1), 0)
        let length = pages * pageSize
        var buffer: UnsafeMutableRawPointer?
        XCTAssertEqual(posix_memalign(&buffer, pageSize, length), 0)
        let bytes = try XCTUnwrap(buffer)
        defer { free(bytes) }
        memset(bytes, 7, length)
        XCTAssertEqual(write(descriptor, bytes, length), length)
        XCTAssertEqual(fsync(descriptor), 0)
        let mapped = try XCTUnwrap(mmap(nil, length, PROT_READ, MAP_FILE | MAP_PRIVATE, descriptor, 0))
        XCTAssertNotEqual(mapped, MAP_FAILED)
        return mapped
    }

    func testReadingBringsPagesBackFromDisk() throws {
        let count = 1_500
        let mapped = try mappedFile(pages: count)
        defer { munmap(mapped, count * pageSize) }
        let pages = (0 ..< count).map { UInt(bitPattern: mapped) + UInt($0 * pageSize) }
        XCTAssertLessThan(pages.filter(isResident).count, count / 2, "the file was in memory from the start")
        let keeper = CodePageKeeper(workspaceCenter: NotificationCenter())
        let range = pages[0] ..< pages[0] + UInt(count * pageSize)
        XCTAssertLessThan(keeper.debugResidentPages(in: range).count, count / 2, "a page on disk counts as in memory")
        keeper.debugReplacePages(Set(pages))
        XCTAssertEqual(keeper.debugRead(), count)
        XCTAssertEqual(pages.filter(isResident).count, count)
        XCTAssertEqual(keeper.debugResidentPages(in: range), pages)
    }

    func testAnUnmappedPageCostsOnlyItself() throws {
        let count = 1_500
        let mapped = try mappedFile(pages: count)
        defer { munmap(mapped, count * pageSize) }
        let gaps = [0, 700, count - 1]
        for gap in gaps { XCTAssertEqual(munmap(mapped + gap * pageSize, pageSize), 0) }
        let pages = (0 ..< count).map { UInt(bitPattern: mapped) + UInt($0 * pageSize) }
        let keeper = CodePageKeeper(workspaceCenter: NotificationCenter())
        keeper.debugReplacePages(Set(pages))
        XCTAssertEqual(keeper.debugRead(), count - gaps.count)
        let missed = pages.indices.filter { !gaps.contains($0) && !isResident(pages[$0]) }
        XCTAssertEqual(missed, [])
    }

    func testLearningKeepsTheDrawingCodeWithinTheLimit() {
        let keeper = CodePageKeeper(workspaceCenter: NotificationCenter())
        keeper.learn()
        let pages = keeper.debugPages
        XCTAssertGreaterThan(pages.count, 100)
        XCTAssertLessThanOrEqual(pages.count, CodePageKeeper.defaultPageLimit)
        XCTAssertTrue(pages.allSatisfy { $0 % UInt(pageSize) == 0 })
        XCTAssertEqual(keeper.debugRead(), pages.count, "a learned page could not be read")
    }

    func testLearningStopsAtTheLimit() {
        let keeper = CodePageKeeper(pageLimit: 50, workspaceCenter: NotificationCenter())
        keeper.learn()
        keeper.learn()
        XCTAssertEqual(keeper.debugPages.count, 50)
    }

    /// The system's libraries share one block of link edit data of over 1 GB.
    func testLinkEditDataIsNotKept() throws {
        let index = try XCTUnwrap((0 ..< _dyld_image_count()).first {
            String(cString: _dyld_get_image_name($0)).hasSuffix("/SwiftUI")
        })
        let header = try XCTUnwrap(_dyld_get_image_header(index))
        var size: UInt = 0
        let start = try header.withMemoryRebound(to: mach_header_64.self, capacity: 1) {
            UInt(bitPattern: try XCTUnwrap(getsegmentdata($0, SEG_LINKEDIT, &size)))
        }
        let keeper = CodePageKeeper(workspaceCenter: NotificationCenter())
        XCTAssertFalse(keeper.debugResidentPages(in: start ..< start + size).isEmpty, "nothing to tell apart")
        keeper.learn()
        XCTAssertFalse(keeper.debugPages.contains { $0 >= start && $0 < start + size })
    }

    func testReadingRestsWhileTheDisplaysSleep() {
        let center = NotificationCenter()
        let keeper = CodePageKeeper(workspaceCenter: center)
        XCTAssertFalse(keeper.debugIsRunning)
        keeper.start()
        XCTAssertTrue(keeper.debugIsRunning)
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertFalse(keeper.debugIsRunning)
        keeper.start()
        XCTAssertFalse(keeper.debugIsRunning, "a start read for a sleeping display")
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertTrue(keeper.debugIsRunning)
        keeper.stop()
        XCTAssertFalse(keeper.debugIsRunning)
    }

    /// A card switches to the fast beat with a reading of its own, once.
    func testACardReadsAtOnce() throws {
        let mapped = try mappedFile(pages: 4)
        defer { munmap(mapped, 4 * pageSize) }
        let keeper = CodePageKeeper(workspaceCenter: NotificationCenter())
        keeper.debugReplacePages([UInt(bitPattern: mapped)])
        func wait(for readings: Int) -> Bool {
            let deadline = Date().addingTimeInterval(3)
            while keeper.debugReadings < readings, Date() < deadline { usleep(5_000) }
            return keeper.debugReadings >= readings
        }
        keeper.start()
        XCTAssertTrue(wait(for: 1))
        keeper.setCardIsUp(true)
        XCTAssertTrue(wait(for: 2), "the card waited for the slow beat")
        keeper.setCardIsUp(true)
        usleep(100_000)
        XCTAssertEqual(keeper.debugReadings, 2, "a card that was already up read again")
        keeper.stop()
        keeper.setCardIsUp(false)
        XCTAssertFalse(keeper.debugIsRunning, "a card that closed started a stopped keeper")
    }

    func testAKeeperThatIsGoneStopsReading() {
        weak var released: CodePageKeeper?
        autoreleasepool {
            let keeper = CodePageKeeper(workspaceCenter: NotificationCenter())
            keeper.start()
            XCTAssertTrue(keeper.debugIsRunning)
            released = keeper
        }
        XCTAssertNil(released)
    }
}

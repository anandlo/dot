import AppKit
import XCTest

/// A window whose queued release is gone before the press reaches it, as a
/// text view on a CI runner found it.
private final class ReleaseLosingWindow: OffscreenWindow {
    private(set) var removed = 0

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            // Waits for the first, so that a release still on its way to the
            // queue is not missed.
            var patience = Date(timeIntervalSinceNow: 5)
            while NSApplication.shared.nextEvent(
                matching: .leftMouseUp, until: patience, inMode: .default, dequeue: true
            ) != nil {
                removed += 1
                patience = .distantPast
            }
        }
        super.sendEvent(event)
    }
}

/// Says whether a press reached it, and tracks it as any text field does.
private final class PressedField: NSTextField {
    private(set) var presses = 0

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        presses += 1
        super.mouseDown(with: event)
    }
}

/// Counts its presses and releases, and does not track.
private final class UntrackingView: NSView {
    private(set) var presses = 0
    private(set) var releases = 0

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { presses += 1 }
    override func mouseUp(with event: NSEvent) { releases += 1 }
}

/// A control that takes three releases from the queue and puts two back, as a
/// tracking loop leaves behind those that were posted after it had its own.
private final class LeftOversView: NSView {
    private(set) var presses = 0
    private(set) var releases = 0

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        presses += 1
        guard let window else { return }
        let taken = (1...3).compactMap { _ in window.nextEvent(matching: .leftMouseUp) }
        for release in taken.dropFirst() {
            window.postEvent(release, atStart: false)
        }
    }

    override func mouseUp(with event: NSEvent) {
        releases += 1
    }
}

@MainActor
final class ClickTestSupportTests: XCTestCase {
    private let point = NSPoint(x: 100, y: 32)
    private let size = CGSize(width: 200, height: 80)

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
    }

    func testAClickReturnsThoughItsQueuedReleaseWasTaken() throws {
        let window = shown(ReleaseLosingWindow(size: size))
        defer { window.close() }
        let field = PressedField(string: "words")
        field.frame = NSRect(x: 20, y: 20, width: 160, height: 24)
        window.contentView?.addSubview(field)

        let rescue = try rescue(window)
        let trouble = try pressAndRelease(window, at: point)

        XCTAssertEqual(window.removed, 1, "the queued release was not removed")
        XCTAssertGreaterThan(trouble.queuedAgain, 0, "the release was not told as queued again")
        XCTAssertGreaterThan(trouble.foundNone, 0, "the release was not told as gone")
        XCTAssertEqual(rescue.count, 0, "the click waited for a release that never came")
        XCTAssertEqual(field.presses, 1, "the press did not reach the field")
        assertNoReleaseQueued()
    }

    func testAClickLeavesNoReleaseOnTheQueue() throws {
        let window = shown(OffscreenWindow(size: size))
        defer { window.close() }
        let view = LeftOversView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
        window.contentView?.addSubview(view)

        let rescue = try rescue(window)
        try pressAndRelease(window, at: point)

        XCTAssertEqual(rescue.count, 0, "a later release never came")
        XCTAssertEqual(view.presses, 1, "the press did not reach the control")
        XCTAssertEqual(view.releases, 0, "a control that took its release was sent another")
        assertNoReleaseQueued()
    }

    func testAPressThatFindsItsReleaseHasNothingToTell() throws {
        let window = shown(OffscreenWindow(size: size))
        defer { window.close() }
        let field = PressedField(string: "words")
        field.frame = NSRect(x: 20, y: 20, width: 160, height: 24)
        window.contentView?.addSubview(field)

        let trouble = try pressAndRelease(window, at: point)

        XCTAssertEqual(trouble, ReleaseTrouble())
        XCTAssertEqual(field.presses, 1, "the press did not reach the field")
        assertNoReleaseQueued()
    }

    func testAControlThatDoesNotTrackGetsOneRelease() throws {
        let window = shown(OffscreenWindow(size: size))
        defer { window.close() }
        let view = UntrackingView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
        window.contentView?.addSubview(view)

        let trouble = try pressAndRelease(window, at: point)

        XCTAssertEqual(trouble, ReleaseTrouble())
        XCTAssertEqual(view.presses, 1, "the press did not reach the control")
        XCTAssertEqual(view.releases, 1, "the control was not released once")
        assertNoReleaseQueued()
    }

    private func shown<Window: NSWindow>(_ window: Window) -> Window {
        window.orderFrontRegardless()
        window.makeKey()
        return window
    }

    /// Ends the wait of a click that would otherwise hang the suite: another
    /// release after every five seconds of a tracking loop.
    private func rescue(_ window: NSWindow) throws -> QueuedRelease {
        let release = QueuedRelease(try primaryButtonEvent(.leftMouseUp, in: window, at: point))
        let deadline = Timer(
            timeInterval: 5, target: release, selector: #selector(QueuedRelease.post),
            userInfo: nil, repeats: true
        )
        RunLoop.main.add(deadline, forMode: .eventTracking)
        addTeardownBlock { @MainActor in deadline.invalidate() }
        return release
    }

    /// Looks in the event tracking mode and for a little while, so that a
    /// release still being posted again is found too.
    private func assertNoReleaseQueued() {
        XCTAssertNil(
            NSApplication.shared.nextEvent(
                matching: .leftMouseUp, until: Date(timeIntervalSinceNow: 0.3),
                inMode: .eventTracking, dequeue: true
            ),
            "a release was left on the queue"
        )
    }
}

import AppKit
import XCTest

/// What a press needed beyond the one release queued ahead of it.
struct ReleaseTrouble: Equatable {
    /// How often the release was queued again while the press was handled.
    var queuedAgain = 0
    /// How many of those times no release was waiting on the queue.
    var foundNone = 0
}

/// A release of the primary button that can be put on the event queue, how
/// often it has been, and how often none was waiting when it was put again.
@MainActor
final class QueuedRelease: NSObject {
    private let event: NSEvent
    private(set) var count = 0
    private(set) var foundNone = 0

    var trouble: ReleaseTrouble {
        ReleaseTrouble(queuedAgain: max(0, count - 1), foundNone: foundNone)
    }

    init(_ event: NSEvent) {
        self.event = event
    }

    @objc func post() {
        NSApplication.shared.postEvent(event, atStart: false)
        count += 1
    }

    /// Queues the release for a press that is still being handled.
    @objc func postAgain() {
        if NSApplication.shared.nextEvent(
            matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: false
        ) == nil {
            foundNone += 1
        }
        post()
        // A press that nothing ends never gets to tell of itself.
        if count == 50 { report("so far") }
    }

    /// One line on the test log, under the name of the running test.
    func report(_ when: String) {
        let told = "queued again \(trouble.queuedAgain), none waiting \(trouble.foundNone)"
        fputs("CLICK-RELEASE \(when): \(told), at \(event.locationInWindow) of window \(event.windowNumber)\n", stderr)
    }
}

/// An event of the primary button at a point of a window.
@MainActor
func primaryButtonEvent(
    _ type: NSEvent.EventType, in window: NSWindow, at point: NSPoint
) throws -> NSEvent {
    try XCTUnwrap(NSEvent.mouseEvent(
        with: type,
        location: point,
        modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber,
        context: nil,
        eventNumber: 1,
        clickCount: 1,
        pressure: type == .leftMouseDown ? 1 : 0
    ))
}

/// Presses and releases the primary button at a point of a window.
///
/// A text view tracks a press in a loop of its own and waits for the release on
/// the event queue, while a control that does not track returns at once. So the
/// release is queued before the press is sent, and queued again for as long as
/// the press is being handled in the event tracking mode, because a release
/// that has gone from the queue would keep that loop waiting for ever.
/// Afterwards no release stays queued, and one is delivered here when the press
/// took none. A press that needed the release again says so on the test log.
@MainActor
@discardableResult
func pressAndRelease(_ window: NSWindow, at point: NSPoint) throws -> ReleaseTrouble {
    let application = NSApplication.shared
    let down = try primaryButtonEvent(.leftMouseDown, in: window, at: point)
    let release = QueuedRelease(try primaryButtonEvent(.leftMouseUp, in: window, at: point))
    release.post()
    let again = Timer(
        timeInterval: 0.1, target: release, selector: #selector(QueuedRelease.postAgain),
        userInfo: nil, repeats: true
    )
    RunLoop.current.add(again, forMode: .eventTracking)
    window.sendEvent(down)
    again.invalidate()

    var left: [NSEvent] = []
    while let queued = application.nextEvent(
        matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true
    ) {
        left.append(queued)
    }
    if left.count >= release.count, let untaken = left.first {
        window.sendEvent(untaken)
    }
    if release.trouble != ReleaseTrouble() { release.report("after the press") }
    return release.trouble
}

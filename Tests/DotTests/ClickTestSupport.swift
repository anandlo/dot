import AppKit
import XCTest

/// A release of the primary button that can be put on the event queue, and
/// how often it has been.
@MainActor
final class QueuedRelease: NSObject {
    private let event: NSEvent
    private(set) var count = 0

    init(_ event: NSEvent) {
        self.event = event
    }

    @objc func post() {
        NSApplication.shared.postEvent(event, atStart: false)
        count += 1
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
/// took none.
@MainActor
func pressAndRelease(_ window: NSWindow, at point: NSPoint) throws {
    let application = NSApplication.shared
    let down = try primaryButtonEvent(.leftMouseDown, in: window, at: point)
    let release = QueuedRelease(try primaryButtonEvent(.leftMouseUp, in: window, at: point))
    release.post()
    let again = Timer(
        timeInterval: 0.1, target: release, selector: #selector(QueuedRelease.post),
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
}
